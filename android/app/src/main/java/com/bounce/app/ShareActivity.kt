package com.bounce.app

import android.app.Activity
import android.content.ClipData
import android.content.Intent
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.OpenableColumns
import android.text.TextUtils
import android.text.format.Formatter
import android.util.Size
import android.view.Gravity
import android.view.View
import android.view.animation.DecelerateInterpolator
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import com.bounce.app.files.TransferManager

/**
 * Share target (ACTION_SEND / ACTION_SEND_MULTIPLE, any type): asks "Send N files to <Mac>?",
 * then hands the files to [BounceService] with the read grant. Shows a bottom sheet over a dimmed scrim.
 *
 * The activity is exported, so any app can start it; the confirmation keeps one from pushing
 * files to the Mac silently.
 *
 * Only content:// URIs are taken: a file:// URI from another app could point at Bounce's own
 * private files.
 */
class ShareActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val uris = streams(intent).filter { it.scheme == "content" }
        when {
            uris.isEmpty() -> toast("Nothing to send")
            BounceService.instance == null || !BounceState.connected -> toast(TransferManager.NOT_CONNECTED)
            else -> {
                confirm(uris)
                return
            }
        }
        finish()
    }

    private var sheet: View? = null
    private var closing = false

    /** Bottom sheet: Mac name, file previews, name and size, Send / Cancel. */
    private fun confirm(uris: List<Uri>) {
        val mac = BounceService.connectedMacName() ?: "your Mac"
        val root = FrameLayout(this).apply {
            setBackgroundColor(0x99000000.toInt())
            alpha = 0f
            setOnClickListener { close() }
        }

        val card = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            isClickable = true // taps inside don't fall through to the scrim
            background = GradientDrawable().apply {
                setColor(COLOR_CARD)
                cornerRadii = FloatArray(8) { i -> if (i < 4) dp(28).toFloat() else 0f }
            }
            setPadding(dp(20), dp(10), dp(20), dp(16))
        }

        // Grab handle.
        card.addView(View(this).apply {
            background = rounded(0x33FFFFFF, 3)
        }, LinearLayout.LayoutParams(dp(36), dp(5)).apply {
            gravity = Gravity.CENTER_HORIZONTAL
            bottomMargin = dp(18)
        })

        // Header: laptop glyph + "Send to Mac" + Mac name.
        val header = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        header.addView(ImageView(this).apply {
            setImageResource(R.drawable.ic_laptop)
            background = rounded(0x263DDC84, 14)
            setPadding(dp(10), dp(10), dp(10), dp(10))
        }, LinearLayout.LayoutParams(dp(46), dp(46)))
        val titles = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        titles.addView(text("Send to Mac", 19f, COLOR_TEXT, bold = true))
        titles.addView(text(mac, 13.5f, COLOR_MUTED))
        header.addView(titles, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
            leftMargin = dp(14)
        })
        card.addView(header)

        // Previews: up to 4 thumbnails, the last one showing "+N" when there are more.
        val previews = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        val shown = uris.take(4)
        val tiles = shown.mapIndexed { index, _ ->
            val tile = FrameLayout(this).apply {
                background = rounded(COLOR_TILE, 14)
                clipToOutline = true
            }
            val image = ImageView(this).apply { scaleType = ImageView.ScaleType.CENTER_CROP }
            tile.addView(image, FrameLayout.LayoutParams(-1, -1))
            val extra = uris.size - shown.size
            if (index == shown.lastIndex && extra > 0) {
                tile.addView(text("+$extra", 18f, COLOR_TEXT, bold = true).apply {
                    gravity = Gravity.CENTER
                    setBackgroundColor(0x88000000.toInt())
                }, FrameLayout.LayoutParams(-1, -1))
            }
            previews.addView(tile, LinearLayout.LayoutParams(dp(72), dp(72)).apply {
                if (index > 0) leftMargin = dp(8)
            })
            image
        }
        card.addView(previews, LinearLayout.LayoutParams(-2, -2).apply { topMargin = dp(20) })

        val summary = text(if (uris.size == 1) "1 file" else "${uris.size} files", 14.5f, COLOR_TEXT, bold = true)
            .apply { maxLines = 1; ellipsize = TextUtils.TruncateAt.MIDDLE }
        val detail = text("Arrives in Downloads/Bounce on the Mac", 12.5f, COLOR_MUTED)
        card.addView(summary, LinearLayout.LayoutParams(-1, -2).apply { topMargin = dp(14) })
        card.addView(detail, LinearLayout.LayoutParams(-1, -2).apply { topMargin = dp(2) })

        // Buttons.
        val sendButton = text("Send", 16f, COLOR_ON_ACCENT, bold = true).apply {
            gravity = Gravity.CENTER
            background = rounded(COLOR_ACCENT, 26)
            setOnClickListener { send(uris); close() }
        }
        card.addView(sendButton, LinearLayout.LayoutParams(-1, dp(52)).apply { topMargin = dp(22) })
        val cancelButton = text("Cancel", 15f, COLOR_MUTED, bold = true).apply {
            gravity = Gravity.CENTER
            setOnClickListener { close() }
        }
        card.addView(cancelButton, LinearLayout.LayoutParams(-1, dp(46)).apply { topMargin = dp(4) })

        root.addView(card, FrameLayout.LayoutParams(-1, -2, Gravity.BOTTOM))
        // Keep the buttons above the navigation bar.
        card.setOnApplyWindowInsetsListener { v, insets ->
            @Suppress("DEPRECATION")
            v.setPadding(dp(20), dp(10), dp(20), dp(16) + insets.systemWindowInsetBottom)
            insets
        }
        setContentView(root)
        sheet = card

        // Slide up.
        card.translationY = resources.displayMetrics.heightPixels.toFloat()
        root.animate().alpha(1f).setDuration(180).start()
        card.animate().translationY(0f).setDuration(260)
            .setInterpolator(DecelerateInterpolator(2f)).start()

        loadDetails(uris, tiles, summary)
    }

    /** Names, total size and thumbnails, read off the main thread. */
    private fun loadDetails(uris: List<Uri>, tiles: List<ImageView>, summary: TextView) {
        Thread {
            var total = 0L
            var known = true
            var firstName: String? = null
            for (uri in uris) {
                runCatching {
                    contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE),
                        null, null, null)?.use { c ->
                        if (c.moveToFirst()) {
                            if (firstName == null) firstName = c.getString(0)
                            if (c.isNull(1)) known = false else total += c.getLong(1)
                        }
                    }
                }.onFailure { known = false }
            }
            val thumbs = tiles.indices.map { i ->
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    runCatching { contentResolver.loadThumbnail(uris[i], Size(dp(144), dp(144)), null) }.getOrNull()
                } else null
            }
            val name = firstName
            runOnUiThread {
                if (isFinishing) return@runOnUiThread
                val size = if (known && total > 0) " · " + Formatter.formatShortFileSize(this, total) else ""
                summary.text = if (uris.size == 1 && name != null) "$name$size" else (if (uris.size == 1) "1 file" else "${uris.size} files") + size
                tiles.forEachIndexed { i, view ->
                    val bitmap = thumbs[i]
                    if (bitmap != null) view.setImageBitmap(bitmap)
                    else {
                        view.setImageResource(android.R.drawable.ic_menu_upload)
                        view.scaleType = ImageView.ScaleType.CENTER
                        view.setColorFilter(COLOR_MUTED)
                    }
                }
            }
        }.start()
    }

    private fun close() {
        if (closing) return
        closing = true
        val card = sheet ?: return finish()
        (card.parent as? View)?.animate()?.alpha(0f)?.setDuration(160)?.start()
        card.animate().translationY(card.height.toFloat()).setDuration(180)
            .withEndAction { finish(); overridePendingTransition(0, 0) }.start()
    }

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() = close()

    private fun text(value: String, sizeSp: Float, color: Int, bold: Boolean = false) = TextView(this).apply {
        text = value
        textSize = sizeSp
        setTextColor(color)
        typeface = if (bold) Typeface.create("sans-serif-medium", Typeface.BOLD) else Typeface.DEFAULT
    }

    private fun rounded(color: Int, radiusDp: Int) = GradientDrawable().apply {
        setColor(color)
        cornerRadius = dp(radiusDp).toFloat()
    }

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density).toInt()

    private companion object {
        const val COLOR_CARD = 0xFF151B23.toInt()
        const val COLOR_TILE = 0xFF1F2731.toInt()
        const val COLOR_TEXT = 0xFFE6EDF3.toInt()
        const val COLOR_MUTED = 0xFF8B98A5.toInt()
        const val COLOR_ACCENT = 0xFF3DDC84.toInt()
        const val COLOR_ON_ACCENT = 0xFF06210F.toInt()
    }

    private fun send(uris: List<Uri>) {
        if (BounceService.instance == null || !BounceState.connected) {
            toast(TransferManager.NOT_CONNECTED)
            return
        }
        // The grant this activity got ends with it; a service intent carries it on for the
        // service's lifetime.
        val clip = ClipData.newRawUri("files", uris.first())
        for (uri in uris.drop(1)) clip.addItem(ClipData.Item(uri))
        val forward = Intent(this, BounceService::class.java)
            .setAction(BounceService.ACTION_SEND_FILES)
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        forward.clipData = clip
        startService(forward)
    }

    private fun streams(intent: Intent?): List<Uri> {
        intent ?: return emptyList()
        return when (intent.action) {
            Intent.ACTION_SEND -> listOfNotNull(
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableExtra(Intent.EXTRA_STREAM)
                }
            )
            Intent.ACTION_SEND_MULTIPLE -> (
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM)
                }
                ).orEmpty().filterNotNull()
            else -> emptyList()
        }
    }

    private fun toast(text: String) = Toast.makeText(applicationContext, text, Toast.LENGTH_SHORT).show()
}
