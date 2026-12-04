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
            val hosts = (q["h"] ?: "").split(",").filter { it.isNotEmpty() }
            if (hosts.isEmpty()) return null
            val port = q["p"]?.toIntOrNull() ?: return null
            if (port !in 1..65535) return null
            val fp = Pairing.fromBase64url(q["fp"] ?: return null) ?: return null
            if (fp.size != 32) return null
            val s = Pairing.fromBase64url(q["s"] ?: return null) ?: return null
            return PairingUri(name, hosts, port, fp, s)
        }
    }
}
