package com.droidbridge.app

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** Restarts the bridge after a reboot or an app update. */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action ?: return
        if (action != Intent.ACTION_BOOT_COMPLETED && action != Intent.ACTION_MY_PACKAGE_REPLACED) return
        if (!Prefs(context).autoStart) return
        try {
            BridgeService.start(context)
        } catch (_: Exception) {
            // Some builders block background foreground-service starts; the
            // user can still open the app and tap Start bridge.
        }
    }
}
