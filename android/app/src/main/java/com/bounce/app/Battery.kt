package com.bounce.app

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.BatteryManager
import android.provider.Settings
import org.json.JSONObject

/** Battery level and a stable device id, shared by `hello` and `battery` messages. */
object Battery {
    data class Reading(val level: Int, val charging: Boolean)

    fun read(context: Context): Reading? = parse(
        context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
    )

    fun parse(intent: Intent?): Reading? {
        intent ?: return null
        val level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
        val scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, -1)
        if (level < 0 || scale <= 0) return null
        val status = intent.getIntExtra(BatteryManager.EXTRA_STATUS, -1)
        val charging = status == BatteryManager.BATTERY_STATUS_CHARGING ||
            status == BatteryManager.BATTERY_STATUS_FULL
        return Reading(level * 100 / scale, charging)
    }

    fun message(reading: Reading): String = JSONObject()
        .put("v", 2)
        .put("type", "battery")
        .put("battery", reading.level)
        .put("charging", reading.charging)
        .put("ts", System.currentTimeMillis() / 1000.0)
        .toString()

    /** The phone's display name, sent as `device` in `hello` and `pair`. */
    fun deviceName(): String = "${android.os.Build.MANUFACTURER} ${android.os.Build.MODEL}".trim()

    /** ANDROID_ID, sent as `deviceId` in `hello` and `pair`. */
    @SuppressLint("HardwareIds")
    fun deviceId(context: Context): String =
        Settings.Secure.getString(context.contentResolver, Settings.Secure.ANDROID_ID) ?: ""
}
