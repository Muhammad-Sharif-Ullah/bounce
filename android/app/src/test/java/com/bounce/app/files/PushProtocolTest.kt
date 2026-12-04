package com.bounce.app.files

import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.InputStream
import java.util.concurrent.atomic.AtomicReference
import kotlin.random.Random

class PushProtocolTest {
    private fun payload(n: Int) = Random(n).nextBytes(n)

    /** Runs a push of [data] against a fake Mac that reads the header and exactly `size` bytes. */
    private fun pushOk(data: ByteArray) {
        val header = AtomicReference<JSONObject>()
        val got = AtomicReference<ByteArray>()
        FakeMac { s ->
            val h = JSONObject(FakeMac.readLine(s.getInputStream())!!)
            header.set(h)
            got.set(FakeMac.readUpTo(s.getInputStream(), h.getLong("size")))
            FakeMac.send(s, """{"ok":true,"type":"file_done","v":2}""")
        }.use { mac ->
            val socket = mac.connect()
            val push = PushProtocol("batch-1", 2, "a.bin", data.size.toLong(), "application/octet-stream")
            val outcome = socket.use {
                push.run(it.getInputStream(), it.getOutputStream(), ByteArrayInputStream(data))
            }
            mac.join()
            assertEquals(Outcome.Done(data.size.toLong()), outcome)
        }
        val h = header.get()
        assertEquals(2, h.getInt("v"))
        assertEquals("file_push", h.getString("type"))
        assertEquals("batch-1", h.getString("id"))
        assertEquals(2, h.getInt("index"))
        assertEquals("a.bin", h.getString("name"))
        assertEquals(data.size.toLong(), h.getLong("size"))
        assertEquals("application/octet-stream", h.getString("mime"))
        assertArrayEquals(data, got.get())
    }

    @Test fun pushZeroBytes() = pushOk(ByteArray(0))

    @Test fun pushOneByte() = pushOk(byteArrayOf(42))

    @Test fun pushOneMiB() = pushOk(payload(1024 * 1024))

    @Test fun pushSendsExactlySizeEvenIfSourceIsLonger() {
        val count = AtomicReference<Long>()
        FakeMac { s ->
            FakeMac.readLine(s.getInputStream())
            val body = FakeMac.readUpTo(s.getInputStream(), 1000)
            FakeMac.send(s, """{"ok":true,"type":"file_done","v":2}""")
            s.shutdownOutput()
            count.set(body.size + FakeMac.drain(s))
        }.use { mac ->
            val outcome = mac.connect().use {
                PushProtocol("b", 0, "x", 1000, "text/plain")
                    .run(it.getInputStream(), it.getOutputStream(), ByteArrayInputStream(payload(5000)))
            }
            mac.join()
            assertEquals(Outcome.Done(1000), outcome)
            assertEquals(1000L, count.get())
        }
    }

    @Test fun doneWithoutMessageKeyIsSuccess() {
        FakeMac { s ->
            FakeMac.readLine(s.getInputStream())
            FakeMac.readUpTo(s.getInputStream(), 3)
            FakeMac.send(s, """{"type":"file_done","ok":true}""")
        }.use { mac ->
            val outcome = mac.connect().use {
                PushProtocol("b", 0, "x", 3, "text/plain")
                    .run(it.getInputStream(), it.getOutputStream(), ByteArrayInputStream(byteArrayOf(1, 2, 3)))
            }
            mac.join()
            assertEquals(Outcome.Done(3), outcome)
        }
    }

    @Test fun refusalBeforeDataSmallFile() {
        FakeMac { s ->
            FakeMac.readLine(s.getInputStream())
            FakeMac.send(s, """{"message":"Not enough space","ok":false,"type":"file_done","v":2}""")
        }.use { mac ->
            val outcome = mac.connect().use {
                PushProtocol("b", 0, "x", 0, "text/plain")
                    .run(it.getInputStream(), it.getOutputStream(), ByteArrayInputStream(ByteArray(0)))
            }
            mac.join()
            assertEquals(Outcome.Failed("Not enough space"), outcome)
        }
    }

    @Test fun refusalBeforeDataLargeFileWhileWriting() {
        FakeMac { s ->
            FakeMac.readLine(s.getInputStream())
            FakeMac.send(s, """{"message":"Duplicate transfer","ok":false,"type":"file_done","v":2}""")
            s.shutdownOutput()
            FakeMac.drain(s, 2000)   // as a graceful close would; never stores the bytes
        }.use { mac ->
            val outcome = mac.connect().use {
                PushProtocol("b", 0, "x", 8L * 1024 * 1024, "text/plain")
                    .run(it.getInputStream(), it.getOutputStream(), ByteArrayInputStream(payload(8 * 1024 * 1024)))
            }
            mac.join()
            assertEquals(Outcome.Failed("Duplicate transfer"), outcome)
        }
    }

    @Test fun refusalWithAbruptCloseIsAFailure() {
        FakeMac { s ->
            FakeMac.readLine(s.getInputStream())
            FakeMac.send(s, """{"message":"Too many transfers","ok":false,"type":"file_done","v":2}""")
            s.setSoLinger(true, 0)   // reset, like a cancelled connection with unread bytes
        }.use { mac ->
            val outcome = mac.connect().use {
                PushProtocol("b", 0, "x", 32L * 1024 * 1024, "text/plain")
                    .run(it.getInputStream(), it.getOutputStream(), ByteArrayInputStream(payload(32 * 1024 * 1024)))
            }
            mac.join()
            assertTrue(outcome is Outcome.Failed)
        }
    }

    @Test fun macCloseWithoutFileDoneIsAFailure() {
        FakeMac { s ->
            FakeMac.readLine(s.getInputStream())
            FakeMac.readUpTo(s.getInputStream(), 10)
            // Mac cancelled the push: closes without file_done.
        }.use { mac ->
            val outcome = mac.connect().use {
                PushProtocol("b", 0, "x", 10, "text/plain")
                    .run(it.getInputStream(), it.getOutputStream(), ByteArrayInputStream(payload(10)))
            }
            mac.join()
            assertTrue(outcome is Outcome.Failed)
            assertTrue((outcome as Outcome.Failed).lost)
        }
    }

    @Test fun replyTimeoutFails() {
        FakeMac { s ->
            FakeMac.readLine(s.getInputStream())
            FakeMac.readUpTo(s.getInputStream(), 10)
            FakeMac.sleep(1500)
        }.use { mac ->
            val timeouts = mutableListOf<Int>()
            val outcome = mac.connect().use { sock ->
                PushProtocol("b", 0, "x", 10, "text/plain").run(
                    sock.getInputStream(), sock.getOutputStream(), ByteArrayInputStream(payload(10)),
                    setReadTimeout = { ms -> timeouts += ms; sock.soTimeout = 200 },
                )
            }
            mac.join()
            assertEquals(Outcome.Failed("Timed out"), outcome)
            assertTrue(timeouts.contains(PushProtocol.REPLY_TIMEOUT_MS))
            assertTrue(PushProtocol.REPLY_TIMEOUT_MS >= 60_000)
        }
    }

    @Test fun shortSourceFailsWithoutFileDone() {
        val count = AtomicReference<Long>()
        FakeMac { s ->
            FakeMac.readLine(s.getInputStream())
            count.set(FakeMac.drain(s))
        }.use { mac ->
            val outcome = mac.connect().use {
                PushProtocol("b", 0, "x", 100, "text/plain")
                    .run(it.getInputStream(), it.getOutputStream(), ByteArrayInputStream(payload(40)))
            }
            mac.join()
            assertEquals(Outcome.Failed("File changed while sending"), outcome)
            assertEquals(40L, count.get())
        }
    }

    @Test fun sourceReturningZeroForeverIsTreatedAsEnd() {
        FakeMac { s ->
            FakeMac.readLine(s.getInputStream())
            FakeMac.drain(s)
        }.use { mac ->
            val stuck = object : InputStream() {
                override fun read() = 0
                override fun read(b: ByteArray, off: Int, len: Int) = 0
            }
            val outcome = mac.connect().use {
                PushProtocol("b", 0, "x", 10, "text/plain").run(it.getInputStream(), it.getOutputStream(), stuck)
            }
            mac.join()
            assertEquals(Outcome.Failed("File changed while sending"), outcome)
        }
    }

    @Test fun cancelMidStream() {
        val count = AtomicReference<Long>()
        val cancel = Cancellation()
        FakeMac { s ->
            FakeMac.readLine(s.getInputStream())
            count.set(FakeMac.drain(s))
        }.use { mac ->
            val socket = mac.connect()
            cancel.onCancel { socket.close() }
            val size = 64L * 1024 * 1024
            val source = object : InputStream() {
                override fun read() = 0
                override fun read(b: ByteArray, off: Int, len: Int) = len
            }
            val outcome = socket.use {
                PushProtocol("b", 0, "x", size, "text/plain").run(
                    it.getInputStream(), it.getOutputStream(), source, cancel,
                    progress = { sent -> if (sent >= 1024 * 1024) cancel.cancel() },
                )
            }
            mac.join()
            assertEquals(Outcome.Cancelled, outcome)
            assertTrue(count.get() < size)
        }
    }

    @Test fun cancelledBeforeStartSendsNothing() {
        val cancel = Cancellation().also { it.cancel() }
        val count = AtomicReference<Long>()
        FakeMac { s -> count.set(FakeMac.drain(s)) }.use { mac ->
            val outcome = mac.connect().use {
                PushProtocol("b", 0, "x", 10, "text/plain")
                    .run(it.getInputStream(), it.getOutputStream(), ByteArrayInputStream(payload(10)), cancel)
            }
            mac.join()
            assertEquals(Outcome.Cancelled, outcome)
            assertEquals(0L, count.get())
        }
    }

    @Test fun idValidation() {
        assertTrue(Wire.validId("a"))
        assertTrue(Wire.validId("x".repeat(128)))
        assertFalse(Wire.validId(""))
        assertFalse(Wire.validId("x".repeat(129)))
        assertTrue(Wire.validId("é".repeat(64)))    // 128 UTF-8 bytes
        assertFalse(Wire.validId("é".repeat(65)))   // 130 UTF-8 bytes
        for (bad in listOf("", "x".repeat(129))) {
            try {
                PushProtocol(bad, 0, "x", 1, "text/plain")
                fail("accepted id of ${bad.length}")
            } catch (_: IllegalArgumentException) {
            }
        }
        try { PushProtocol("ok", -1, "x", 1, "text/plain"); fail("negative index") } catch (_: IllegalArgumentException) {}
        try { PushProtocol("ok", 0, "x", -1, "text/plain"); fail("negative size") } catch (_: IllegalArgumentException) {}
    }

    @Test fun headerIsOneLineUnderTheLimit() {
        val h = PushProtocol("id", 0, "line\nbreak " + "n".repeat(10_000), 5, "text/plain").header()
        assertFalse(h.contains('\n'))
        assertTrue(h.toByteArray().size < Wire.MAX_LINE_BYTES)
        assertEquals(OutboundNameLimit, JSONObject(h).getString("name").length)
    }

    @Test fun parseDoneVariants() {
        assertEquals(Wire.Done(true, null), Wire.parseDone("""{"type":"file_done","ok":true}"""))
        assertEquals(Wire.Done(false, "Nope"), Wire.parseDone("""{"type":"file_done","ok":false,"message":"Nope"}"""))
        assertEquals(Wire.Done(false, null), Wire.parseDone("""{"type":"file_done","ok":false}"""))
        assertEquals(null, Wire.parseDone("""{"type":"pong"}"""))
        assertEquals(null, Wire.parseDone("not json"))
    }

    private companion object {
        const val OutboundNameLimit = 4000
    }
}
