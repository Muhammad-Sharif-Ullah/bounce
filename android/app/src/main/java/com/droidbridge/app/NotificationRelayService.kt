package com.droidbridge.app

import android.app.Notification
import android.app.PendingIntent
import android.app.RemoteInput
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Bundle
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import java.util.concurrent.ConcurrentHashMap

/**
 * Mirrors notifications from other apps (WhatsApp, Messenger, mail, …) to the
 * bridge. Requires the user to grant notification access in system settings.
 */
class NotificationRelayService : NotificationListenerService() {
    companion object {
        /** Set by BridgeService while the bridge is running. */
        @Volatile
        var sink: ((NotificationEvent) -> Unit)? = null

        private val active = ConcurrentHashMap<String, StatusBarNotification>()

        /** Sends a RemoteInput reply to the app that posted the notification. */
        fun reply(context: Context, key: String, text: String): String? {
            if (text.isBlank()) return "Empty reply"
            val sbn = active[key] ?: return "Notification is no longer active"
            val notification = sbn.notification ?: return "Notification unavailable"
            val actions = notification.actions ?: return "This app does not allow replies"
            for (action in actions) {
                val inputs = action.remoteInputs ?: continue
                if (inputs.isEmpty()) continue
                val intent = Intent()
                val results = Bundle()
                for (input in inputs) {
                    results.putCharSequence(input.resultKey, text)
                }
                RemoteInput.addResultsToIntent(inputs, intent, results)
                return try {
                    action.actionIntent.send(context, 0, intent)
                    null
                } catch (error: PendingIntent.CanceledException) {
                    "Reply failed: ${error.message ?: "cancelled"}"
                } catch (error: Exception) {
                    "Reply failed: ${error.message ?: error.javaClass.simpleName}"
                }
            }
            return "This app does not allow replies"
        }
    }

    private val appLabels = HashMap<String, String>()
    private val recent = LinkedHashMap<String, Long>()
    private val ignoredPackages = setOf(
        "android",
        "com.android.dialer",
        "com.google.android.dialer",
        "com.android.server.telecom",
        "com.android.incallui",
        "com.android.phone"
    )

    override fun onNotificationPosted(sbn: StatusBarNotification) {
        active[sbn.key] = sbn
        val sink = sink ?: return
        try {
            val event = buildEvent(sbn) ?: return
            if (isDuplicate(event)) return
            sink(event)
        } catch (_: Exception) {
            // Never let a malformed notification kill the listener.
        }
    }

    override fun onNotificationRemoved(sbn: StatusBarNotification?) {
        sbn?.let { active.remove(it.key) }
    }

    private fun buildEvent(sbn: StatusBarNotification): NotificationEvent? {
        if (sbn.packageName == packageName) return null
        if (sbn.packageName in ignoredPackages) return null
        if (sbn.isOngoing) return null

        val notification = sbn.notification ?: return null
        if (notification.flags and Notification.FLAG_GROUP_SUMMARY != 0) return null
        if (notification.category == Notification.CATEGORY_TRANSPORT) return null

        val extras = notification.extras
        if (extras.containsKey(Notification.EXTRA_MEDIA_SESSION)) return null

        val title = (
            extras.getCharSequence(Notification.EXTRA_CONVERSATION_TITLE)
                ?: extras.getCharSequence(Notification.EXTRA_TITLE)
            )?.toString()?.trim().orEmpty()
        val body = extractBody(extras)
        if (title.isEmpty() && body.isEmpty()) return null

        return NotificationEvent(
            app = appLabel(sbn.packageName),
            packageName = sbn.packageName,
            title = title,
            body = body.take(600),
            key = sbn.key ?: sbn.packageName,
            postedAt = sbn.postTime,
            canReply = notification.actions?.any { !it.remoteInputs.isNullOrEmpty() } == true,
            icon = notificationIcon(notification, sbn.packageName)
        )
    }

    @Suppress("DEPRECATION")
    private fun extractBody(extras: Bundle): String {
        val messages = extras.getParcelableArray(Notification.EXTRA_MESSAGES)
        if (messages != null && messages.isNotEmpty()) {
            val lines = ArrayList<String>()
            for (item in messages) {
                val bundle = item as? Bundle ?: continue
                val text = bundle.getCharSequence("text")?.toString()?.trim().orEmpty()
                if (text.isEmpty()) continue
                val sender = bundle.getCharSequence("sender")?.toString()?.trim().orEmpty()
                lines.add(if (sender.isEmpty()) text else "$sender: $text")
            }
            if (lines.isNotEmpty()) return lines.takeLast(3).joinToString("\n")
        }

        val big = extras.getCharSequence(Notification.EXTRA_BIG_TEXT)?.toString()?.trim().orEmpty()
        if (big.isNotEmpty()) return big
        return extras.getCharSequence(Notification.EXTRA_TEXT)?.toString()?.trim().orEmpty()
    }

    /** Sender avatar when the app provides one, otherwise the app icon. */
    private fun notificationIcon(notification: Notification, pkg: String): String? {
        try {
            Images.fromIcon(this, notification.getLargeIcon())?.let { return it }
            Images.fromIcon(this, notification.getSmallIcon())?.let { return it }
            Images.fromDrawable(packageManager.getApplicationIcon(pkg))?.let { return it }
        } catch (_: Exception) {
            // An unreadable icon must never drop the notification itself.
        }
        return null
    }

    private fun appLabel(pkg: String): String {
        synchronized(appLabels) {
            appLabels[pkg]?.let { return it }
        }
        val label = try {
            val info = packageManager.getApplicationInfo(pkg, 0)
            packageManager.getApplicationLabel(info).toString()
        } catch (_: PackageManager.NameNotFoundException) {
            pkg
        }
        synchronized(appLabels) { appLabels[pkg] = label }
        return label
    }

    private fun isDuplicate(event: NotificationEvent): Boolean {
        val hash = "${event.key}|${event.title.hashCode()}|${event.body.hashCode()}"
        val now = System.currentTimeMillis()
        synchronized(recent) {
            val iterator = recent.entries.iterator()
            while (iterator.hasNext()) {
                if (now - iterator.next().value > 20_000) iterator.remove()
            }
            if (recent.containsKey(hash)) return true
            recent[hash] = now
            while (recent.size > 100) {
                val oldest = recent.entries.firstOrNull() ?: break
                recent.remove(oldest.key)
            }
            return false
        }
    }
}
