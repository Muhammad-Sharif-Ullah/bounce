package com.bounce.app.files

import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/** How one file transfer ended, as the phone sees it. */
sealed class Outcome {
    data class Done(val bytes: Long) : Outcome()

    /** [lost]: the connection dropped without a `file_done` (also how the Mac cancels). */
    data class Failed(val message: String, val lost: Boolean = false) : Outcome()

    object Cancelled : Outcome() {
        override fun toString() = "Cancelled"
    }
}

/**
 * Cancels one transfer from any thread, in two steps:
 * - [mark]: the transfer's loops stop at their next check; its socket stays open.
 * - [cancel]: marks too, and runs the [onCancel] action (closing the socket) once.
 * A user cancel marks first and closes only once `file_cancel` reached the Mac (see
 * [CancelSequencer]); the Mac's own cancel closes at once.
 */
class Cancellation {
    @Volatile var isCancelled = false
        private set
    private val marked = CountDownLatch(1)
    private val fired = CountDownLatch(1)
    private var action: (() -> Unit)? = null
    private var ran = false

    /** Registers the close action; it runs at once if [cancel] already happened (not on [mark]). */
    fun onCancel(block: () -> Unit) {
        val runNow = synchronized(this) {
            action = block
            if (fired.count == 0L && !ran) { ran = true; true } else false
        }
        if (runNow) runCatching(block)
    }

    fun mark() {
        isCancelled = true
        marked.countDown()
    }

    fun cancel() {
        mark()
        val block = synchronized(this) {
            fired.countDown()
            if (ran) null else action?.also { ran = true }
        }
        block?.let { runCatching(it) }
    }

    /** Waits up to [ms] for [mark] or [cancel]; true if it happened. */
    fun await(ms: Long): Boolean = marked.await(ms, TimeUnit.MILLISECONDS)

    /** Waits up to [ms] for [cancel] (the close step); true if it happened. */
    fun awaitFired(ms: Long): Boolean = fired.await(ms, TimeUnit.MILLISECONDS)
}

/**
 * A user cancel must reach the Mac before the file sockets close: otherwise the Mac sees the
 * close first and marks the file failed, then ignores the `file_cancel`. [run] queues the line
 * via [send], and calls [close] once its write completes or after [fallbackMs], whichever is first.
 */
class CancelSequencer(private val scheduler: ScheduledExecutorService, private val fallbackMs: Long = 2_000) {
    fun run(send: (onWritten: () -> Unit) -> Unit, close: () -> Unit) {
        val once = AtomicBoolean(false)
        val fire = { if (once.compareAndSet(false, true)) runCatching(close) }
        val timer = scheduler.schedule({ fire() }, fallbackMs, TimeUnit.MILLISECONDS)
        send {
            timer.cancel(false)
            fire()
        }
    }
}

/** Thrown by a [FetchSink] that will not take the file; [message] goes to the Mac in `file_done`. */
class Refused(message: String) : Exception(message)

/** Shared wire rules for file connections (protocol v2, spec "File sharing"). Free of android.*. */
object Wire {
    const val VERSION = 2
    /** The Mac drops any line over 256 KiB. */
    const val MAX_LINE_BYTES = 256 * 1024
    const val CHUNK_BYTES = 256 * 1024
    const val MAX_ID_BYTES = 128
    /** Cap for the file name we send (the Mac sanitises it again). */
    const val MAX_NAME = 4000

    /** Ids are non-empty and at most 128 UTF-8 bytes (the Mac refuses others). */
    fun validId(id: String) = id.isNotEmpty() && id.toByteArray(Charsets.UTF_8).size <= MAX_ID_BYTES

    data class Done(val ok: Boolean, val message: String?)

    /** A `file_done` line, or null for anything else. `message` is optional free text. */
    fun parseDone(line: String): Done? {
        val o = try { JSONObject(line) } catch (_: Exception) { return null }
        if (o.optString("type") != "file_done") return null
        val message = if (o.has("message") && !o.isNull("message")) o.optString("message") else null
        return Done(o.optBoolean("ok", false), message)
    }

    fun doneLine(ok: Boolean, message: String? = null): String {
        val o = JSONObject().put("v", VERSION).put("type", "file_done").put("ok", ok)
        if (!ok && message != null) o.put("message", message.take(MAX_NAME))
        return o.toString()
    }

    /** `file_cancel` for the control connection; a null [index] cancels the whole offer or batch. */
    fun cancelLine(id: String, index: Int?): String {
        val o = JSONObject().put("v", VERSION).put("type", "file_cancel").put("id", id)
        if (index != null) o.put("index", index)
        return o.toString()
    }

    fun writeLine(output: OutputStream, line: String) {
        output.write((line + "\n").toByteArray(Charsets.UTF_8))
        output.flush()
    }

    /** User-facing text for an exception: never the raw message (paths, uids, errno). */
    fun userMessage(e: Throwable): String = when (e) {
        is java.net.SocketTimeoutException -> "Timed out"
        is java.io.FileNotFoundException, is SecurityException -> "Cannot read file"
        is IOException -> "Connection lost"
        else -> "Transfer failed"
    }

    /** A Mac-supplied free-text message, capped for display. */
    fun macText(message: String): String = message.take(MAX_MAC_TEXT)

    private const val MAX_MAC_TEXT = 200

    /** A malformed or oversized line from the Mac. */
    class BadLine(message: String) : IOException(message)

    /**
     * Reads one '\n'-terminated UTF-8 line (a trailing '\r' is dropped). Null at end of stream,
     * including a partial last line. Throws [BadLine] past [MAX_LINE_BYTES]. Reads byte by byte
     * from [input], which must be buffered, so nothing after the line is consumed.
     */
    fun readLine(input: InputStream): String? {
        val out = ByteArrayOutputStream(256)
        while (true) {
            val b = input.read()
            if (b < 0) return null
            if (b == '\n'.code) break
            if (out.size() >= MAX_LINE_BYTES) throw BadLine("Line too long")
            out.write(b)
        }
        val s = out.toString("UTF-8")
        return if (s.endsWith("\r")) s.dropLast(1) else s
    }
}
