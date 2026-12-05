package com.bounce.app

import org.json.JSONArray
import org.json.JSONObject

/** A Mac this phone has paired with. [fingerprint] is lowercase hex SHA-256 of its certificate DER. */
data class PairedMac(
    val fingerprint: String,
    val name: String,
    val lastHosts: List<String>,
    val lastUsed: Long,
)

/**
 * Paired Macs, persisted as JSON through [load]/[save] (SharedPreferences in the app,
 * see [Prefs.pairedMacs]). Kept free of android.* so it runs in JVM unit tests.
 */
class PairedMacs(
    private val load: () -> String,
    private val save: (String) -> Unit,
    private val now: () -> Long = System::currentTimeMillis,
) {
    fun all(): List<PairedMac> = synchronized(LOCK) { fromJson(load()) }

    /** Adds [mac], replacing any entry with the same fingerprint. */
    fun add(mac: PairedMac) = synchronized(LOCK) {
        val fp = mac.fingerprint.lowercase()
        write(all().filter { it.fingerprint != fp } + mac.copy(fingerprint = fp))
    }

    fun remove(fingerprint: String) = synchronized(LOCK) {
        val fp = fingerprint.lowercase()
        write(all().filter { it.fingerprint != fp })
    }

    /** Marks a successful connection: bumps lastUsed and moves [host] to the front of lastHosts. */
    fun touch(fingerprint: String, host: String) = synchronized(LOCK) {
        val fp = fingerprint.lowercase()
        write(all().map { mac ->
            if (mac.fingerprint != fp) return@map mac
            val hosts = if (isLoopback(host)) mac.lastHosts
            else (listOf(host) + mac.lastHosts.filter { it != host }).take(MAX_HOSTS)
            mac.copy(lastHosts = hosts, lastUsed = now())
        })
    }

    fun toJson(): String = toJson(all())

    private fun write(macs: List<PairedMac>) = save(toJson(macs))

    companion object {
        private const val MAX_HOSTS = 4
        /** Shared by every instance: they all read and write the same stored list. */
        private val LOCK = Any()

        /** The Mac last reached over USB first, then most recently used first. */
        fun order(macs: List<PairedMac>, usbFingerprint: String?): List<PairedMac> {
            val byRecent = macs.sortedByDescending { it.lastUsed }
            val usb = byRecent.filter { it.fingerprint == usbFingerprint }
            return usb + byRecent.filter { it.fingerprint != usbFingerprint }
        }

        fun toJson(macs: List<PairedMac>): String {
            val array = JSONArray()
            for (mac in macs) {
                array.put(JSONObject()
                    .put("fingerprint", mac.fingerprint)
                    .put("name", mac.name)
                    .put("lastHosts", JSONArray(mac.lastHosts))
                    .put("lastUsed", mac.lastUsed))
            }
            return array.toString()
        }

        /** Unreadable or empty input yields no Macs; malformed entries are skipped. */
        fun fromJson(json: String): List<PairedMac> {
            val array = try { JSONArray(json) } catch (_: Exception) { return emptyList() }
            val out = ArrayList<PairedMac>()
            for (i in 0 until array.length()) {
                val o = array.optJSONObject(i) ?: continue
                val fp = o.optString("fingerprint").lowercase()
                if (fp.isEmpty()) continue
                val hosts = o.optJSONArray("lastHosts")
                out += PairedMac(
                    fingerprint = fp,
                    name = o.optString("name"),
                    lastHosts = (0 until (hosts?.length() ?: 0)).mapNotNull { hosts?.optString(it)?.takeIf(String::isNotEmpty) },
                    lastUsed = o.optLong("lastUsed"),
                )
            }
            return out
        }

        fun isLoopback(host: String): Boolean =
            host == "127.0.0.1" || host == "localhost" || host == "::1"
    }
}
