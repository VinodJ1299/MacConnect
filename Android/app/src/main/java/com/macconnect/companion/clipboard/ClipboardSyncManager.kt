package com.macconnect.companion.clipboard

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.os.Build
import com.macconnect.companion.networking.MessageType
import com.macconnect.companion.networking.ProtocolEnvelope
import com.macconnect.companion.security.AppLogger
import com.macconnect.companion.security.LogLevel
import org.json.JSONObject
import java.util.UUID

data class ClipboardReadResult(
    val text: String?,
    val isSensitive: Boolean,
    val hasContent: Boolean,
)

data class ClipboardPolicyState(
    val syncEnabled: Boolean = false,
    val acceptFromMac: Boolean = true,
    val maskPreviews: Boolean = true,
)

data class ClipboardSyncSummary(
    val lastDirection: String,
    val charCount: Int,
    val previewMasked: String,
    val sha256Prefix: String,
    val statusText: String,
    val timestampMs: Long,
)

data class ClipboardPushOutcome(
    val sent: Boolean,
    val message: String,
    val sha256: String? = null,
)

interface SystemClipboardAdapter {
    fun readForegroundPrimaryClip(): ClipboardReadResult
    fun writePrimaryClip(label: String, text: String)
}

class AndroidSystemClipboardAdapter(context: Context) : SystemClipboardAdapter {
    private val appContext = context.applicationContext
    private val clipboard = appContext.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager

    override fun readForegroundPrimaryClip(): ClipboardReadResult {
        if (!clipboard.hasPrimaryClip()) {
            return ClipboardReadResult(text = null, isSensitive = false, hasContent = false)
        }
        val clip = clipboard.primaryClip ?: return ClipboardReadResult(text = null, isSensitive = false, hasContent = false)
        val isSensitive = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            clip.description.extras?.getBoolean(ClipDescription.EXTRA_IS_SENSITIVE, false) == true
        } else {
            clip.description.extras?.getBoolean("android.content.extra.IS_SENSITIVE", false) == true
        }
        val item = if (clip.itemCount > 0) clip.getItemAt(0) else null
        val itemText = item?.text?.toString()
            ?: item?.takeIf {
                clip.description.hasMimeType(ClipDescription.MIMETYPE_TEXT_PLAIN) ||
                    clip.description.hasMimeType(ClipDescription.MIMETYPE_TEXT_HTML)
            }?.coerceToText(appContext)?.toString()
        return ClipboardReadResult(
            text = itemText,
            isSensitive = isSensitive,
            hasContent = !itemText.isNullOrEmpty(),
        )
    }

    override fun writePrimaryClip(label: String, text: String) {
        clipboard.setPrimaryClip(ClipData.newPlainText(label, text))
    }
}

class ClipboardSyncController(
    private val clipboardAdapter: SystemClipboardAdapter,
) {
    interface TransportDelegate {
        fun isAuthenticated(): Boolean
        fun sendAuthenticatedJson(envelopeJson: JSONObject): Boolean
    }

    private val lock = Any()
    private var policy = ClipboardPolicyState()
    private var deviceId: String = ""
    private var transport: TransportDelegate? = null
    private var lastAppliedRemoteSha256: String? = null
    private var lastAppliedRemoteAtMs: Long = 0L
    private var lastPushedSha256: String? = null
    private var lastSummary: ClipboardSyncSummary? = null

    var onStateUpdated: (() -> Unit)? = null

    fun registerTransport(deviceIdHex: String, delegate: TransportDelegate) {
        synchronized(lock) {
            deviceId = deviceIdHex
            transport = delegate
        }
        onStateUpdated?.invoke()
    }

    fun unregisterTransport(delegate: TransportDelegate? = null) {
        synchronized(lock) {
            if (delegate == null || transport === delegate) {
                transport = null
            }
        }
        onStateUpdated?.invoke()
    }

    fun getPolicy(): ClipboardPolicyState = synchronized(lock) { policy }

    fun getLastSummary(): ClipboardSyncSummary? = synchronized(lock) { lastSummary }

    fun updatePolicy(newPolicy: ClipboardPolicyState) {
        synchronized(lock) {
            policy = newPolicy
            if (!newPolicy.syncEnabled) {
                lastSummary = null
                lastAppliedRemoteSha256 = null
                lastPushedSha256 = null
            }
        }
        AppLogger.log(
            LogLevel.INFO,
            "Clipboard",
            "Updated policy enabled=${newPolicy.syncEnabled} acceptMac=${newPolicy.acceptFromMac} mask=${newPolicy.maskPreviews}",
        )
        onStateUpdated?.invoke()
    }

    fun clearHistoryAndReset() {
        synchronized(lock) {
            lastSummary = null
            lastAppliedRemoteSha256 = null
            lastPushedSha256 = null
            lastAppliedRemoteAtMs = 0L
        }
        onStateUpdated?.invoke()
    }

    /**
     * Explicit foreground / user-triggered push of the current Android primary clip to Mac.
     * Never called from background observers.
     */
    fun pushForegroundClipboard(
        originTrigger: ClipboardOriginTrigger = ClipboardOriginTrigger.MANUAL_BUTTON,
        nowMs: Long = System.currentTimeMillis(),
    ): ClipboardPushOutcome {
        val currentPolicy = synchronized(lock) { policy }
        if (!currentPolicy.syncEnabled) {
            AppLogger.log(
                LogLevel.INFO,
                "Clipboard",
                "Push skipped source=android trigger=${originTrigger.wireValue} reason=disabled",
            )
            return recordOutcome(false, "Clipboard sharing is disabled (enable toggle first)")
        }

        val clip = clipboardAdapter.readForegroundPrimaryClip()
        if (clip.isSensitive) {
            AppLogger.log(
                LogLevel.INFO,
                "Clipboard",
                "Push rejected source=android trigger=${originTrigger.wireValue} reason=concealed_excluded",
            )
            return recordOutcome(false, "Skipped sensitive/concealed Android clipboard item")
        }
        val text = clip.text
        if (text.isNullOrEmpty()) {
            AppLogger.log(
                LogLevel.INFO,
                "Clipboard",
                "Push skipped source=android trigger=${originTrigger.wireValue} reason=empty_or_unfocused",
            )
            return recordOutcome(false, "Clipboard is empty or unreadable (ensure app is foregrounded)")
        }
        AppLogger.log(
            LogLevel.INFO,
            "Clipboard",
            "Foreground clipboard event detected source=android trigger=${originTrigger.wireValue} chars=${text.length}",
        )
        return pushExplicitText(text, originTrigger = originTrigger, nowMs = nowMs)
    }

    /**
     * Explicit push of UTF-8 text (either from foreground clipboard read or explicit Share Sheet action).
     */
    fun pushExplicitText(
        text: String,
        originTrigger: ClipboardOriginTrigger = ClipboardOriginTrigger.MANUAL_BUTTON,
        nowMs: Long = System.currentTimeMillis(),
    ): ClipboardPushOutcome {
        val (currentPolicy, activeTransport, activeDeviceId, remoteSha, remoteAt) = synchronized(lock) {
            Tuple5(policy, transport, deviceId, lastAppliedRemoteSha256, lastAppliedRemoteAtMs)
        }

        if (!currentPolicy.syncEnabled) {
            AppLogger.log(LogLevel.INFO, "Clipboard", "Push rejected reason=disabled")
            return recordOutcome(false, "Clipboard sharing is disabled (enable toggle first)")
        }
        if (text.isEmpty()) {
            AppLogger.log(LogLevel.INFO, "Clipboard", "Push rejected reason=empty")
            return recordOutcome(false, "Clipboard text is empty")
        }
        val byteCount = text.toByteArray(Charsets.UTF_8).size
        if (text.length > ClipboardPushPayload.MAX_TEXT_LENGTH || byteCount > ClipboardPushPayload.MAX_TEXT_LENGTH) {
            AppLogger.log(LogLevel.WARN, "Clipboard", "Push rejected reason=oversized bytes=$byteCount chars=${text.length}")
            return recordOutcome(false, "Clipboard exceeds 64 KB limit ($byteCount bytes)")
        }

        val payload = ClipboardPushPayload.create(
            textUtf8 = text,
            sourcePlatform = "android",
            originTrigger = originTrigger,
        )

        // Loop prevention: avoid immediately echoing content that just arrived from macOS.
        val ageMs = nowMs - remoteAt
        if (remoteSha == payload.contentSha256 && ageMs < LOOP_SUPPRESS_WINDOW_MS) {
            AppLogger.log(
                LogLevel.INFO,
                "Clipboard",
                "Anti-loop suppression source=android reason=recent_mac_clip ageMs=$ageMs sha=${payload.contentSha256.take(8)}",
            )
            return recordOutcome(false, "Suppressed echo of clipboard received from Mac", payload.contentSha256)
        }

        val isAuthed = activeTransport?.isAuthenticated() == true
        if (activeTransport == null || !isAuthed || activeDeviceId.isBlank()) {
            AppLogger.log(
                LogLevel.WARN,
                "Clipboard",
                "Push rejected type=clipboard.push auth=$isAuthed hasDeviceId=${activeDeviceId.isNotBlank()} bytes=$byteCount reason=unauthenticated_or_disconnected",
            )
            return recordOutcome(false, "Not connected over authenticated TLS session", payload.contentSha256)
        }

        val sent = sendEnvelope(
            transport = activeTransport,
            deviceId = activeDeviceId,
            messageType = MessageType.CLIPBOARD_PUSH,
            payloadJson = payload.toJson(),
            nowMs = nowMs,
        )
        if (!sent) {
            AppLogger.log(
                LogLevel.WARN,
                "Clipboard",
                "Send failed type=clipboard.push auth=$isAuthed bytes=$byteCount sha=${payload.contentSha256.take(8)}",
            )
            return recordOutcome(false, "Failed to transmit clipboard push", payload.contentSha256)
        }

        synchronized(lock) {
            lastPushedSha256 = payload.contentSha256
            lastSummary = ClipboardSyncSummary(
                lastDirection = "Android -> Mac",
                charCount = text.length,
                previewMasked = buildMaskedPreview(text, currentPolicy.maskPreviews),
                sha256Prefix = payload.contentSha256.take(12),
                statusText = "Sent (${text.length} chars) • Awaiting Mac ack",
                timestampMs = nowMs,
            )
        }
        AppLogger.log(
            LogLevel.INFO,
            "Clipboard",
            "Sent type=clipboard.push src=android trigger=${originTrigger.wireValue} auth=true chars=${text.length} bytes=$byteCount sha=${payload.contentSha256.take(8)}",
        )
        onStateUpdated?.invoke()
        return ClipboardPushOutcome(true, "Sent clipboard to Mac", payload.contentSha256)
    }

    fun handleIncomingMessage(type: String, payloadJson: JSONObject, nowMs: Long = System.currentTimeMillis()) {
        when (type) {
            MessageType.CLIPBOARD_PUSH.wireValue -> {
                val push = ClipboardPushPayload.fromJson(payloadJson)
                if (push == null) {
                    AppLogger.log(LogLevel.WARN, "Clipboard", "Rejected malformed type=clipboard.push reason=invalid_payload")
                    return
                }
                val ack = handleIncomingPush(push, nowMs)
                sendAck(ack, nowMs)
            }
            MessageType.CLIPBOARD_ACK.wireValue -> {
                val ack = ClipboardAckPayload.fromJson(payloadJson)
                if (ack == null) {
                    AppLogger.log(LogLevel.WARN, "Clipboard", "Ignored malformed type=clipboard.ack reason=invalid_payload")
                    return
                }
                handleIncomingAck(ack, nowMs)
            }
        }
    }

    fun handleIncomingPush(
        push: ClipboardPushPayload,
        nowMs: Long = System.currentTimeMillis(),
    ): ClipboardAckPayload {
        val currentPolicy = synchronized(lock) { policy }
        val byteCount = push.textUtf8.toByteArray(Charsets.UTF_8).size
        AppLogger.log(
            LogLevel.INFO,
            "Clipboard",
            "Received type=clipboard.push src=${push.sourcePlatform} trigger=${push.originTrigger.wireValue} enabled=${currentPolicy.syncEnabled} acceptMac=${currentPolicy.acceptFromMac} bytes=$byteCount sha=${push.contentSha256.take(8)}",
        )

        if (!currentPolicy.syncEnabled || !currentPolicy.acceptFromMac) {
            AppLogger.log(LogLevel.INFO, "Clipboard", "Rejected incoming clipboard.push reason=disabled")
            recordSummary(
                direction = "Mac -> Android",
                text = "",
                sha = push.contentSha256,
                status = "Skipped (disabled on Android)",
                nowMs = nowMs,
            )
            return ClipboardAckPayload(
                applied = false,
                contentSha256 = push.contentSha256,
                skippedReason = ClipboardSkippedReason.DISABLED,
            )
        }

        if (push.textUtf8.isEmpty() ||
            push.textUtf8.length > ClipboardPushPayload.MAX_TEXT_LENGTH ||
            byteCount > ClipboardPushPayload.MAX_TEXT_LENGTH
        ) {
            AppLogger.log(LogLevel.WARN, "Clipboard", "Rejected incoming clipboard.push reason=oversized bytes=$byteCount")
            return ClipboardAckPayload(
                applied = false,
                contentSha256 = push.contentSha256,
                skippedReason = ClipboardSkippedReason.OVERSIZED,
            )
        }

        val actualSha = ClipboardPushPayload.sha256Hex(push.textUtf8)
        if (actualSha != push.contentSha256) {
            AppLogger.log(LogLevel.WARN, "Clipboard", "Rejected incoming clipboard.push reason=sha_mismatch")
            return ClipboardAckPayload(
                applied = false,
                contentSha256 = push.contentSha256,
                skippedReason = ClipboardSkippedReason.CONCEALED_EXCLUDED,
            )
        }

        val isDuplicate = synchronized(lock) {
            lastAppliedRemoteSha256 == actualSha && (nowMs - lastAppliedRemoteAtMs) < LOOP_SUPPRESS_WINDOW_MS
        }
        if (isDuplicate) {
            AppLogger.log(
                LogLevel.INFO,
                "Clipboard",
                "Anti-loop suppression source=android reason=duplicate_remote_push sha=${actualSha.take(8)}",
            )
            return ClipboardAckPayload(
                applied = false,
                contentSha256 = actualSha,
                skippedReason = ClipboardSkippedReason.DUPLICATE,
            )
        }

        clipboardAdapter.writePrimaryClip("MacConnect", push.textUtf8)
        synchronized(lock) {
            lastAppliedRemoteSha256 = actualSha
            lastAppliedRemoteAtMs = nowMs
            lastSummary = ClipboardSyncSummary(
                lastDirection = "Mac -> Android",
                charCount = push.textUtf8.length,
                previewMasked = buildMaskedPreview(push.textUtf8, currentPolicy.maskPreviews),
                sha256Prefix = actualSha.take(12),
                statusText = "Applied from Mac (${push.textUtf8.length} chars)",
                timestampMs = nowMs,
            )
        }
        AppLogger.log(
            LogLevel.INFO,
            "Clipboard",
            "Applied type=clipboard.push src=${push.sourcePlatform} chars=${push.textUtf8.length} bytes=$byteCount sha=${actualSha.take(8)}",
        )
        onStateUpdated?.invoke()
        return ClipboardAckPayload(applied = true, contentSha256 = actualSha, skippedReason = null)
    }

    fun handleIncomingAck(ack: ClipboardAckPayload, nowMs: Long = System.currentTimeMillis()) {
        val status = if (ack.applied) {
            "Applied by Mac"
        } else {
            "Mac skipped (${ack.skippedReason?.wireValue ?: "unknown"})"
        }
        synchronized(lock) {
            val prev = lastSummary
            if (prev != null && ack.contentSha256.startsWith(prev.sha256Prefix)) {
                lastSummary = prev.copy(statusText = status, timestampMs = nowMs)
            }
        }
        AppLogger.log(
            LogLevel.INFO,
            "Clipboard",
            "Received type=clipboard.ack applied=${ack.applied} reason=${ack.skippedReason?.wireValue ?: "none"} sha=${ack.contentSha256.take(8)}",
        )
        onStateUpdated?.invoke()
    }

    private fun sendAck(ack: ClipboardAckPayload, nowMs: Long) {
        val (activeTransport, activeDeviceId) = synchronized(lock) { transport to deviceId }
        val isAuthed = activeTransport?.isAuthenticated() == true
        if (activeTransport == null || !isAuthed || activeDeviceId.isBlank()) {
            AppLogger.log(LogLevel.WARN, "Clipboard", "Cannot send clipboard.ack auth=$isAuthed")
            return
        }
        val sent = sendEnvelope(
            transport = activeTransport,
            deviceId = activeDeviceId,
            messageType = MessageType.CLIPBOARD_ACK,
            payloadJson = ack.toJson(),
            nowMs = nowMs,
        )
        AppLogger.log(
            LogLevel.INFO,
            "Clipboard",
            "Sent type=clipboard.ack sent=$sent applied=${ack.applied} reason=${ack.skippedReason?.wireValue ?: "none"} sha=${ack.contentSha256.take(8)}",
        )
    }

    private fun sendEnvelope(
        transport: TransportDelegate,
        deviceId: String,
        messageType: MessageType,
        payloadJson: JSONObject,
        nowMs: Long,
    ): Boolean {
        if (!transport.isAuthenticated()) return false
        val envelope = JSONObject().apply {
            put("id", UUID.randomUUID().toString())
            put("type", messageType.wireValue)
            put("timestamp", nowMs)
            put("deviceId", deviceId)
            put("version", ProtocolEnvelope.SUPPORTED_VERSION)
            put("payload", payloadJson)
        }
        return transport.sendAuthenticatedJson(envelope)
    }

    private fun recordSummary(
        direction: String,
        text: String,
        sha: String,
        status: String,
        nowMs: Long,
    ) {
        synchronized(lock) {
            lastSummary = ClipboardSyncSummary(
                lastDirection = direction,
                charCount = text.length,
                previewMasked = buildMaskedPreview(text, policy.maskPreviews),
                sha256Prefix = sha.take(12),
                statusText = status,
                timestampMs = nowMs,
            )
        }
        onStateUpdated?.invoke()
    }

    private fun recordOutcome(sent: Boolean, message: String, sha: String? = null): ClipboardPushOutcome {
        if (!sent) {
            synchronized(lock) {
                val existing = lastSummary
                lastSummary = ClipboardSyncSummary(
                    lastDirection = "Android -> Mac",
                    charCount = existing?.charCount ?: 0,
                    previewMasked = existing?.previewMasked ?: "",
                    sha256Prefix = (sha ?: existing?.sha256Prefix ?: "").take(12),
                    statusText = message,
                    timestampMs = System.currentTimeMillis(),
                )
            }
            onStateUpdated?.invoke()
        }
        return ClipboardPushOutcome(sent, message, sha)
    }

    private data class Tuple5<A, B, C, D, E>(val a: A, val b: B, val c: C, val d: D, val e: E)

    companion object {
        private const val LOOP_SUPPRESS_WINDOW_MS = 10_000L

        fun buildMaskedPreview(text: String, mask: Boolean): String {
            if (text.isEmpty()) return "Empty"
            if (mask) {
                return "${"•".repeat(text.length.coerceIn(4, 16))} (${text.length} chars)"
            }
            val singleLine = text.replace('\n', ' ').trim()
            return if (singleLine.length <= 80) singleLine else singleLine.take(77) + "..."
        }
    }
}

object ClipboardSyncBridge {
    @Volatile
    private var controller: ClipboardSyncController? = null

    fun initialize(context: Context): ClipboardSyncController {
        return controller ?: synchronized(this) {
            controller ?: ClipboardSyncController(AndroidSystemClipboardAdapter(context)).also {
                controller = it
            }
        }
    }

    fun getOrNull(): ClipboardSyncController? = controller
}
