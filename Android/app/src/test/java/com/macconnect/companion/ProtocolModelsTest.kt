package com.macconnect.companion

import com.macconnect.companion.networking.CallControlRole
import com.macconnect.companion.networking.DeviceCapabilities
import com.macconnect.companion.networking.DeviceInfoPayload
import com.macconnect.companion.networking.MessageType
import com.macconnect.companion.networking.ProtocolEnvelope
import com.macconnect.companion.security.MacConnectError
import com.macconnect.companion.security.MacConnectErrorCode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class ProtocolModelsTest {
    private val validDeviceId = "a".repeat(64)

    @Test
    fun envelopeValidatesSupportedVersionAndDeviceId() {
        val info = DeviceInfoPayload(
            deviceId = validDeviceId,
            deviceName = "OnePlus Nord CE 4",
            manufacturer = "OnePlus",
            model = "CPH2613",
            osVersion = "15",
            apiLevel = 35,
            appVersion = "1.0.0",
            capabilities = DeviceCapabilities(
                wirelessAdb = true,
                notificationSync = false,
                safFiles = false,
                mediaStorePhotos = false,
                callNotifications = false,
                callControlRole = CallControlRole.NONE,
                clipboardPush = false,
            ),
        )
        val envelope = ProtocolEnvelope(
            type = MessageType.DEVICE_INFO,
            deviceId = validDeviceId,
            payload = info,
        )
        envelope.validateBasics()
        assertEquals(19, MessageType.entries.size)
        assertEquals(12, MacConnectErrorCode.entries.size)
    }

    @Test
    fun envelopeRejectsUnsupportedVersion() {
        val badEnvelope = ProtocolEnvelope(
            type = MessageType.SYSTEM_PING,
            deviceId = validDeviceId,
            version = "2.0",
            payload = emptyMap<String, Any>(),
        )
        assertThrows(MacConnectError.UnsupportedProtocolVersion::class.java) {
            badEnvelope.validateBasics()
        }
    }
}
