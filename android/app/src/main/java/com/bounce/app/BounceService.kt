package com.bounce.app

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
import com.bounce.app.files.TransferManager

class BounceService : Service() {
    companion object {
        const val ACTION_START = "com.bounce.app.action.START"
        const val ACTION_STOP = "com.bounce.app.action.STOP"
        /** From [ShareActivity]: files in clipData, with the read grant. */
        const val ACTION_SEND_FILES = "com.bounce.app.action.SEND_FILES"
        private const val CHANNEL_ID = "bounce"
        private const val NOTIFICATION_ID = 42

        @Volatile
        var instance: BounceService? = null
            private set

        fun start(context: Context) {
            val intent = Intent(context, BounceService::class.java).setAction(ACTION_START)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, BounceService::class.java))
        }

        /** The connected Mac's name, null when not connected. */
        fun connectedMacName(): String? = instance?.client?.connectedMacName()

        /**
         * Restarts the client's candidate loop at once with its backoff reset, after a Mac was
         * paired or forgotten. Does nothing if the bridge is not running. Off the main thread,
         * since closing a TLS socket writes to the network.
         */
        fun reconnect() {
            val client = instance?.client ?: return
            Thread({ client.reconnect() }, "bounce-reconnect").apply {
                isDaemon = true
                start()
            }
        }
    }

    private lateinit var prefs: Prefs
    /** Read by [reconnect] from the pairing thread. */
    @Volatile private var client: BounceClient? = null
    /** File transfers with the connected Mac; null while the bridge is stopped. */
    @Volatile var transfers: TransferManager? = null
        private set
    private var monitor: CallMonitor? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var watchdog: PendingIntent? = null
    private var lastBattery: Battery.Reading? = null
    private val batteryReceiver = object : android.content.BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            val reading = Battery.parse(intent) ?: return
            if (reading == lastBattery) return
            lastBattery = reading
            if (BounceState.connected) client?.send(Battery.message(reading))
        }
    }

    override fun onCreate() {
        super.onCreate()
        instance = this
        prefs = Prefs(this)
        createChannel()
        BounceState.running = true
        BounceState.status = "Starting…"
        startForegroundCompat(notification("Starting…"))
        acquireLocks()
        scheduleWatchdog()
        registerReceiver(batteryReceiver, android.content.IntentFilter(Intent.ACTION_BATTERY_CHANGED))
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        return when (intent?.action) {
            ACTION_STOP -> {
                stopBridge()
                START_NOT_STICKY
            }
            ACTION_SEND_FILES -> {
                startBridge()
                sendFiles(intent)
                START_STICKY
            }
            else -> {
                startBridge()
                START_STICKY
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        runCatching { unregisterReceiver(batteryReceiver) }
        cancelWatchdog()
        releaseLocks()
        NotificationRelayService.sink = null
        monitor?.stop()
        monitor = null
        transfers?.shutdown()
        transfers = null
        client?.stop()
        client = null
        BounceState.running = false
        BounceState.connected = false
        BounceState.status = "Stopped"
        stopForeground(STOP_FOREGROUND_REMOVE)
        instance = null
        super.onDestroy()
    }

    fun sendTestAlert() {
        val current = client
        if (current == null) {
            BounceState.log("Start the bridge before sending a test")
            return
        }
        current.sendTestAlert()
    }

    // MARK: - Bridge lifecycle

    private fun startBridge() {
        if (client != null) return
        BounceState.running = true
        BounceState.log("Bridge service started")

        val bridge = BounceClient(this, prefs, object : BounceClient.Listener {
            override fun onStatus(text: String, connected: Boolean, host: String, transport: String) {
                BounceState.status = text
                BounceState.connected = connected
                BounceState.host = host
                BounceState.transport = transport
                updateNotification()
            }

            override fun onLog(line: String) {
                BounceState.log(line)
                updateNotification()
            }

            override fun onCommand(action: String, key: String?, text: String?, number: String?) {
                val result = runCatching { handleCommand(action, key, text, number) }
                    .getOrElse { it.message ?: "Command failed" }
                val payload = org.json.JSONObject()
                    .put("v", 2)
                    .put("type", "result")
                    .put("action", action)
                    .put("ok", result == null)
                result?.let { payload.put("message", it.take(OutboundQueue.MAX_TEXT)) }
                client?.send(payload.toString())
                BounceState.log(
                    if (result == null) "Command $action ok" else "Command $action failed: $result"
                )
            }

            override fun onFileOffer(message: org.json.JSONObject) {
                BounceState.log("Files offered by the Mac")
                transfers?.onOffer(message)
            }

            override fun onFileCancel(id: String, index: Int) {
                transfers?.cancel(id, index)
            }
        })
        transfers = TransferManager(
            this,
            connect = { bridge.openFileSocket() },
            sendControl = { line, onWritten -> bridge.send(line, onWritten) },
            macName = { bridge.connectedMacName() },
            macFingerprint = { bridge.connectedFingerprint() },
        )
        client = bridge
        bridge.start()

        NotificationRelayService.sink = { event ->
            bridge.send(event.json())
            BounceState.log("Notification ${event.app}: ${event.title}")
        }

        val callMonitor = CallMonitor(this) { event -> bridge.send(event.json()) }
        monitor = callMonitor
        callMonitor.start()
    }

    private fun sendFiles(intent: Intent) {
        val clip = intent.clipData ?: return
        val uris = (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }
        val manager = transfers
        if (manager == null || !BounceState.connected) {
            android.widget.Toast.makeText(this, TransferManager.NOT_CONNECTED, android.widget.Toast.LENGTH_SHORT).show()
            return
        }
        BounceState.log("Sharing ${uris.size} file(s) with the Mac")
        manager.push(uris)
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
        transfers?.shutdown()
        transfers = null
        client?.stop()
        client = null
        BounceState.running = false
        BounceState.connected = false
        BounceState.status = "Stopped"
        BounceState.log("Bridge stopped")
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    // Locks keep the socket alive while the screen is off and the device dozes.

    private fun acquireLocks() {
        if (wakeLock == null) {
            val power = getSystemService(PowerManager::class.java)
            wakeLock = power
                ?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Bounce:bridge")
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
                ?.createWifiLock(mode, "Bounce:wifi")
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
            description = "Shows whether Bounce is connected to your Mac"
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
            .setContentTitle("Bounce")
            .setContentText(text)
            .setContentIntent(contentIntent)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .build()
    }

    private fun updateNotification() {
        val manager = getSystemService(NotificationManager::class.java)
        manager.notify(NOTIFICATION_ID, notification(BounceState.status))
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
