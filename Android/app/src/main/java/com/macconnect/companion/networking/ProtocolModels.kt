package com.macconnect.companion.networking

import com.macconnect.companion.security.MacConnectError
import java.util.UUID

/**
 * All 19 message types defined in `shared/protocol/protocol-spec-v1.md` and `envelope.schema.json`.
 */
enum class MessageType(val wireValue: String) {
    AUTH_CHALLENGE("auth.challenge"),
    AUTH_VERIFY("auth.verify"),
    AUTH_ACK("auth.ack"),
    SYSTEM_PING("system.ping"),
    SYSTEM_PONG("system.pong"),
    SYSTEM_ERROR("system.error"),
    DEVICE_INFO("device.info"),
    TELEMETRY_BATTERY("telemetry.battery"),
    NOTIFICATION_POSTED("notification.posted"),
    NOTIFICATION_REMOVED("notification.removed"),
    NOTIFICATION_DISMISS_REQUEST("notification.dismiss_request"),
    NOTIFICATION_ACTION_REQUEST("notification.action_request"),
    NOTIFICATION_FILTER_POLICY("notification.filter_policy"),
    FILE_TRANSFER_PROGRESS("file.transfer_progress"),
    FILE_TRANSFER_CONTROL("file.transfer_control"),
    CLIPBOARD_PUSH("clipboard.push"),
    CLIPBOARD_ACK("clipboard.ack"),
    CALL_EVENT("call.event"),
    CALL_ACTION_REQUEST("call.action_request"),
}

enum class CallControlRole(val wireValue: String) {
    NONE("none"),
    DIALER("dialer"),
    CALL_SCREENING("call_screening"),
}

data class DeviceCapabilities(
    val wirelessAdb: Boolean,
    val notificationSync: Boolean,
    val safFiles: Boolean,
    val mediaStorePhotos: Boolean,
    val callNotifications: Boolean,
    val callControlRole: CallControlRole,
    val clipboardPush: Boolean,
)

data class DeviceInfoPayload(
    val deviceId: String,
    val platform: String = "android",
    val deviceName: String,
    val manufacturer: String,
    val model: String,
    val osVersion: String,
    val apiLevel: Int,
    val appVersion: String,
    val capabilities: DeviceCapabilities,
)

data class ProtocolEnvelope<T>(
    val id: String = UUID.randomUUID().toString(),
    val type: MessageType,
    val timestamp: Long = System.currentTimeMillis(),
    val correlationId: String? = null,
    val deviceId: String,
    val version: String = SUPPORTED_VERSION,
    val payload: T,
) {
    fun validateBasics() {
        if (version != SUPPORTED_VERSION) {
            throw MacConnectError.UnsupportedProtocolVersion(version)
        }
        if (!DEVICE_ID_REGEX.matches(deviceId)) {
            throw MacConnectError.ProtocolError(
                code = com.macconnect.companion.security.MacConnectErrorCode.INVALID_ENVELOPE,
                message = "deviceId must be a 64-character lowercase hex SHA-256 fingerprint",
                retryable = false,
            )
        }
        runCatching { UUID.fromString(id) }.getOrElse {
            throw MacConnectError.ProtocolError(
                code = com.macconnect.companion.security.MacConnectErrorCode.INVALID_ENVELOPE,
                message = "id must be a valid UUID",
                retryable = false,
            )
        }
    }

    companion object {
        const val SUPPORTED_VERSION = "1.0"
        private val DEVICE_ID_REGEX = Regex("^[a-f0-9]{64}$")
    }
}
