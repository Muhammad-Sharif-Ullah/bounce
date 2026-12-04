package com.bounce.app

/**
 * Notices that a paired Mac no longer trusts this phone (Forget on the Mac, a new Mac identity,
 * a restored backup): its certificate still matches the pin, yet it keeps refusing the link before
 * it is established. Pure; [BounceClient] feeds it one result per attempt, on its own thread.
 */
class TrustLoss(private val threshold: Int = 2) {
    /** Consecutive refusals per Mac fingerprint since the last established link. */
    private val refusals = HashMap<String, Int>()
    private val names = HashMap<String, String>()
    private var lost: String? = null

    /**
     * One attempt to the Mac with [fingerprint]. [pinMatched]: its certificate matched the pin,
     * so the TLS handshake got that far. [established]: the link proved itself. Attempts whose
     * pin never matched (nothing listening, another Mac on that host) change nothing.
     */
    fun onAttempt(fingerprint: String, name: String, pinMatched: Boolean, established: Boolean) {
        if (established) {
            reset()
            return
        }
        if (!pinMatched) return
        val count = (refusals[fingerprint] ?: 0) + 1
        refusals[fingerprint] = count
        names[fingerprint] = name
        if (count >= threshold) lost = fingerprint
    }

    /** The status to show instead of "Searching for Mac…", or null. */
    fun status(): String? = lost?.let { "${names[it]} no longer recognises this phone — forget it and pair again" }

    fun reset() {
        refusals.clear()
        names.clear()
        lost = null
    }
}
