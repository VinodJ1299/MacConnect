package com.macconnect.companion.ui

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import com.macconnect.companion.clipboard.ClipboardOriginTrigger
import com.macconnect.companion.clipboard.ClipboardPolicyState
import com.macconnect.companion.calls.CallFilterPolicy
import com.macconnect.companion.calls.CallSyncBridge
import com.macconnect.companion.clipboard.ClipboardSyncBridge
import com.macconnect.companion.clipboard.ClipboardSyncSummary
import com.macconnect.companion.device.DeviceCapabilityDetector
import com.macconnect.companion.device.DeviceTelemetryBridge
import com.macconnect.companion.device.MacConnectForegroundService
import com.macconnect.companion.files.AndroidMediaStorePhotoManager
import com.macconnect.companion.files.AndroidSafStorageManager
import com.macconnect.companion.files.AndroidTransferRecord
import com.macconnect.companion.files.FileTransferBridge
import com.macconnect.companion.files.FileTransferRelayClient
import com.macconnect.companion.files.MediaAccessStatus
import com.macconnect.companion.files.SafRootModel
import com.macconnect.companion.networking.DiscoveredMacEndpoint
import com.macconnect.companion.networking.DiscoveryState
import com.macconnect.companion.networking.MacConnectWebSocketClient
import com.macconnect.companion.networking.NsdDiscoveryManager
import com.macconnect.companion.networking.NsdDiscoveryProtocol
import com.macconnect.companion.networking.SessionConnectionState
import com.macconnect.companion.notifications.NotificationFilterPolicy
import com.macconnect.companion.notifications.NotificationFilterStore
import com.macconnect.companion.notifications.NotificationSyncBridge
import com.macconnect.companion.pairing.PairedMacTrust
import com.macconnect.companion.pairing.PairingClient
import com.macconnect.companion.pairing.PermissionOnboardingBuilder
import com.macconnect.companion.pairing.PermissionRationaleItem
import com.macconnect.companion.pairing.QrPayloadParser
import com.macconnect.companion.security.AndroidKeystoreManager
import com.macconnect.companion.security.AppLogger
import com.macconnect.companion.security.KeystoreStorageProtocol
import com.macconnect.companion.security.LogLevel
import java.util.concurrent.Executors

enum class CompanionDestination(val title: String) {
    STATUS("Status"),
    DISCOVER("Discover"),
    PERMISSIONS("Permissions"),
    DIAGNOSTICS("Diagnostics"),
}

/**
 * UI state holder for MacConnect Android Companion (Phases 4 & 5).
 * Never fabricates Mac pairing or active connection state.
 */
class MacConnectAppState(
    context: Context,
    private val keystore: KeystoreStorageProtocol = AndroidKeystoreManager(context),
    private val discoveryManager: NsdDiscoveryProtocol = NsdDiscoveryManager(context),
) {
    private val appContext = context.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())
    private val ioExecutor = Executors.newSingleThreadExecutor()
    private val pairingClient = PairingClient(keystore)
    private val notificationFilterStore = NotificationFilterStore(appContext)
    private val clipboardController = ClipboardSyncBridge.initialize(appContext)
    private val telemetryController = DeviceTelemetryBridge.initialize(appContext)
    private val callController = CallSyncBridge.initialize(appContext)
    private val clipboardPrefs = appContext.getSharedPreferences("macconnect_clipboard_prefs", Context.MODE_PRIVATE)
    private val safManager = AndroidSafStorageManager(appContext)
    private val mediaManager = AndroidMediaStorePhotoManager(appContext)
    private lateinit var fileRelay: FileTransferRelayClient

    var selectedDestination by mutableStateOf(CompanionDestination.STATUS)
    var deviceProfile by mutableStateOf(DeviceCapabilityDetector.snapshot(appContext))
        private set
    var deviceIdHex by mutableStateOf("")
        private set
    var discoveryState by mutableStateOf<DiscoveryState>(DiscoveryState.Idle)
        private set
    var discoveredMacs by mutableStateOf<List<DiscoveredMacEndpoint>>(emptyList())
        private set
    var foregroundServiceRunning by mutableStateOf(false)
        private set
    var postNotificationsGranted by mutableStateOf(checkPermission(appContext, Manifest.permission.POST_NOTIFICATIONS, minApi = 33))
        private set
    var cameraGranted by mutableStateOf(checkPermission(appContext, Manifest.permission.CAMERA, minApi = 23))
        private set
    var notificationListenerGranted by mutableStateOf(checkNotificationListenerEnabled(appContext))
        private set
    var notificationPolicy by mutableStateOf(notificationFilterStore.loadPolicy())
        private set
    var forwardedNotificationCount by mutableStateOf(0)
        private set
    var clipboardPolicy by mutableStateOf(ClipboardPolicyState())
        private set
    var clipboardSummary by mutableStateOf<ClipboardSyncSummary?>(null)
        private set
    var clipboardFeedbackMessage by mutableStateOf<String?>(null)
        private set
    var safRoots by mutableStateOf<List<SafRootModel>>(emptyList())
        private set
    var mediaAccessStatus by mutableStateOf(MediaAccessStatus.NONE)
        private set
    var activeTransfers by mutableStateOf<List<AndroidTransferRecord>>(emptyList())
        private set
    var filesFeedbackMessage by mutableStateOf<String?>(null)
        private set
    var callPolicy by mutableStateOf(CallFilterPolicy())
        private set
    var phoneStateGranted by mutableStateOf(false)
        private set
    var rationales by mutableStateOf<List<PermissionRationaleItem>>(emptyList())
        private set
    var recentLogs by mutableStateOf(AppLogger.recentEntries())
        private set
    var lastErrorMessage by mutableStateOf<String?>(null)
        private set

    // Phase 5 — Pairing & Authenticated Session State
    var pairedTrust by mutableStateOf<PairedMacTrust?>(null)
        private set
    var connectionState by mutableStateOf<SessionConnectionState>(SessionConnectionState.Unpaired)
        private set
    var showQrPairing by mutableStateOf(false)
    var isPairingBusy by mutableStateOf(false)
        private set

    private val wsClient = MacConnectWebSocketClient(
        keystore = keystore,
        pairingClient = pairingClient,
        onStateChanged = { newState ->
            mainHandler.post {
                connectionState = newState
                if (newState is SessionConnectionState.Revoked) {
                    pairedTrust = null
                }
                updateServiceBannerIfRunning(newState)
                recentLogs = AppLogger.recentEntries()
            }
        },
        onTrustUpdated = { updated ->
            mainHandler.post {
                pairedTrust = updated
            }
        },
    )

    init {
        initializeIdentity()
        NotificationSyncBridge.updatePolicy(notificationPolicy)
        NotificationSyncBridge.onPolicyUpdatedFromMac = { updated ->
            mainHandler.post {
                notificationFilterStore.savePolicy(updated)
                notificationPolicy = updated
                recentLogs = AppLogger.recentEntries()
            }
        }
        NotificationSyncBridge.onNotificationCountChanged = { count ->
            mainHandler.post {
                forwardedNotificationCount = count
            }
        }
        val savedClipboardPolicy = ClipboardPolicyState(
            syncEnabled = clipboardPrefs.getBoolean("sync_enabled", false),
            acceptFromMac = clipboardPrefs.getBoolean("accept_from_mac", true),
            maskPreviews = clipboardPrefs.getBoolean("mask_previews", true),
        )
        clipboardPolicy = savedClipboardPolicy
        clipboardController.updatePolicy(savedClipboardPolicy)
        clipboardController.onStateUpdated = {
            mainHandler.post {
                clipboardSummary = clipboardController.getLastSummary()
                recentLogs = AppLogger.recentEntries()
            }
        }
        fileRelay = FileTransferBridge.initialize(
            context = appContext,
            wsSender = { env -> wsClient.sendAuthenticatedJson(env) },
            authChecker = { wsClient.isAuthenticated() },
        )
        fileRelay.coordinator.onTransfersUpdated = { list ->
            mainHandler.post {
                activeTransfers = list
                recentLogs = AppLogger.recentEntries()
            }
        }
        pairedTrust = pairingClient.loadTrust()
        connectionState = if (pairedTrust == null) {
            SessionConnectionState.Unpaired
        } else {
            SessionConnectionState.Disconnected
        }
        refreshState()
    }

    private fun initializeIdentity() {
        runCatching {
            deviceIdHex = keystore.getOrCreateDeviceIdHex()
        }.onFailure { err ->
            lastErrorMessage = err.message ?: "Failed to initialize AndroidKeyStore identity"
            AppLogger.log(LogLevel.ERROR, "Security", "Keystore init failed", err)
        }
    }

    fun refreshState() {
        deviceProfile = DeviceCapabilityDetector.snapshot(appContext)
        postNotificationsGranted = checkPermission(appContext, Manifest.permission.POST_NOTIFICATIONS, minApi = 33)
        cameraGranted = checkPermission(appContext, Manifest.permission.CAMERA, minApi = 23)
        notificationListenerGranted = checkNotificationListenerEnabled(appContext)
        notificationPolicy = notificationFilterStore.loadPolicy()
        safRoots = safManager.listAuthorizedRoots()
        mediaAccessStatus = mediaManager.currentMediaAccessStatus()
        activeTransfers = fileRelay.coordinator.snapshotTransfers()
        callPolicy = callController.getPolicy()
        phoneStateGranted = callController.hasPhoneStatePermission()
        callController.refreshListenerRegistration()
        wsClient.safFilesAuthorized = safRoots.isNotEmpty()
        wsClient.mediaPhotosAuthorized = mediaAccessStatus.isAccessible
        rationales = PermissionOnboardingBuilder.buildRationales(
            apiLevel = deviceProfile.apiLevel,
            postNotificationsGranted = postNotificationsGranted,
            cameraGranted = cameraGranted,
            notificationListenerGranted = notificationListenerGranted,
            mediaAndSafGranted = mediaAccessStatus.isAccessible || safRoots.isNotEmpty(),
            phoneStateGranted = phoneStateGranted,
            batteryOptimizationIgnored = deviceProfile.isBatteryOptimizationIgnored,
        )
        recentLogs = AppLogger.recentEntries()
    }

    fun addAuthorizedSafRoot(uri: Uri) {
        val added = safManager.persistTreeUri(uri)
        refreshState()
        if (added != null) {
            filesFeedbackMessage = "Authorized folder: ${added.displayName}"
            if (connectionState is SessionConnectionState.Connected) {
                wsClient.sendDeviceInfoUpdate(deviceProfile)
                fileRelay.coordinator.syncAuthorizedRootsToMac()
            }
        } else {
            filesFeedbackMessage = "Failed to authorize selected folder"
        }
        recentLogs = AppLogger.recentEntries()
    }

    fun removeAuthorizedSafRoot(treeUriId: String) {
        safManager.releaseTreeUri(treeUriId)
        refreshState()
        if (connectionState is SessionConnectionState.Connected) {
            wsClient.sendDeviceInfoUpdate(deviceProfile)
            fileRelay.coordinator.syncAuthorizedRootsToMac()
        }
        filesFeedbackMessage = "Revoked folder authorization"
        recentLogs = AppLogger.recentEntries()
    }

    fun sendPickedPhotosToMac(uris: List<Uri>) {
        if (uris.isEmpty()) return
        ioExecutor.execute {
            val queued = fileRelay.coordinator.enqueuePickedUrisToMac(uris, isMedia = true)
            mainHandler.post {
                filesFeedbackMessage = if (queued > 0) {
                    "Queued $queued photo/video transfer(s) to Mac"
                } else {
                    "Unable to queue photo transfer (verify active connection & size <= 2 GB)"
                }
                recentLogs = AppLogger.recentEntries()
            }
        }
    }

    fun sendPickedFilesToMac(uris: List<Uri>) {
        if (uris.isEmpty()) return
        ioExecutor.execute {
            val queued = fileRelay.coordinator.enqueuePickedUrisToMac(uris, isMedia = false)
            mainHandler.post {
                filesFeedbackMessage = if (queued > 0) {
                    "Queued $queued file transfer(s) to Mac"
                } else {
                    "Unable to queue file transfer (verify active connection & size <= 2 GB)"
                }
                recentLogs = AppLogger.recentEntries()
            }
        }
    }

    fun pauseTransfer(transferId: String) {
        fileRelay.coordinator.applyControlAction(transferId, com.macconnect.companion.files.FileTransferAction.PAUSE)
    }

    fun resumeTransfer(transferId: String) {
        fileRelay.coordinator.applyControlAction(transferId, com.macconnect.companion.files.FileTransferAction.RESUME)
    }

    fun cancelTransfer(transferId: String) {
        fileRelay.coordinator.applyControlAction(transferId, com.macconnect.companion.files.FileTransferAction.CANCEL)
    }

    fun retryTransfer(transferId: String) {
        fileRelay.coordinator.retryTransfer(transferId)
    }

    fun setNotificationSyncEnabled(enabled: Boolean) {
        val updated = notificationFilterStore.setSyncEnabled(enabled)
        notificationPolicy = updated
        NotificationSyncBridge.updatePolicy(updated)
        if (enabled) {
            NotificationSyncBridge.notifyAuthenticatedSessionReady()
        }
        recentLogs = AppLogger.recentEntries()
    }

    fun setMaskSensitiveNotifications(mask: Boolean) {
        val updated = notificationPolicy.copy(maskSensitiveContent = mask)
        notificationFilterStore.savePolicy(updated)
        notificationPolicy = updated
        NotificationSyncBridge.updatePolicy(updated)
        recentLogs = AppLogger.recentEntries()
    }

    fun setClipboardSyncEnabled(enabled: Boolean) {
        val updated = clipboardPolicy.copy(syncEnabled = enabled)
        persistAndApplyClipboardPolicy(updated)
        if (connectionState is SessionConnectionState.Connected) {
            wsClient.sendDeviceInfoUpdate(deviceProfile)
        }
        clipboardFeedbackMessage = if (enabled) {
            "Clipboard sharing enabled (manual foreground push / Mac receive)"
        } else {
            "Clipboard sharing disabled and history cleared"
        }
    }

    fun reportShareFeedback(message: String) {
        clipboardFeedbackMessage = message
        recentLogs = AppLogger.recentEntries()
    }

    fun setAcceptClipboardFromMac(accept: Boolean) {
        val updated = clipboardPolicy.copy(acceptFromMac = accept)
        persistAndApplyClipboardPolicy(updated)
    }

    fun setMaskClipboardPreviews(mask: Boolean) {
        val updated = clipboardPolicy.copy(maskPreviews = mask)
        persistAndApplyClipboardPolicy(updated)
    }

    fun pushForegroundClipboardNow() {
        val outcome = clipboardController.pushForegroundClipboard(ClipboardOriginTrigger.MANUAL_BUTTON)
        clipboardFeedbackMessage = outcome.message
        clipboardSummary = clipboardController.getLastSummary()
        recentLogs = AppLogger.recentEntries()
    }

    fun handleSharedTextFromIntent(text: String) {
        val outcome = clipboardController.pushExplicitText(text, originTrigger = ClipboardOriginTrigger.MANUAL_BUTTON)
        clipboardFeedbackMessage = outcome.message
        clipboardSummary = clipboardController.getLastSummary()
        recentLogs = AppLogger.recentEntries()
    }

    fun clearClipboardHistory() {
        clipboardController.clearHistoryAndReset()
        clipboardSummary = null
        clipboardFeedbackMessage = "Cleared clipboard sync status"
    }

    private fun persistAndApplyClipboardPolicy(updated: ClipboardPolicyState) {
        clipboardPolicy = updated
        clipboardPrefs.edit()
            .putBoolean("sync_enabled", updated.syncEnabled)
            .putBoolean("accept_from_mac", updated.acceptFromMac)
            .putBoolean("mask_previews", updated.maskPreviews)
            .apply()
        clipboardController.updatePolicy(updated)
        clipboardSummary = clipboardController.getLastSummary()
        recentLogs = AppLogger.recentEntries()
    }

    fun startQrPairing(rawJson: String) {
        if (isPairingBusy) return
        lastErrorMessage = null
        isPairingBusy = true

        ioExecutor.execute {
            runCatching {
                val qr = QrPayloadParser.parse(rawJson)
                val trust = pairingClient.pairWithQr(qr, deviceProfile)
                trust
            }.onSuccess { trust ->
                mainHandler.post {
                    isPairingBusy = false
                    showQrPairing = false
                    pairedTrust = trust
                    connectionState = SessionConnectionState.Disconnected
                    recentLogs = AppLogger.recentEntries()
                    connectToPairedMac()
                }
            }.onFailure { err ->
                AppLogger.log(LogLevel.WARN, "Pairing", "Pairing failed: ${err.message}")
                mainHandler.post {
                    isPairingBusy = false
                    lastErrorMessage = err.message ?: "Pairing failed"
                    recentLogs = AppLogger.recentEntries()
                }
            }
        }
    }

    fun connectToPairedMac() {
        val trust = pairedTrust ?: return
        lastErrorMessage = null
        wsClient.connect(trust, deviceProfile)
        if (postNotificationsGranted) {
            MacConnectForegroundService.start(appContext, "Connecting to ${trust.macDisplayName}…")
            foregroundServiceRunning = true
        }
    }

    fun disconnectSession() {
        wsClient.disconnect()
        if (foregroundServiceRunning) {
            MacConnectForegroundService.stop(appContext)
            foregroundServiceRunning = false
        }
        recentLogs = AppLogger.recentEntries()
    }

    fun revokePairedMac() {
        val trust = pairedTrust
        wsClient.disconnect()
        if (foregroundServiceRunning) {
            MacConnectForegroundService.stop(appContext)
            foregroundServiceRunning = false
        }
        ioExecutor.execute {
            if (trust != null) {
                pairingClient.revokeRemoteBestEffort(trust)
            } else {
                pairingClient.clearLocalTrust()
            }
            mainHandler.post {
                pairedTrust = null
                connectionState = SessionConnectionState.Revoked
                setClipboardSyncEnabled(false)
                clipboardController.clearHistoryAndReset()
                fileRelay.stopSession(cancelTransfers = true)
                safManager.releaseAllTreeUris()
                refreshState()
            }
        }
    }

    fun startDiscovery() {
        lastErrorMessage = null
        discoveryManager.startDiscovery(
            onStateChanged = { state ->
                mainHandler.post {
                    discoveryState = state
                    if (state is DiscoveryState.WifiUnavailable) {
                        lastErrorMessage = state.reason
                    } else if (state is DiscoveryState.Failed) {
                        lastErrorMessage = state.reason
                    }
                    recentLogs = AppLogger.recentEntries()
                }
            },
            onEndpointsChanged = { endpoints ->
                mainHandler.post {
                    discoveredMacs = endpoints
                    // If paired Mac resolved on new IP/port via NSD, update endpoint seamlessly
                    val resolved = endpoints.firstOrNull { it.resolved && it.hostAddress != null && it.port != null }
                    if (resolved != null && pairedTrust != null) {
                        wsClient.updateEndpointAndReconnect(resolved.hostAddress!!, resolved.port!!)
                    }
                    recentLogs = AppLogger.recentEntries()
                }
            },
        )
    }

    fun stopDiscovery() {
        discoveryManager.stopDiscovery()
        discoveryState = DiscoveryState.Idle
        discoveredMacs = emptyList()
        recentLogs = AppLogger.recentEntries()
    }

    fun startForegroundCompanionService() {
        if (Build.VERSION.SDK_INT >= 33 && !postNotificationsGranted) {
            lastErrorMessage = "Grant Notification permission first so the connectedDevice status notification can be shown."
            return
        }
        lastErrorMessage = null
        val text = if (pairedTrust != null) "Paired (${pairedTrust!!.macHost})" else "Ready on Wi-Fi (Not Paired)"
        MacConnectForegroundService.start(appContext, text)
        foregroundServiceRunning = true
        recentLogs = AppLogger.recentEntries()
    }

    fun stopForegroundCompanionService() {
        MacConnectForegroundService.stop(appContext)
        foregroundServiceRunning = false
        recentLogs = AppLogger.recentEntries()
    }

    fun setCallSyncEnabled(enabled: Boolean) {
        callController.updatePolicy(callPolicy.copy(syncEnabled = enabled))
        callPolicy = callController.getPolicy()
        wsClient.sendDeviceInfoUpdate(deviceProfile)
    }

    fun setCallShowCallerName(enabled: Boolean) {
        callController.updatePolicy(callPolicy.copy(showCallerName = enabled))
        callPolicy = callController.getPolicy()
    }

    fun setCallNotifyMissed(enabled: Boolean) {
        callController.updatePolicy(callPolicy.copy(notifyMissedCalls = enabled))
        callPolicy = callController.getPolicy()
    }

    fun clearError() {
        lastErrorMessage = null
    }

    private fun updateServiceBannerIfRunning(state: SessionConnectionState) {
        if (!foregroundServiceRunning || !postNotificationsGranted) return
        val statusText = when (state) {
            is SessionConnectionState.Connected -> {
                val rttSuffix = state.rttMs?.let { " (${it} ms)" } ?: ""
                "Connected to Mac$rttSuffix"
            }
            is SessionConnectionState.Reconnecting -> "Reconnecting (Attempt ${state.attempt})…"
            is SessionConnectionState.Authenticating -> "Authenticating TLS Session…"
            is SessionConnectionState.ConnectingTls -> "Connecting over TLS 1.3…"
            SessionConnectionState.Revoked -> "Mac Trust Revoked"
            else -> "Ready on Wi-Fi"
        }
        MacConnectForegroundService.start(appContext, statusText)
    }

    companion object {
        private fun checkPermission(context: Context, permission: String, minApi: Int): Boolean {
            return if (Build.VERSION.SDK_INT >= minApi) {
                ContextCompat.checkSelfPermission(context, permission) == PackageManager.PERMISSION_GRANTED
            } else {
                true
            }
        }

        private fun checkNotificationListenerEnabled(context: Context): Boolean {
            return NotificationManagerCompat.getEnabledListenerPackages(context).contains(context.packageName)
        }
    }
}
