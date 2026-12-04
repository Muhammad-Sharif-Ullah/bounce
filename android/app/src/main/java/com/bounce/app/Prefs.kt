package com.bounce.app

import android.content.Context

class Prefs(context: Context) {
    private val sp = context.applicationContext.getSharedPreferences("bounce", Context.MODE_PRIVATE)

    var host: String
        get() = sp.getString("host", "") ?: ""
        set(value) = sp.edit().putString("host", value.trim()).apply()

    var port: Int
        get() = sp.getInt("port", 8765)
        set(value) = sp.edit().putInt("port", value).apply()

    /** Fingerprint (hex) of the Mac last reached over USB; tried first on loopback. */
    var usbFingerprint: String
        get() = sp.getString("usb_fingerprint", "") ?: ""
        set(value) = sp.edit().putString("usb_fingerprint", value).apply()

    /** Paired Macs as JSON, see [PairedMacs]. Written synchronously so pairing survives a crash. */
    fun pairedMacs(): PairedMacs = PairedMacs(
        load = { sp.getString("paired_macs", "") ?: "" },
        save = { sp.edit().putString("paired_macs", it).commit() },
    )

    var autoStart: Boolean
        get() = sp.getBoolean("auto_start", true)
        set(value) = sp.edit().putBoolean("auto_start", value).apply()
}
