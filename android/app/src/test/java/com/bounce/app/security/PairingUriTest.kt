package com.bounce.app.security

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PairingUriTest {
    private val mac = ByteArray(32) { it.toByte() }
    private val s = ByteArray(16) { 0x11 }
    private val hosts = "h=192.168.1.5,10.0.0.2"
    private val url = "bounce://pair?v=2&n=Studio%20Mac&$hosts&p=8765&fp=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8&s=EREREREREREREREREREREQ"

    private fun withHosts(h: String) = PairingUri.parse(url.replace(hosts, "h=$h"))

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
        assertNull(withHosts(""))
        assertNull(withHosts(","))
        assertNull(PairingUri.parse(url.replace("$hosts&", "")))
        assertEquals(listOf("10.0.0.2"), withHosts(",10.0.0.2")!!.hosts)
    }

    @Test fun secretMustBe16Bytes() {
        // 15 and 17 bytes of 0x11.
        assertNull(PairingUri.parse(url.replace("s=EREREREREREREREREREREQ", "s=ERERERERERERERERERER")))
        assertNull(PairingUri.parse(url.replace("s=EREREREREREREREREREREQ", "s=EREREREREREREREREREREREQ")))
        assertNull(PairingUri.parse(url.replace("s=EREREREREREREREREREREQ", "s=")))
    }

    @Test fun acceptsPrivateAndLinkLocalHosts() {
        for (h in listOf("10.0.0.1", "10.255.255.255", "172.16.0.1", "172.31.255.254", "192.168.0.10",
            "169.254.3.4", "fd12:3456:789a::1", "fc00::1", "fe80::1", "FE80::AbCd",
            "fd00:0:0:0:0:0:0:1", "fd00::192.168.1.1")) {
            assertNotNull(h, withHosts(h))
        }
        assertEquals(listOf("192.168.1.5", "fd00::1"), withHosts("192.168.1.5,fd00::1")!!.hosts)
    }

    private val invalid = listOf("8.8.8.8", "172.32.0.1", "172.15.255.255", "11.0.0.1", "192.169.0.1", "100.64.0.1",
        "127.0.0.1", "0.0.0.0", "255.255.255.255", "::1", "::", "2001:db8::1", "fec0::1",
        "localhost", "mac.local", "example.com", "192.168.1", "192.168.1.256", "192.168.01.1",
        "192.168.1.5.6", "fd00::1::2", "fd00:12345::1", "fd00:0:0:0:0:0:0:0:1", "fe80::1%25en0", "[fd00::1]")

    @Test fun rejectsPublicLoopbackAndNames() {
        for (h in invalid) {
            assertFalse(h, PairingUri.isPrivateLiteral(h))
            assertNull(h, withHosts(h))   // nothing valid left
        }
        assertNull(withHosts(invalid.joinToString(",")))
    }

    @Test fun dropsInvalidHostsFromMixedList() {
        val u = withHosts("8.8.8.8,192.168.1.5,100.101.102.103,mac.local,10.0.0.2,127.0.0.1,fd00::1")!!
        assertEquals(listOf("192.168.1.5", "10.0.0.2", "fd00::1"), u.hosts)
    }

    @Test fun capsHostsAtEight() {
        val twelve = (1..12).map { "10.0.0.$it" }
        assertEquals(twelve.take(8), withHosts(twelve.joinToString(","))!!.hosts)
        // The cap applies after filtering.
        assertEquals(twelve.take(8), withHosts("8.8.8.8,1.1.1.1," + twelve.joinToString(","))!!.hosts)
    }

    @Test fun privateRanges() {
        assertTrue(PairingUri.isPrivateLiteral("192.168.1.5"))
        assertFalse(PairingUri.isPrivateLiteral("mac.local"))
    }
}
