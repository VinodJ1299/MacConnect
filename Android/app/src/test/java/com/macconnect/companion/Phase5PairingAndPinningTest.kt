package com.macconnect.companion

import com.macconnect.companion.networking.MacConnectWebSocketClient
import com.macconnect.companion.pairing.PairedMacTrust
import com.macconnect.companion.pairing.PairingClient
import com.macconnect.companion.pairing.QrPayloadParser
import com.macconnect.companion.security.KeystoreStorageProtocol
import com.macconnect.companion.security.MacConnectError
import com.macconnect.companion.security.TlsPinningFactory
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

private class EphemeralKeystore : KeystoreStorageProtocol {
    private val map = mutableMapOf<String, ByteArray>()
    override fun getOrCreateDeviceIdHex(): String = "a".repeat(64)
    override fun getIdentityPublicKeyBase64(): String = "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE" + "A".repeat(40)
    override fun signChallenge(data: ByteArray): ByteArray = data.copyOf()
    override fun saveEncryptedSecret(key: String, plaintext: ByteArray) {
        map[key] = plaintext.copyOf()
    }
    override fun loadEncryptedSecret(key: String): ByteArray? = map[key]?.copyOf()
    override fun deleteSecret(key: String) {
        map.remove(key)
    }
    override fun clearAllTrust() {
        map.clear()
    }
}

class Phase5PairingAndPinningTest {
    private val macId = "b".repeat(64)
    private val pin = "c".repeat(64)

    @Test
    fun qrPayloadParserAcceptsValidAndRejectsExpiredOrMalformed() {
        val now = 1_795_938_221_000L
        val validJson = """
            {
              "kind": "qr_payload",
              "v": "1.0",
              "ip": "10.42.176.145",
              "port": 51443,
              "macDeviceId": "$macId",
              "certFingerprint": "$pin",
              "challenge": "AbCdEfGhIjKlMnOpQrStUv",
              "expiresAtMs": ${now + 120_000}
            }
        """.trimIndent()

        val parsed = QrPayloadParser.parse(validJson, nowMs = now)
        assertEquals("10.42.176.145", parsed.ip)
        assertEquals(51443, parsed.port)

        // Expired QR must throw
        assertThrows(MacConnectError.ProtocolError::class.java) {
            QrPayloadParser.parse(validJson, nowMs = now + 120_001)
        }

        // Malformed JSON must throw
        assertThrows(MacConnectError.ProtocolError::class.java) {
            QrPayloadParser.parse("{bad-json", nowMs = now)
        }
    }

    @Test
    fun trustPersistenceAndRevocationWorks() {
        val client = PairingClient(EphemeralKeystore())
        assertNull(client.loadTrust())

        val trust = PairedMacTrust(
            macDeviceId = macId,
            macCertFingerprint = pin,
            macHost = "10.42.176.145",
            macPort = 51443,
            macDisplayName = "MacBook Air",
            accessToken = "acc_" + "x".repeat(32),
            refreshToken = "ref_" + "y".repeat(32),
            accessTokenExpiresAtMs = 1_796_024_621_000L,
            refreshTokenExpiresAtMs = 1_798_530_221_000L,
        )
        client.saveTrust(trust)
        val loaded = client.loadTrust()
        assertNotNull(loaded)
        assertEquals(macId, loaded?.macDeviceId)

        client.clearLocalTrust()
        assertNull(client.loadTrust())
    }

    @Test
    fun pinningFactoryRejectsInvalidPinFormatAndConstantTimeMatches() {
        assertThrows(IllegalArgumentException::class.java) {
            TlsPinningFactory.createPinnedClient("not-a-64-hex-pin")
        }
        assertTrue(TlsPinningFactory.constantTimeEquals(pin, pin))
        assertFalse(TlsPinningFactory.constantTimeEquals(pin, "d".repeat(64)))
    }

    @Test
    fun exponentialBackoffCapsAt30Seconds() {
        assertEquals(1L, MacConnectWebSocketClient.backoffSecondsForAttempt(1))
        assertEquals(2L, MacConnectWebSocketClient.backoffSecondsForAttempt(2))
        assertEquals(4L, MacConnectWebSocketClient.backoffSecondsForAttempt(3))
        assertEquals(8L, MacConnectWebSocketClient.backoffSecondsForAttempt(4))
        assertEquals(16L, MacConnectWebSocketClient.backoffSecondsForAttempt(5))
        assertEquals(30L, MacConnectWebSocketClient.backoffSecondsForAttempt(6))
        assertEquals(30L, MacConnectWebSocketClient.backoffSecondsForAttempt(10))
    }
}
