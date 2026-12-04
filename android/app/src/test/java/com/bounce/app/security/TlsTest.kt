package com.bounce.app.security

import org.junit.Assert.assertArrayEquals
import org.junit.Test
import java.security.cert.CertificateException
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate

class TlsTest {
    private val der: ByteArray = javaClass.classLoader!!.getResourceAsStream("test-cert.der")!!.readBytes()
    private val cert = CertificateFactory.getInstance("X.509")
        .generateCertificate(der.inputStream()) as X509Certificate

    /** `shasum -a 256 test-cert.der` */
    private val fixtureFp = hex("a02238270015cbd9d7a9f257bebb5f5b1b80151bc78c5bc72a55f7c1a8ff3326")

    @Test fun fixtureFingerprint() = assertArrayEquals(fixtureFp, Pairing.fingerprint(cert.encoded))

    @Test fun pinnedMatchAccepts() {
        PinningTrustManager(fixtureFp).checkServerTrusted(arrayOf(cert), "ECDHE_ECDSA")
    }

    @Test(expected = CertificateException::class)
    fun pinnedMismatchRejects() {
        PinningTrustManager(ByteArray(32)).checkServerTrusted(arrayOf(cert), "ECDHE_ECDSA")
    }

    @Test fun unpinnedReportsLeaf() {
        var leaf: ByteArray? = null
        PinningTrustManager(null) { leaf = it }.checkServerTrusted(arrayOf(cert), "ECDHE_ECDSA")
        assertArrayEquals(fixtureFp, leaf)
    }

    @Test(expected = CertificateException::class)
    fun emptyChainRejects() {
        PinningTrustManager(null).checkServerTrusted(arrayOf(), "ECDHE_ECDSA")
    }

    @Test(expected = CertificateException::class)
    fun neverTrustsClients() {
        PinningTrustManager(fixtureFp).checkClientTrusted(arrayOf(cert), "EC")
    }

    private fun hex(s: String) = ByteArray(s.length / 2) { s.substring(it * 2, it * 2 + 2).toInt(16).toByte() }
}
