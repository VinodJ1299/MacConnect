package com.macconnect.companion.pairing

import android.util.Base64
import com.macconnect.companion.device.DeviceProfileSnapshot
import com.macconnect.companion.security.AppLogger
import com.macconnect.companion.security.KeystoreStorageProtocol
import com.macconnect.companion.security.LogLevel
import com.macconnect.companion.security.MacConnectError
import com.macconnect.companion.security.MacConnectErrorCode
import com.macconnect.companion.security.TlsPinningFactory
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject

data class PairedMacTrust(
    val macDeviceId: String,
    val macCertFingerprint: String,
    val macHost: String,
    val macPort: Int,
    val macDisplayName: String,
    val accessToken: String,
    val refreshToken: String,
    val accessTokenExpiresAtMs: Long,
    val refreshTokenExpiresAtMs: Long,
)

/**
 * Executes TLS 1.3 pinned HTTPS pairing, token refresh, and revocation against the macOS server.
 */
class PairingClient(
    private val keystore: KeystoreStorageProtocol,
) {
    fun loadTrust(): PairedMacTrust? {
        val raw = keystore.loadEncryptedSecret(TRUST_SECRET_KEY) ?: return null
        val obj = runCatching { JSONObject(String(raw, Charsets.UTF_8)) }.getOrNull() ?: return null
        return PairedMacTrust(
            macDeviceId = obj.optString("macDeviceId"),
            macCertFingerprint = obj.optString("macCertFingerprint"),
            macHost = obj.optString("macHost"),
            macPort = obj.optInt("macPort"),
            macDisplayName = obj.optString("macDisplayName", "Mac"),
            accessToken = obj.optString("accessToken"),
            refreshToken = obj.optString("refreshToken"),
            accessTokenExpiresAtMs = obj.optLong("accessTokenExpiresAtMs"),
            refreshTokenExpiresAtMs = obj.optLong("refreshTokenExpiresAtMs"),
        ).takeIf { it.macDeviceId.isNotBlank() && it.accessToken.isNotBlank() }
    }

    fun saveTrust(trust: PairedMacTrust) {
        val obj = JSONObject().apply {
            put("macDeviceId", trust.macDeviceId)
            put("macCertFingerprint", trust.macCertFingerprint)
            put("macHost", trust.macHost)
            put("macPort", trust.macPort)
            put("macDisplayName", trust.macDisplayName)
            put("accessToken", trust.accessToken)
            put("refreshToken", trust.refreshToken)
            put("accessTokenExpiresAtMs", trust.accessTokenExpiresAtMs)
            put("refreshTokenExpiresAtMs", trust.refreshTokenExpiresAtMs)
        }
        keystore.saveEncryptedSecret(TRUST_SECRET_KEY, obj.toString().toByteArray(Charsets.UTF_8))
    }

    fun clearLocalTrust() {
        keystore.clearAllTrust()
    }

    fun pairWithQr(
        qr: QrPairingPayload,
        profile: DeviceProfileSnapshot,
        appVersion: String = "1.0.0",
    ): PairedMacTrust {
        val deviceId = keystore.getOrCreateDeviceIdHex()
        val pubKeyB64 = keystore.getIdentityPublicKeyBase64()
        val proofInput = "${qr.challenge}|${qr.macDeviceId}|${qr.certFingerprint}".toByteArray(Charsets.UTF_8)
        val signatureB64 = Base64.encodeToString(keystore.signChallenge(proofInput), Base64.NO_WRAP)

        val requestJson = JSONObject().apply {
            put("kind", "pairing_request")
            put("challenge", qr.challenge)
            put("devicePubKeyBase64", pubKeyB64)
            put("clientCertFingerprint", deviceId)
            put("proofSignatureBase64", signatureB64)
            put(
                "deviceInfo",
                JSONObject().apply {
                    put("deviceId", deviceId)
                    put("platform", "android")
                    put("deviceName", profile.marketName)
                    put("manufacturer", profile.manufacturer)
                    put("model", profile.model)
                    put("osVersion", profile.androidRelease)
                    put("apiLevel", profile.apiLevel)
                    put("appVersion", appVersion)
                    put(
                        "capabilities",
                        JSONObject().apply {
                            put("wirelessAdb", true)
                            put("notificationSync", false)
                            put("safFiles", false)
                            put("mediaStorePhotos", false)
                            put("callNotifications", false)
                            put("callControlRole", "none")
                            put("clipboardPush", false)
                        },
                    )
                },
            )
        }

        val client = TlsPinningFactory.createPinnedClient(qr.certFingerprint, callTimeoutSeconds = 70)
        val req = Request.Builder()
            .url("https://${qr.ip}:${qr.port}/v1/pair/request")
            .post(requestJson.toString().toRequestBody(JSON_MEDIA_TYPE))
            .build()

        client.newCall(req).execute().use { resp ->
            val bodyText = resp.body?.string().orEmpty()
            val obj = runCatching { JSONObject(bodyText) }.getOrNull()

            if (!resp.isSuccessful) {
                val errCode = obj?.optString("code").orEmpty()
                val errMsg = obj?.optString("message").orEmpty()
                    .ifBlank { obj?.optString("rejectionReason").orEmpty() }
                    .ifBlank { "Pairing failed (HTTP ${resp.code})" }
                val mappedCode = MacConnectErrorCode.entries.firstOrNull { it.wireValue == errCode }
                    ?: if (resp.code == 403 && obj?.optBoolean("approved", true) == false) {
                        MacConnectErrorCode.PAIRING_REJECTED
                    } else {
                        MacConnectErrorCode.UNAUTHORIZED
                    }
                throw MacConnectError.ProtocolError(mappedCode, errMsg, retryable = resp.code == 429)
            }

            if (obj == null || !obj.optBoolean("approved", false)) {
                throw MacConnectError.ProtocolError(
                    MacConnectErrorCode.PAIRING_REJECTED,
                    obj?.optString("rejectionReason", "Pairing declined by Mac user.")
                        ?: "Pairing declined.",
                    retryable = false,
                )
            }

            val trust = PairedMacTrust(
                macDeviceId = obj.getString("macDeviceId").lowercase(),
                macCertFingerprint = obj.getString("macCertFingerprint").lowercase(),
                macHost = qr.ip,
                macPort = qr.port,
                macDisplayName = "Mac (${qr.ip})",
                accessToken = obj.getString("accessToken"),
                refreshToken = obj.getString("refreshToken"),
                accessTokenExpiresAtMs = obj.getLong("accessTokenExpiresAtMs"),
                refreshTokenExpiresAtMs = obj.getLong("refreshTokenExpiresAtMs"),
            )
            saveTrust(trust)
            AppLogger.log(LogLevel.INFO, "Pairing", "Paired successfully with macPrefix=${trust.macDeviceId.take(8)}")
            return trust
        }
    }

    fun refreshTokens(current: PairedMacTrust): PairedMacTrust {
        val deviceId = keystore.getOrCreateDeviceIdHex()
        val body = JSONObject().apply {
            put("kind", "auth_refresh_request")
            put("deviceId", deviceId)
            put("refreshToken", current.refreshToken)
        }
        val client = TlsPinningFactory.createPinnedClient(current.macCertFingerprint, callTimeoutSeconds = 15)
        val req = Request.Builder()
            .url("https://${current.macHost}:${current.macPort}/v1/auth/refresh")
            .post(body.toString().toRequestBody(JSON_MEDIA_TYPE))
            .build()

        client.newCall(req).execute().use { resp ->
            val raw = resp.body?.string().orEmpty()
            val obj = runCatching { JSONObject(raw) }.getOrNull()
            if (!resp.isSuccessful || obj == null) {
                if (resp.code == 401) {
                    clearLocalTrust()
                }
                throw MacConnectError.ProtocolError(
                    MacConnectErrorCode.UNAUTHORIZED,
                    obj?.optString("message") ?: "Token refresh rejected (HTTP ${resp.code})",
                    retryable = false,
                )
            }
            val updated = current.copy(
                accessToken = obj.getString("accessToken"),
                refreshToken = obj.getString("refreshToken"),
                accessTokenExpiresAtMs = obj.getLong("accessTokenExpiresAtMs"),
                refreshTokenExpiresAtMs = obj.getLong("refreshTokenExpiresAtMs"),
            )
            saveTrust(updated)
            AppLogger.log(LogLevel.INFO, "Auth", "Rotated access and refresh tokens")
            return updated
        }
    }

    fun revokeRemoteBestEffort(trust: PairedMacTrust) {
        runCatching {
            val deviceId = keystore.getOrCreateDeviceIdHex()
            val client = TlsPinningFactory.createPinnedClient(trust.macCertFingerprint, callTimeoutSeconds = 5)
            val req = Request.Builder()
                .url("https://${trust.macHost}:${trust.macPort}/v1/auth/revoke")
                .header("Authorization", "Bearer ${trust.accessToken}")
                .header("X-MacConnect-Device-Id", deviceId)
                .post("{}".toRequestBody(JSON_MEDIA_TYPE))
                .build()
            client.newCall(req).execute().close()
        }
        clearLocalTrust()
    }

    companion object {
        private const val TRUST_SECRET_KEY = "paired_mac_trust_v1"
        private val JSON_MEDIA_TYPE = "application/json; charset=utf-8".toMediaType()
    }
}
