package com.droidbridge.app

import android.os.Build
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/** In-process state shared between the foreground service and the UI. */
object BridgeState {
    @Volatile var running: Boolean = false
    @Volatile var status: String = "Idle"
    @Volatile var connected: Boolean = false
    @Volatile var host: String = "—"
    @Volatile var transport: String = "—"
    @Volatile var device: String = Build.MODEL

    private const val MAX_LINES = 120
    private val lines = ArrayDeque<String>()
    private val stamp = SimpleDateFormat("HH:mm:ss", Locale.US)

    fun log(line: String) {
        val entry = "${stamp.format(Date())}  $line"
        synchronized(lines) {
            lines.addLast(entry)
            while (lines.size > MAX_LINES) lines.removeFirst()
        }
    }

    fun tail(count: Int): String = synchronized(lines) {
        lines.toList().takeLast(count).joinToString("\n")
    }
}
