package com.bounce.app

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.bounce.app.security.Tls
import org.json.JSONObject
import java.io.BufferedReader
import java.io.BufferedWriter
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.net.Socket
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.SSLSocket

/**
 * Keeps a mutual-TLS, newline-delimited JSON (protocol v2) connection to a paired Mac alive.
 *
 * Only paired Macs are ever contacted, each pinned to its certificate fingerprint. Tries,
 * in order: USB (adb reverse maps the phone's 127.0.0.1:8765 to the Mac) pinned to each
 * paired Mac in turn, discovery replies whose fingerprint prefix matches a paired Mac,
 * each Mac's last known hosts, and finally the manually configured host.
 */
class BounceClient(
    private val context: Context,
    private val prefs: Prefs,
    private val listener: Listener
) {
    interface Listener {
        fun onStatus(text: String, connected: Boolean, host: String, transport: String)
        fun onLog(line: String)
        fun onCommand(action: String, key: String?, text: String?, number: String?)
        /** A `file_offer` from the connected Mac. Called on the reader thread: don't block. */
        fun onFileOffer(message: JSONObject) {}
        /** The Mac's `file_cancel` for one file (a push of ours or a file it offered). */
        fun onFileCancel(id: String, index: Int) {}
    }

    private data class Target(val host: String, val port: Int, val transport: String, val mac: PairedMac)

    /** Survives failed attempts and reconnects; cleared only by [stop]. */
    private val queue = OutboundQueue()
    @Volatile private var running = false
    @Volatile private var socket: Socket? = null
    /** The raw socket of an attempt still connecting or handshaking, so [stop] can abort it. */
    @Volatile private var connecting: Socket? = null
    @Volatile private var disconnected = true
    /** The Mac of the current established link; file connections go to the same host and pin. */
    @Volatile private var linked: Target? = null
    /** Write callbacks by line identity (the queue holds the same String instances). */
    private val written = java.util.Collections.synchronizedMap(java.util.IdentityHashMap<String, () -> Unit>())
    /** Set by [pump] once the current link proved itself; read by [loop] however pump ended. */
    @Volatile private var linkEstablished = false
    /** Set during the TLS handshake of the current attempt when the Mac's certificate matched the pin. */
    @Volatile private var pinMatched = false
    /** Notices a paired Mac that keeps refusing this phone although its certificate matches. */
    private val trustLoss = TrustLoss()
    private var thread: Thread? = null
    /** Set by [reconnect]: drop the current link and start a fresh round with the backoff reset. */
    @Volatile private var restart = false
    /** [sleepQuietly] waits on this so [reconnect] can cut a backoff short. */
    private val wake = Object()

    fun start() {
        if (running) return
        running = true
        thread = Thread({ loop() }, "bounce-client").apply {
            isDaemon = true
            start()
        }
    }

    fun stop() {
        running = false
        try { connecting?.close() } catch (_: Exception) {}
        closeQuietly()
        queue.clear()
        written.clear()
        thread?.interrupt()
        thread = null
    }

    /**
     * Drops the current link (or attempt) and starts a new round of candidates at once, with the
     * backoff reset. Called after pairing or forgetting a Mac.
     */
    fun reconnect() {
        if (!running) return
        restart = true
        try { connecting?.close() } catch (_: Exception) {}
        closeQuietly()
        synchronized(wake) { wake.notifyAll() }
    }

    /**
     * Queues [line]. [onWritten] runs on the client thread once the line was written to an
     * established link; never if it is dropped or the client stops (callers need a fallback).
     */
    fun send(line: String, onWritten: (() -> Unit)? = null) {
        if (!running) return
        if (onWritten != null) written[line] = onWritten
        if (!queue.offer(line)) {
            written.remove(line)
            // The Mac drops any connection that sends a line over 256 KiB.
            Log.w(TAG, "Dropped outbound line of ${line.toByteArray(Charsets.UTF_8).size} bytes " +
                "(limit ${OutboundQueue.MAX_LINE_BYTES})")
            listener.onLog("Dropped an oversized message")
        }
    }

    /**
     * A new pinned mutual-TLS socket to the Mac this client is connected to (same host, port and
     * fingerprint), for one file transfer; null if no link is established. Blocks: call off main.
     * Throws [Tls.ConnectFailure] or a TLS error if the Mac can't be reached.
     */
    fun openFileSocket(): SSLSocket? {
        val target = linked ?: return null
        if (disconnected) return null
        val pin = fromHex(target.mac.fingerprint) ?: return null
        return Tls.socket(target.host, target.port, pinned = pin, timeoutMs = FILE_CONNECT_TIMEOUT_MS)
    }

    /** The connected Mac's certificate fingerprint (lowercase hex), null when not connected. */
    fun connectedFingerprint(): String? = linked?.mac?.fingerprint?.lowercase()

    /** The connected Mac's name (or host), null when not connected. */
    fun connectedMacName(): String? = linked?.let { t -> t.mac.name.ifBlank { t.host } }

    fun sendTestAlert() {
        send(CallEvent("ringing", "+15550109999").json())
        Handler(Looper.getMainLooper()).postDelayed({
            send(CallEvent("ended", "+15550109999", 3).json())
        }, 4000)
        listener.onLog("Test alert queued")
    }

    private fun loop() {
        var backoff = MIN_BACKOFF_MS
        while (running) {
            if (restart) {
                restart = false
                backoff = MIN_BACKOFF_MS
                // A Mac was paired or forgotten: start judging trust afresh.
                trustLoss.reset()
            }
            val macs = prefs.pairedMacs().all()
            if (macs.isEmpty()) {
                trustLoss.reset()
                // Never fall back to an unpaired Mac; wait for pairing with the normal backoff.
                listener.onStatus(NOT_PAIRED, false, "—", "—")
                sleepQuietly(MIN_BACKOFF_MS)
                continue
            }
            var reached = false
            // Hosts whose TCP connect failed this round: trying another pin on them won't help.
            val unreachable = HashSet<String>()
            for (target in candidates(macs)) {
                if (!running || restart) break
                if (target.host in unreachable) continue
                linkEstablished = false
                pinMatched = false
                try {
                    // While a Mac is known to refuse this phone, keep saying so instead.
                    if (trustLoss.status() == null) {
                        listener.onStatus("Connecting to ${target.host}:${target.port}…", false, target.host, target.transport)
                    }
                    pump(target)
                } catch (error: Exception) {
                    if (error is Tls.ConnectFailure) unreachable += target.host
                    if (running) {
                        val reason = error.message ?: error.javaClass.simpleName
                        listener.onLog("${target.host}:${target.port} (${target.mac.name}) — $reason")
                    }
                } finally {
                    closeQuietly()
                }
                if (running && !restart) {
                    trustLoss.onAttempt(target.mac.fingerprint, target.mac.name.ifBlank { target.host },
                        pinMatched, linkEstablished)
                }
                // A handshake alone is not success: with TLS 1.3 the Mac can still reject this
                // phone right after it. Only a link that proved itself counts, however it ended.
                if (linkEstablished) {
                    reached = true
                    break
                }
            }
            if (reached) {
                backoff = MIN_BACKOFF_MS
            } else if (running) {
                listener.onStatus(trustLoss.status() ?: "Searching for Mac…", false, "—", "—")
                sleepQuietly(backoff)
                backoff = minOf(backoff * 2, MAX_BACKOFF_MS)
            }
        }
        listener.onStatus("Stopped", false, "—", "—")
    }

    /**
     * Runs one link until it drops (returning or throwing). Sets [linkEstablished] once the Mac
     * sent a line (it answers the ping sent right after hello) or the link stayed up
     * [ESTABLISHED_MS]. Queued events are held until then, so a link the Mac rejects right
     * away loses none.
     */
    private fun pump(target: Target) {
        val pin = fromHex(target.mac.fingerprint) ?: throw IllegalStateException("Bad stored fingerprint")
        val connection = try {
            // onLeaf runs only when the certificate matched the pin.
            Tls.socket(target.host, target.port, pinned = pin, onLeaf = { pinMatched = true }, onConnecting = {
                connecting = it
                if (!running) it.close()
            })
        } finally {
            connecting = null
        }
        socket = connection
        disconnected = false

        val heard = AtomicBoolean(false)
        val writer = BufferedWriter(OutputStreamWriter(connection.getOutputStream(), Charsets.UTF_8))
        val reader = BufferedReader(InputStreamReader(connection.getInputStream(), Charsets.UTF_8))
        val readerThread = Thread({
            try {
                while (running && !connection.isClosed) {
                    val line = reader.readLine() ?: break
                    heard.set(true)
                    handleIncoming(line)
                }
            } catch (_: Exception) {
            } finally {
                disconnected = true
                try {
                    connection.close()
                } catch (_: Exception) {
                }
            }
        }, "bounce-reader")
        readerThread.isDaemon = true
        readerThread.start()

        try {
            exchange(target, connection, writer, heard)
        } finally {
            linked = null
            // Unblock the reader at once if the exchange ended by an exception.
            try { connection.close() } catch (_: Exception) {}
            readerThread.join(500)
            if (running) {
                listener.onLog(if (linkEstablished) "Link to ${target.host} closed"
                    else "${target.host} closed the link before it was established")
            }
        }
    }

    private fun exchange(target: Target, connection: SSLSocket, writer: BufferedWriter, heard: AtomicBoolean) {
        writeLine(writer, hello(target))
        writeLine(writer, ping())
        val opened = System.currentTimeMillis()
        var lastPing = opened
        var established = false
        while (running && !disconnected && !restart) {
            val now = System.currentTimeMillis()
            if (!established && (heard.get() || now - opened >= ESTABLISHED_MS)) {
                established = true
                linkEstablished = true
                linked = target
                prefs.pairedMacs().touch(target.mac.fingerprint, target.host)
                if (target.transport == "usb") prefs.usbFingerprint = target.mac.fingerprint
                val label = target.mac.name.ifBlank { target.host }
                listener.onStatus("Connected · ${target.transport.uppercase()} · $label", true, target.host, target.transport)
                listener.onLog("Connected to $label at ${target.host}:${target.port} " +
                    "(${target.transport}, ${connection.session.protocol})")
            }
            if (established) {
                // Peek, write, then remove: a write that fails leaves the line queued.
                val outbound = queue.peek(250)
                if (outbound != null) {
                    if (OutboundQueue.isStale(outbound, System.currentTimeMillis())) {
                        listener.onLog("Dropped a stale ringing event")
                        written.remove(outbound)
                    } else {
                        writeLine(writer, outbound)
                        written.remove(outbound)?.let { runCatching(it) }
                    }
                    queue.remove(outbound)
                }
            } else {
                sleepQuietly(50)
            }
            if (now - lastPing >= 15_000) {
                writeLine(writer, ping())
                lastPing = now
            }
        }
    }

    private fun ping() = """{"v":2,"type":"ping","ts":${System.currentTimeMillis() / 1000.0}}"""

    /** Lazy, so USB is tried before the slower discovery probe runs. */
    private fun candidates(paired: List<PairedMac>): Sequence<Target> {
        val port = prefs.port
        val macs = PairedMacs.order(paired, prefs.usbFingerprint.ifEmpty { null })
        return sequence {
            // 1. USB: `adb reverse tcp:8765 tcp:8765` exposes the Mac on device loopback.
            for (mac in macs) yield(Target("127.0.0.1", port, "usb", mac))
            // 2. Discovery replies whose fingerprint prefix matches a paired Mac.
            for ((host, prefix) in Discovery.findMacs(context)) {
                for (mac in macs) if (mac.fingerprint.startsWith(prefix)) yield(Target(host, port, "wifi", mac))
            }
            // 3. Each Mac's last known hosts.
            for (mac in macs) for (host in mac.lastHosts) {
                if (!PairedMacs.isLoopback(host)) yield(Target(host, port, "wifi", mac))
            }
            // 4. The manual host, still pinned to a paired Mac.
            val manual = prefs.host.trim()
            if (manual.isNotEmpty()) {
                val transport = if (PairedMacs.isLoopback(manual)) "usb" else "wifi"
                for (mac in macs) yield(Target(manual, port, transport, mac))
            }
        }.distinctBy { it.host to it.mac.fingerprint }
    }

    private fun hello(target: Target): String {
        val payload = JSONObject()
        payload.put("v", 2)
        payload.put("type", "hello")
        payload.put("device", Battery.deviceName())
        payload.put("android", Build.VERSION.RELEASE)
        payload.put("transport", target.transport)
        payload.put("deviceId", Battery.deviceId(context))
        Battery.read(context)?.let {
            payload.put("battery", it.level)
            payload.put("charging", it.charging)
        }
        payload.put("ts", System.currentTimeMillis() / 1000.0)
        return payload.toString()
    }

    private fun handleIncoming(line: String) {
        val message = try {
            JSONObject(line)
        } catch (_: Exception) {
            return
        }
        when (message.optString("type")) {
            "command" -> listener.onCommand(
                message.optString("action"),
                null,
                null,
                message.optString("number").takeIf { it.isNotEmpty() }
            )
            "reply" -> listener.onCommand(
                "reply",
                message.optString("key").takeIf { it.isNotEmpty() },
                message.optString("text"),
                null
            )
            "file_offer" -> listener.onFileOffer(message)
            "file_cancel" -> {
                val id = message.optString("id")
                val index = message.optInt("index", -1)
                if (id.isNotEmpty() && index >= 0) listener.onFileCancel(id, index)
            }
            else -> Unit
        }
    }

    private fun writeLine(writer: BufferedWriter, line: String) {
        writer.write(line)
        writer.write("\n")
        writer.flush()
    }

    /** Closes the current link. Never touches the outbound queue. */
    private fun closeQuietly() {
        disconnected = true
        linked = null
        try {
            socket?.close()
        } catch (_: Exception) {
        }
        socket = null
    }

    /** Sleeps up to [millis]; returns early once [reconnect] asks for a new round. */
    private fun sleepQuietly(millis: Long) {
        synchronized(wake) {
            if (restart) return
            try {
                wake.wait(millis)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
            }
        }
    }

    private fun fromHex(s: String): ByteArray? {
        if (s.length != 64) return null
        return try {
            ByteArray(32) { s.substring(it * 2, it * 2 + 2).toInt(16).toByte() }
        } catch (_: NumberFormatException) {
            null
        }
    }

    companion object {
        const val NOT_PAIRED = "Not paired — pair with your Mac"
        private const val TAG = "BounceClient"
        private const val ESTABLISHED_MS = 5_000L
        private const val FILE_CONNECT_TIMEOUT_MS = 5_000
        private const val MIN_BACKOFF_MS = 2_000L
        private const val MAX_BACKOFF_MS = 30_000L
    }
}
