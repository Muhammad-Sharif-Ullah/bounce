package com.bounce.app.security

import java.net.InetSocketAddress
import java.net.Socket
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket

/** Mutual-TLS client sockets to a Mac: the phone presents [Identity], the Mac is pinned. */
object Tls {
    const val BUFFER_BYTES = 256 * 1024

    private val TLS13_SUITES = listOf(
        "TLS_AES_128_GCM_SHA256",
        "TLS_AES_256_GCM_SHA384",
        "TLS_CHACHA20_POLY1305_SHA256",
    )

    /** The only TLS 1.2 suites allowed (Global Constraints). */
    private val TLS12_SUITES = listOf(
        "TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256",
        "TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384",
        "TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256",
    )

    /**
     * Connects and completes the handshake. With [pinned] set, only the Mac whose certificate
     * fingerprint equals it is accepted; `null` (code pairing only) accepts any Mac and reports
     * its fingerprint to [onLeaf]. The returned socket has no read timeout.
     */
    fun socket(
        host: String,
        port: Int,
        pinned: ByteArray?,
        onLeaf: (ByteArray) -> Unit = {},
        timeoutMs: Int = 2500,
    ): SSLSocket {
        val context = SSLContext.getInstance("TLS")
        context.init(arrayOf(Identity.keyManager()), arrayOf(PinningTrustManager(pinned, onLeaf)), null)

        val raw = Socket()
        try {
            raw.receiveBufferSize = BUFFER_BYTES
            raw.sendBufferSize = BUFFER_BYTES
            raw.tcpNoDelay = true
            raw.keepAlive = true
            raw.connect(InetSocketAddress(host, port), timeoutMs)
            raw.soTimeout = timeoutMs

            val ssl = context.socketFactory.createSocket(raw, host, port, true) as SSLSocket
            try {
                val protocols = ssl.supportedProtocols.toSet()
                ssl.enabledProtocols =
                    if ("TLSv1.3" in protocols) arrayOf("TLSv1.3", "TLSv1.2") else arrayOf("TLSv1.2")
                val supported = ssl.supportedCipherSuites.toSet()
                val suites = (TLS13_SUITES + TLS12_SUITES).filter { it in supported }
                if (suites.none { it in TLS12_SUITES }) throw IllegalStateException("No allowed TLS 1.2 cipher suite")
                ssl.enabledCipherSuites = suites.toTypedArray()
                ssl.startHandshake()
                ssl.soTimeout = 0
                return ssl
            } catch (e: Exception) {
                try { ssl.close() } catch (_: Exception) {}
                throw e
            }
        } catch (e: Exception) {
            try { raw.close() } catch (_: Exception) {}
            throw e
        }
    }
}
