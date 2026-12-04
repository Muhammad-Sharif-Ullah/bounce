package com.bounce.app.security

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PairingWireTest {
    @Test fun qrPairMessage() {
        val o = JSONObject(PairingWire.pairQr("cHJvb2Y", "Pixel 8", "abc123"))
        assertEquals(2, o.getInt("v"))
        assertEquals("pair", o.getString("type"))
        assertEquals("qr", o.getString("mode"))
        assertEquals("cHJvb2Y", o.getString("proof"))
        assertEquals("Pixel 8", o.getString("device"))
        assertEquals("abc123", o.getString("deviceId"))
        assertEquals(6, o.length())
    }

    @Test fun codePairMessageHasNoProof() {
        val o = JSONObject(PairingWire.pairCode("Pixel 8", "abc123"))
        assertEquals(2, o.getInt("v"))
        assertEquals("pair", o.getString("type"))
        assertEquals("code", o.getString("mode"))
        assertFalse(o.has("proof"))
        assertEquals("Pixel 8", o.getString("device"))
        assertEquals("abc123", o.getString("deviceId"))
        assertEquals(5, o.length())
    }

    @Test fun confirmMessage() {
        val yes = JSONObject(PairingWire.confirm(true))
        assertEquals(2, yes.getInt("v"))
        assertEquals("pair_confirm", yes.getString("type"))
        assertTrue(yes.getBoolean("ok"))
        assertFalse(JSONObject(PairingWire.confirm(false)).getBoolean("ok"))
        assertEquals(3, yes.length())
    }

    @Test fun parsesReplies() {
        assertEquals(PairingWire.Reply.Code, PairingWire.parse("""{"type":"pair_code"}"""))
        assertEquals(PairingWire.Reply.MacConfirmed, PairingWire.parse("""{"type":"pair_confirm","ok":true}"""))
        assertEquals(PairingWire.Reply.Paired("Studio"), PairingWire.parse("""{"v":2,"type":"paired","ok":true,"name":"Studio"}"""))
        assertEquals(PairingWire.Reply.Paired(""), PairingWire.parse("""{"type":"paired","ok":true}"""))
        assertEquals(PairingWire.Reply.Failed("Code rejected on the Mac"),
            PairingWire.parse("""{"type":"paired","ok":false,"message":"Code rejected on the Mac"}"""))
        assertEquals(PairingWire.Reply.Failed("The Mac refused pairing"), PairingWire.parse("""{"type":"paired"}"""))
        assertEquals(PairingWire.Reply.Failed("The Mac refused pairing"), PairingWire.parse("""{"type":"paired","ok":false,"message":" "}"""))
    }

    @Test fun ignoresOtherLines() {
        assertNull(PairingWire.parse("""{"type":"pair_confirm","ok":false}"""))
        assertNull(PairingWire.parse("""{"type":"pong"}"""))
        assertNull(PairingWire.parse("not json"))
        assertNull(PairingWire.parse(""))
    }

    @Test fun storedHostsSkipLoopback() {
        assertEquals(emptyList<String>(), PairingWire.hostsToStore("127.0.0.1"))
        assertEquals(emptyList<String>(), PairingWire.hostsToStore("localhost"))
        assertEquals(emptyList<String>(), PairingWire.hostsToStore("::1"))
        assertEquals(listOf("192.168.1.5"), PairingWire.hostsToStore("192.168.1.5"))
    }

    @Test fun qrHostsStoredAfterUsbPairing() {
        assertEquals(listOf("192.168.1.5", "10.0.0.2"),
            PairingWire.qrHostsToStore("127.0.0.1", listOf("192.168.1.5", "10.0.0.2")))
        // The host that worked goes first.
        assertEquals(listOf("10.0.0.2", "192.168.1.5"),
            PairingWire.qrHostsToStore("10.0.0.2", listOf("192.168.1.5", "10.0.0.2")))
        assertEquals(listOf("10.0.0.2"), PairingWire.qrHostsToStore("127.0.0.1", listOf("127.0.0.1", "10.0.0.2")))
    }

    @Test fun splitsLinesAcrossChunks() {
        val s = LineSplitter(maxLine = 64)
        assertEquals(emptyList<String>(), s.feed("{\"a\":".toByteArray(), 5))
        assertEquals(listOf("{\"a\":1}", "{\"b\":2}"), s.feed("1}\n{\"b\":2}\r\n{\"c".toByteArray(), 15))
        assertEquals(listOf("{\"c\":3}"), s.feed("\":3}\n".toByteArray(), 5))
        // UTF-8 split across chunks is reassembled.
        val bytes = "\"é\"\n".toByteArray(Charsets.UTF_8)
        assertEquals(emptyList<String>(), s.feed(bytes.copyOfRange(0, 2), 2))
        assertEquals(listOf("\"é\""), s.feed(bytes.copyOfRange(2, bytes.size), bytes.size - 2))
    }

    @Test(expected = java.io.IOException::class)
    fun rejectsOverlongLine() {
        LineSplitter(maxLine = 8).feed(ByteArray(9) { 'x'.code.toByte() }, 9)
    }
}
