package com.macconnect.companion.networking

import android.util.Base64
import com.macconnect.companion.calls.CallSyncBridge
import com.macconnect.companion.calls.CallTransportDelegate
import com.macconnect.companion.clipboard.ClipboardSyncBridge
import com.macconnect.companion.clipboard.ClipboardSyncController
import com.macconnect.companion.device.DeviceProfileSnapshot
import com.macconnect.companion.device.DeviceTelemetryBridge
import com.macconnect.companion.device.TelemetryTransport
import com.macconnect.companion.files.FileTransferBridge
import com.macconnect.companion.notifications.NotificationSyncBridge
import com.macconnect.companion.pairing.PairedMacTrust
import com.macconnect.companion.pairing.PairingClient
import com.macconnect.companion.security.AppLogger
import com.macconnect.companion.security.KeystoreStorageProtocol
import com.macconnect.companion.security.LogLevel
import com.macconnect.companion.security.TlsPinningFactory
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONObject
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

sealed class SessionConnectionState {
    data object Unpaired : SessionConnectionState()
    data object Disconnected : SessionConnectionState()
    data object ConnectingTls : SessionConnectionState()
    data object Authenticating : SessionConnectionState()
    data class Connected(val rttMs: Int?, val lastSyncMs: Long) : SessionConnectionState()
    data class Reconnecting(val attempt: Int, val nextRetrySeconds: Long) : SessionConnectionState()
    data object Revoked : SessionConnectionState()
    data class Error(val message: String) : SessionConnectionState()
}

/**
 * TLS 1.3 pinned WebSocket client handling `auth.challenge` -> `auth.verify` -> `auth.ack`,
 * 15s `system.ping`/`system.pong` heartbeats, missed-pong detection, and exponential backoff reconnect.
 */
class MacConnectWebSocketClient(
    private val keystore: KeystoreStorageProtocol,
    private val pairingClient: PairingClient,
    private val onStateChanged: (SessionConnectionState) -> Unit,
    private val onTrustUpdated: (PairedMacTrust) -> Unit,
) : NotificationSyncBridge.TransportDelegate,
    ClipboardSyncController.TransportDelegate,
    TelemetryTransport,
    CallTransportDelegate {
    private val scheduler: ScheduledExecutorService = Executors.newSingleThreadScheduledExecutor()
    private val shouldStayConnected = AtomicBoolean(false)
    private val sessionAuthenticated = AtomicBoolean(false)
    private val reconnectAttempt = AtomicInteger(0)
    private val pingSeq = AtomicInteger(0)
    private val missedPongs = AtomicInteger(0)
    private val lastPingSentMs = AtomicLong(0L)

    override fun isAuthenticated(): Boolean = sessionAuthenticated.get() && activeSocket != null

    override fun sendAuthenticatedJson(envelopeJson: JSONObject): Boolean {
        val socket = activeSocket
        val isAuthed = sessionAuthenticated.get()
        if (!isAuthed || socket == null) {
            AppLogger.log(
                LogLevel.WARN,
                "WebSocket",
                "Blocked outbound type=${envelopeJson.optString("type")} auth=$isAuthed socketPresent=${socket != null}",
            )
            return false
        }
        return socket.send(envelopeJson.toString())
    }

    fun sendDeviceInfoUpdate(profile: DeviceProfileSnapshot): Boolean {
        val deviceId = runCatching { keystore.getOrCreateDeviceIdHex() }.getOrNull() ?: return false
        val infoEnvelope = JSONObject().apply {
            put("id", UUID.randomUUID().toString())
            put("type", MessageType.DEVICE_INFO.wireValue)
            put("timestamp", System.currentTimeMillis())
            put("deviceId", deviceId)
            put("version", ProtocolEnvelope.SUPPORTED_VERSION)
            put("payload", buildDeviceInfoJson(deviceId, profile))
        }
        val sent = sendAuthenticatedJson(infoEnvelope)
        if (sent) {
            AppLogger.log(
                LogLevel.INFO,
                "Clipboard",
                "Sent device.info capability update clipboardPush=${ClipboardSyncBridge.getOrNull()?.getPolicy()?.syncEnabled == true}",
            )
        }
        return sent
    }

    override fun sendBatteryTelemetry(telemetryJson: JSONObject): Boolean {
        val deviceId = runCatching { keystore.getOrCreateDeviceIdHex() }.getOrNull() ?: return false
        val envelope = JSONObject().apply {
            put("id", UUID.randomUUID().toString())
            put("type", MessageType.TELEMETRY_BATTERY.wireValue)
            put("timestamp", System.currentTimeMillis())
            put("deviceId", deviceId)
            put("version", ProtocolEnvelope.SUPPORTED_VERSION)
            put("payload", telemetryJson)
        }
        return sendAuthenticatedJson(envelope)
    }

    override fun sendCallEvent(payloadJson: JSONObject): Boolean {
        val deviceId = runCatching { keystore.getOrCreateDeviceIdHex() }.getOrNull() ?: return false
        val envelope = JSONObject().apply {
            put("id", UUID.randomUUID().toString())
            put("type", MessageType.CALL_EVENT.wireValue)
            put("timestamp", System.currentTimeMillis())
            put("deviceId", deviceId)
            put("version", ProtocolEnvelope.SUPPORTED_VERSION)
            put("payload", payloadJson)
        }
        return sendAuthenticatedJson(envelope)
    }

    private val socketLock = Any()

    @Volatile
    private var activeSocket: WebSocket? = null

    @Volatile
    private var cachedPinClient: Pair<String, okhttp3.OkHttpClient>? = null

    @Volatile
    private var heartbeatTask: ScheduledFuture<*>? = null

    @Volatile
    private var reconnectTask: ScheduledFuture<*>? = null

    @Volatile
    private var currentTrust: PairedMacTrust? = null

    @Volatile
    private var currentProfile: DeviceProfileSnapshot? = null

    @Volatile
    var safFilesAuthorized: Boolean = false

    @Volatile
    var mediaPhotosAuthorized: Boolean = false

    fun connect(trust: PairedMacTrust, profile: DeviceProfileSnapshot) {
        synchronized(socketLock) {
            if (sessionAuthenticated.get() && activeSocket != null && currentTrust == trust) {
                currentProfile = profile
                return
            }
            currentTrust = trust
            currentProfile = profile
            shouldStayConnected.set(true)
            reconnectAttempt.set(0)
            openSocket(trust, profile)
        }
    }

    fun updateEndpointAndReconnect(host: String, port: Int) {
        val existing = currentTrust ?: return
        val profile = currentProfile ?: return
        if (existing.macHost == host && existing.macPort == port) return
        val updated = existing.copy(macHost = host, macPort = port)
        pairingClient.saveTrust(updated)
        currentTrust = updated
        onTrustUpdated(updated)
        if (shouldStayConnected.get()) {
            openSocket(updated, profile)
        }
    }

    fun disconnect() {
        shouldStayConnected.set(false)
        sessionAuthenticated.set(false)
        NotificationSyncBridge.unregisterTransport(this)
        ClipboardSyncBridge.getOrNull()?.unregisterTransport(this)
        FileTransferBridge.getOrNull()?.stopSession(cancelTransfers = false)
        DeviceTelemetryBridge.getOrNull()?.stopSession()
        CallSyncBridge.getOrNull()?.unregisterTransport(this)
        cancelTimers()
        activeSocket?.close(1000, "User disconnected")
        activeSocket = null
        onStateChanged(if (currentTrust == null) SessionConnectionState.Unpaired else SessionConnectionState.Disconnected)
    }

    private fun getOrCreatePinnedClient(fingerprint: String): okhttp3.OkHttpClient {
        val existing = cachedPinClient
        if (existing != null && existing.first == fingerprint) {
            return existing.second
        }
        val created = TlsPinningFactory.createPinnedClient(fingerprint, callTimeoutSeconds = 30)
        cachedPinClient = fingerprint to created
        return created
    }

    private fun openSocket(trust: PairedMacTrust, profile: DeviceProfileSnapshot) {
        synchronized(socketLock) {
            sessionAuthenticated.set(false)
            cancelTimers()
            val previous = activeSocket
            activeSocket = null
            previous?.cancel()
            onStateChanged(SessionConnectionState.ConnectingTls)

            val deviceId = keystore.getOrCreateDeviceIdHex()
            val effectiveTrust = if (System.currentTimeMillis() + 60_000 >= trust.accessTokenExpiresAtMs) {
                runCatching { pairingClient.refreshTokens(trust) }.getOrElse {
                    onStateChanged(SessionConnectionState.Revoked)
                    shouldStayConnected.set(false)
                    return
                }
            } else {
                trust
            }
            currentTrust = effectiveTrust
            onTrustUpdated(effectiveTrust)

            val client = getOrCreatePinnedClient(effectiveTrust.macCertFingerprint)
            val request = Request.Builder()
                .url("https://${effectiveTrust.macHost}:${effectiveTrust.macPort}/v1/ws")
                .header("Authorization", "Bearer ${effectiveTrust.accessToken}")
                .header("X-MacConnect-Device-Id", deviceId)
                .build()

            activeSocket = client.newWebSocket(
                request,
                object : WebSocketListener() {
                    override fun onOpen(webSocket: WebSocket, response: Response) {
                        if (webSocket !== activeSocket) return
                        AppLogger.log(LogLevel.INFO, "WebSocket", "TLS 1.3 WebSocket opened; awaiting auth.challenge")
                        onStateChanged(SessionConnectionState.Authenticating)
                    }

                    override fun onMessage(webSocket: WebSocket, text: String) {
                        if (webSocket !== activeSocket) return
                        handleMessage(webSocket, text, deviceId, profile)
                    }

                    override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                        if (webSocket !== activeSocket) return
                        webSocket.close(code, reason)
                        if (!shouldReconnectAfterClose(code)) {
                            AppLogger.log(LogLevel.WARN, "WebSocket", "Revoked/unauthorized WS close code=$code")
                        }
                    }

                    override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                        if (webSocket !== activeSocket) return
                        activeSocket = null
                        sessionAuthenticated.set(false)
                        unregisterSessionBridges()
                        cancelTimers()
                        if (!shouldReconnectAfterClose(code)) {
                            shouldStayConnected.set(false)
                            onStateChanged(SessionConnectionState.Revoked)
                        } else if (shouldStayConnected.get()) {
                            scheduleReconnect()
                        } else {
                            onStateChanged(SessionConnectionState.Disconnected)
                        }
                    }

                    override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                        if (webSocket !== activeSocket) return
                        activeSocket = null
                        sessionAuthenticated.set(false)
                        unregisterSessionBridges()
                        cancelTimers()
                        val code = response?.code
                        AppLogger.log(LogLevel.WARN, "WebSocket", "WebSocket failure code=$code: ${t.message}")
                        if (code == 401 || code == 403) {
                            val refreshed = runCatching { pairingClient.refreshTokens(effectiveTrust) }.getOrNull()
                            if (refreshed != null) {
                                currentTrust = refreshed
                                onTrustUpdated(refreshed)
                            } else {
                                shouldStayConnected.set(false)
                                onStateChanged(SessionConnectionState.Revoked)
                                return
                            }
                        }
                        if (shouldStayConnected.get()) {
                            scheduleReconnect()
                        } else {
                            onStateChanged(SessionConnectionState.Error(t.message ?: "Connection failed"))
                        }
                    }
                },
            )
        }
    }

    private fun unregisterSessionBridges() {
        NotificationSyncBridge.unregisterTransport(this)
        ClipboardSyncBridge.getOrNull()?.unregisterTransport(this)
        FileTransferBridge.getOrNull()?.stopSession(cancelTransfers = false)
        DeviceTelemetryBridge.getOrNull()?.stopSession()
        CallSyncBridge.getOrNull()?.unregisterTransport(this)
    }

    private fun handleMessage(
        webSocket: WebSocket,
        rawText: String,
        deviceId: String,
        profile: DeviceProfileSnapshot,
    ) {
        val env = runCatching { JSONObject(rawText) }.getOrNull() ?: return
        val type = env.optString("type", "")
        val payload = env.optJSONObject("payload") ?: return

        when (type) {
            MessageType.AUTH_CHALLENGE.wireValue -> {
                val nonce = payload.optString("nonce", "")
                val challengeId = env.optString("id", "")
                val clientTs = System.currentTimeMillis()
                val signedBytes = "$nonce|$deviceId|$clientTs".toByteArray(Charsets.UTF_8)
                val sigB64 = Base64.encodeToString(keystore.signChallenge(signedBytes), Base64.NO_WRAP)

                val verifyPayload = JSONObject().apply {
                    put("kind", "auth_verify")
                    put("nonce", nonce)
                    put("clientTimestampMs", clientTs)
                    put("signatureBase64", sigB64)
                    put("deviceInfo", buildDeviceInfoJson(deviceId, profile))
                }

                val verifyEnvelope = JSONObject().apply {
                    put("id", UUID.randomUUID().toString())
                    put("type", MessageType.AUTH_VERIFY.wireValue)
                    put("timestamp", clientTs)
                    put("correlationId", challengeId)
                    put("deviceId", deviceId)
                    put("version", ProtocolEnvelope.SUPPORTED_VERSION)
                    put("payload", verifyPayload)
                }
                webSocket.send(verifyEnvelope.toString())
            }

            MessageType.AUTH_ACK.wireValue -> {
                if (payload.optBoolean("authenticated", false)) {
                    reconnectAttempt.set(0)
                    missedPongs.set(0)
                    sessionAuthenticated.set(true)
                    NotificationSyncBridge.registerTransport(deviceId, this)
                    ClipboardSyncBridge.getOrNull()?.registerTransport(deviceId, this)
                    currentTrust?.let { trust ->
                        FileTransferBridge.getOrNull()?.startSession(trust, deviceId)
                        DeviceTelemetryBridge.getOrNull()?.startSession(trust, deviceId, this)
                    }
                    CallSyncBridge.getOrNull()?.registerTransport(this)
                    val scopes = payload.optJSONArray("grantedScopes")?.toString() ?: "[]"
                    AppLogger.log(
                        LogLevel.INFO,
                        "WebSocket",
                        "Authenticated session established scopes=$scopes clipboardCap=${ClipboardSyncBridge.getOrNull()?.getPolicy()?.syncEnabled == true}",
                    )
                    onStateChanged(SessionConnectionState.Connected(rttMs = null, lastSyncMs = System.currentTimeMillis()))
                    startHeartbeatLoop(webSocket, deviceId)
                    NotificationSyncBridge.notifyAuthenticatedSessionReady()
                }
            }

            MessageType.SYSTEM_PONG.wireValue -> {
                missedPongs.set(0)
                val rtt = payload.optInt("rttMs", -1).takeIf { it >= 0 }
                    ?: (System.currentTimeMillis() - lastPingSentMs.get()).toInt().coerceAtLeast(0)
                onStateChanged(SessionConnectionState.Connected(rttMs = rtt, lastSyncMs = System.currentTimeMillis()))
            }

            MessageType.NOTIFICATION_DISMISS_REQUEST.wireValue,
            MessageType.NOTIFICATION_ACTION_REQUEST.wireValue,
            MessageType.NOTIFICATION_FILTER_POLICY.wireValue -> {
                if (sessionAuthenticated.get()) {
                    NotificationSyncBridge.handleIncomingCommand(type, payload)
                }
            }

            MessageType.CLIPBOARD_PUSH.wireValue,
            MessageType.CLIPBOARD_ACK.wireValue -> {
                if (!sessionAuthenticated.get()) {
                    AppLogger.log(LogLevel.WARN, "Clipboard", "Rejected pre-auth message type=$type reason=not_authenticated")
                } else {
                    val bridge = ClipboardSyncBridge.getOrNull()
                    if (bridge == null) {
                        AppLogger.log(LogLevel.WARN, "Clipboard", "Dropped message type=$type reason=bridge_uninitialized")
                    } else {
                        bridge.handleIncomingMessage(type, payload)
                    }
                }
            }

            MessageType.FILE_TRANSFER_CONTROL.wireValue -> {
                if (sessionAuthenticated.get()) {
                    FileTransferBridge.getOrNull()?.coordinator?.handleIncomingWsControl(payload)
                }
            }

            MessageType.CALL_ACTION_REQUEST.wireValue -> {
                if (sessionAuthenticated.get()) {
                    CallSyncBridge.getOrNull()?.handleIncomingActionRequest(payload)
                }
            }
        }
    }

    private fun buildDeviceInfoJson(deviceId: String, profile: DeviceProfileSnapshot): JSONObject =
        JSONObject().apply {
            put("deviceId", deviceId)
            put("platform", "android")
            put("deviceName", profile.marketName)
            put("manufacturer", profile.manufacturer)
            put("model", profile.model)
            put("osVersion", profile.androidRelease)
            put("apiLevel", profile.apiLevel)
            put("appVersion", "1.0.0")
            put(
                "capabilities",
                JSONObject().apply {
                    put("wirelessAdb", true)
                    put("notificationSync", NotificationSyncBridge.listenerConnected && NotificationSyncBridge.getPolicy().syncEnabled)
                    put("safFiles", safFilesAuthorized)
                    put("mediaStorePhotos", mediaPhotosAuthorized)
                    val callCtrl = CallSyncBridge.getOrNull()
                    put("callNotifications", callCtrl != null && callCtrl.getPolicy().syncEnabled && callCtrl.hasPhoneStatePermission())
                    put("callControlRole", callCtrl?.detectCallControlRole() ?: "none")
                    put("clipboardPush", ClipboardSyncBridge.getOrNull()?.getPolicy()?.syncEnabled == true)
                },
            )
        }

    private fun startHeartbeatLoop(webSocket: WebSocket, deviceId: String) {
        heartbeatTask?.cancel(false)
        heartbeatTask = scheduler.scheduleAtFixedRate(
            {
                if (missedPongs.incrementAndGet() > 2) {
                    AppLogger.log(LogLevel.WARN, "WebSocket", "Missed 2 consecutive heartbeats; reconnecting")
                    webSocket.cancel()
                    return@scheduleAtFixedRate
                }
                val now = System.currentTimeMillis()
                lastPingSentMs.set(now)
                val seq = pingSeq.incrementAndGet()
                val ping = JSONObject().apply {
                    put("id", UUID.randomUUID().toString())
                    put("type", MessageType.SYSTEM_PING.wireValue)
                    put("timestamp", now)
                    put("deviceId", deviceId)
                    put("version", ProtocolEnvelope.SUPPORTED_VERSION)
                    put(
                        "payload",
                        JSONObject().apply {
                            put("kind", "ping")
                            put("seq", seq)
                            put("sentAtMs", now)
                        },
                    )
                }
                webSocket.send(ping.toString())
            },
            15,
            15,
            TimeUnit.SECONDS,
        )
    }

    private fun scheduleReconnect() {
        val attempt = reconnectAttempt.incrementAndGet()
        val delaySec = backoffSecondsForAttempt(attempt)
        onStateChanged(SessionConnectionState.Reconnecting(attempt = attempt, nextRetrySeconds = delaySec))
        reconnectTask?.cancel(false)
        reconnectTask = scheduler.schedule(
            {
                val trust = currentTrust
                val profile = currentProfile
                if (shouldStayConnected.get() && trust != null && profile != null) {
                    openSocket(trust, profile)
                }
            },
            delaySec,
            TimeUnit.SECONDS,
        )
    }

    private fun cancelTimers() {
        heartbeatTask?.cancel(false)
        heartbeatTask = null
        reconnectTask?.cancel(false)
        reconnectTask = null
    }

    companion object {
        fun backoffSecondsForAttempt(attempt: Int): Long {
            val exp = (attempt - 1).coerceIn(0, 5)
            return (1L shl exp).coerceAtMost(30L)
        }

        fun shouldReconnectAfterClose(closeCode: Int): Boolean =
            closeCode != 4001 && closeCode != 4003
    }
}
