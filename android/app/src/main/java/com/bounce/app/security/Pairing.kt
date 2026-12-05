package com.bounce.app.security

import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

object Pairing {
    fun fingerprint(certificateDER: ByteArray): ByteArray =
        MessageDigest.getInstance("SHA-256").digest(certificateDER)

    /** Size in bytes of the code-pairing nonces Np (phone) and Nm (Mac). */
    const val NONCE_BYTES = 16

    private val random = SecureRandom()

    /**
     * 6-digit confirmation code, identical to the Mac side: BE UInt32 of the first 4 bytes of
     * SHA-256("bounce-pair-v2" ‖ macFp ‖ phoneFp ‖ Np ‖ Nm) mod 1e6, zero-padded.
     *
     * The phone commits to Np before it sees Nm, and the Mac sends Nm only after both TLS
     * identities are fixed, so a man in the middle cannot grind a certificate to match codes.
     */
    fun code(macFingerprint: ByteArray, phoneFingerprint: ByteArray, phoneNonce: ByteArray, macNonce: ByteArray): String {
        val d = MessageDigest.getInstance("SHA-256")
            .digest("bounce-pair-v2".toByteArray(Charsets.UTF_8) + macFingerprint + phoneFingerprint + phoneNonce + macNonce)
        val n = ((d[0].toLong() and 0xff) shl 24) or ((d[1].toLong() and 0xff) shl 16) or
            ((d[2].toLong() and 0xff) shl 8) or (d[3].toLong() and 0xff)
        return String.format(java.util.Locale.ROOT, "%06d", n % 1_000_000L)
    }

    /** The phone's commitment to its nonce: SHA-256(Np). */
    fun commitment(nonce: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(nonce)

    /** [NONCE_BYTES] fresh random bytes from SecureRandom. */
    fun newNonce(): ByteArray = ByteArray(NONCE_BYTES).also { random.nextBytes(it) }

    fun proof(secret: ByteArray, macFingerprint: ByteArray, phoneFingerprint: ByteArray): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(secret, "HmacSHA256"))
        return mac.doFinal(macFingerprint + phoneFingerprint)
    }

    fun hexPrefix(fp: ByteArray): String = hex(fp.copyOf(minOf(8, fp.size)))

    fun hex(d: ByteArray): String = d.joinToString("") { String.format(java.util.Locale.ROOT, "%02x", it) }

    fun base64url(d: ByteArray): String = Base64.getUrlEncoder().withoutPadding().encodeToString(d)

    fun fromBase64url(s: String): ByteArray? = try {
        Base64.getUrlDecoder().decode(s)
    } catch (e: IllegalArgumentException) {
        null
    }
}
