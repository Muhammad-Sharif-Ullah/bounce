package com.bounce.app.files

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.util.Log
import android.widget.Toast
import com.bounce.app.BounceService
import org.json.JSONObject
import java.io.InputStream
import java.net.Socket
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import javax.net.ssl.SSLSocket

/**
 * File transfers with the connected Mac (spec "File sharing"): each file on its own pinned TLS
 * connection from [connect], at most 3 at a time, wire logic in [PushProtocol] / [FetchProtocol].
 *
 * - [push]: share-sheet files to the Mac, one batch (random UUID id, index = position).
 * - [onOffer]: a Mac `file_offer`; every file is fetched once into [MediaStoreSink].
 * - [cancel]: the Mac's `file_cancel`; [cancelBatch]: the user's Cancel (tells the Mac).
 *
 * All networking and disk I/O runs on the pool; every socket is closed on every exit path.
 */
class TransferManager(
    context: Context,
    private val connect: () -> SSLSocket?,
    /**
     * Sends a line on the control connection (for `file_cancel`); the callback, if given, runs
     * once the line was written (maybe never: there is a fallback).
     */
    private val sendControl: (String, (() -> Unit)?) -> Unit = { _, _ -> },
    /** The connected Mac's name, for notifications. */
    private val macName: () -> String? = { null },
    /** The connected Mac's fingerprint (lowercase hex); a batch stays bound to the one it started with. */
    private val macFingerprint: () -> String? = { null },
) {
    private val context = context.applicationContext
    private val pool: ExecutorService = Executors.newFixedThreadPool(PARALLEL) { r ->
        Thread(r, "bounce-file").apply { isDaemon = true }
    }
    /** Socket closes never run on main or the client's reader thread (TLS close writes). */
    private val closer: ExecutorService = Executors.newSingleThreadExecutor { r ->
        Thread(r, "bounce-file-closer").apply { isDaemon = true }
    }
    private val scheduler = Executors.newSingleThreadScheduledExecutor { r ->
        Thread(r, "bounce-file-timer").apply { isDaemon = true }
    }
    private val sequencer = CancelSequencer(scheduler, CANCEL_FALLBACK_MS)
    private val main = Handler(Looper.getMainLooper())
    private val notifier = Notifier(this.context)
    private val batches = ConcurrentHashMap<String, Batch>()

    private class Item(val batch: Batch, val index: Int, @Volatile var name: String, @Volatile var size: Long,
                       val mime: String, val source: Uri?) {
        val cancel = Cancellation()
        @Volatile var bytes = 0L
        @Volatile var outcome: Outcome? = null
        @Volatile var byMac = false
        @Volatile var saved: Uri? = null
        /** A file connection was opened (the Mac knows about this file). */
        @Volatile var connected = false
    }

    private class Batch(val id: String, val push: Boolean, val mac: String, val notificationId: Int,
                        val fingerprint: String?) {
        /** Serialises this batch's notifications; [closed] once the result is posted. */
        val notifyLock = Any()
        var closed = false
        val items = ArrayList<Item>()
        @Volatile var lastNotified = 0L
        @Volatile var cancelSent = false
        @Volatile var toasted = false
        val finished get() = items.all { it.outcome != null }
    }

    init {
        val started = System.currentTimeMillis()
        pool.execute {
            runCatching { MediaStoreSink.sweepStaleParts(this.context, started) }
            runCatching { MediaStoreSink.sweepPending(this.context, started) }
        }
    }

    // MARK: - Phone → Mac

    /** Sends [uris] (content:// only) to the connected Mac as one batch. */
    fun push(uris: List<Uri>) {
        val files = uris.filter { it.scheme == "content" }
        if (files.isEmpty()) return
        val batch = Batch(UUID.randomUUID().toString(), push = true, mac = macLabel(), notificationId = nextId(),
            fingerprint = macFingerprint())
        files.forEachIndexed { i, uri ->
            batch.items += Item(batch, i, "file", -1, "application/octet-stream", uri)
        }
        batches[batch.id] = batch
        notifier.progress(batch)
        for (item in batch.items) pool.execute { runItem(item) { pushItem(item) } }
    }

    private fun pushItem(item: Item): Outcome {
        val uri = item.source ?: return Outcome.Failed("Cannot read file")
        val resolver = context.contentResolver
        val mime = resolver.getType(uri) ?: FetchProtocol.DEFAULT_MIME
        var size = -1L
        resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
            if (c.moveToFirst()) {
                val n = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (n >= 0 && !c.isNull(n)) item.name = c.getString(n).ifBlank { "file" }
                val s = c.getColumnIndex(OpenableColumns.SIZE)
                if (s >= 0 && !c.isNull(s)) size = c.getLong(s)
            }
        }
        // Unknown size: count it by reading the content once (the push must announce exact size).
        if (size < 0) size = resolver.openInputStream(uri)?.use { count(it, item.cancel) } ?: -1
        if (item.cancel.isCancelled) return Outcome.Cancelled
        if (size < 0) return Outcome.Failed("Cannot read file")
        item.size = size
        val protocol = PushProtocol(item.batch.id, item.index, item.name, size, mime)
        return withSocket(item) { socket ->
            val source = resolver.openInputStream(uri) ?: return@withSocket Outcome.Failed("Cannot read file")
            source.use {
                protocol.run(socket.getInputStream(), socket.getOutputStream(), it, item.cancel,
                    setReadTimeout = { ms -> socket.soTimeout = ms },
                    progress = { n -> progress(item, n) })
            }
        }
    }

    private fun displayName(uri: Uri): String? = runCatching {
        context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
            if (c.moveToFirst() && !c.isNull(0)) c.getString(0) else null
        }
    }.getOrNull()

    private fun count(input: InputStream, cancel: Cancellation): Long {
        val buf = ByteArray(Wire.CHUNK_BYTES)
        var total = 0L
        while (!cancel.isCancelled) {
            val n = input.read(buf)
            if (n < 0) return total
            total += n
        }
        return -1
    }

    // MARK: - Mac → phone

    /** A `file_offer` from the connected Mac: fetch every file (auto-accepted from a paired Mac). */
    fun onOffer(json: JSONObject) {
        val offer = FetchProtocol.parseOffer(json) ?: return
        if (offer.files.isEmpty() || batches.containsKey(offer.id)) return
        val batch = Batch(offer.id, push = false, mac = macLabel(), notificationId = nextId(),
            fingerprint = macFingerprint())
        for (f in offer.files) batch.items += Item(batch, f.index, f.name, f.size, f.mime, null)
        batches[batch.id] = batch
        notifier.progress(batch)
        for (item in batch.items) pool.execute { runItem(item) { fetchItem(item) } }
    }

    private fun fetchItem(item: Item): Outcome {
        if (MediaStoreSink.needsPermission(context)) StoragePermission.request(context)
        if (item.cancel.isCancelled) return Outcome.Cancelled
        val protocol = FetchProtocol(item.batch.id, item.index)
        val sink = object : FetchSink {
            var pending: Uri? = null
            override fun open(size: Long): java.io.OutputStream {
                item.size = size   // file_data.size wins over the offer
                val (uri, out) = MediaStoreSink.open(context, item.name, item.mime, size)
                pending = uri
                return out
            }
            override fun commit() {
                val saved = MediaStoreSink.commit(context, pending ?: throw IllegalStateException())
                item.saved = saved
                saved?.let { displayName(it) }?.let { item.name = it }   // e.g. "name (1).ext"
            }
            override fun discard() {
                pending?.let { MediaStoreSink.discard(context, it) }
            }
        }
        return withSocket(item) { socket ->
            protocol.run(socket.getInputStream(), socket.getOutputStream(), sink, item.cancel,
                setReadTimeout = { ms -> socket.soTimeout = ms },
                progress = { n -> progress(item, n) })
        }
    }

    // MARK: - Cancel

    /** The Mac's `file_cancel`: stop that file without telling the Mac back. */
    fun cancel(id: String, index: Int) {
        val item = batches[id]?.items?.firstOrNull { it.index == index } ?: return
        if (item.outcome != null) return
        item.byMac = true
        item.cancel.cancel()
    }

    /**
     * The user's Cancel on a batch: every file stops at its next check at once, but the file
     * sockets close only after `file_cancel{id}` was written to the Mac (or after a fallback),
     * so the Mac records the files as cancelled rather than failed.
     */
    fun cancelBatch(id: String) {
        val batch = batches[id] ?: return
        synchronized(batch) {
            if (batch.cancelSent) return
            batch.cancelSent = true
        }
        for (item in batch.items) item.cancel.mark()
        sequencer.run(
            send = { onWritten -> sendControl(Wire.cancelLine(id, null), onWritten) },
            close = { for (item in batch.items) item.cancel.cancel() },
        )
    }

    /**
     * Stops everything (bridge stopped): no point waiting for the control link, which is going
     * down too. Queued files still run, see they are cancelled and finish their notifications.
     */
    fun shutdown() {
        for (batch in batches.values) {
            batch.cancelSent = true
            for (item in batch.items) item.cancel.cancel()
        }
        pool.shutdown()
        closer.shutdown()
        scheduler.shutdown()
    }

    // MARK: - Running one file

    /** Opens a pinned socket to the connected Mac, runs [body], always closes the socket. */
    private fun withSocket(item: Item, body: (SSLSocket) -> Outcome): Outcome {
        if (item.cancel.isCancelled) return Outcome.Cancelled
        val expected = item.batch.fingerprint ?: return Outcome.Failed(NOT_CONNECTED)
        if (macFingerprint() != expected) return Outcome.Failed(MAC_CHANGED)
        val socket = try {
            connect()
        } catch (e: Exception) {
            Log.w(TAG, "File connection failed: ${e.javaClass.simpleName}")
            return Outcome.Failed("Couldn't reach your Mac")
        } ?: return Outcome.Failed(NOT_CONNECTED)
        try {
            // Pinning already matched the link's Mac; this catches a link that moved meanwhile.
            if (peerFingerprint(socket) != expected) return Outcome.Failed(MAC_CHANGED)
            item.connected = true
            item.cancel.onCancel { closer.execute { closeQuietly(socket) } }
            socket.soTimeout = PushProtocol.IDLE_TIMEOUT_MS
            return body(socket)
        } finally {
            // A user cancel closes only after file_cancel reached the Mac (see cancelBatch).
            if (item.cancel.isCancelled) item.cancel.awaitFired(CANCEL_FALLBACK_MS + 1_000)
            closeQuietly(socket)
        }
    }

    private fun runItem(item: Item, work: () -> Outcome) {
        var outcome = try {
            if (item.cancel.isCancelled) Outcome.Cancelled else work()
        } catch (e: Exception) {
            Log.w(TAG, "Transfer failed: ${e.javaClass.simpleName}")
            if (item.cancel.isCancelled) Outcome.Cancelled else Outcome.Failed(Wire.userMessage(e))
        }
        // The Mac cancels by closing first and sending file_cancel after: give it a moment.
        if (outcome is Outcome.Failed && outcome.lost && item.cancel.await(LATE_CANCEL_MS)) outcome = Outcome.Cancelled
        if (outcome is Outcome.Failed && item.cancel.isCancelled) outcome = Outcome.Cancelled
        // An offered file we never reached would stay queued on the Mac until it expires.
        if (!item.batch.push && !item.connected && outcome !is Outcome.Done && !item.byMac && !item.batch.cancelSent) {
            sendControl(Wire.cancelLine(item.batch.id, item.index), null)
        }
        finish(item, outcome)
    }

    private fun finish(item: Item, outcome: Outcome) {
        val batch = item.batch
        synchronized(batch) {
            if (item.outcome != null) return
            item.outcome = outcome
        }
        if (outcome is Outcome.Done) item.bytes = item.size
        if (outcome is Outcome.Failed && outcome.message == NOT_CONNECTED && !batch.toasted) {
            batch.toasted = true
            toast(NOT_CONNECTED)
        }
        if (!batch.push && outcome is Outcome.Done) notifier.received(item.name, item.mime, item.saved, batch.mac)
        val done = synchronized(batch) { batch.finished }
        if (done) {
            batches.remove(batch.id)
            notifier.finished(batch)
        } else {
            notifier.progress(batch)
        }
    }

    private fun progress(item: Item, bytes: Long) {
        item.bytes = bytes
        val batch = item.batch
        val now = System.currentTimeMillis()
        if (now - batch.lastNotified < NOTIFY_INTERVAL_MS) return
        batch.lastNotified = now
        notifier.progress(batch)
    }

    private fun macLabel() = macName()?.takeIf { it.isNotBlank() } ?: "your Mac"

    private fun toast(text: String) = main.post { Toast.makeText(context, text, Toast.LENGTH_SHORT).show() }

    private fun peerFingerprint(socket: SSLSocket): String? = runCatching {
        val leaf = socket.session.peerCertificates.first().encoded
        java.security.MessageDigest.getInstance("SHA-256").digest(leaf)
            .joinToString("") { "%02x".format(it.toInt() and 0xff) }
    }.getOrNull()

    private fun closeQuietly(socket: Socket) {
        try { socket.close() } catch (_: Exception) {}
    }

    // MARK: - Notifications

    /** One progress notification per batch (with Cancel), then a result. Nothing opens by itself. */
    private class Notifier(private val context: Context) {
        private val manager = context.getSystemService(NotificationManager::class.java)

        init {
            // A channel has one importance: progress is silent (low), results alert (default).
            manager.createNotificationChannel(NotificationChannel(PROGRESS_CHANNEL, "File transfer progress",
                NotificationManager.IMPORTANCE_LOW).apply { setShowBadge(false) })
            manager.createNotificationChannel(NotificationChannel(RESULT_CHANNEL, "File transfers",
                NotificationManager.IMPORTANCE_DEFAULT))
        }

        fun progress(batch: Batch): Unit = synchronized(batch.notifyLock) {
            // A late progress update must never re-post the ongoing notification after the result.
            if (batch.closed) return
            val (total, done, count, finished) = synchronized(batch) {
                Quad(batch.items.sumOf { maxOf(it.size, 0) }, batch.items.sumOf { it.bytes },
                    batch.items.size, batch.items.count { it.outcome != null })
            }
            val title = if (batch.push) "Sending ${files(count)} to ${batch.mac}" else "Receiving ${files(count)} from ${batch.mac}"
            val cancel = PendingIntent.getBroadcast(context, batch.notificationId,
                Intent(context, CancelReceiver::class.java).putExtra(EXTRA_BATCH, batch.id),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
            val permille = if (total > 0) (done * 1000 / total).toInt().coerceIn(0, 1000) else 0
            val n = Notification.Builder(context, PROGRESS_CHANNEL)
                .setSmallIcon(if (batch.push) android.R.drawable.stat_sys_upload else android.R.drawable.stat_sys_download)
                .setContentTitle(title)
                .setContentText("$finished of $count done")
                .setProgress(1000, permille, total <= 0)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .addAction(Notification.Action.Builder(null, "Cancel", cancel).build())
                .build()
            notify(batch.notificationId, n)
        }

        fun finished(batch: Batch): Unit = synchronized(batch.notifyLock) {
            if (batch.closed) return
            batch.closed = true
            val items = synchronized(batch) { batch.items.toList() }
            val ok = items.count { it.outcome is Outcome.Done }
            val cancelled = items.count { it.outcome == Outcome.Cancelled }
            val byMac = items.any { it.outcome == Outcome.Cancelled && it.byMac }
            val failure = items.firstNotNullOfOrNull { (it.outcome as? Outcome.Failed)?.message }?.let(Wire::macText)
            if (!batch.push && ok == items.size) {
                // Each received file already has its own notification.
                manager.cancel(batch.notificationId)
                return
            }
            val title = when {
                batch.push && ok == items.size -> "Sent ${files(ok)} to ${batch.mac}"
                batch.push -> "Sent $ok of ${files(items.size)} to ${batch.mac}"
                else -> "Received $ok of ${files(items.size)} from ${batch.mac}"
            }
            val text = when {
                failure != null -> failure
                cancelled > 0 -> if (byMac) "Cancelled on ${batch.mac}" else "Cancelled"
                else -> null
            }
            val b = Notification.Builder(context, RESULT_CHANNEL)
                .setSmallIcon(if (batch.push) android.R.drawable.stat_sys_upload_done else android.R.drawable.stat_sys_download_done)
                .setContentTitle(title)
                .setAutoCancel(true)
            text?.let { b.setContentText(it) }
            notify(batch.notificationId, b.build())
        }

        /** "Received <name>"; tapping opens it with ACTION_VIEW and a read grant. */
        fun received(name: String, mime: String, uri: Uri?, mac: String) {
            val id = nextId()
            val b = Notification.Builder(context, RESULT_CHANNEL)
                .setSmallIcon(android.R.drawable.stat_sys_download_done)
                .setContentTitle("Received $name")
                .setContentText("From $mac · Download/Bounce")
                .setAutoCancel(true)
            if (uri != null && uri.scheme == "content") {
                val view = Intent(Intent.ACTION_VIEW).setDataAndType(uri, mime)
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
                b.setContentIntent(PendingIntent.getActivity(context, id, view,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
            }
            notify(id, b.build())
        }

        private fun notify(id: Int, n: Notification) {
            try {
                manager.notify(id, n)
            } catch (e: SecurityException) {
                Log.w(TAG, "Cannot post notification: ${e.message}")   // POST_NOTIFICATIONS denied
            }
        }

        private fun files(n: Int) = if (n == 1) "1 file" else "$n files"

        private data class Quad(val total: Long, val done: Long, val count: Int, val finished: Int)
    }

    /** The Cancel action of a progress notification. */
    class CancelReceiver : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            val id = intent.getStringExtra(EXTRA_BATCH) ?: return
            BounceService.instance?.transfers?.cancelBatch(id)
        }
    }

    /**
     * API 26–28 only: asks for WRITE_EXTERNAL_STORAGE when the first fetch needs it. Every
     * fetch waiting at the same time shares one request; nothing is asked on API 29+.
     */
    object StoragePermission {
        private var pending: CountDownLatch? = null

        /** Blocks a pool thread (never main) until the user answers or [WAIT_MS] passes. */
        fun request(context: Context) {
            val latch = synchronized(this) {
                pending ?: CountDownLatch(1).also { latch ->
                    pending = latch
                    // No background-activity-start limits before API 29, the only place this runs.
                    context.startActivity(Intent(context, StoragePermissionActivity::class.java)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                }
            }
            latch.await(WAIT_MS, TimeUnit.MILLISECONDS)
            synchronized(this) { if (pending === latch) pending = null }
        }

        internal fun answered() {
            synchronized(this) {
                pending?.countDown()
                pending = null
            }
        }

        private const val WAIT_MS = 120_000L
    }

    /** Transparent: shows only the system permission dialog. */
    class StoragePermissionActivity : Activity() {
        override fun onCreate(savedInstanceState: Bundle?) {
            super.onCreate(savedInstanceState)
            if (savedInstanceState == null) {
                requestPermissions(arrayOf(android.Manifest.permission.WRITE_EXTERNAL_STORAGE), 1)
            }
        }

        override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
            super.onRequestPermissionsResult(requestCode, permissions, grantResults)
            StoragePermission.answered()
            finish()
        }

        override fun onDestroy() {
            if (isFinishing) StoragePermission.answered()
            super.onDestroy()
        }
    }

    companion object {
        const val NOT_CONNECTED = "Not connected to your Mac"
        const val MAC_CHANGED = "Mac changed"
        private const val CANCEL_FALLBACK_MS = 2_000L
        private const val TAG = "TransferManager"
        private const val PARALLEL = 3
        private const val NOTIFY_INTERVAL_MS = 500L
        private const val LATE_CANCEL_MS = 1500L
        private const val PROGRESS_CHANNEL = "files_progress"
        private const val RESULT_CHANNEL = "files"
        private const val EXTRA_BATCH = "batch"
        private val ids = AtomicInteger(1000)
        private fun nextId() = ids.incrementAndGet()

    }
}
