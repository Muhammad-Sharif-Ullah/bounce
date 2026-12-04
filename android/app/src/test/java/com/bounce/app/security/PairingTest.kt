package com.bounce.app.security

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class PairingTest {
    private val mac = ByteArray(32) { it.toByte() }
    private val phone = ByteArray(32) { (it + 32).toByte() }
    private val s = ByteArray(16) { 0x11 }
    private val url = "bounce://pair?v=2&n=Studio%20Mac&h=192.168.1.5,10.0.0.2&p=8765&fp=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8&s=EREREREREREREREREREREQ"

    @Test fun code() = assertEquals("268257", Pairing.code(mac, phone))
    @Test fun proof() = assertEquals(
        "9859f4fb7354b7e5ea3de4c7444b43e6a3738389052995c3d7c4bef956d39282",
        Pairing.hex(Pairing.proof(s, mac, phone)))
    @Test fun prefix() = assertEquals("0001020304050607", Pairing.hexPrefix(mac))
    @Test fun base64url() {
        assertEquals("AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8", Pairing.base64url(mac))
        assertArrayEquals(s, Pairing.fromBase64url("EREREREREREREREREREREQ"))
    }
    @Test fun parse() {
        val u = PairingUri.parse(url)!!
        assertEquals(PairingUri("Studio Mac", listOf("192.168.1.5", "10.0.0.2"), 8765, mac, s), u)
    }
    @Test fun parseRejects() {
        assertNull(PairingUri.parse(url.replace("&s=EREREREREREREREREREREQ", "")))
        assertNull(PairingUri.parse(url.replace("v=2", "v=1")))
        assertNull(PairingUri.parse(url.replace("bounce://", "http://")))
        assertNull(PairingUri.parse(url.replace("fp=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8", "fp=AAEC")))
    }
    @Test fun parseRejectsBadPort() {
        assertNull(PairingUri.parse(url.replace("p=8765", "p=0")))
        assertNull(PairingUri.parse(url.replace("p=8765", "p=65536")))
        assertNull(PairingUri.parse(url.replace("p=8765", "p=-1")))
        assertNull(PairingUri.parse(url.replace("p=8765", "p=")))
        assertEquals(65535, PairingUri.parse(url.replace("p=8765", "p=65535"))!!.port)
        assertEquals(1, PairingUri.parse(url.replace("p=8765", "p=1"))!!.port)
    }
    @Test fun parseRejectsNoHosts() {
        assertNull(PairingUri.parse(url.replace("h=192.168.1.5,10.0.0.2", "h=")))
        assertNull(PairingUri.parse(url.replace("h=192.168.1.5,10.0.0.2", "h=,")))
        assertNull(PairingUri.parse(url.replace("h=192.168.1.5,10.0.0.2&", "")))
        assertEquals(listOf("10.0.0.2"), PairingUri.parse(url.replace("h=192.168.1.5,10.0.0.2", "h=,10.0.0.2"))!!.hosts)
    }
}
