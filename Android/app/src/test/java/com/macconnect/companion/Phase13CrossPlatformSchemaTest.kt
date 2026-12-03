package com.macconnect.companion

import android.os.BatteryManager
import com.macconnect.companion.calls.CallCapabilityLevel
import com.macconnect.companion.calls.CallEventPayload
import com.macconnect.companion.calls.CallState
import com.macconnect.companion.device.DeviceTelemetryCollector
import com.macconnect.companion.files.ConflictPolicy
import com.macconnect.companion.files.FileTransferInitModel
import com.macconnect.companion.files.TransferDirection
import com.macconnect.companion.networking.MessageType
import com.macconnect.companion.networking.ProtocolEnvelope
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Phase 13: Verifies cross-platform JSON schema and protocol wire-format consistency
 * between Android and macOS across all 19 MessageType values.
 */
class Phase13CrossPlatformSchemaTest {

    @Test
    fun all19MessageTypesAndProtocolVersionMatchV1Spec() {
        assertEquals(19, MessageType.entries.size)
        assertEquals("1.0", ProtocolEnvelope.SUPPORTED_VERSION)
        val wireValues = MessageType.entries.map { it.wireValue }.toSet()
        assertEquals(19, wireValues.size)
        assertTrue(wireValues.contains("auth.challenge"))
        assertTrue(wireValues.contains("auth.verify"))
        assertTrue(wireValues.contains("auth.ack"))
        assertTrue(wireValues.contains("system.ping"))
        assertTrue(wireValues.contains("system.pong"))
        assertTrue(wireValues.contains("system.error"))
        assertTrue(wireValues.contains("device.info"))
        assertTrue(wireValues.contains("telemetry.battery"))
        assertTrue(wireValues.contains("notification.posted"))
        assertTrue(wireValues.contains("notification.removed"))
        assertTrue(wireValues.contains("notification.dismiss_request"))
        assertTrue(wireValues.contains("notification.action_request"))
        assertTrue(wireValues.contains("notification.filter_policy"))
        assertTrue(wireValues.contains("file.transfer_progress"))
        assertTrue(wireValues.contains("file.transfer_control"))
        assertTrue(wireValues.contains("clipboard.push"))
        assertTrue(wireValues.contains("clipboard.ack"))
        assertTrue(wireValues.contains("call.event"))
        assertTrue(wireValues.contains("call.action_request"))
    }

    @Test
    fun telemetryCallAndFileTransferPayloadsMatchMacOSSchemaContracts() {
        val battJson = DeviceTelemetryCollector.fromRawValues(
            rawLevel = 78,
            rawScale = 100,
            batteryStatus = BatteryManager.BATTERY_STATUS_CHARGING,
            plugged = BatteryManager.BATTERY_PLUGGED_USB,
            health = BatteryManager.BATTERY_HEALTH_GOOD,
            tempTenthsCelsius = 315,
            voltageMv = 4120,
            powerSaveMode = false,
            wifiConnected = true,
            wifiRssiDbm = -55,
            wifiLinkSpeedMbps = 390,
            sampledAtMs = 1_750_000_000_000L,
        ).toJson()
        assertEquals(78, battJson.getInt("levelPercent"))
        assertEquals("usb", battJson.getString("chargeSource"))
        assertEquals("good", battJson.getString("batteryHealth"))

        val callJson = CallEventPayload(
            callId = "e2e-call-1",
            state = CallState.RINGING,
            callerDisplayName = "Caller",
            callerNumberMasked = "***-***-1234",
            capabilityLevel = CallCapabilityLevel.LEVEL_1_NOTIFICATIONS,
            supportedActions = emptyList(),
            audioForwardingSupported = false,
        ).toJson()
        assertEquals("call_event", callJson.getString("kind"))
        assertEquals("ringing", callJson.getString("state"))
        assertFalse(callJson.getBoolean("audioForwardingSupported"))

        val transferInit = FileTransferInitModel(
            transferId = "11111111-1111-1111-1111-111111111111",
            direction = TransferDirection.DOWNLOAD,
            targetParentEntryId = "mac-downloads",
            fileName = "photo.jpg",
            mimeType = "image/jpeg",
            totalBytes = 262_144L,
            sha256Hex = "a".repeat(64),
            conflictPolicy = ConflictPolicy.RENAME,
        )
        assertEquals(262_144L, transferInit.totalBytes)
        assertEquals(TransferDirection.DOWNLOAD, transferInit.direction)
        assertEquals("download", transferInit.toJson().getString("direction"))
    }
}
