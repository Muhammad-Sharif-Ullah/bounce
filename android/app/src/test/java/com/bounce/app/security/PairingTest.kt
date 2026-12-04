package com.bounce.app.security

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Test

class PairingTest {
    private val mac = ByteArray(32) { it.toByte() }
    private val phone = ByteArray(32) { (it + 32).toByte() }
    private val s = ByteArray(16) { 0x11 }

    @Test fun code() = assertEquals("268257", Pairing.code(mac, phone))
    @Test fun proof() = assertEquals(
        "9859f4fb7354b7e5ea3de4c7444b43e6a3738389052995c3d7c4bef956d39282",
        Pairing.hex(Pairing.proof(s, mac, phone)))
    @Test fun prefix() = assertEquals("0001020304050607", Pairing.hexPrefix(mac))
    @Test fun base64url() {
        assertEquals("AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8", Pairing.base64url(mac))
        assertArrayEquals(s, Pairing.fromBase64url("EREREREREREREREREREREQ"))
    }
}
