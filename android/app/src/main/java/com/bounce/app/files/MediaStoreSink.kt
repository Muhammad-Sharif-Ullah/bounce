package com.bounce.app.files

import android.Manifest
import android.annotation.TargetApi
import android.content.ContentResolver
import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.content.pm.PackageManager
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.StatFs
import android.provider.MediaStore
import java.io.File
import java.io.IOException
import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.file.FileAlreadyExistsException
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardCopyOption
import java.nio.file.StandardOpenOption
import java.security.SecureRandom
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong

/**
 * Saves received files to the public `Download/Bounce/` folder.
 *
 * - API 29+: a MediaStore Downloads row with `IS_PENDING=1` until [commit]; MediaStore resolves
 *   name clashes. [discard] deletes the row.
 * - API 26–28: the public Downloads/Bounce folder (needs `WRITE_EXTERNAL_STORAGE`), mirroring the
 *   Mac's PartFile: the final name is reserved with an exclusive create (`name (1).ext` on a
 *   clash), bytes go to a hidden `.<name>.<8 hex>.part` opened exclusively, fsynced, then renamed
 *   over the reservation. [discard] removes both; commit and discard each happen at most once.
 */
object MediaStoreSink {
    const val FOLDER = "Bounce"
    private const val PART_TRIES = 16
    private const val NAME_TRIES = 10_000
    private val partPattern = Regex("""^\..+\.[0-9a-f]{8}\.part$""")

    /** Bytes promised to fetches still writing, so parallel fetches don't overcommit the disk. */
    private val reserved = AtomicLong(0)
    private val sizes = ConcurrentHashMap<Uri, Long>()

    private class LegacyPart(val final: Path, val part: Path, val channel: FileChannel)
    private val legacy = ConcurrentHashMap<Uri, LegacyPart>()
    private val random = SecureRandom()

    /** True on API 26–28 when saving still needs the storage permission. */
    fun needsPermission(context: Context): Boolean =
        Build.VERSION.SDK_INT <= Build.VERSION_CODES.P &&
            context.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED

    /** Free bytes on the volume holding Download/, or null if unknown. */
    fun freeBytes(): Long? = try {
        @Suppress("DEPRECATION")
        StatFs(Environment.getExternalStorageDirectory().path).availableBytes
    } catch (_: Exception) {
        null
    }

    /**
     * Creates the pending file. Throws [Refused] ("No permission to save", "Not enough space")
     * before anything is created, or [IOException].
     */
    fun open(context: Context, name: String, mime: String, size: Long): Pair<Uri, OutputStream> {
        if (needsPermission(context)) throw Refused("No permission to save")
        val promised = reserved.addAndGet(size)
        try {
            val free = freeBytes()
            if (free != null && free - (promised - size) < size) throw Refused("Not enough space")
            val opened = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) openPending(context, name, mime)
                else openLegacy(name)
            sizes[opened.first] = size
            return opened
        } catch (e: Exception) {
            reserved.addAndGet(-size)
            throw e
        }
    }

    /** Makes the file visible; returns a content Uri to view it with, or null if there is none. */
    fun commit(context: Context, uri: Uri): Uri? {
        release(uri)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val values = ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }
            if (context.contentResolver.update(uri, values, null, null) != 1) {
                runCatching { context.contentResolver.delete(uri, null, null) }
                throw IOException("Cannot save file")
            }
            return uri
        }
        val part = legacy.remove(uri) ?: throw IOException("Already finished")
        try {
            if (part.channel.isOpen) {
                part.channel.force(true)
                part.channel.close()
            }
            Files.move(part.part, part.final, StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
        } catch (e: IOException) {
            runCatching { part.channel.close() }
            runCatching { Files.deleteIfExists(part.part) }
            runCatching { Files.deleteIfExists(part.final) }
            throw e
        }
        return scan(context, part.final.toFile())
    }

    /** Removes the pending file. A no-op after [commit] or a previous discard. */
    fun discard(context: Context, uri: Uri) {
        release(uri)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            runCatching { context.contentResolver.delete(uri, null, null) }
            return
        }
        val part = legacy.remove(uri) ?: return
        runCatching { part.channel.close() }
        runCatching { Files.deleteIfExists(part.part) }
        runCatching { Files.deleteIfExists(part.final) }   // our reservation, never a user's file
    }

    /** Removes hidden part files left by a crash (API 26–28 only), never anything else. */
    fun sweepStaleParts(context: Context, createdBefore: Long) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q || needsPermission(context)) return
        val dir = legacyFolder()
        val names = dir.list() ?: return
        for (name in names) {
            if (!partPattern.matches(name)) continue
            val f = File(dir, name)
            val path = f.toPath()
            if (!Files.isRegularFile(path, java.nio.file.LinkOption.NOFOLLOW_LINKS)) continue
            if (f.lastModified() < createdBefore) runCatching { Files.delete(path) }
        }
    }

    /**
     * API 29+: deletes our own `IS_PENDING=1` rows in Download/Bounce/ left by a crash, added
     * before [createdBefore] (so a fetch started since is never touched). MediaStore only shows
     * an app its own pending rows; the owner check is belt and braces.
     */
    fun sweepPending(context: Context, createdBefore: Long) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return
        sweepPendingQ(context, createdBefore)
    }

    @TargetApi(Build.VERSION_CODES.Q)
    private fun sweepPendingQ(context: Context, createdBefore: Long) {
        val resolver = context.contentResolver
        val collection = MediaStore.Downloads.EXTERNAL_CONTENT_URI
        val projection = arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.OWNER_PACKAGE_NAME)
        val selection = "${MediaStore.MediaColumns.IS_PENDING}=1 AND " +
            "${MediaStore.MediaColumns.RELATIVE_PATH}=? AND ${MediaStore.MediaColumns.DATE_ADDED}<?"
        val args = arrayOf("${Environment.DIRECTORY_DOWNLOADS}/$FOLDER/", (createdBefore / 1000).toString())
        val cursor = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val query = Bundle().apply {
                putString(ContentResolver.QUERY_ARG_SQL_SELECTION, selection)
                putStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS, args)
                putInt(MediaStore.QUERY_ARG_MATCH_PENDING, MediaStore.MATCH_ONLY)
            }
            resolver.query(collection, projection, query, null)
        } else {
            @Suppress("DEPRECATION")
            resolver.query(MediaStore.setIncludePending(collection), projection, selection, args, null)
        } ?: return
        cursor.use { c ->
            while (c.moveToNext()) {
                val owner = if (c.isNull(1)) null else c.getString(1)
                if (owner != null && owner != context.packageName) continue
                runCatching { resolver.delete(ContentUris.withAppendedId(collection, c.getLong(0)), null, null) }
            }
        }
    }

    private fun release(uri: Uri) {
        sizes.remove(uri)?.let { reserved.addAndGet(-it) }
    }

    // MARK: - API 29+

    @TargetApi(Build.VERSION_CODES.Q)
    private fun openPending(context: Context, name: String, mime: String): Pair<Uri, OutputStream> {
        val resolver = context.contentResolver
        fun insert(type: String): Uri? {
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                put(MediaStore.MediaColumns.MIME_TYPE, type)
                put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/" + FOLDER)
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            return resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
        }
        val uri = try {
            insert(mime)
        } catch (_: IllegalArgumentException) {
            insert(FetchProtocol.DEFAULT_MIME)   // a MIME type MediaStore won't take
        } ?: throw IOException("Cannot save file")
        val out = try {
            resolver.openOutputStream(uri, "w")
        } catch (e: Exception) {
            null
        }
        if (out == null) {
            runCatching { resolver.delete(uri, null, null) }
            throw IOException("Cannot save file")
        }
        return uri to out
    }

    // MARK: - API 26–28

    @Suppress("DEPRECATION")
    private fun legacyFolder() =
        File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), FOLDER)

    private fun openLegacy(name: String): Pair<Uri, OutputStream> {
        val dir = legacyFolder()
        if (!dir.isDirectory && !dir.mkdirs()) throw IOException("Cannot save file")
        val final = reserve(dir.toPath(), name)
        var channel: FileChannel? = null
        var part: Path? = null
        for (attempt in 0 until PART_TRIES) {
            val candidate = dir.toPath().resolve(".${final.fileName}.${hex8()}.part")
            try {
                // CREATE_NEW is O_CREAT|O_EXCL: never follows or reuses an existing entry.
                channel = FileChannel.open(candidate, StandardOpenOption.CREATE_NEW, StandardOpenOption.WRITE)
                part = candidate
                break
            } catch (_: FileAlreadyExistsException) {
            }
        }
        if (channel == null || part == null) {
            runCatching { Files.deleteIfExists(final) }
            throw IOException("Cannot save file")
        }
        val uri = Uri.fromFile(part.toFile())
        legacy[uri] = LegacyPart(final, part, channel)
        return uri to ChannelStream(channel)
    }

    /** Creates `name`, or `name (n)` for the smallest free n, exclusively; returns its path. */
    private fun reserve(dir: Path, name: String): Path {
        for (n in 0 until NAME_TRIES) {
            val candidate = dir.resolve(if (n == 0) name else FileName.numbered(name, n))
            try {
                Files.createFile(candidate)
                return candidate
            } catch (_: FileAlreadyExistsException) {
            }
        }
        throw IOException("No free name")
    }

    private fun hex8(): String {
        val b = ByteArray(4).also { random.nextBytes(it) }
        return b.joinToString("") { "%02x".format(it.toInt() and 0xff) }
    }

    /** Makes the file show up in MediaStore and returns its content Uri (waits up to 5 s). */
    private fun scan(context: Context, file: File): Uri? {
        val latch = CountDownLatch(1)
        var result: Uri? = null
        MediaScannerConnection.scanFile(context, arrayOf(file.path), null) { _, uri ->
            result = uri
            latch.countDown()
        }
        latch.await(5, TimeUnit.SECONDS)
        return result
    }

    /** Writes straight to the channel; close fsyncs first, so commit's rename follows durable data. */
    private class ChannelStream(private val channel: FileChannel) : OutputStream() {
        override fun write(b: Int) = write(byteArrayOf(b.toByte()), 0, 1)
        override fun write(b: ByteArray, off: Int, len: Int) {
            val buf = ByteBuffer.wrap(b, off, len)
            while (buf.hasRemaining()) channel.write(buf)
        }
        override fun close() {
            if (!channel.isOpen) return
            try {
                channel.force(true)
            } finally {
                channel.close()
            }
        }
    }
}
