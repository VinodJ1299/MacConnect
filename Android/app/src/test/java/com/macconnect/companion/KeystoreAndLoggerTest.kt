package com.macconnect.companion

import com.macconnect.companion.security.AndroidKeystoreManager
import com.macconnect.companion.security.AppLogger
import com.macconnect.companion.security.KeystoreStorageProtocol
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

private class InMemoryKeystoreStorage : KeystoreStorageProtocol {
    private val secrets = mutableMapOf<String, ByteArray>()
    private val fixedId = "b".repeat(64)

    override fun getOrCreateDeviceIdHex(): String = fixedId
    override fun getIdentityPublicKeyBase64(): String = "ZmFrZVB1YktleQ=="
    override fun signChallenge(data: ByteArray): ByteArray = data.reversedArray()
    override fun saveEncryptedSecret(key: String, plaintext: ByteArray) {
        secrets[key] = plaintext.copyOf()
    }
    override fun loadEncryptedSecret(key: String): ByteArray? = secrets[key]?.copyOf()
    override fun deleteSecret(key: String) {
        secrets.remove(key)
    }
    override fun clearAllTrust() {
        secrets.clear()
    }
}

class KeystoreAndLoggerTest {
    @Test
    fun keystoreAbstractionRoundTripAndRevocation() {
        val store: KeystoreStorageProtocol = InMemoryKeystoreStorage()
        assertEquals(64, store.getOrCreateDeviceIdHex().length)

        val token = "sample-token".toByteArray()
        store.saveEncryptedSecret("access_token", token)
        assertArrayEquals(token, store.loadEncryptedSecret("access_token"))

        store.clearAllTrust()
        assertNull(store.loadEncryptedSecret("access_token"))
    }

    @Test
    fun sha256HexProducesLowercase64CharDigest() {
        val digest = AndroidKeystoreManager.sha256Hex("macconnect".toByteArray())
        assertEquals(64, digest.length)
        assertTrue(digest.all { it in '0'..'9' || it in 'a'..'f' })
    }

    @Test
    fun loggerRedactsSensitiveTokensAndChallenges() {
        val raw = "Authorization: Bearer superToken123 accessToken=abc999 challenge: mySecretChallenge"
        val redacted = AppLogger.redactSensitive(raw)
        assertFalse(redacted.contains("superToken123"))
        assertFalse(redacted.contains("abc999"))
        assertFalse(redacted.contains("mySecretChallenge"))
        assertTrue(redacted.contains("[REDACTED]"))
    }
}
