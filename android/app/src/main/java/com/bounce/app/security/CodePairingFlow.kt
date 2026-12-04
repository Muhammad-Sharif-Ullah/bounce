package com.bounce.app.security

/**
 * The phone's side of code pairing as a pure state machine (no I/O), so its ordering rules are
 * testable on the JVM:
 *
 *   COMMITTED ── pair_code(Nm) ──▶ GOT_PAIR_CODE ── reveal sent ──▶ REVEALED ── user Pair ──▶ CONFIRMED
 *
 * - [pairLine] commits to Np without revealing it.
 * - [onPairCode] hands out the `pair_nonce` line once, only in COMMITTED; later `pair_code`
 *   messages are ignored (null).
 * - [onRevealSent] hands out the code once, only after the reveal; the caller must have written
 *   the `pair_nonce` line first.
 * - [confirm] hands out `pair_confirm ok:true` once, only after the code was shown.
 *
 * Not thread-safe: one pairing thread drives it.
 */
class CodePairingFlow(
    private val macFingerprint: ByteArray,
    private val phoneFingerprint: ByteArray,
    device: String,
    deviceId: String,
    private val phoneNonce: ByteArray = Pairing.newNonce(),
) {
    enum class State { COMMITTED, GOT_PAIR_CODE, REVEALED, CONFIRMED }

    var state = State.COMMITTED
        private set

    private var macNonce: ByteArray? = null

    /** The first line to send: `pair` with the commitment to Np. */
    val pairLine: String = PairingWire.pairCode(device, deviceId, phoneNonce)

    /** True once the code may be (and has been handed out to be) shown. */
    val codeShown: Boolean get() = state == State.REVEALED || state == State.CONFIRMED

    val confirmed: Boolean get() = state == State.CONFIRMED

    /** The Mac's nonce arrived. Returns the `pair_nonce` line to send, or null to ignore. */
    fun onPairCode(nm: ByteArray): String? {
        if (state != State.COMMITTED) return null
        macNonce = nm.copyOf()
        state = State.GOT_PAIR_CODE
        return PairingWire.nonce(phoneNonce)
    }

    /** The `pair_nonce` line was written. Returns the code to show, once; otherwise null. */
    fun onRevealSent(): String? {
        if (state != State.GOT_PAIR_CODE) return null
        val nm = macNonce ?: return null
        state = State.REVEALED
        return Pairing.code(macFingerprint, phoneFingerprint, phoneNonce, nm)
    }

    /** The user tapped Pair. Returns the `pair_confirm ok:true` line, once; otherwise null. */
    fun confirm(): String? {
        if (state != State.REVEALED) return null
        state = State.CONFIRMED
        return PairingWire.confirm(true)
    }
}
