package com.bounce.app.security

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class CodePairingFlowTest {
    private val macFp = ByteArray(32) { 0x01 }
    private val phoneFp = ByteArray(32) { 0x02 }
    private val np = ByteArray(16) { 0x03 }
    private val nm = ByteArray(16) { 0x04 }

    private fun flow() = CodePairingFlow(macFp, phoneFp, "Pixel 8", "abc123", np)

    @Test fun startsCommittedWithCommitOnly() {
        val f = flow()
        assertEquals(CodePairingFlow.State.COMMITTED, f.state)
        val pair = JSONObject(f.pairLine)
        assertEquals("pair", pair.getString("type"))
        assertEquals("Y5n22GOwj0ZSs0LC4TULTAHikTMtnYTYS1db9ycol9I", pair.getString("commit"))
        assertFalse(f.pairLine.contains(Pairing.base64url(np)))
        assertFalse(f.codeShown)
    }

    @Test fun revealOnlyAfterPairCode() {
        val f = flow()
        assertNull("no code before pair_code and reveal", f.onRevealSent())
        val reveal = JSONObject(f.onPairCode(nm)!!)
        assertEquals("pair_nonce", reveal.getString("type"))
        assertEquals("AwMDAwMDAwMDAwMDAwMDAw", reveal.getString("nonce"))
        assertEquals(CodePairingFlow.State.GOT_PAIR_CODE, f.state)
    }

    @Test fun showOnlyAfterReveal() {
        val f = flow()
        f.onPairCode(nm)
        assertFalse("pair_code alone does not show the code", f.codeShown)
        assertEquals("809176", f.onRevealSent())
        assertEquals(CodePairingFlow.State.REVEALED, f.state)
        assertTrue(f.codeShown)
        assertNull("the code is handed out once", f.onRevealSent())
    }

    @Test fun laterPairCodesAreIgnored() {
        val f = flow()
        f.onPairCode(nm)
        assertNull(f.onPairCode(ByteArray(16) { 0x05 }))
        assertEquals("809176", f.onRevealSent())
        assertNull(f.onPairCode(ByteArray(16) { 0x05 }))
        assertEquals(CodePairingFlow.State.REVEALED, f.state)
    }

    @Test fun confirmOnlyAfterShownAndOnce() {
        val f = flow()
        assertNull(f.confirm())
        f.onPairCode(nm)
        assertNull(f.confirm())
        f.onRevealSent()
        val c = JSONObject(f.confirm()!!)
        assertEquals("pair_confirm", c.getString("type"))
        assertTrue(c.getBoolean("ok"))
        assertEquals(CodePairingFlow.State.CONFIRMED, f.state)
        assertTrue(f.confirmed)
        assertNull(f.confirm())
        assertNull(f.onPairCode(nm))
    }

    @Test fun freshNonceByDefault() {
        val a = JSONObject(CodePairingFlow(macFp, phoneFp, "P", "d").pairLine).getString("commit")
        val b = JSONObject(CodePairingFlow(macFp, phoneFp, "P", "d").pairLine).getString("commit")
        assertFalse(a == b)
    }
}
