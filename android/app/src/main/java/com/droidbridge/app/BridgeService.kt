package com.droidbridge.app

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager

class BridgeService : Service() {
    companion object {
        const val ACTION_START = "com.droidbridge.app.action.START"
        const val ACTION_STOP = "com.droidbridge.app.action.STOP"
        private const val CHANNEL_ID = "droidbridge"
        private const val NOTIFICATION_ID = 42

        @Volatile
        var instance: BridgeService? = null
            private set

        fun start(context: Context) {
            val intent = Intent(context, BridgeService::class.java).setAction(ACTION_START)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, BridgeService::class.java))
        }
    }

    private lateinit var prefs: Prefs
    private var client: BridgeClient? = null
    private var monitor: CallMonitor? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var watchdog: PendingIntent? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        prefs = Prefs(this)
        createChannel()
        BridgeState.running = true
        BridgeState.status = "Starting…"
        startForegroundCompat(notification("Starting…"))
        acquireLocks()
        scheduleWatchdog()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        return when (intent?.action) {
            ACTION_STOP -> {
                stopBridge()
                START_NOT_STICKY
            }
            else -> {
                startBridge()
                START_STICKY
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        cancelWatchdog()
        releaseLocks()
        NotificationRelayService.sink = null
        monitor?.stop()
        monitor = null
        client?.stop()
        client = null
        BridgeState.running = false
        BridgeState.connected = false
        BridgeState.status = "Stopped"
        stopForeground(STOP_FOREGROUND_REMOVE)
        instance = null
        super.onDestroy()
    }

    fun sendTestAlert() {
        val current = client
        if (current == null) {
            BridgeState.log("Start the bridge before sending a test")
            return
        }
        current.sendTestAlert()
    }

    // MARK: - Bridge lifecycle

    private fun startBridge() {
        if (client != null) return
        BridgeState.running = true
        BridgeState.log("Bridge service started")

        val bridge = BridgeClient(this, prefs, object : BridgeClient.Listener {
            override fun onStatus(text: String, connected: Boolean, host: String, transport: String) {
                BridgeState.status = text
                BridgeState.connected = connected
                BridgeState.host = host
                BridgeState.transport = transport
                updateNotification()
            }

            override fun onLog(line: String) {
                BridgeState.log(line)
                updateNotification()
            }

            override fun onCommand(action: String, key: String?, text: String?, number: String?) {
                val result = runCatching { handleCommand(action, key, text, number) }
                    .getOrElse { it.message ?: "Command failed" }
                val payload = org.json.JSONObject()
                    .put("v", 1)
                    .put("type", "result")
                    .put("action", action)
                    .put("ok", result == null)
                result?.let { payload.put("message", it) }
                client?.send(payload.toString())
                BridgeState.log(
                    if (result == null) "Command $action ok" else "Command $action failed: $result"
                )
            }
        })
        client = bridge
        bridge.start()

        NotificationRelayService.sink = { event ->
            bridge.send(event.json())
            BridgeState.log("Notification ${event.app}: ${event.title}")
        }

        val callMonitor = CallMonitor(this) { event -> bridge.send(event.json()) }
        monitor = callMonitor
        callMonitor.start()
    }

    /// Returns null on success or an error message.
    private fun handleCommand(action: String, key: String?, text: String?, number: String?): String? {
        return when (action) {
            "answer" -> CallController.answer(this)
            "hangup" -> CallController.hangUp(this)
            "dial" -> {
                if (number.isNullOrEmpty()) return "Missing number"
                CallController.dial(this, number)
            }
            "reply" -> {
                if (key.isNullOrEmpty()) return "Missing notification key"
                if (text.isNullOrEmpty()) return "Empty reply"
                NotificationRelayService.reply(this, key, text)
            }
            else -> "Unknown command: $action"
        }
    }

    private fun stopBridge() {
        cancelWatchdog()
        releaseLocks()
        NotificationRelayService.sink = null
        monitor?.stop()
        monitor = null
        client?.stop()
        client = null
        BridgeState.running = false
        BridgeState.connected = false
        BridgeState.status = "Stopped"
        BridgeState.log("Bridge stopped")
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    // Locks keep the socket alive while the screen is off and the device dozes.

    private fun acquireLocks() {
        if (wakeLock == null) {
            val power = getSystemService(PowerManager::class.java)
            wakeLock = power
                ?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "DroidBridge:bridge")
                ?.apply {
                    setReferenceCounted(false)
                    acquire()
                }
        }
        if (wifiLock == null) {
            val wifi = applicationContext.getSystemService(WifiManager::class.java)
            val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                WifiManager.WIFI_MODE_FULL_LOW_LATENCY
            } else {
                @Suppress("DEPRECATION")
                WifiManager.WIFI_MODE_FULL_HIGH_PERF
            }
            wifiLock = wifi
                ?.createWifiLock(mode, "DroidBridge:wifi")
                ?.apply {
                    setReferenceCounted(false)
                    acquire()
                }
        }
    }

    private fun releaseLocks() {
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
        wifiLock?.let { if (it.isHeld) it.release() }
        wifiLock = null
    }

    // Watchdog restarts the bridge if the vendor kills the service.

    private fun scheduleWatchdog() {
        val alarm = getSystemService(AlarmManager::class.java) ?: return
        val intent = Intent(this, WatchdogReceiver::class.java)
        val pending = PendingIntent.getBroadcast(
            this, 0, intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        watchdog = pending
        val interval = 15 * 60 * 1000L
        alarm.setInexactRepeating(
            AlarmManager.RTC_WAKEUP,
            System.currentTimeMillis() + interval,
            interval,
            pending
        )
    }

    private fun cancelWatchdog() {
        val pending = watchdog ?: return
        getSystemService(AlarmManager::class.java)?.cancel(pending)
        watchdog = null
    }

    // MARK: - Notification

    private fun createChannel() {
        val manager = getSystemService(NotificationManager::class.java)
        val channel = NotificationChannel(CHANNEL_ID, "Bridge status", NotificationManager.IMPORTANCE_LOW).apply {
            description = "Shows whether DroidBridge is connected to your Mac"
            setShowBadge(false)
        }
        manager.createNotificationChannel(channel)
    }

    private fun notification(text: String): Notification {
        val contentIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        return Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_phone)
            .setContentTitle("DroidBridge")
            .setContentText(text)
            .setContentIntent(contentIntent)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .build()
    }

    private fun updateNotification() {
        val manager = getSystemService(NotificationManager::class.java)
        manager.notify(NOTIFICATION_ID, notification(BridgeState.status))
    }

    private fun startForegroundCompat(notification: Notification) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }
}
