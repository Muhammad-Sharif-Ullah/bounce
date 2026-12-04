package com.droidbridge.app

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.Drawable
import android.graphics.drawable.Icon
import android.net.Uri
import android.util.Base64
import java.io.ByteArrayOutputStream

/** Turns icons and contact photos into small base64 PNGs for the wire. */
object Images {
    private const val MAX = 96

    fun fromIcon(context: Context, icon: Icon?): String? = try {
        fromDrawable(icon?.loadDrawable(context))
    } catch (_: Exception) {
        null
    }

    fun fromDrawable(drawable: Drawable?): String? {
        val source = drawable ?: return null
        return fromBitmap(drawableToBitmap(source))
    }

    fun fromUri(context: Context, uri: Uri?): String? {
        if (uri == null) return null
        return try {
            context.contentResolver.openInputStream(uri)?.use { stream ->
                fromBitmap(android.graphics.BitmapFactory.decodeStream(stream))
            }
        } catch (_: Exception) {
            null
        }
    }

    fun fromBitmap(bitmap: Bitmap?): String? {
        val source = bitmap ?: return null
        return try {
            val scaled = scale(source)
            val output = ByteArrayOutputStream()
            scaled.compress(Bitmap.CompressFormat.PNG, 100, output)
            Base64.encodeToString(output.toByteArray(), Base64.NO_WRAP)
        } catch (_: Exception) {
            null
        }
    }

    private fun drawableToBitmap(drawable: Drawable): Bitmap? {
        val width = drawable.intrinsicWidth.takeIf { it > 0 } ?: MAX
        val height = drawable.intrinsicHeight.takeIf { it > 0 } ?: MAX
        if (width <= 0 || height <= 0) return null
        val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        drawable.setBounds(0, 0, canvas.width, canvas.height)
        drawable.draw(canvas)
        return bitmap
    }

    private fun scale(source: Bitmap): Bitmap {
        val largest = maxOf(source.width, source.height)
        if (largest <= MAX) return source
        val factor = MAX.toFloat() / largest
        return Bitmap.createScaledBitmap(
            source,
            (source.width * factor).toInt().coerceAtLeast(1),
            (source.height * factor).toInt().coerceAtLeast(1),
            true
        )
    }
}
