package com.bounce.app.security

import com.bounce.app.PairedMac
import com.bounce.app.PairedMacs
import org.junit.Assert.assertEquals
import org.junit.Test

class PairedMacsTest {
    private var stored = ""
    private var clock = 1000L
    private fun store() = PairedMacs({ stored }, { stored = it }, { clock })

    @Test fun pairedMacsRoundTrip() {
        val macs = store()
        macs.add(PairedMac("aa", "Studio", listOf("10.0.0.2"), 1))
        macs.add(PairedMac("bb", "Air", emptyList(), 2))
        macs.add(PairedMac("aa", "Studio Mac", listOf("10.0.0.3"), 3))
        assertEquals(2, macs.all().size)
        assertEquals("Studio Mac", macs.all().first { it.fingerprint == "aa" }.name)

        clock = 5000L
        macs.touch("aa", "192.168.1.5")
        val aa = macs.all().first { it.fingerprint == "aa" }
        assertEquals(listOf("192.168.1.5", "10.0.0.3"), aa.lastHosts)
        assertEquals(5000L, aa.lastUsed)
        macs.touch("aa", "10.0.0.3")
        assertEquals(listOf("10.0.0.3", "192.168.1.5"), macs.all().first { it.fingerprint == "aa" }.lastHosts)
        macs.touch("aa", "127.0.0.1") // loopback (USB) is never remembered as a Wi-Fi host
        assertEquals(listOf("10.0.0.3", "192.168.1.5"), macs.all().first { it.fingerprint == "aa" }.lastHosts)

        // Persisted through the store, and JSON round-trips.
        assertEquals(macs.all(), store().all())
        assertEquals(macs.all(), PairedMacs.fromJson(macs.toJson()))

        macs.remove("aa")
        assertEquals(listOf("bb"), macs.all().map { it.fingerprint })
        assertEquals(emptyList<PairedMac>(), PairedMacs.fromJson("not json"))
    }

    @Test fun orderPrefersUsbThenLastUsed() {
        val macs = listOf(
            PairedMac("aa", "A", emptyList(), 10),
            PairedMac("bb", "B", emptyList(), 5),
            PairedMac("cc", "C", emptyList(), 30),
        )
        assertEquals(listOf("bb", "cc", "aa"), PairedMacs.order(macs, usbFingerprint = "bb").map { it.fingerprint })
        assertEquals(listOf("cc", "aa", "bb"), PairedMacs.order(macs, usbFingerprint = null).map { it.fingerprint })
    }
}
