package com.macconnect.companion.pairing

import com.macconnect.companion.security.MacConnectError
import com.macconnect.companion.security.MacConnectErrorCode
import org.json.JSONObject

data class QrPairingPayload(
    val ip: String,
    val port: Int,
    val macDeviceId: String,
    val certFingerprint: String,
    val challenge: String,
    val expiresAtMs: Long,
)

object QrPayloadParser {
    private val HEX_64 = Regex("^[a-f0-9]{64}$")
    private val CHALLENGE_RX = Regex("^[A-Za-z0-9_-]{16,128}$")

    fun parse(rawJson: String, nowMs: Long = System.currentTimeMillis()): QrPairingPayload {
        val obj = runCatching { JSONObject(rawJson.trim()) }.getOrElse {
            throw MacConnectError.ProtocolError(
                MacConnectErrorCode.INVALID_ENVELOPE,
                "Invalid QR code JSON format.",
                retryable = false,
            )
        }

        val kind = obj.optString("kind", "")
        val version = obj.optString("v", "")
        if (kind != "qr_payload" || version != "1.0") {
            throw MacConnectError.UnsupportedProtocolVersion(version.ifBlank { "unknown" })
        }

        val ip = obj.optString("ip", "").trim()
        val port = obj.optInt("port", -1)
        val macDeviceId = obj.optString("macDeviceId", "").lowercase()
        val certFingerprint = obj.optString("certFingerprint", "").lowercase()
        val challenge = obj.optString("challenge", "")
        val expiresAtMs = obj.optLong("expiresAtMs", 0L)

        if (ip.length < 3 || port !in 1024..65535 ||
            !HEX_64.matches(macDeviceId) || !HEX_64.matches(certFingerprint) ||
            !CHALLENGE_RX.matches(challenge)
        ) {
            throw MacConnectError.ProtocolError(
                MacConnectErrorCode.INVALID_ENVELOPE,
                "QR pairing payload contains invalid fields.",
                retryable = false,
            )
        }

        if (nowMs > expiresAtMs) {
            throw MacConnectError.ProtocolError(
                MacConnectErrorCode.CHALLENGE_EXPIRED,
                "QR pairing challenge has expired. Refresh the QR code on your Mac.",
                retryable = false,
            )
        }

        return QrPairingPayload(
            ip = ip,
            port = port,
            macDeviceId = macDeviceId,
            certFingerprint = certFingerprint,
            challenge = challenge,
            expiresAtMs = expiresAtMs,
        )
    }
}
