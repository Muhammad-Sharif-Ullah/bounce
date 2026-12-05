package com.bounce.app

import android.content.Context
import android.content.SharedPreferences

class Prefs(context: Context) {
    private val sp = context.applicationContext.getSharedPreferences(FILE, Context.MODE_PRIVATE)
    /**
     * Pairing state, kept out of backups and device transfers (res/xml/backup_rules.xml and
     * data_extraction_rules.xml): the phone's TLS key lives in AndroidKeyStore and is never
     * restored, so restored pairings would point at Macs that don't know the new key.
     */
    private val pairing = context.applicationContext.getSharedPreferences(PAIRING_FILE, Context.MODE_PRIVATE)

    init {
        migrate(sp, pairing)
    }

    var host: String
        get() = sp.getString("host", "") ?: ""
        set(value) = sp.edit().putString("host", value.trim()).apply()

    var port: Int
        get() = sp.getInt("port", 8765)
        set(value) = sp.edit().putInt("port", value).apply()

    /** Fingerprint (hex) of the Mac last reached over USB; tried first on loopback. */
    var usbFingerprint: String
        get() = pairing.getString(KEY_USB, "") ?: ""
        set(value) = pairing.edit().putString(KEY_USB, value).apply()

    /** Paired Macs as JSON, see [PairedMacs]. Written synchronously so pairing survives a crash. */
    fun pairedMacs(): PairedMacs = PairedMacs(
        load = { pairing.getString(KEY_MACS, "") ?: "" },
        save = { pairing.edit().putString(KEY_MACS, it).commit() },
    )

    var autoStart: Boolean
        get() = sp.getBoolean("auto_start", true)
        set(value) = sp.edit().putBoolean("auto_start", value).apply()

    companion object {
        /** Settings; backed up. */
        const val FILE = "bounce"
        /** Paired Macs and the USB fingerprint; excluded from backup (see the XML rules). */
        const val PAIRING_FILE = "bounce_pairing"
        private const val KEY_MACS = "paired_macs"
        private const val KEY_USB = "usb_fingerprint"

        /** Earlier 2.0 builds kept the pairing keys in [FILE]: move them once. */
        private fun migrate(from: SharedPreferences, to: SharedPreferences) {
            if (!from.contains(KEY_MACS) && !from.contains(KEY_USB)) return
            val edit = to.edit()
            if (!to.contains(KEY_MACS)) from.getString(KEY_MACS, null)?.let { edit.putString(KEY_MACS, it) }
            if (!to.contains(KEY_USB)) from.getString(KEY_USB, null)?.let { edit.putString(KEY_USB, it) }
            edit.commit()
            from.edit().remove(KEY_MACS).remove(KEY_USB).commit()
        }
    }
}
