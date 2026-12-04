package com.bounce.app.files

import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.OutputStream
import java.util.concurrent.atomic.AtomicReference
import kotlin.random.Random

class FetchProtocolTest {
    /** Records what the protocol does with the sink. */
    private class Sink(private val refuse: String? = null) : FetchSink {
        val data = ByteArrayOutputStream()
        var openedSize: Long? = null
        var committed = false
        var discarded = false
        override fun open(size: Long): OutputStream {
            openedSize = size
            refuse?.let { throw Refused(it) }
            return data
        }
        override fun commit() { committed = true }
        override fun discard() { discarded = true }
    }

    private fun payload(n: Int) = Random(n).nextBytes(n)

    /**
     * A fake Mac serving one fetch: checks the request, sends `file_data{size}`, then [body]
     * (which may differ from size), then records the phone's reply line.
     */
    private fun serve(size: Long, body: ByteArray, closeAfterBody: Boolean = false,
                      request: AtomicReference<JSONObject>? = null,
                      reply: AtomicReference<String?>? = null) = FakeMac { s ->
        val req = JSONObject(FakeMac.readLine(s.getInputStream())!!)
        request?.set(req)
        val out = s.getOutputStream()
        out.write("""{"size":$size,"type":"file_data","v":2}""".toByteArray() + "\n".toByteArray() + body)
        out.flush()
        if (closeAfterBody) return@FakeMac
        s.soTimeout = 5000
        reply?.set(FakeMac.readLine(s.getInputStream()))
    }

    @Test fun successfulFetch() {
        val body = payload(700_000)
        val request = AtomicReference<JSONObject>()
        val reply = AtomicReference<String?>()
        val sink = Sink()
        val progress = mutableListOf<Long>()
        serve(body.size.toLong(), body, request = request, reply = reply).use { mac ->
            val outcome = mac.connect().use {
                FetchProtocol("offer-1", 3).run(it.getInputStream(), it.getOutputStream(), sink,
                    progress = { n -> progress += n })
            }
            mac.join()
            assertEquals(Outcome.Done(body.size.toLong()), outcome)
        }
        val req = request.get()
        assertEquals(2, req.getInt("v"))
        assertEquals("file_fetch", req.getString("type"))
        assertEquals("offer-1", req.getString("id"))
        assertEquals(3, req.getInt("index"))
        assertEquals(body.size.toLong(), sink.openedSize)
        assertArrayEquals(body, sink.data.toByteArray())
        assertTrue(sink.committed)
        assertFalse(sink.discarded)
        assertEquals(body.size.toLong(), progress.last())
        val done = JSONObject(reply.get()!!)
        assertEquals("file_done", done.getString("type"))
        assertEquals(2, done.getInt("v"))
        assertTrue(done.getBoolean("ok"))
        assertFalse(done.has("message"))
    }

    @Test fun zeroByteFetch() {
        val reply = AtomicReference<String?>()
        val sink = Sink()
        serve(0, ByteArray(0), reply = reply).use { mac ->
            val outcome = mac.connect().use { FetchProtocol("o", 0).run(it.getInputStream(), it.getOutputStream(), sink) }
            mac.join()
            assertEquals(Outcome.Done(0), outcome)
        }
        assertTrue(sink.committed)
        assertTrue(JSONObject(reply.get()!!).getBoolean("ok"))
    }

    @Test fun firstLineFileDoneIsARefusal() {
        val sink = Sink()
        FakeMac { s ->
            FakeMac.readLine(s.getInputStream())
            FakeMac.send(s, """{"message":"Unknown file","ok":false,"type":"file_done","v":2}""")
        }.use { mac ->
            val outcome = mac.connect().use { FetchProtocol("o", 0).run(it.getInputStream(), it.getOutputStream(), sink) }
            mac.join()
            assertEquals(Outcome.Failed("Unknown file"), outcome)
        }
        assertNull(sink.openedSize)
        assertFalse(sink.committed)
    }

    @Test fun firstLineFileDoneOkTrueIsABadReply() {
        val sink = Sink()
        FakeMac { s ->
            FakeMac.readLine(s.getInputStream())
            FakeMac.send(s, """{"ok":true,"type":"file_done","v":2,"message":"weird"}""")
        }.use { mac ->
            val outcome = mac.connect().use { FetchProtocol("o", 0).run(it.getInputStream(), it.getOutputStream(), sink) }
            mac.join()
            assertEquals(Outcome.Failed("Bad reply from Mac"), outcome)
        }
        assertNull(sink.openedSize)
    }

    @Test fun firstLineFileDoneWithoutMessage() {
        FakeMac { s ->
            FakeMac.readLine(s.getInputStream())
            FakeMac.send(s, """{"ok":false,"type":"file_done"}""")
        }.use { mac ->
            val outcome = mac.connect().use { FetchProtocol("o", 0).run(it.getInputStream(), it.getOutputStream(), Sink()) }
            mac.join()
            assertTrue(outcome is Outcome.Failed)
        }
    }

    @Test fun shortStreamIsDiscarded() {
        val sink = Sink()
        serve(1000, payload(400), closeAfterBody = true).use { mac ->
            val outcome = mac.connect().use { FetchProtocol("o", 0).run(it.getInputStream(), it.getOutputStream(), sink) }
            mac.join()
            assertTrue(outcome is Outcome.Failed)
            assertTrue((outcome as Outcome.Failed).lost)
        }
        assertTrue(sink.discarded)
        assertFalse(sink.committed)
    }

    @Test fun overrunFailsAndWritesNothingExtra() {
        val reply = AtomicReference<String?>()
        val sink = Sink()
        val body = payload(1000) + payload(10)
        serve(1000, body, reply = reply).use { mac ->
            val outcome = mac.connect().use { FetchProtocol("o", 0).run(it.getInputStream(), it.getOutputStream(), sink) }
            mac.join()
            assertEquals(Outcome.Failed("Received more than 1000 bytes"), outcome)
        }
        assertTrue(sink.data.size() <= 1000)
        assertTrue(sink.discarded)
        assertFalse(sink.committed)
        val done = JSONObject(reply.get()!!)
        assertFalse(done.getBoolean("ok"))
        assertEquals("Received more than 1000 bytes", done.getString("message"))
    }

    @Test fun overrunAcrossLargeFile() {
        val sink = Sink()
        val body = payload(600_000) + payload(1)
        serve(600_000, body).use { mac ->
            val outcome = mac.connect().use { FetchProtocol("o", 0).run(it.getInputStream(), it.getOutputStream(), sink) }
            mac.join()
            assertTrue(outcome is Outcome.Failed)
        }
        assertFalse(sink.committed)
        assertTrue(sink.discarded)
    }

    @Test fun sinkRefusalRepliesWithItsMessage() {
        val reply = AtomicReference<String?>()
        val sink = Sink(refuse = "Not enough space")
        serve(5000, payload(5000), reply = reply).use { mac ->
            val outcome = mac.connect().use { FetchProtocol("o", 0).run(it.getInputStream(), it.getOutputStream(), sink) }
            mac.join()
            assertEquals(Outcome.Failed("Not enough space"), outcome)
        }
        assertEquals(5000L, sink.openedSize)
        assertEquals(0, sink.data.size())
        val done = JSONObject(reply.get()!!)
        assertEquals("file_done", done.getString("type"))
        assertFalse(done.getBoolean("ok"))
        assertEquals("Not enough space", done.getString("message"))
    }

    @Test fun sinkCrashStillRepliesFileDone() {
        val reply = AtomicReference<String?>()
        val sink = object : FetchSink {
            override fun open(size: Long): OutputStream = throw SecurityException("denied")
            override fun commit() {}
            override fun discard() {}
        }
        serve(10, payload(10), reply = reply).use { mac ->
            val outcome = mac.connect().use { FetchProtocol("o", 0).run(it.getInputStream(), it.getOutputStream(), sink) }
            mac.join()
            assertEquals(Outcome.Failed("Cannot save file"), outcome)
        }
        assertEquals("Cannot save file", JSONObject(reply.get()!!).getString("message"))
    }

    @Test fun cancelMidStream() {
        val sink = Sink()
        val cancel = Cancellation()
        FakeMac { s ->
            FakeMac.readLine(s.getInputStream())
            val out = s.getOutputStream()
            out.write("""{"size":${64L * 1024 * 1024},"type":"file_data","v":2}""".toByteArray() + "\n".toByteArray())
            try {
                repeat(256) { out.write(ByteArray(256 * 1024)); out.flush() }
            } catch (_: Exception) {
                // the phone closed
            }
        }.use { mac ->
            val socket = mac.connect()
            cancel.onCancel { socket.close() }
            val outcome = socket.use {
                FetchProtocol("o", 0).run(it.getInputStream(), it.getOutputStream(), sink, cancel,
                    progress = { n -> if (n >= 1024 * 1024) cancel.cancel() })
            }
            mac.join()
            assertEquals(Outcome.Cancelled, outcome)
        }
        assertTrue(sink.discarded)
        assertFalse(sink.committed)
    }

    @Test fun dataTimeoutFails() {
        val sink = Sink()
        FakeMac { s ->
            FakeMac.readLine(s.getInputStream())
            s.getOutputStream().write("""{"size":100,"type":"file_data","v":2}""".toByteArray() + "\n".toByteArray() + ByteArray(10))
            s.getOutputStream().flush()
            FakeMac.sleep(1500)
        }.use { mac ->
            val timeouts = mutableListOf<Int>()
            val outcome = mac.connect().use { sock ->
                FetchProtocol("o", 0).run(sock.getInputStream(), sock.getOutputStream(), sink,
                    setReadTimeout = { ms -> timeouts += ms; sock.soTimeout = 200 })
            }
            mac.join()
            assertEquals(Outcome.Failed("Timed out"), outcome)
            assertTrue(timeouts.contains(FetchProtocol.IDLE_TIMEOUT_MS))
        }
        assertTrue(sink.discarded)
    }

    @Test fun badHeaderFails() {
        val reply = AtomicReference<String?>()
        FakeMac { s ->
            FakeMac.readLine(s.getInputStream())
            FakeMac.send(s, """{"type":"file_data","v":2}""")
            s.soTimeout = 5000
            reply.set(FakeMac.readLine(s.getInputStream()))
        }.use { mac ->
            val outcome = mac.connect().use { FetchProtocol("o", 0).run(it.getInputStream(), it.getOutputStream(), Sink()) }
            mac.join()
            assertTrue(outcome is Outcome.Failed)
        }
        assertFalse(JSONObject(reply.get()!!).getBoolean("ok"))
    }

    @Test fun idValidation() {
        for (bad in listOf("", "x".repeat(129))) {
            try {
                FetchProtocol(bad, 0)
                fail("accepted id of ${bad.length}")
            } catch (_: IllegalArgumentException) {
            }
        }
        try { FetchProtocol("ok", -1); fail("negative index") } catch (_: IllegalArgumentException) {}
        FetchProtocol("x".repeat(128), 0)
    }

    @Test fun parseOffer() {
        val offer = FetchProtocol.parseOffer(JSONObject(
            """{"type":"file_offer","v":2,"id":"o1","files":[
              {"index":0,"name":"../a.pdf","size":12,"mime":"application/pdf"},
              {"index":1,"name":"b","size":0},
              {"index":-1,"name":"bad","size":1},
              {"index":2,"name":"neg","size":-5}]}"""))!!
        assertEquals("o1", offer.id)
        assertEquals(2, offer.files.size)
        assertEquals(FetchProtocol.OfferedFile(0, "a.pdf", 12, "application/pdf"), offer.files[0])
        assertEquals(FetchProtocol.OfferedFile(1, "b", 0, "application/octet-stream"), offer.files[1])
        assertNull(FetchProtocol.parseOffer(JSONObject("""{"type":"file_offer","id":"","files":[]}""")))
        assertNull(FetchProtocol.parseOffer(JSONObject("""{"type":"file_offer","files":[]}""")))
    }

    @Test fun cancelLines() {
        assertEquals(JSONObject("""{"v":2,"type":"file_cancel","id":"o","index":1}""").toString(),
            JSONObject(Wire.cancelLine("o", 1)).toString())
        val whole = JSONObject(Wire.cancelLine("o", null))
        assertEquals("file_cancel", whole.getString("type"))
        assertFalse(whole.has("index"))
    }
}
