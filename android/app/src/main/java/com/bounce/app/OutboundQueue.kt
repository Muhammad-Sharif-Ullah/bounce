package com.bounce.app

/**
 * Bounded queue of outbound NDJSON lines that survives failed connection attempts.
 *
 * - Lines over [maxLineBytes] (UTF-8) are refused: the Mac drops any connection that
 *   sends a line over 256 KiB, so such a line would otherwise be retried forever.
 * - When full, queued pings are dropped first, then the oldest line.
 * - The writer [peek]s, writes, and only then [remove]s, so a write that fails half way
 *   leaves the line at the head for the next link.
 *
 * Free of android.* so it runs in JVM unit tests.
 */
class OutboundQueue(
    private val capacity: Int = 48,
    private val maxLineBytes: Int = MAX_LINE_BYTES,
) {
    private val items = ArrayDeque<String>()
    private val lock = Object()

    /** False if [line] is too large and was dropped. */
    fun offer(line: String): Boolean {
        if (line.toByteArray(Charsets.UTF_8).size > maxLineBytes) return false
        synchronized(lock) {
            while (items.size >= capacity) {
                val ping = items.indexOfFirst(::isPing)
                if (ping >= 0) items.removeAt(ping) else items.removeFirst()
            }
            items.addLast(line)
            lock.notifyAll()
        }
        return true
    }

    /** The head line without removing it, waiting up to [timeoutMs]; null if none arrived. */
    fun peek(timeoutMs: Long): String? = synchronized(lock) {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (items.isEmpty()) {
            val left = deadline - System.currentTimeMillis()
            if (left <= 0) return null
            lock.wait(left)
        }
        items.first()
    }

    /** Removes exactly [line] (by identity) once it has been written; no-op if it was trimmed meanwhile. */
    fun remove(line: String) = synchronized(lock) {
        val i = items.indexOfFirst { it === line }
        if (i >= 0) items.removeAt(i)
    }

    fun clear() = synchronized(lock) { items.clear() }

    fun size(): Int = synchronized(lock) { items.size }

    fun snapshot(): List<String> = synchronized(lock) { items.toList() }

    private fun isPing(line: String) = line.contains("\"type\":\"ping\"")

    companion object {
        /** Comfortably under the Mac's 256 KiB line limit. */
        const val MAX_LINE_BYTES = 200 * 1024
        /** Cap for free-text fields (titles, bodies, names) at the source. */
        const val MAX_TEXT = 4000
        /** A queued `ringing` older than this is dropped at drain time: the call is long over. */
        const val RINGING_MAX_AGE_MS = 30_000L

        /**
         * True for a `call` / `ringing` line whose `ts` is more than [RINGING_MAX_AGE_MS] before
         * [nowMs]. Everything else (missed, ended, answered, notifications) is never stale.
         */
        fun isStale(line: String, nowMs: Long): Boolean {
            if (!line.contains("ringing")) return false
            val o = try { org.json.JSONObject(line) } catch (_: Exception) { return false }
            if (o.optString("type") != "call" || o.optString("state") != "ringing") return false
            val ts = o.optDouble("ts", Double.NaN)
            if (ts.isNaN()) return false
            return nowMs - (ts * 1000).toLong() > RINGING_MAX_AGE_MS
        }
    }
}
