package com.bounce.app.files

import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.SocketTimeoutException

/** Where a fetched file goes. [open] may throw [Refused]; exactly one of commit/discard follows a successful open. */
interface FetchSink {
    /** Called once `file_data` gave the size, before any byte is read. */
    fun open(size: Long): OutputStream
    /** All `size` bytes were written and the stream closed: make the file visible. */
    fun commit()
    /** Remove whatever was written. */
    fun discard()
}

/**
 * Mac → phone on one file connection: send `file_fetch`, read `file_data{size}` (or an early
 * `file_done ok:false` refusal), then exactly `size` raw bytes, and answer `file_done`.
 * `file_data.size` is trusted over the offer. Each offered file can be fetched once: never retry.
 * Free of android.*; [TransferManager] runs it on a pinned TLS socket.
 */
class FetchProtocol(val id: String, val index: Int) {
    init {
        require(Wire.validId(id)) { "Bad transfer id" }
        require(index >= 0) { "Bad index" }
    }

    fun request(): String = JSONObject()
        .put("v", Wire.VERSION)
        .put("type", "file_fetch")
        .put("id", id)
        .put("index", index)
        .toString()

    /** Never throws for I/O; the caller closes the socket. */
    fun run(
        input: InputStream,
        output: OutputStream,
        sink: FetchSink,
        cancel: Cancellation = Cancellation(),
        setReadTimeout: (Int) -> Unit = {},
        progress: (Long) -> Unit = {},
    ): Outcome {
        if (cancel.isCancelled) return Outcome.Cancelled
        val reader = BufferedInputStream(input, Wire.CHUNK_BYTES)
        var out: OutputStream? = null
        var committed = false

        /** Tells the Mac why, best effort, and fails. */
        fun refuse(message: String): Outcome {
            runCatching { Wire.writeLine(output, Wire.doneLine(false, message)) }
            return Outcome.Failed(message)
        }

        try {
            setReadTimeout(IDLE_TIMEOUT_MS)
            Wire.writeLine(output, request())
            val line = Wire.readLine(reader)
                ?: return if (cancel.isCancelled) Outcome.Cancelled
                else Outcome.Failed("Mac closed the connection", lost = true)
            val header = try { JSONObject(line) } catch (_: Exception) { return refuse(BAD_HEADER) }
            when (header.optString("type")) {
                "file_done" -> {
                    val done = Wire.parseDone(line)
                    // ok:true before any data makes no sense: a bad reply, whatever its text.
                    if (done == null || done.ok) return Outcome.Failed(BAD_HEADER)
                    return Outcome.Failed(done.message ?: "Mac refused the file")
                }
                "file_data" -> Unit
                else -> return refuse(BAD_HEADER)
            }
            if (!header.has("size")) return refuse(BAD_HEADER)
            val size = header.optLong("size", -1)
            if (size < 0) return refuse(BAD_HEADER)

            out = try {
                sink.open(size)
            } catch (e: Refused) {
                return refuse(e.message ?: "Cannot save file")
            } catch (_: Exception) {
                return refuse("Cannot save file")
            }

            val buf = ByteArray(Wire.CHUNK_BYTES)
            var received = 0L
            while (received < size) {
                if (cancel.isCancelled) return Outcome.Cancelled
                // Read a whole chunk even near the end, so extra bytes show up as an overrun.
                val n = reader.read(buf, 0, buf.size)
                if (n < 0) {
                    return if (cancel.isCancelled) Outcome.Cancelled
                    else Outcome.Failed("Connection lost", lost = true)
                }
                if (received + n > size) return refuse("Received more than $size bytes")
                try {
                    out.write(buf, 0, n)
                } catch (_: IOException) {
                    return refuse("Cannot write file")
                }
                received += n
                progress(received)
            }
            // The Mac sends nothing after the data until our file_done: anything here is an overrun.
            if (reader.available() > 0) return refuse("Received more than $size bytes")
            if (cancel.isCancelled) return Outcome.Cancelled
            try {
                out.close()
                sink.commit()
                committed = true
            } catch (_: Exception) {
                return refuse("Cannot save file")
            }
            // Saved: a lost confirmation does not unsave it.
            runCatching { Wire.writeLine(output, Wire.doneLine(true)) }
            return Outcome.Done(size)
        } catch (_: SocketTimeoutException) {
            if (cancel.isCancelled) return Outcome.Cancelled
            return refuse("Timed out")
        } catch (_: IOException) {
            return if (cancel.isCancelled) Outcome.Cancelled else Outcome.Failed("Connection lost", lost = true)
        } finally {
            val opened = out
            if (opened != null && !committed) {
                runCatching { opened.close() }
                runCatching { sink.discard() }
            }
        }
    }

    /** One entry of a `file_offer`, its name already sanitised. */
    data class OfferedFile(val index: Int, val name: String, val size: Long, val mime: String)

    data class Offer(val id: String, val files: List<OfferedFile>)

    companion object {
        /** Matches the Mac's idle timeout: no bytes moving for this long fails. */
        const val IDLE_TIMEOUT_MS = 60_000
        private const val BAD_HEADER = "Bad reply from Mac"
        const val DEFAULT_MIME = "application/octet-stream"

        /** Valid entries of a `file_offer` (bad index/size skipped); null if the id is unusable. */
        fun parseOffer(json: JSONObject): Offer? {
            val id = json.optString("id")
            if (!Wire.validId(id)) return null
            val files = json.optJSONArray("files") ?: return Offer(id, emptyList())
            val out = ArrayList<OfferedFile>()
            val seen = HashSet<Int>()
            for (i in 0 until files.length()) {
                val f = files.optJSONObject(i) ?: continue
                val index = f.optInt("index", -1)
                val size = f.optLong("size", -1)
                if (index < 0 || size < 0 || !seen.add(index)) continue
                val mime = f.optString("mime").ifBlank { DEFAULT_MIME }
                out += OfferedFile(index, FileName.sanitize(f.optString("name")), size, mime)
            }
            return Offer(id, out)
        }
    }
}
