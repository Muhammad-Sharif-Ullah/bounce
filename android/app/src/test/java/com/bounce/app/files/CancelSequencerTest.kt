package com.bounce.app.files

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

class CancelSequencerTest {
    private val scheduler = Executors.newSingleThreadScheduledExecutor()

    @After fun tearDown() { scheduler.shutdownNow() }

    @Test fun closesOnlyAfterTheControlLineWasWritten() {
        val written = AtomicReference<() -> Unit>()
        val events = mutableListOf<String>()
        val closed = CountDownLatch(1)
        CancelSequencer(scheduler, fallbackMs = 5_000).run(
            send = { onWritten -> synchronized(events) { events += "queued" }; written.set(onWritten) },
            close = { synchronized(events) { events += "closed" }; closed.countDown() },
        )
        assertFalse(closed.await(200, TimeUnit.MILLISECONDS))
        synchronized(events) { assertEquals(listOf("queued"), events) }
        written.get()()
        assertTrue(closed.await(1, TimeUnit.SECONDS))
        synchronized(events) { assertEquals(listOf("queued", "closed"), events) }
    }

    @Test fun fallbackClosesWhenTheLineIsNeverWritten() {
        val closed = CountDownLatch(1)
        val start = System.nanoTime()
        CancelSequencer(scheduler, fallbackMs = 300).run(send = { }, close = { closed.countDown() })
        assertTrue(closed.await(2, TimeUnit.SECONDS))
        assertTrue(TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - start) >= 250)
    }

    @Test fun closesOnceEvenIfWrittenAndFallbackBothFire() {
        val count = AtomicInteger()
        val written = AtomicReference<() -> Unit>()
        CancelSequencer(scheduler, fallbackMs = 100).run(send = { written.set(it) }, close = { count.incrementAndGet() })
        Thread.sleep(300)
        written.get()()
        written.get()()
        assertEquals(1, count.get())
    }

    @Test fun markStopsLoopsWithoutRunningTheCloseAction() {
        val c = Cancellation()
        val closes = AtomicInteger()
        c.onCancel { closes.incrementAndGet() }
        c.mark()
        assertTrue(c.isCancelled)
        assertTrue(c.await(0))
        assertEquals(0, closes.get())
        assertFalse(c.awaitFired(50))
        c.cancel()
        assertEquals(1, closes.get())
        assertTrue(c.awaitFired(0))
        c.cancel()
        assertEquals(1, closes.get())
    }

    @Test fun onCancelAfterMarkDoesNotCloseButAfterCancelDoes() {
        val marked = Cancellation().also { it.mark() }
        val a = AtomicInteger()
        marked.onCancel { a.incrementAndGet() }
        assertEquals(0, a.get())
        val fired = Cancellation().also { it.cancel() }
        fired.onCancel { a.incrementAndGet() }
        assertEquals(1, a.get())
    }

    @Test fun userMessagesNeverLeakExceptionText() {
        assertEquals("Timed out", Wire.userMessage(java.net.SocketTimeoutException("read timed out at 0x1234")))
        assertEquals("Cannot read file", Wire.userMessage(java.io.FileNotFoundException("/secret/path")))
        assertEquals("Cannot read file", Wire.userMessage(SecurityException("Permission Denial: uid 10123")))
        assertEquals("Connection lost", Wire.userMessage(java.io.IOException("ECONNRESET")))
        assertEquals("Transfer failed", Wire.userMessage(IllegalStateException("boom")))
        assertEquals(200, Wire.macText("x".repeat(500)).length)
    }
}
