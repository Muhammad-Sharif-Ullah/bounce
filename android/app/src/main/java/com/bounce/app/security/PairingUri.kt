package com.bounce.app.security

import java.net.URI
import java.net.URLDecoder

data class PairingUri(
    val name: String,
    val hosts: List<String>,
    val port: Int,
    val fingerprint: ByteArray,
    val secret: ByteArray,
) {
    override fun equals(other: Any?): Boolean =
        other is PairingUri && name == other.name && hosts == other.hosts && port == other.port &&
            fingerprint.contentEquals(other.fingerprint) && secret.contentEquals(other.secret)

    override fun hashCode(): Int {
        var r = name.hashCode()
        r = 31 * r + hosts.hashCode()
        r = 31 * r + port
        r = 31 * r + fingerprint.contentHashCode()
        r = 31 * r + secret.contentHashCode()
        return r
    }

    companion object {
        const val MAX_HOSTS = 8
        /** The Mac's single-use pairing secret (PairingSession.swift). */
        const val SECRET_BYTES = 16

        private val V4 = Regex("(0|[1-9][0-9]{0,2})(\\.(0|[1-9][0-9]{0,2})){3}")

        /**
         * True for an IP literal in a private or link-local range: 10/8, 172.16/12, 192.168/16,
         * 169.254/16, fc00::/7, fe80::/10. No `%zone` and no brackets. Parsed by hand, so a name
         * is never looked up.
         */
        fun isPrivateLiteral(host: String): Boolean {
            ipv4(host)?.let { (a, b) ->
                return a == 10 || (a == 172 && b in 16..31) || (a == 192 && b == 168) || (a == 169 && b == 254)
            }
            val bytes = ipv6(host) ?: return false
            val uniqueLocal = (bytes[0] and 0xfe) == 0xfc
            val linkLocal = bytes[0] == 0xfe && (bytes[1] and 0xc0) == 0x80
            return uniqueLocal || linkLocal
        }

        /** Dotted-quad IPv4 (no leading zeros) as four octets, or null. */
        private fun ipv4(s: String): List<Int>? {
            if (!V4.matches(s)) return null
            val parts = s.split(".").map { it.toInt() }
            return if (parts.all { it <= 255 }) parts else null
        }

        /** An IPv6 literal (with optional `::` and IPv4 tail) as 16 octets, or null. */
        private fun ipv6(s: String): List<Int>? {
            if (s.isEmpty() || s.any { !(it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' || it == ':' || it == '.') }) return null
            val halves = s.split("::")
            if (halves.size > 2) return null
            val left = groups(halves[0], allowV4 = halves.size == 1) ?: return null
            val words = if (halves.size == 1) {
                if (left.size != 8) return null
                left
            } else {
                val right = groups(halves[1], allowV4 = true) ?: return null
                if (left.size + right.size > 7) return null
                left + List(8 - left.size - right.size) { 0 } + right
            }
            return words.flatMap { listOf(it shr 8, it and 0xff) }
        }

        private fun groups(part: String, allowV4: Boolean): List<Int>? {
            if (part.isEmpty()) return emptyList()
            val items = part.split(":")
            val out = ArrayList<Int>()
            for ((i, g) in items.withIndex()) {
                if ('.' in g) {
                    if (!allowV4 || i != items.lastIndex) return null
                    val v4 = ipv4(g) ?: return null
                    out += (v4[0] shl 8) or v4[1]
                    out += (v4[2] shl 8) or v4[3]
                } else {
                    if (g.length !in 1..4) return null
                    out += g.toIntOrNull(16) ?: return null
                }
            }
            return out
        }

        fun parse(uri: String): PairingUri? {
            val u = try { URI(uri) } catch (e: Exception) { return null }
            if (u.scheme != "bounce" || u.host != "pair") return null
            val raw = u.rawQuery ?: return null
            val q = HashMap<String, String>()
            for (part in raw.split("&")) {
                val i = part.indexOf('=')
                if (i > 0) q[part.substring(0, i)] = part.substring(i + 1)
            }
            if (q["v"] != "2") return null
            val name = try {
                // Only `n` is percent-encoded; "+" is a literal plus, not a space.
                URLDecoder.decode((q["n"] ?: "").replace("+", "%2B"), "UTF-8")
            } catch (e: Exception) { return null }
            // Only LAN address literals are kept: the phone never resolves names or contacts public
            // hosts from a link that any web page could open. Others are dropped, never contacted.
            val hosts = (q["h"] ?: "").split(",").filter(::isPrivateLiteral).distinct().take(MAX_HOSTS)
            if (hosts.isEmpty()) return null
            val port = q["p"]?.toIntOrNull() ?: return null
            if (port !in 1..65535) return null
            val fp = Pairing.fromBase64url(q["fp"] ?: return null) ?: return null
            if (fp.size != 32) return null
            val s = Pairing.fromBase64url(q["s"] ?: return null) ?: return null
            if (s.size != SECRET_BYTES) return null
            return PairingUri(name, hosts, port, fp, s)
        }
    }
}
