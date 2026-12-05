package com.bounce.app.files

import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.SocketTimeoutException

/**
 * Phone → Mac on one file connection: the `file_push` header line, exactly [size] raw bytes,
 * then the Mac's `file_done`. Works over plain streams (no android.*), so it is unit-tested
 * against a fake Mac; [TransferManager] runs it on a pinned TLS socket.
 *
 * The Mac may refuse with `file_done ok:false` right after the header, before reading any
 * data; that reply is read even when the refusal makes our writes fail. A close without
 * `file_done` is a failure (it is also how the Mac cancels a push).
 */
class PushProtocol(
    val id: String,
    val index: Int,
    val name: String,
    val size: Long,
    val mime: String,
) {
    init {
        require(Wire.validId(id)) { "Bad transfer id" }
        require(index >= 0) { "Bad index" }
        require(size >= 0) { "Bad size" }
    }

    fun header(): String = JSONObject()
        .put("v", Wire.VERSION)
        .put("type", "file_push")
        .put("id", id)
        .put("index", index)
        .put("name", name.take(Wire.MAX_NAME))
        .put("size", size)
        .put("mime", mime)
        .toString()

    /**
     * Sends [source] (at least [size] bytes; only the first [size] are sent). [setReadTimeout]
     * sets the socket's read timeout in ms; [progress] gets the byte count after each chunk.
     * Never throws for I/O; the caller closes the socket.
     */
    fun run(
        input: InputStream,
        output: OutputStream,
        source: InputStream,
        cancel: Cancellation = Cancellation(),
        setReadTimeout: (Int) -> Unit = {},
        progress: (Long) -> Unit = {},
    ): Outcome {
        if (cancel.isCancelled) return Outcome.Cancelled
        val reader = BufferedInputStream(input, 8 * 1024)
        var sent = 0L
        try {
            Wire.writeLine(output, header())
            val buf = ByteArray(Wire.CHUNK_BYTES)
            while (sent < size) {
                if (cancel.isCancelled) return Outcome.Cancelled
                val want = minOf(buf.size.toLong(), size - sent).toInt()
                val n = try {
                    source.read(buf, 0, want)
                } catch (_: IOException) {
                    return Outcome.Failed("Cannot read file")
                }
                // 0 breaks the InputStream contract for len > 0: treat it as the end, never spin.
                if (n <= 0) return Outcome.Failed("File changed while sending")
                output.write(buf, 0, n)
                sent += n
                progress(sent)
            }
            output.flush()
        } catch (_: IOException) {
            if (cancel.isCancelled) return Outcome.Cancelled
            // A refusal may be waiting: the Mac answered and closed instead of reading.
            val refusal = runCatching {
                setReadTimeout(REFUSAL_TIMEOUT_MS)
                Wire.readLine(reader)?.let { Wire.parseDone(it) }
            }.getOrNull()
            if (refusal != null && !refusal.ok) return Outcome.Failed(refusal.message ?: REFUSED)
            return Outcome.Failed("Connection lost", lost = true)
        }

        // The Mac answers only after fsync, rename and quarantine: allow it time.
        return try {
            setReadTimeout(REPLY_TIMEOUT_MS)
            awaitDone(reader, cancel, sent)
        } catch (_: SocketTimeoutException) {
            if (cancel.isCancelled) Outcome.Cancelled else Outcome.Failed("Timed out")
        } catch (_: IOException) {
            if (cancel.isCancelled) Outcome.Cancelled else Outcome.Failed("Connection lost", lost = true)
        }
    }

    /** Skips any other line; only `file_done` ends the push. */
    private fun awaitDone(reader: InputStream, cancel: Cancellation, sent: Long): Outcome {
        while (!cancel.isCancelled) {
            val line = Wire.readLine(reader) ?: break
            val done = Wire.parseDone(line) ?: continue
            return if (done.ok) Outcome.Done(sent) else Outcome.Failed(done.message ?: REFUSED)
        }
        return if (cancel.isCancelled) Outcome.Cancelled
        else Outcome.Failed("Mac closed the connection", lost = true)
    }

    companion object {
        /** Wait for `file_done` after the last byte (the Mac fsyncs first). */
        const val REPLY_TIMEOUT_MS = 90_000
        /** Matches the Mac's idle timeout while bytes should be moving. */
        const val IDLE_TIMEOUT_MS = 60_000
        private const val REFUSAL_TIMEOUT_MS = 3_000
        private const val REFUSED = "Mac refused the file"
    }
}
