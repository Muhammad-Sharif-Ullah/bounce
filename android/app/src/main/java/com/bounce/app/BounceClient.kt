package com.bounce.app

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import com.bounce.app.security.Tls
import org.json.JSONObject
import java.io.BufferedReader
import java.io.BufferedWriter
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.net.ConnectException
import java.net.NoRouteToHostException
import java.net.Socket
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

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
    }

    private data class Target(val host: String, val port: Int, val transport: String, val mac: PairedMac)

    private val queue = LinkedBlockingQueue<String>(64)
    @Volatile private var running = false
    @Volatile private var socket: Socket? = null
    @Volatile private var disconnected = true
    private var thread: Thread? = null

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
        closeQuietly()
        thread?.interrupt()
        thread = null
    }

    fun send(line: String) {
        if (!running) return
        if (queue.size >= 48) queue.clear()
        queue.offer(line)
    }

    fun sendTestAlert() {
        send(CallEvent("ringing", "+15550109999").json())
        Handler(Looper.getMainLooper()).postDelayed({
            send(CallEvent("ended", "+15550109999", 3).json())
        }, 4000)
        listener.onLog("Test alert queued")
    }

    private fun loop() {
        while (running) {
            val macs = prefs.pairedMacs().all()
            if (macs.isEmpty()) {
                // Never fall back to an unpaired Mac; wait for pairing with the normal backoff.
                listener.onStatus(NOT_PAIRED, false, "—", "—")
                sleepQuietly(2000)
                continue
            }
            var reached = false
            // Hosts whose TCP connect failed this round: trying another pin on them won't help.
            val unreachable = HashSet<String>()
            for (target in candidates(macs)) {
                if (!running) break
                if (target.host in unreachable) continue
                try {
                    listener.onStatus("Connecting to ${target.host}:${target.port}…", false, target.host, target.transport)
                    pump(target)
                    reached = true
                    break
                } catch (error: Exception) {
                    if (error is ConnectException || error is NoRouteToHostException) unreachable += target.host
                    if (running) {
                        val reason = error.message ?: error.javaClass.simpleName
                        listener.onLog("${target.host}:${target.port} (${target.mac.name}) — $reason")
                    }
                } finally {
                    closeQuietly()
                }
            }
            if (!reached && running) {
                listener.onStatus("Searching for Mac…", false, "—", "—")
                sleepQuietly(2000)
            }
        }
        listener.onStatus("Stopped", false, "—", "—")
    }

    private fun pump(target: Target) {
        val pin = fromHex(target.mac.fingerprint) ?: throw IllegalStateException("Bad stored fingerprint")
        val connection = Tls.socket(target.host, target.port, pinned = pin)
        socket = connection
        disconnected = false

        val writer = BufferedWriter(OutputStreamWriter(connection.getOutputStream(), Charsets.UTF_8))
        writeLine(writer, hello(target))
        prefs.pairedMacs().touch(target.mac.fingerprint, target.host)
        if (target.transport == "usb") prefs.usbFingerprint = target.mac.fingerprint
        val label = target.mac.name.ifBlank { target.host }
        listener.onStatus("Connected · ${target.transport.uppercase()} · $label", true, target.host, target.transport)
        listener.onLog("Connected to $label at ${target.host}:${target.port} (${target.transport}, ${connection.session.protocol})")

        val reader = BufferedReader(InputStreamReader(connection.getInputStream(), Charsets.UTF_8))
        val readerThread = Thread({
            try {
                while (running && !connection.isClosed) {
                    val line = reader.readLine() ?: break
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

        var lastPing = System.currentTimeMillis()
        while (running && !disconnected) {
            val outbound = queue.poll(250, TimeUnit.MILLISECONDS)
            if (outbound != null) writeLine(writer, outbound)

            val now = System.currentTimeMillis()
            if (now - lastPing >= 15_000) {
                writeLine(writer, """{"v":2,"type":"ping","ts":${now / 1000.0}}""")
                lastPing = now
            }
        }
        readerThread.join(500)
        if (running) listener.onLog("Link to ${target.host} closed")
    }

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
        payload.put("device", "${Build.MANUFACTURER} ${Build.MODEL}".trim())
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
            else -> Unit
        }
    }

    private fun writeLine(writer: BufferedWriter, line: String) {
        writer.write(line)
        writer.write("\n")
        writer.flush()
    }

    private fun closeQuietly() {
        disconnected = true
        try {
            socket?.close()
        } catch (_: Exception) {
        }
        socket = null
        queue.clear()
    }

    private fun sleepQuietly(millis: Long) {
        try {
            Thread.sleep(millis)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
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
    }
}
