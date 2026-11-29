package com.macconnect.companion

import com.macconnect.companion.clipboard.ClipboardOriginTrigger
import com.macconnect.companion.clipboard.ClipboardPolicyState
import com.macconnect.companion.clipboard.ClipboardPushPayload
import com.macconnect.companion.clipboard.ClipboardReadResult
import com.macconnect.companion.clipboard.ClipboardSkippedReason
import com.macconnect.companion.clipboard.ClipboardSyncController
import com.macconnect.companion.clipboard.SystemClipboardAdapter
import com.macconnect.companion.networking.MessageType
import com.macconnect.companion.security.AppLogger
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

private class FakeClipboardAdapter : SystemClipboardAdapter {
    var currentText: String? = null
    var isSensitive: Boolean = false
    val writtenTexts = mutableListOf<Pair<String, String>>()

    override fun readForegroundPrimaryClip(): ClipboardReadResult = ClipboardReadResult(
        text = currentText,
        isSensitive = isSensitive,
        hasContent = !currentText.isNullOrEmpty(),
    )

    override fun writePrimaryClip(label: String, text: String) {
        currentText = text
        writtenTexts.add(label to text)
    }
}

private class RecordingClipboardTransport(
    var authenticated: Boolean = false,
) : ClipboardSyncController.TransportDelegate {
    val sentEnvelopes = mutableListOf<JSONObject>()

    override fun isAuthenticated(): Boolean = authenticated

    override fun sendAuthenticatedJson(envelopeJson: JSONObject): Boolean {
        if (!authenticated) return false
        sentEnvelopes.add(envelopeJson)
        return true
    }
}

class Phase7ClipboardSyncTest {
    private val validDeviceId = "b".repeat(64)

    @Test
    fun payloadSerializationAndSha256MatchSchemaContract() {
        val payload = ClipboardPushPayload.create(
            textUtf8 = "Hello MacConnect",
            sourcePlatform = "android",
            originTrigger = ClipboardOriginTrigger.MANUAL_BUTTON,
        )
        val json = payload.toJson()
        val parsed = ClipboardPushPayload.fromJson(json)
        assertEquals(payload, parsed)
        assertEquals(64, payload.contentSha256.length)
        assertEquals("clipboard_push", json.getString("kind"))
        assertEquals("text/plain", json.getString("contentType"))
    }

    @Test
    fun refusesPushWhenDisabledOrUnauthenticatedAndRespectsSensitiveFlag() {
        val adapter = FakeClipboardAdapter().apply {
            currentText = "top-secret-value"
        }
        val transport = RecordingClipboardTransport(authenticated = false)
        val controller = ClipboardSyncController(adapter)
        controller.registerTransport(validDeviceId, transport)

        // Default is disabled (explicit opt-in required)
        val disabledOutcome = controller.pushForegroundClipboard()
        assertFalse(disabledOutcome.sent)
        assertTrue(transport.sentEnvelopes.isEmpty())

        // Enable policy, but session is NOT authenticated -> blocked
        controller.updatePolicy(ClipboardPolicyState(syncEnabled = true, acceptFromMac = true, maskPreviews = true))
        val unauthOutcome = controller.pushForegroundClipboard()
        assertFalse(unauthOutcome.sent)
        assertTrue(transport.sentEnvelopes.isEmpty())

        // Authenticate, but clipboard is marked EXTRA_IS_SENSITIVE -> blocked
        transport.authenticated = true
        adapter.isSensitive = true
        val sensitiveOutcome = controller.pushForegroundClipboard()
        assertFalse(sensitiveOutcome.sent)
        assertTrue(sensitiveOutcome.message.contains("sensitive", ignoreCase = true))
        assertTrue(transport.sentEnvelopes.isEmpty())
    }

    @Test
    fun incomingMacPushAppliesWritesSystemClipboardSendsAckAndPreventsEchoLoop() {
        val adapter = FakeClipboardAdapter()
        val transport = RecordingClipboardTransport(authenticated = true)
        val controller = ClipboardSyncController(adapter)
        controller.registerTransport(validDeviceId, transport)
        controller.updatePolicy(ClipboardPolicyState(syncEnabled = true, acceptFromMac = true, maskPreviews = true))

        val secretClipboard = "CLIPBOARD_SECRET_NO_LOG_XYZ123"
        val incoming = ClipboardPushPayload.create(
            textUtf8 = secretClipboard,
            sourcePlatform = "macos",
            originTrigger = ClipboardOriginTrigger.PASTEBOARD_OBSERVER,
        )

        controller.handleIncomingMessage(MessageType.CLIPBOARD_PUSH.wireValue, incoming.toJson(), nowMs = 10_000L)
        assertEquals(secretClipboard, adapter.currentText)
        assertEquals(1, adapter.writtenTexts.size)
        assertEquals(1, transport.sentEnvelopes.size)
        val ackEnv = transport.sentEnvelopes.first()
        assertEquals(MessageType.CLIPBOARD_ACK.wireValue, ackEnv.getString("type"))
        assertTrue(ackEnv.getJSONObject("payload").getBoolean("applied"))

        // Immediate attempt to push identical text back must be loop-suppressed
        val echoAttempt = controller.pushForegroundClipboard(nowMs = 11_000L)
        assertFalse(echoAttempt.sent)
        assertEquals(1, transport.sentEnvelopes.size)

        // Duplicate incoming delivery of identical SHA-256 within loop window returns skippedReason=duplicate
        val dupAck = controller.handleIncomingPush(incoming, nowMs = 12_000L)
        assertFalse(dupAck.applied)
        assertEquals(ClipboardSkippedReason.DUPLICATE, dupAck.skippedReason)

        // Ensure raw clipboard text never appears in diagnostic logs
        val logsJoined = AppLogger.recentEntries().joinToString("\n") { it.message }
        assertFalse(logsJoined.contains(secretClipboard))
    }

    @Test
    fun oversizedAndDisabledIncomingPushesReturnAccurateAckReasons() {
        val adapter = FakeClipboardAdapter()
        val controller = ClipboardSyncController(adapter)
        val hugeText = "a".repeat(ClipboardPushPayload.MAX_TEXT_LENGTH + 1)
        val validSmall = ClipboardPushPayload.create("small", sourcePlatform = "macos")

        // Disabled -> skippedReason = disabled
        val disabledAck = controller.handleIncomingPush(validSmall)
        assertFalse(disabledAck.applied)
        assertEquals(ClipboardSkippedReason.DISABLED, disabledAck.skippedReason)

        // Enabled -> oversized text rejected with oversized
        controller.updatePolicy(ClipboardPolicyState(syncEnabled = true))
        val oversized = ClipboardPushPayload(
            textUtf8 = hugeText,
            contentSha256 = ClipboardPushPayload.sha256Hex(hugeText),
            sourcePlatform = "macos",
            originTrigger = ClipboardOriginTrigger.MANUAL_BUTTON,
        )
        val oversizedAck = controller.handleIncomingPush(oversized)
        assertFalse(oversizedAck.applied)
        assertEquals(ClipboardSkippedReason.OVERSIZED, oversizedAck.skippedReason)
    }

    @Test
    fun explicitSharePushOversizedOutgoingRefusalAndAckStatusUpdates() {
        val adapter = FakeClipboardAdapter()
        val transport = RecordingClipboardTransport(authenticated = true)
        val controller = ClipboardSyncController(adapter)
        controller.registerTransport(validDeviceId, transport)
        controller.updatePolicy(ClipboardPolicyState(syncEnabled = true, acceptFromMac = true, maskPreviews = true))

        val sharedText = "EXPLICIT_SHARE_SECRET_5544"
        val shareOutcome = controller.pushExplicitText(sharedText, originTrigger = ClipboardOriginTrigger.MANUAL_BUTTON)
        assertTrue(shareOutcome.sent)
        assertEquals(1, transport.sentEnvelopes.size)
        val sentSha = shareOutcome.sha256!!

        // Receiving applied ack updates status cleanly
        val appliedAckJson = JSONObject().apply {
            put("kind", "clipboard_ack")
            put("applied", true)
            put("contentSha256", sentSha)
            put("skippedReason", JSONObject.NULL)
        }
        controller.handleIncomingMessage(MessageType.CLIPBOARD_ACK.wireValue, appliedAckJson)
        assertEquals("Applied by Mac", controller.getLastSummary()?.statusText)

        // Oversized outgoing push must be refused cleanly without transport transmission
        val tooLarge = "z".repeat(ClipboardPushPayload.MAX_TEXT_LENGTH + 1)
        val oversizedOutcome = controller.pushExplicitText(tooLarge)
        assertFalse(oversizedOutcome.sent)
        assertEquals(1, transport.sentEnvelopes.size)

        val logsJoined = AppLogger.recentEntries().joinToString("\n") { it.message }
        assertFalse(logsJoined.contains(sharedText))
        assertTrue(logsJoined.contains("reason=oversized"))
    }
}
