package com.bounce.app

import android.app.Activity
import android.app.AlertDialog
import android.content.ClipData
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.widget.Toast
import com.bounce.app.files.TransferManager

/**
 * Share target (ACTION_SEND / ACTION_SEND_MULTIPLE, any type): asks "Send N files to <Mac>?",
 * then hands the files to [BounceService] with the read grant. Transparent: only the dialog shows.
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

    private fun confirm(uris: List<Uri>) {
        val mac = BounceService.connectedMacName() ?: "your Mac"
        val files = if (uris.size == 1) "1 file" else "${uris.size} files"
        AlertDialog.Builder(this, android.R.style.Theme_Material_Dialog_Alert)
            .setTitle("Send $files to $mac?")
            .setPositiveButton("Send") { _, _ -> send(uris) }
            .setNegativeButton("Cancel", null)
            .setOnDismissListener { finish() }
            .show()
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
