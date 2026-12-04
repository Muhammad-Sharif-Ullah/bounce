package com.bounce.app.files

import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

/**
 * An in-process stand-in for the Mac's file connection handling: accepts one plain TCP
 * connection on localhost and runs [script] on it (TLS is not under test here).
 */
class FakeMac(private val script: (Socket) -> Unit) : AutoCloseable {
    private val server = ServerSocket(0, 1, InetAddress.getLoopbackAddress())
    val error = AtomicReference<Throwable?>(null)
    private val thread = Thread({
        try {
            server.accept().use { script(it) }
        } catch (t: Throwable) {
            error.set(t)
        }
    }, "fake-mac").apply { isDaemon = true; start() }

    /** The phone's end of the connection. */
    fun connect(): Socket = Socket(InetAddress.getLoopbackAddress(), server.localPort)

    fun join(timeoutMs: Long = 10_000) {
        thread.join(timeoutMs)
        error.get()?.let { throw AssertionError("fake Mac failed", it) }
    }

    override fun close() {
        server.close()
    }

    companion object {
        /** Reads one '\n'-terminated line byte by byte, so no data after it is consumed. */
        fun readLine(input: InputStream): String? {
            val out = ByteArrayOutputStream()
            while (true) {
                val b = input.read()
                if (b < 0) return if (out.size() == 0) null else out.toString("UTF-8")
                if (b == '\n'.code) return out.toString("UTF-8")
                out.write(b)
            }
        }

        /** Reads exactly [n] bytes or fewer if the stream ends; returns what was read. */
        fun readUpTo(input: InputStream, n: Long): ByteArray {
            val out = ByteArrayOutputStream()
            val buf = ByteArray(64 * 1024)
            var left = n
            while (left > 0) {
                val r = input.read(buf, 0, minOf(buf.size.toLong(), left).toInt())
                if (r < 0) break
                out.write(buf, 0, r)
                left -= r
            }
            return out.toByteArray()
        }

        /** Reads until EOF, for at most [timeoutMs]; returns the byte count. */
        fun drain(socket: Socket, timeoutMs: Int = 5000): Long {
            socket.soTimeout = timeoutMs
            val buf = ByteArray(64 * 1024)
            var total = 0L
            try {
                while (true) {
                    val r = socket.getInputStream().read(buf)
                    if (r < 0) break
                    total += r
                }
            } catch (_: Exception) {
            }
            return total
        }

        fun send(socket: Socket, line: String) {
            socket.getOutputStream().write((line + "\n").toByteArray(Charsets.UTF_8))
            socket.getOutputStream().flush()
        }

        fun sleep(ms: Long) = TimeUnit.MILLISECONDS.sleep(ms)
    }
}
