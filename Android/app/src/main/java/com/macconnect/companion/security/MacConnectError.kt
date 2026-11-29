package com.macconnect.companion.security

/**
 * Standardized Phase 2 protocol error codes matching `shared/schemas/error.schema.json`.
 */
enum class MacConnectErrorCode(val wireValue: String) {
    INVALID_ENVELOPE("ERR_INVALID_ENVELOPE"),
    UNSUPPORTED_VERSION("ERR_UNSUPPORTED_VERSION"),
    UNAUTHORIZED("ERR_UNAUTHORIZED"),
    CHALLENGE_EXPIRED("ERR_CHALLENGE_EXPIRED"),
    RATE_LIMITED("ERR_RATE_LIMITED"),
    PAIRING_REJECTED("ERR_PAIRING_REJECTED"),
    PERMISSION_MISSING("ERR_PERMISSION_MISSING"),
    CAPABILITY_UNSUPPORTED("ERR_CAPABILITY_UNSUPPORTED"),
    TRANSFER_CONFLICT("ERR_TRANSFER_CONFLICT"),
    TRANSFER_CHECKSUM("ERR_TRANSFER_CHECKSUM"),
    NOT_FOUND("ERR_NOT_FOUND"),
    INTERNAL("ERR_INTERNAL"),
}

sealed class MacConnectError(
    override val message: String,
    val retryable: Boolean,
    cause: Throwable? = null,
) : Exception(message, cause) {

    class ProtocolError(
        val code: MacConnectErrorCode,
        message: String,
        retryable: Boolean,
    ) : MacConnectError("[${code.wireValue}] $message", retryable)

    class UnsupportedProtocolVersion(version: String) :
        MacConnectError("Unsupported protocol version: $version", retryable = false)

    class KeystoreFailure(operation: String, cause: Throwable? = null) :
        MacConnectError("Android Keystore $operation failed", retryable = false, cause = cause)

    class DiscoveryFailure(reason: String) :
        MacConnectError("mDNS/NSD discovery failed: $reason", retryable = true)

    class PermissionRequired(permissionName: String) :
        MacConnectError("Required permission not granted: $permissionName", retryable = false)

    class WifiUnavailable :
        MacConnectError("Local Wi-Fi network is disconnected or unavailable.", retryable = true)
}
