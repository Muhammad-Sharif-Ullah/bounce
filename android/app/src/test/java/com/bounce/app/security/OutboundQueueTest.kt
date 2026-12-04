package com.bounce.app.security

import com.bounce.app.NotificationEvent
import com.bounce.app.OutboundQueue
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class OutboundQueueTest {
    private val ping = """{"v":2,"type":"ping","ts":1}"""
    private fun event(i: Int) = """{"v":2,"type":"call","n":$i}"""

    @Test fun dropsOversizedLines() {
        val q = OutboundQueue(capacity = 4, maxLineBytes = 200 * 1024)
        assertFalse(q.offer("x".repeat(200 * 1024 + 1)))
        assertTrue(q.offer("x".repeat(200 * 1024)))
        // Multi-byte characters count as UTF-8 bytes, not chars.
        assertFalse(q.offer("é".repeat(100 * 1024 + 1)))
        assertEquals(1, q.size())
    }

    @Test fun trimsPingsFirstThenOldest() {
        val q = OutboundQueue(capacity = 3)
        q.offer(event(1)); q.offer(ping); q.offer(event(2))
        q.offer(event(3)) // full: the ping goes
        assertEquals(listOf(event(1), event(2), event(3)), q.snapshot())
        q.offer(event(4)) // full, no pings: the oldest goes
        assertEquals(listOf(event(2), event(3), event(4)), q.snapshot())
    }

    @Test fun peekKeepsItemUntilRemoved() {
        val q = OutboundQueue(capacity = 3)
        q.offer(event(1)); q.offer(event(2))
        val head = q.peek(10)!!
        assertEquals(event(1), head)
        // A failed write leaves it queued; it is retried first on the next link.
        assertEquals(event(1), q.peek(10))
        q.remove(head)
        assertEquals(event(2), q.peek(10))
        q.clear()
        assertNull(q.peek(10))
    }

    @Test fun removeIsByIdentityAfterTrim() {
        val q = OutboundQueue(capacity = 2)
        q.offer(event(1)); q.offer(event(2))
        val head = q.peek(10)!!
        q.offer(event(3)) // trims event(1) while it is being written
        q.remove(head)    // must not remove anything else
        assertEquals(listOf(event(2), event(3)), q.snapshot())
    }

    @Test fun staleRingingIsDroppedOnDrain() {
        val now = 1_000_000L // ms
        fun call(state: String, ageSec: Int) = """{"v":2,"type":"call","state":"$state","number":"1","ts":${(now / 1000.0) - ageSec}}"""
        assertTrue(OutboundQueue.isStale(call("ringing", 31), now))
        assertFalse(OutboundQueue.isStale(call("ringing", 29), now))
        assertFalse(OutboundQueue.isStale(call("missed", 3600), now))
        assertFalse(OutboundQueue.isStale(call("ended", 3600), now))
        assertFalse(OutboundQueue.isStale(call("answered", 3600), now))
        assertFalse(OutboundQueue.isStale("""{"v":2,"type":"notification","title":"ringing","ts":1}""", now))
        assertFalse(OutboundQueue.isStale("""{"v":2,"type":"call","state":"ringing"}""", now)) // no ts: keep
        assertFalse(OutboundQueue.isStale("not json ringing", now))
    }

    @Test fun notificationTextIsCapped() {
        val long = "a".repeat(10_000)
        val json = JSONObject(NotificationEvent(long, "pkg", long, long, "k", 0).json())
        assertEquals(4000, json.getString("title").length)
        assertEquals(4000, json.getString("body").length)
        assertEquals(4000, json.getString("app").length)
    }
}
