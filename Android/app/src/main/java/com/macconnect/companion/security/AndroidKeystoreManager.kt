package com.macconnect.companion.security

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Abstraction for hardware-backed device identity keys and encrypted credential storage.
 */
interface KeystoreStorageProtocol {
    fun getOrCreateDeviceIdHex(): String
    fun getIdentityPublicKeyBase64(): String
    fun signChallenge(data: ByteArray): ByteArray
    fun saveEncryptedSecret(key: String, plaintext: ByteArray)
    fun loadEncryptedSecret(key: String): ByteArray?
    fun deleteSecret(key: String)
    fun clearAllTrust()
}

/**
 * Android Keystore implementation (`AndroidKeyStore`) using non-exportable ECDSA P-256 identity keys
 * and AES-256-GCM wrapped secret persistence in private SharedPreferences.
 */
class AndroidKeystoreManager(
    context: Context,
) : KeystoreStorageProtocol {

    private val appContext = context.applicationContext
    private val prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    private fun loadKeyStore(): KeyStore =
        KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }

    @Synchronized
    private fun ensureIdentityKeyPair() {
        try {
            val ks = loadKeyStore()
            if (ks.containsAlias(IDENTITY_ALIAS)) return

            val spec = KeyGenParameterSpec.Builder(
                IDENTITY_ALIAS,
                KeyProperties.PURPOSE_SIGN or KeyProperties.PURPOSE_VERIFY,
            )
                .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                .setDigests(KeyProperties.DIGEST_SHA256)
                .build()

            val generator = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, ANDROID_KEYSTORE)
            generator.initialize(spec)
            generator.generateKeyPair()
            AppLogger.log(LogLevel.INFO, "Security", "Generated ECDSA P-256 identity key in AndroidKeyStore")
        } catch (t: Throwable) {
            throw MacConnectError.KeystoreFailure("generateIdentityKey", t)
        }
    }

    @Synchronized
    private fun getOrCreateWrappingKey(): SecretKey {
        try {
            val ks = loadKeyStore()
            val existing = ks.getEntry(WRAPPING_ALIAS, null) as? KeyStore.SecretKeyEntry
            if (existing != null) return existing.secretKey

            val spec = KeyGenParameterSpec.Builder(
                WRAPPING_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build()

            val keyGen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE)
            keyGen.init(spec)
            return keyGen.generateKey()
        } catch (t: Throwable) {
            throw MacConnectError.KeystoreFailure("getOrCreateWrappingKey", t)
        }
    }

    override fun getOrCreateDeviceIdHex(): String {
        ensureIdentityKeyPair()
        val ks = loadKeyStore()
        val pubKeyEncoded = ks.getCertificate(IDENTITY_ALIAS)?.publicKey?.encoded
            ?: throw MacConnectError.KeystoreFailure("readIdentityPublicKey")
        return sha256Hex(pubKeyEncoded)
    }

    override fun getIdentityPublicKeyBase64(): String {
        ensureIdentityKeyPair()
        val ks = loadKeyStore()
        val pubKeyEncoded = ks.getCertificate(IDENTITY_ALIAS)?.publicKey?.encoded
            ?: throw MacConnectError.KeystoreFailure("readIdentityPublicKey")
        return Base64.encodeToString(pubKeyEncoded, Base64.NO_WRAP)
    }

    override fun signChallenge(data: ByteArray): ByteArray {
        ensureIdentityKeyPair()
        return try {
            val ks = loadKeyStore()
            val entry = ks.getEntry(IDENTITY_ALIAS, null) as? KeyStore.PrivateKeyEntry
                ?: throw MacConnectError.KeystoreFailure("loadPrivateKey")
            Signature.getInstance("SHA256withECDSA").run {
                initSign(entry.privateKey)
                update(data)
                sign()
            }
        } catch (e: MacConnectError) {
            throw e
        } catch (t: Throwable) {
            throw MacConnectError.KeystoreFailure("signChallenge", t)
        }
    }

    override fun saveEncryptedSecret(key: String, plaintext: ByteArray) {
        try {
            val cipher = Cipher.getInstance(AES_GCM_TRANSFORMATION)
            cipher.init(Cipher.ENCRYPT_MODE, getOrCreateWrappingKey())
            val iv = cipher.iv
            val ciphertext = cipher.doFinal(plaintext)
            val blob = Base64.encodeToString(iv, Base64.NO_WRAP) + ":" +
                Base64.encodeToString(ciphertext, Base64.NO_WRAP)
            prefs.edit().putString(key, blob).apply()
        } catch (e: MacConnectError) {
            throw e
        } catch (t: Throwable) {
            throw MacConnectError.KeystoreFailure("saveEncryptedSecret", t)
        }
    }

    override fun loadEncryptedSecret(key: String): ByteArray? {
        val blob = prefs.getString(key, null) ?: return null
        val parts = blob.split(":", limit = 2)
        if (parts.size != 2) return null

        return try {
            val iv = Base64.decode(parts[0], Base64.NO_WRAP)
            val ciphertext = Base64.decode(parts[1], Base64.NO_WRAP)
            val cipher = Cipher.getInstance(AES_GCM_TRANSFORMATION)
            cipher.init(Cipher.DECRYPT_MODE, getOrCreateWrappingKey(), GCMParameterSpec(GCM_TAG_BITS, iv))
            cipher.doFinal(ciphertext)
        } catch (e: MacConnectError) {
            throw e
        } catch (t: Throwable) {
            throw MacConnectError.KeystoreFailure("loadEncryptedSecret", t)
        }
    }

    override fun deleteSecret(key: String) {
        prefs.edit().remove(key).apply()
    }

    override fun clearAllTrust() {
        prefs.edit().clear().apply()
        AppLogger.log(LogLevel.INFO, "Security", "Cleared all paired Mac trust credentials")
    }

    companion object {
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val IDENTITY_ALIAS = "macconnect_ecdsa_identity_v1"
        private const val WRAPPING_ALIAS = "macconnect_aes_wrap_v1"
        private const val PREFS_NAME = "macconnect_secure_store"
        private const val AES_GCM_TRANSFORMATION = "AES/GCM/NoPadding"
        private const val GCM_TAG_BITS = 128

        fun sha256Hex(bytes: ByteArray): String {
            val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
            return digest.joinToString("") { "%02x".format(it) }
        }
    }
}
