package com.macconnect.companion.files

import android.content.Context
import com.macconnect.companion.pairing.PairedMacTrust
import com.macconnect.companion.security.AppLogger
import com.macconnect.companion.security.LogLevel
import com.macconnect.companion.security.TlsPinningFactory
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * Authenticated TLS 1.3 + SPKI-pinned OkHttp client driving Phase 8 long-poll relay commands
 * and chunked HTTPS streams against MacServer. Never opens listening ports on Android.
 */
class FileTransferRelayClient(
    val coordinator: FileTransferCoordinator,
    private val wsSender: (JSONObject) -> Boolean,
    private val authChecker: () -> Boolean,
) : FileTransferCoordinator.TransportDelegate {
    private val lock = Any()
    private val running = AtomicBoolean(false)
    private val pollExecutor = Executors.newSingleThreadExecutor()
    private val pinnedClientRef = AtomicReference<OkHttpClient?>(null)

    @Volatile
    private var activeTrust: PairedMacTrust? = null

    @Volatile
    private var activeDeviceId: String = ""

    fun startSession(trust: PairedMacTrust, deviceIdHex: String) {
        synchronized(lock) {
            activeTrust = trust
            activeDeviceId = deviceIdHex
            pinnedClientRef.set(TlsPinningFactory.createPinnedClient(trust.macCertFingerprint, callTimeoutSeconds = 30))
        }
        coordinator.registerTransport(deviceIdHex, this)
        if (running.compareAndSet(false, true)) {
            pollExecutor.execute { runCommandLongPollLoop() }
        }
    }

    fun stopSession(cancelTransfers: Boolean = false) {
        running.set(false)
        coordinator.unregisterTransport(this)
        if (cancelTransfers) {
            coordinator.cancelAllAndCleanup()
        }
    }

    override fun isAuthenticated(): Boolean = authChecker() && activeTrust != null && activeDeviceId.isNotBlank()

    override fun sendAuthenticatedWsJson(envelopeJson: JSONObject): Boolean = wsSender(envelopeJson)

    override fun pushCatalogRoots(roots: FileRootsResponseModel): Boolean {
        val trust = activeTrust ?: return false
        val client = pinnedClientRef.get() ?: return false
        val url = "https://${trust.macHost}:${trust.macPort}/v1/files/catalog/roots"
        val req = Request.Builder()
            .url(url)
            .post(roots.toJson().toString().toRequestBody("application/json; charset=utf-8".toMediaType()))
            .addHeader("Authorization", "Bearer ${trust.accessToken}")
            .addHeader("X-MacConnect-Device-Id", activeDeviceId)
            .build()
        return runCatching {
            client.newCall(req).execute().use { resp -> resp.isSuccessful }
        }.getOrDefault(false)
    }

    override fun postCommandJsonResult(requestId: String, body: JSONObject, isError: Boolean): Boolean {
        val trust = activeTrust ?: return false
        val client = pinnedClientRef.get() ?: return false
        val url = "https://${trust.macHost}:${trust.macPort}/v1/transfers/commands/$requestId/response"
        val req = Request.Builder()
            .url(url)
            .post(body.toString().toRequestBody("application/json; charset=utf-8".toMediaType()))
            .addHeader("Authorization", "Bearer ${trust.accessToken}")
            .addHeader("X-MacConnect-Device-Id", activeDeviceId)
            .addHeader("X-MacConnect-Command-Error", if (isError) "true" else "false")
            .build()
        return runCatching {
            client.newCall(req).execute().use { resp -> resp.isSuccessful }
        }.getOrDefault(false)
    }

    override fun postCommandBinaryResult(requestId: String, contentType: String, bytes: ByteArray): Boolean {
        val trust = activeTrust ?: return false
        val client = pinnedClientRef.get() ?: return false
        val url = "https://${trust.macHost}:${trust.macPort}/v1/transfers/commands/$requestId/response"
        val req = Request.Builder()
            .url(url)
            .post(bytes.toRequestBody(contentType.toMediaType()))
            .addHeader("Authorization", "Bearer ${trust.accessToken}")
            .addHeader("X-MacConnect-Device-Id", activeDeviceId)
            .build()
        return runCatching {
            client.newCall(req).execute().use { resp -> resp.isSuccessful }
        }.getOrDefault(false)
    }

    override fun initDownloadToMac(initPayload: FileTransferInitModel): InitRemoteDownloadResult {
        val trust = activeTrust ?: return InitRemoteDownloadResult(0L, "error", "ERR_UNAUTHORIZED")
        val client = pinnedClientRef.get() ?: return InitRemoteDownloadResult(0L, "error", "ERR_UNAUTHORIZED")
        val url = "https://${trust.macHost}:${trust.macPort}/v1/files/transfer/init"
        val req = Request.Builder()
            .url(url)
            .post(initPayload.toJson().toString().toRequestBody("application/json; charset=utf-8".toMediaType()))
            .addHeader("Authorization", "Bearer ${trust.accessToken}")
            .addHeader("X-MacConnect-Device-Id", activeDeviceId)
            .build()
        return runCatching {
            client.newCall(req).execute().use { resp ->
                val raw = resp.body?.string().orEmpty()
                val json = runCatching { JSONObject(raw) }.getOrNull()
                if (!resp.isSuccessful) {
                    val code = json?.optString("code", "ERR_INTERNAL") ?: "ERR_INTERNAL"
                    return@use InitRemoteDownloadResult(0L, "error", code)
                }
                val offset = json?.optLong("offsetBytes", 0L) ?: 0L
                val status = json?.optString("status", "ready") ?: "ready"
                InitRemoteDownloadResult(offset, status, null)
            }
        }.getOrElse {
            InitRemoteDownloadResult(0L, "error", "ERR_INTERNAL")
        }
    }

    override fun uploadChunkToMac(
        transferId: String,
        startOffset: Long,
        totalBytes: Long,
        chunk: ByteArray,
    ): ChunkUploadResult {
        val trust = activeTrust ?: return ChunkUploadResult(false, startOffset, false, "ERR_UNAUTHORIZED", false)
        val client = pinnedClientRef.get() ?: return ChunkUploadResult(false, startOffset, false, "ERR_UNAUTHORIZED", false)
        val url = "https://${trust.macHost}:${trust.macPort}/v1/files/transfer/$transferId/chunk"
        val contentRange = if (totalBytes == 0L) {
            "bytes */0"
        } else {
            val end = startOffset + chunk.size - 1L
            "bytes $startOffset-$end/$totalBytes"
        }
        val req = Request.Builder()
            .url(url)
            .put(chunk.toRequestBody("application/octet-stream".toMediaType()))
            .addHeader("Authorization", "Bearer ${trust.accessToken}")
            .addHeader("X-MacConnect-Device-Id", activeDeviceId)
            .addHeader("Content-Range", contentRange)
            .build()
        return runCatching {
            client.newCall(req).execute().use { resp ->
                val raw = resp.body?.string().orEmpty()
                val json = runCatching { JSONObject(raw) }.getOrNull()
                if (!resp.isSuccessful) {
                    val code = json?.optString("code", "ERR_INTERNAL") ?: "ERR_INTERNAL"
                    val retryable = json?.optBoolean("retryable", resp.code >= 500) ?: (resp.code >= 500)
                    return@use ChunkUploadResult(false, startOffset, false, code, retryable)
                }
                val committed = json?.optLong("bytesTransferred", startOffset + chunk.size) ?: (startOffset + chunk.size)
                val completed = json?.optBoolean("completed", false) ?: false
                ChunkUploadResult(true, committed, completed, null, false)
            }
        }.getOrElse {
            ChunkUploadResult(false, startOffset, false, "ERR_INTERNAL", true)
        }
    }

    override fun fetchUploadChunkFromMac(transferId: String, startOffset: Long, endInclusive: Long): ByteArray? {
        val trust = activeTrust ?: return null
        val client = pinnedClientRef.get() ?: return null
        val url = "https://${trust.macHost}:${trust.macPort}/v1/files/transfer/$transferId/chunk"
        val req = Request.Builder()
            .url(url)
            .get()
            .addHeader("Authorization", "Bearer ${trust.accessToken}")
            .addHeader("X-MacConnect-Device-Id", activeDeviceId)
            .addHeader("Range", "bytes=$startOffset-$endInclusive")
            .build()
        return runCatching {
            client.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) return@use null
                resp.body?.bytes()
            }
        }.getOrNull()
    }

    private fun runCommandLongPollLoop() {
        while (running.get()) {
            val trust = activeTrust
            val client = pinnedClientRef.get()
            if (trust == null || client == null || !authChecker()) {
                Thread.sleep(500)
                continue
            }
            val url = "https://${trust.macHost}:${trust.macPort}/v1/transfers/commands/next?waitMs=12000"
            val req = Request.Builder()
                .url(url)
                .get()
                .addHeader("Authorization", "Bearer ${trust.accessToken}")
                .addHeader("X-MacConnect-Device-Id", activeDeviceId)
                .build()
            runCatching {
                client.newCall(req).execute().use { resp ->
                    if (resp.code == 200) {
                        val raw = resp.body?.string().orEmpty()
                        val arr = runCatching { JSONArray(raw) }.getOrNull()
                        if (arr != null && arr.length() > 0) {
                            val list = (0 until arr.length()).mapNotNull { idx -> arr.optJSONObject(idx) }
                            coordinator.handleRelayCommands(list)
                        }
                    } else if (resp.code == 401 || resp.code == 403) {
                        AppLogger.log(LogLevel.WARN, "Files", "Command poll returned HTTP ${resp.code}; pausing relay")
                        Thread.sleep(1500)
                    }
                }
            }.onFailure {
                if (running.get()) {
                    Thread.sleep(1000)
                }
            }
        }
    }
}

object FileTransferBridge {
    @Volatile
    private var relayClient: FileTransferRelayClient? = null

    fun initialize(
        context: Context,
        wsSender: (JSONObject) -> Boolean,
        authChecker: () -> Boolean,
    ): FileTransferRelayClient {
        return relayClient ?: synchronized(this) {
            relayClient ?: run {
                val saf = AndroidSafStorageManager(context)
                val media = AndroidMediaStorePhotoManager(context)
                val coordinator = FileTransferCoordinator(saf, media)
                FileTransferRelayClient(coordinator, wsSender, authChecker).also {
                    relayClient = it
                }
            }
        }
    }

    fun getOrNull(): FileTransferRelayClient? = relayClient
}
