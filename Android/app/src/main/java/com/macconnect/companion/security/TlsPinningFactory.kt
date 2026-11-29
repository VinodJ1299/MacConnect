package com.macconnect.companion.security

import okhttp3.ConnectionSpec
import okhttp3.OkHttpClient
import okhttp3.TlsVersion
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.util.concurrent.TimeUnit
import javax.net.ssl.HostnameVerifier
import javax.net.ssl.SSLContext
import javax.net.ssl.X509TrustManager

/**
 * Builds `OkHttpClient` instances enforcing TLS 1.3 and strict out-of-band SHA-256 SPKI pinning (`ADR-003`).
 * Never weakens verification by falling back to trust-all.
 */
object TlsPinningFactory {
    private val HEX_64 = Regex("^[a-f0-9]{64}$")

    fun createPinnedClient(
        expectedSpkiSha256Hex: String,
        callTimeoutSeconds: Long = 70,
    ): OkHttpClient {
        val normalizedPin = expectedSpkiSha256Hex.lowercase()
        require(HEX_64.matches(normalizedPin)) {
            "Expected SPKI SHA-256 pin must be 64 lowercase hex characters"
        }

        val trustManager = PinnedSpkiTrustManager(normalizedPin)
        val sslContext = SSLContext.getInstance("TLSv1.3").apply {
            init(null, arrayOf(trustManager), SecureRandom())
        }

        val tls13Spec = ConnectionSpec.Builder(ConnectionSpec.RESTRICTED_TLS)
            .tlsVersions(TlsVersion.TLS_1_3)
            .build()

        // Host identity on local Wi-Fi IPs is authenticated cryptographically by the pinned SPKI leaf key.
        val pinnedHostVerifier = HostnameVerifier { _, session ->
            val certs = runCatching { session.peerCertificates }.getOrNull() ?: return@HostnameVerifier false
            val leaf = certs.firstOrNull() as? X509Certificate ?: return@HostnameVerifier false
            verifyCertificatePin(leaf, normalizedPin)
        }

        return OkHttpClient.Builder()
            .connectionSpecs(listOf(tls13Spec))
            .sslSocketFactory(sslContext.socketFactory, trustManager)
            .hostnameVerifier(pinnedHostVerifier)
            .connectTimeout(10, TimeUnit.SECONDS)
            .readTimeout(callTimeoutSeconds, TimeUnit.SECONDS)
            .writeTimeout(15, TimeUnit.SECONDS)
            .callTimeout(callTimeoutSeconds, TimeUnit.SECONDS)
            .build()
    }

    fun spkiSha256Hex(cert: X509Certificate): String {
        val spki = cert.publicKey.encoded
        val digest = MessageDigest.getInstance("SHA-256").digest(spki)
        return digest.joinToString("") { "%02x".format(it) }
    }

    fun verifyCertificatePin(cert: X509Certificate, expectedSpkiSha256Hex: String): Boolean {
        val expected = expectedSpkiSha256Hex.lowercase()
        if (!HEX_64.matches(expected)) return false
        val actual = spkiSha256Hex(cert)
        return constantTimeEquals(actual, expected)
    }

    fun constantTimeEquals(a: String, b: String): Boolean {
        if (a.length != b.length) return false
        var diff = 0
        for (i in a.indices) {
            diff = diff or (a[i].code xor b[i].code)
        }
        return diff == 0
    }
}

private class PinnedSpkiTrustManager(
    private val expectedPinHex: String,
) : X509TrustManager {
    override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) {
        throw CertificateException("Client authentication not supported in this TrustManager")
    }

    override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {
        val leaf = chain?.firstOrNull()
            ?: throw CertificateException("Empty server certificate chain")
        leaf.checkValidity()
        if (!TlsPinningFactory.verifyCertificatePin(leaf, expectedPinHex)) {
            throw CertificateException("Server SPKI SHA-256 pin mismatch")
        }
    }

    override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
}
