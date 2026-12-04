package com.bounce.app.files

import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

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
 * Cancels one transfer from any thread. [onCancel] registers the action that unblocks the
 * transfer's I/O (closing its socket); it runs at once if cancel already happened.
 */
class Cancellation {
    @Volatile var isCancelled = false
        private set
    private val latch = CountDownLatch(1)
    private var action: (() -> Unit)? = null

    fun onCancel(block: () -> Unit) {
        val runNow = synchronized(this) {
            action = block
            isCancelled
        }
        if (runNow) runCatching(block)
    }

    fun cancel() {
        val block = synchronized(this) {
            if (isCancelled) return
            isCancelled = true
            action
        }
        latch.countDown()
        block?.let { runCatching(it) }
    }

    /** Waits up to [ms] for [cancel]; true if it happened. */
    fun await(ms: Long): Boolean = latch.await(ms, TimeUnit.MILLISECONDS)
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
