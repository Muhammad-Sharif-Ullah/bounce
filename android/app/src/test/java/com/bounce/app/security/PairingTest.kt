package com.bounce.app.security

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Test

class PairingTest {
    private val mac = ByteArray(32) { it.toByte() }
    private val phone = ByteArray(32) { (it + 32).toByte() }
    private val s = ByteArray(16) { 0x11 }

    private val vMac = ByteArray(32) { 0x01 }
    private val vPhone = ByteArray(32) { 0x02 }
    private val np = ByteArray(16) { 0x03 }
    private val nm = ByteArray(16) { 0x04 }

    /**
     * Shared vector (same constant in the Mac's PairingTests), computed independently with
     * python3 hashlib over "bounce-pair-v2" || 32x01 || 32x02 || 16x03 || 16x04.
     */
    @Test fun code() = assertEquals("809176", Pairing.code(vMac, vPhone, np, nm))

    @Test fun codeDependsOnEveryInput() {
        val base = Pairing.code(vMac, vPhone, np, nm)
        fun flipped(d: ByteArray) = d.copyOf().also { it[0] = (it[0].toInt() xor 0x80).toByte() }
        assertNotEquals(base, Pairing.code(flipped(vMac), vPhone, np, nm))
        assertNotEquals(base, Pairing.code(vMac, flipped(vPhone), np, nm))
        assertNotEquals(base, Pairing.code(vMac, vPhone, flipped(np), nm))
        assertNotEquals(base, Pairing.code(vMac, vPhone, np, flipped(nm)))
    }

    /** Shared vector: base64url(SHA-256(16x03)), the same constant on the Mac. */
    @Test fun commitment() =
        assertEquals("Y5n22GOwj0ZSs0LC4TULTAHikTMtnYTYS1db9ycol9I", Pairing.base64url(Pairing.commitment(np)))

    @Test fun nonceIsSixteenRandomBytes() {
        val a = Pairing.newNonce()
        assertEquals(16, a.size)
        assertFalse(a.contentEquals(Pairing.newNonce()))
    }

    @Test fun proof() = assertEquals(
        "9859f4fb7354b7e5ea3de4c7444b43e6a3738389052995c3d7c4bef956d39282",
        Pairing.hex(Pairing.proof(s, mac, phone)))
    @Test fun prefix() = assertEquals("0001020304050607", Pairing.hexPrefix(mac))
    @Test fun base64url() {
        assertEquals("AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8", Pairing.base64url(mac))
        assertArrayEquals(s, Pairing.fromBase64url("EREREREREREREREREREREQ"))
    }
}
