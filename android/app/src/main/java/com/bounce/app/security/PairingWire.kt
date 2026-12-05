package com.bounce.app.security

import com.bounce.app.PairedMacs
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.IOException

/**
 * The pairing-connection messages (protocol v2). An untrusted connection may send only `pair`,
 * `pair_nonce` and `pair_confirm`; anything else (hello, ping) makes the Mac close it.
 *
 * Code mode is commit-then-reveal: `pair` carries SHA-256(Np), the Mac answers `pair_code` with
 * its nonce Nm, the phone reveals Np in `pair_nonce`, and only then do both show the code.
 */
object PairingWire {
    /** The Mac drops a connection that sends or receives a longer line. */
    const val MAX_LINE_BYTES = 256 * 1024
    const val REFUSED = "The Mac refused pairing"
    const val BAD_NONCE = "The Mac sent no valid pairing nonce. Update Bounce on the Mac and try again."

    sealed class Reply {
        /** Code mode: the Mac's nonce Nm (16 bytes). The phone reveals Np, then shows the code. */
        class Code(val macNonce: ByteArray) : Reply() {
            override fun equals(other: Any?) = other is Code && macNonce.contentEquals(other.macNonce)
            override fun hashCode() = macNonce.contentHashCode()
            override fun toString() = "Code(${Pairing.base64url(macNonce)})"
        }
        /** The Mac's user clicked Pair. Informational: the phone's user must still confirm. */
        object MacConfirmed : Reply()
        data class Paired(val name: String) : Reply()
        data class Failed(val message: String) : Reply()
    }

    fun pairQr(proof: String, device: String, deviceId: String): String =
        pair("qr", device, deviceId).put("proof", proof).toString()

    /** Code mode `pair`, committing to [phoneNonce] (Np) without revealing it. */
    fun pairCode(device: String, deviceId: String, phoneNonce: ByteArray): String =
        pair("code", device, deviceId).put("commit", Pairing.base64url(Pairing.commitment(phoneNonce))).toString()

    /** Reveals Np; sent once, after `pair_code` and before the code is shown. */
    fun nonce(phoneNonce: ByteArray): String =
        JSONObject().put("v", 2).put("type", "pair_nonce").put("nonce", Pairing.base64url(phoneNonce)).toString()

    fun confirm(ok: Boolean): String =
        JSONObject().put("v", 2).put("type", "pair_confirm").put("ok", ok).toString()

    /** A Mac reply that matters to pairing, or null for anything else. */
    fun parse(line: String): Reply? {
        val o = try { JSONObject(line) } catch (_: Exception) { return null }
        return when (o.optString("type")) {
            "pair_code" -> {
                val nm = Pairing.fromBase64url(o.optString("nonce"))
                if (nm != null && nm.size == Pairing.NONCE_BYTES) Reply.Code(nm) else Reply.Failed(BAD_NONCE)
            }
            "pair_confirm" -> if (o.optBoolean("ok", false)) Reply.MacConfirmed else null
            "paired" -> if (o.optBoolean("ok", false)) Reply.Paired(o.optString("name"))
                else Reply.Failed(o.optString("message").ifBlank { REFUSED })
            else -> null
        }
    }

    /** Shown with a code-pairing failure that looks like a Mac still running Bounce 1.x. */
    const val OLD_MAC_HINT = "Is Bounce on your Mac updated to 2.0?"

    /**
     * The hosts QR pairing contacts, in order: only the QR code's own addresses, never loopback.
     * When adb reverse is off, any app on the phone can listen on 127.0.0.1:8765 and fire a
     * `bounce://pair` link carrying its own fingerprint; trying loopback would let it pose as the
     * Mac. (Code pairing may still try loopback: there the user compares a code.)
     */
    fun qrCandidates(uriHosts: List<String>): List<String> =
        uriHosts.filter { !PairedMacs.isLoopback(it) && !it.startsWith("127.") }.distinct()

    /**
     * [detail] for a failed code pairing, with [OLD_MAC_HINT] added when [oldMacSuspected]: the
     * TLS handshake failed or timed out, or the Mac closed or went silent, before any `pair_code`.
     */
    fun codeFailureDetail(detail: String, oldMacSuspected: Boolean): String = when {
        !oldMacSuspected -> detail
        detail.isEmpty() -> OLD_MAC_HINT
        else -> "$detail\n\n$OLD_MAC_HINT"
    }

    /** USB loopback is never remembered: it is always tried anyway. */
    fun hostsToStore(host: String): List<String> = if (PairedMacs.isLoopback(host)) emptyList() else listOf(host)

    /**
     * After QR pairing: the host that worked (unless loopback) first, then the QR code's other
     * addresses, so the phone has every Wi-Fi address to try later.
     */
    fun qrHostsToStore(used: String, uriHosts: List<String>): List<String> =
        (hostsToStore(used) + uriHosts.filter { !PairedMacs.isLoopback(it) }).distinct()

    private fun pair(mode: String, device: String, deviceId: String): JSONObject =
        JSONObject().put("v", 2).put("type", "pair").put("mode", mode)
            .put("device", device).put("deviceId", deviceId)
}

/**
 * Splits a byte stream into UTF-8 lines (LF or CRLF). Keeps partial input between [feed] calls,
 * so a read that times out loses nothing.
 */
class LineSplitter(private val maxLine: Int = PairingWire.MAX_LINE_BYTES) {
    private val pending = ByteArrayOutputStream()

    /** Feeds `bytes[0 until count]` and returns the lines it completed. Throws past [maxLine]. */
    fun feed(bytes: ByteArray, count: Int): List<String> {
        val lines = ArrayList<String>()
        for (i in 0 until count) {
            val b = bytes[i]
            if (b == '\n'.code.toByte()) {
                var line = pending.toByteArray()
                if (line.isNotEmpty() && line.last() == '\r'.code.toByte()) line = line.copyOf(line.size - 1)
                lines += String(line, Charsets.UTF_8)
                pending.reset()
            } else {
                if (pending.size() >= maxLine) throw IOException("Line longer than $maxLine bytes")
                pending.write(b.toInt())
            }
        }
        return lines
    }
}
