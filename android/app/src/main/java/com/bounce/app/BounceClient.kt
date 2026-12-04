package com.bounce.app

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import org.json.JSONObject
import java.io.BufferedReader
import java.io.BufferedWriter
import java.io.IOException
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/**
 * Keeps a newline-delimited JSON connection to the Mac alive.
 *
 * Tries, in order: a manually configured host, USB (adb reverse maps the
 * phone's 127.0.0.1:8765 to the Mac), UDP discovery, and the last known host.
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

    private data class Target(val host: String, val port: Int, val transport: String)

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
            var reached = false
            for (target in candidates()) {
                if (!running) break
                try {
                    listener.onStatus("Connecting to ${target.host}:${target.port}…", false, target.host, target.transport)
                    pump(target)
                    reached = true
                    break
                } catch (error: Exception) {
                    if (running) {
                        val reason = error.message ?: error.javaClass.simpleName
                        listener.onLog("${target.host}:${target.port} — $reason")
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
        val connection = Socket()
        connection.tcpNoDelay = true
        connection.keepAlive = true
        connection.connect(InetSocketAddress(target.host, target.port), 2500)
        socket = connection
        disconnected = false

        val writer = BufferedWriter(OutputStreamWriter(connection.getOutputStream(), Charsets.UTF_8))
        writeLine(writer, hello(target))
        prefs.lastHost = target.host
        listener.onStatus("Connected · ${target.transport.uppercase()} · ${target.host}", true, target.host, target.transport)
        listener.onLog("Connected to ${target.host}:${target.port} (${target.transport})")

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
                writeLine(writer, """{"v":1,"type":"ping","ts":${now / 1000.0}}""")
                lastPing = now
            }
        }
        readerThread.join(500)
        if (running) listener.onLog("Link to ${target.host} closed")
    }

    private fun candidates(): List<Target> {
        val port = prefs.port
        val list = mutableListOf<Target>()

        val manual = prefs.host.trim()
        if (manual.isNotEmpty()) {
            list += Target(manual, port, if (isLoopback(manual)) "usb" else "wifi")
        }
        // USB: `adb reverse tcp:8765 tcp:8765` exposes the Mac on device loopback.
        list += Target("127.0.0.1", port, "usb")
        Discovery.findMac(context)?.let { list += Target(it, port, "wifi") }

        val last = prefs.lastHost.trim()
        if (last.isNotEmpty() && last != "127.0.0.1") {
            list += Target(last, port, "wifi")
        }
        return list.distinctBy { it.host }
    }

    private fun hello(target: Target): String {
        val payload = JSONObject()
        payload.put("v", 1)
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

    private fun isLoopback(host: String): Boolean =
        host == "127.0.0.1" || host == "localhost" || host == "::1"
}
