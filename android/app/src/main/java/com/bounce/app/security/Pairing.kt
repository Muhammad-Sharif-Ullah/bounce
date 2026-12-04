package com.bounce.app.security

import java.security.MessageDigest
import java.util.Base64
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

object Pairing {
    fun fingerprint(certificateDER: ByteArray): ByteArray =
        MessageDigest.getInstance("SHA-256").digest(certificateDER)

    /** 6-digit confirmation code; identical to the Mac side. */
    fun code(macFingerprint: ByteArray, phoneFingerprint: ByteArray): String {
        val d = MessageDigest.getInstance("SHA-256")
            .digest("bounce-pair".toByteArray(Charsets.UTF_8) + macFingerprint + phoneFingerprint)
        val n = ((d[0].toLong() and 0xff) shl 24) or ((d[1].toLong() and 0xff) shl 16) or
            ((d[2].toLong() and 0xff) shl 8) or (d[3].toLong() and 0xff)
        return String.format(java.util.Locale.ROOT, "%06d", n % 1_000_000L)
    }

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
