package com.bounce.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class TrustLossTest {
    private val fpA = "a".repeat(64)
    private val fpB = "b".repeat(64)

    @Test fun oneRefusalIsNotEnough() {
        val t = TrustLoss()
        t.onAttempt(fpA, "Studio", pinMatched = true, established = false)
        assertNull(t.status())
    }

    @Test fun twoRefusalsInARowFromAMatchingMacSayItForgotThisPhone() {
        val t = TrustLoss()
        t.onAttempt(fpA, "Studio", pinMatched = true, established = false)
        t.onAttempt(fpA, "Studio", pinMatched = true, established = false)
        assertEquals("Studio no longer recognises this phone — forget it and pair again", t.status())
    }

    @Test fun unreachableOrWrongCertificateNeitherCountsNorResets() {
        val t = TrustLoss()
        t.onAttempt(fpA, "Studio", pinMatched = true, established = false)
        // Nothing listening, or another Mac's certificate on that host: says nothing about trust.
        t.onAttempt(fpA, "Studio", pinMatched = false, established = false)
        assertNull(t.status())
        t.onAttempt(fpA, "Studio", pinMatched = true, established = false)
        assertEquals("Studio no longer recognises this phone — forget it and pair again", t.status())
    }

    @Test fun aRealLinkClearsIt() {
        val t = TrustLoss()
        repeat(3) { t.onAttempt(fpA, "Studio", pinMatched = true, established = false) }
        t.onAttempt(fpA, "Studio", pinMatched = true, established = true)
        assertNull(t.status())
        // And the count starts over.
        t.onAttempt(fpA, "Studio", pinMatched = true, established = false)
        assertNull(t.status())
    }

    @Test fun aLinkToAnotherMacClearsIt() {
        val t = TrustLoss()
        repeat(2) { t.onAttempt(fpA, "Studio", pinMatched = true, established = false) }
        t.onAttempt(fpB, "Laptop", pinMatched = true, established = true)
        assertNull(t.status())
    }

    @Test fun countsPerMac() {
        val t = TrustLoss()
        t.onAttempt(fpA, "Studio", pinMatched = true, established = false)
        t.onAttempt(fpB, "Laptop", pinMatched = true, established = false)
        assertNull(t.status())
        t.onAttempt(fpB, "Laptop", pinMatched = true, established = false)
        assertEquals("Laptop no longer recognises this phone — forget it and pair again", t.status())
    }

    @Test fun resetForgetsEverything() {
        val t = TrustLoss()
        repeat(2) { t.onAttempt(fpA, "Studio", pinMatched = true, established = false) }
        t.reset()
        assertNull(t.status())
        t.onAttempt(fpA, "Studio", pinMatched = true, established = false)
        assertNull(t.status())
    }
}
