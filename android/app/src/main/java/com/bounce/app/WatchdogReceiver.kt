package com.bounce.app

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** Restarts the bridge if the service was killed while the screen was off. */
class WatchdogReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        if (BounceState.running) return
        if (!Prefs(context).autoStart) return
        try {
            BounceService.start(context)
        } catch (_: Exception) {
            // Background start blocked; the next alarm or app launch retries.
        }
    }
}
