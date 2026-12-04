package com.bounce.app.security

import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketTimeoutException
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket

/** Mutual-TLS client sockets to a Mac: the phone presents [Identity], the Mac is pinned. */
object Tls {
    const val BUFFER_BYTES = 256 * 1024
    /** Default budget for connect + handshake together; a slow Wi-Fi handshake can take a few seconds. */
    const val DEFAULT_TIMEOUT_MS = 4000

    /** The TCP connect failed (refused, unreachable or timed out): nothing listens at that host. */
    class ConnectFailure(cause: IOException) : IOException(cause.message ?: cause.javaClass.simpleName, cause)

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

    /** Closes sockets whose connect + handshake overran their deadline. */
    private val watchdog: ScheduledExecutorService = Executors.newSingleThreadScheduledExecutor { r ->
        Thread(r, "bounce-tls-watchdog").apply { isDaemon = true }
    }

    /**
     * Connects and completes the handshake within [timeoutMs] in total. With [pinned] set, only
     * the Mac whose certificate fingerprint equals it is accepted; `null` (code pairing only)
     * accepts any Mac and reports its fingerprint to [onLeaf]. [onConnecting] receives the raw
     * socket before connecting, so a caller can close it to abort. The returned socket has no
     * read timeout. Connect failures throw [ConnectFailure]; anything else is a TLS failure.
     */
    fun socket(
        host: String,
        port: Int,
        pinned: ByteArray?,
        onLeaf: (ByteArray) -> Unit = {},
        timeoutMs: Int = DEFAULT_TIMEOUT_MS,
        onConnecting: (Socket) -> Unit = {},
    ): SSLSocket {
        val context = SSLContext.getInstance("TLS")
        context.init(arrayOf(Identity.keyManager()), arrayOf(PinningTrustManager(pinned, onLeaf)), null)

        val raw = Socket()
        val expired = AtomicBoolean(false)
        val deadline = watchdog.schedule({
            expired.set(true)
            try { raw.close() } catch (_: Exception) {}
        }, timeoutMs.toLong(), TimeUnit.MILLISECONDS)
        try {
            onConnecting(raw)
            raw.receiveBufferSize = BUFFER_BYTES
            raw.sendBufferSize = BUFFER_BYTES
            raw.tcpNoDelay = true
            raw.keepAlive = true
            try {
                raw.connect(InetSocketAddress(host, port), timeoutMs)
            } catch (e: IOException) {
                throw ConnectFailure(if (expired.get()) SocketTimeoutException("connect timed out") else e)
            }
            raw.soTimeout = timeoutMs

            val ssl = context.socketFactory.createSocket(raw, host, port, true) as SSLSocket
            val protocols = ssl.supportedProtocols.toSet()
            ssl.enabledProtocols =
                if ("TLSv1.3" in protocols) arrayOf("TLSv1.3", "TLSv1.2") else arrayOf("TLSv1.2")
            val supported = ssl.supportedCipherSuites.toSet()
            val suites = (TLS13_SUITES + TLS12_SUITES).filter { it in supported }
            if (suites.none { it in TLS12_SUITES }) throw IllegalStateException("No allowed TLS 1.2 cipher suite")
            ssl.enabledCipherSuites = suites.toTypedArray()
            try {
                ssl.startHandshake()
            } catch (e: IOException) {
                if (expired.get()) throw SocketTimeoutException("TLS handshake timed out")
                throw e
            }
            if (!deadline.cancel(false) || expired.get()) throw SocketTimeoutException("TLS handshake timed out")
            ssl.soTimeout = 0
            return ssl
        } catch (e: Exception) {
            deadline.cancel(false)
            try { raw.close() } catch (_: Exception) {}
            throw e
        }
    }
}
