package com.bounce.app

import android.app.Activity
import android.content.Intent
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import com.bounce.app.MainActivity.Companion.COLOR_ACCENT
import com.bounce.app.MainActivity.Companion.COLOR_BG
import com.bounce.app.MainActivity.Companion.COLOR_BUTTON
import com.bounce.app.MainActivity.Companion.COLOR_CARD
import com.bounce.app.MainActivity.Companion.COLOR_MUTED
import com.bounce.app.MainActivity.Companion.COLOR_TEXT
import com.bounce.app.MainActivity.Companion.COLOR_WARN
import com.bounce.app.security.CodePairingFlow
import com.bounce.app.security.Identity
import com.bounce.app.security.LineSplitter
import com.bounce.app.security.Pairing
import com.bounce.app.security.PairingUri
import com.bounce.app.security.PairingWire
import com.bounce.app.security.Tls
import java.io.OutputStream
import java.net.Socket
import java.net.SocketTimeoutException
import javax.net.ssl.SSLSocket

/**
 * Pairs this phone with a Mac, either from a scanned QR deep link (`bounce://pair?...`, extra
 * [EXTRA_MODE] = [MODE_QR] or no extra) or by comparing a 6-digit code ([MODE_CODE]).
 *
 * Each attempt runs on its own background thread and its socket is closed on every exit. The
 * pairing connection may only carry `pair`, `pair_nonce` and `pair_confirm`; it never sends
 * hello or ping.
 * Nothing is stored until the Mac answers `paired ok:true`.
 */
class PairActivity : Activity() {
    companion object {
        const val EXTRA_MODE = "mode"
        const val MODE_QR = "qr"
        const val MODE_CODE = "code"
        const val BAD_QR = "This QR code isn't a Bounce pairing code"
        const val NO_MAC = "No Mac found — open Pair a phone on your Mac, or set its IP"
        private const val TAG = "PairActivity"
        private const val USB_HOST = "127.0.0.1"
        /** QR pairing, and code pairing once both sides confirmed: how long to wait for `paired`. */
        private const val REPLY_TIMEOUT_MS = 10_000L
        /** Per-host connect + handshake budget (Tls.socket's default). */
        private const val CONNECT_TIMEOUT_MS = Tls.DEFAULT_TIMEOUT_MS
        /** Read timeout used to poll for Cancel and for the user's decision. */
        private const val POLL_MS = 250
    }

    private lateinit var prefs: Prefs
    private val main = Handler(Looper.getMainLooper())
    private var attempt: Attempt? = null
    private var qr: PairingUri? = null

    private lateinit var titleView: TextView
    private lateinit var detailView: TextView
    private lateinit var codeView: TextView
    private lateinit var codeLabel: TextView
    private lateinit var macConfirmedView: TextView
    private lateinit var actions: LinearLayout

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        prefs = Prefs(this)
        window.statusBarColor = COLOR_BG
        window.navigationBarColor = COLOR_BG
        buildUi()
        begin(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        attempt?.cancel()
        attempt = null
        begin(intent)
    }

    override fun onDestroy() {
        attempt?.cancel()
        attempt = null
        main.removeCallbacksAndMessages(null)
        super.onDestroy()
    }

    private fun begin(intent: Intent) {
        val mode = intent.getStringExtra(EXTRA_MODE) ?: if (intent.data != null) MODE_QR else MODE_CODE
        if (mode == MODE_QR) {
            val uri = intent.data?.toString()?.let { PairingUri.parse(it) }
            if (uri == null) {
                showFailure(BAD_QR, "", retry = null)
                return
            }
            qr = uri
            confirmQr(uri)
        } else {
            discoverForCode()
        }
    }

    // MARK: - QR

    /**
     * A web page or another app can open a `bounce://pair` link too, so the user confirms which
     * Mac this is before the phone contacts it.
     */
    private fun confirmQr(uri: PairingUri) {
        val name = uri.name.ifBlank { "this Mac" }
        showProgress("Pair with $name?",
            "Only continue if you just scanned the QR code shown in Pair a phone on your Mac.\n" +
                "Mac ${Pairing.hexPrefix(uri.fingerprint)} · ${uri.hosts.joinToString(", ")}")
        actions.removeAllViews()
        actions.addView(button("Pair", COLOR_ACCENT, COLOR_BG) { startQr(uri) }, params(top = 16))
        actions.addView(button("Cancel", COLOR_CARD, COLOR_TEXT) { finish() }, params(top = 8))
    }

    private fun startQr(uri: PairingUri) {
        val name = uri.name.ifBlank { "your Mac" }
        showProgress("Pairing with $name…", "Connecting…")
        showCancelOnly()
        start { a ->
            val phoneFp = Identity.fingerprint()
            val proof = Pairing.base64url(Pairing.proof(uri.secret, uri.fingerprint, phoneFp))
            // Only the addresses the Mac listed, never USB loopback: with adb reverse off, any app
            // on this phone can listen on 127.0.0.1:8765 and open a bounce://pair link carrying
            // its own fingerprint. (Code pairing still tries loopback; the user compares a code.)
            val hosts = PairingWire.qrCandidates(uri.hosts)
            // One deadline for the whole attempt: every connect plus the wait for `paired`. Each
            // host gets at most CONNECT_TIMEOUT_MS of it, and never more than what is left.
            val deadline = System.currentTimeMillis() + REPLY_TIMEOUT_MS
            for (host in hosts) {
                if (a.cancelled) return@start
                val left = deadline - System.currentTimeMillis()
                if (left <= 0) break
                a.ui { detailView.text = "Trying $host…" }
                val socket = try {
                    a.connect(host, uri.port, pinned = uri.fingerprint,
                        timeoutMs = minOf(left, CONNECT_TIMEOUT_MS.toLong()).toInt())
                } catch (e: Exception) {
                    if (a.cancelled) return@start
                    Log.i(TAG, "QR pairing: $host failed: ${e.message ?: e.javaClass.simpleName}")
                    continue   // unreachable, or not the Mac in the QR code
                }
                a.converse(socket, uri.fingerprint, PairingWire.pairQr(proof, Battery.deviceName(), Battery.deviceId(this)),
                    codeFlow = null, fallbackName = uri.name, replyDeadline = deadline,
                    storeHosts = PairingWire.qrHostsToStore(host, uri.hosts))
                return@start
            }
            if (System.currentTimeMillis() >= deadline) {
                a.fail("Pairing failed", "The Mac didn't answer in time.")
            } else {
                a.fail("Pairing failed",
                    "Couldn't reach $name. Keep Pair a phone open on the Mac and put both on the same network, " +
                        "or use Pair with code (it also works over USB).")
            }
        }
    }

    // MARK: - Code

    private fun discoverForCode() {
        showProgress("Pair with code", "Looking for your Mac…")
        showCancelOnly()
        start { a ->
            val found = Discovery.findMacs(this)
            if (a.cancelled) return@start
            val manual = prefs.host.trim()
            when {
                found.size > 1 -> a.ui { showPicker(found) }
                found.size == 1 -> a.ui { startCode(found[0].first, usbFallback = false) }
                manual.isNotEmpty() -> a.ui { startCode(manual, usbFallback = false) }
                // Discovery doesn't cross USB: try adb reverse before giving up.
                else -> a.ui { startCode(USB_HOST, usbFallback = true) }
            }
        }
    }

    private fun showPicker(found: List<Pair<String, String>>) {
        showProgress("Choose your Mac", "More than one Mac answered. Pick the one showing Pair a phone.")
        actions.removeAllViews()
        for ((host, prefix) in found) {
            actions.addView(button("$host  ·  $prefix", COLOR_BUTTON, COLOR_TEXT, monospace = true) {
                startCode(host, usbFallback = false)
            }, params(top = 8))
        }
        actions.addView(button("Cancel", COLOR_CARD, COLOR_TEXT) { finish() }, params(top = 16))
    }

    private fun startCode(host: String, usbFallback: Boolean) {
        val port = prefs.port
        showProgress("Pair with code", "Connecting to $host…")
        showCancelOnly()
        start { a ->
            var leaf: ByteArray? = null
            val socket = try {
                // Not pinned: the Mac's fingerprint comes from its certificate, and the user
                // checks it by comparing the code derived from it.
                a.connect(host, port, pinned = null, onLeaf = { leaf = it })
            } catch (e: Exception) {
                if (a.cancelled) return@start
                // TCP worked but TLS did not (closed, timed out, not TLS): Pair a phone isn't open
                // on the Mac (it then refuses unknown phones), or it runs Bounce 1.x.
                val tlsTrouble = e !is Tls.ConnectFailure
                val detail = if (tlsTrouble) "The Mac at $host refused the secure connection. " +
                    "Open Pair a phone on your Mac and try again."
                    else "Couldn't reach the Mac at $host: ${e.message ?: e.javaClass.simpleName}"
                if (usbFallback && !tlsTrouble) a.fail(NO_MAC, "")
                else a.fail("Pairing failed", PairingWire.codeFailureDetail(detail, tlsTrouble))
                return@start
            }
            val macFp = leaf
            if (macFp == null) {
                try { socket.close() } catch (_: Exception) {}
                a.fail("Pairing failed", "The Mac sent no certificate")
                return@start
            }
            // Commits to a fresh Np now; it is revealed only after the Mac has sent its Nm.
            val flow = CodePairingFlow(macFp, Identity.fingerprint(), Battery.deviceName(), Battery.deviceId(this))
            a.converse(socket, macFp, flow.pairLine, codeFlow = flow, fallbackName = "",
                replyDeadline = System.currentTimeMillis() + REPLY_TIMEOUT_MS,
                storeHosts = PairingWire.hostsToStore(host))
        }
    }

    private fun showCode(a: Attempt, code: String) {
        titleView.text = "Pair with code"
        detailView.text = "Check the code on your Mac."
        codeView.text = code
        codeView.visibility = View.VISIBLE
        codeLabel.visibility = View.VISIBLE
        actions.removeAllViews()
        actions.addView(button("Pair", COLOR_ACCENT, COLOR_BG) {
            a.decide()
            detailView.text = "Waiting for your Mac…"
            showCancelOnly()
        }, params(top = 16))
        actions.addView(button("Cancel", COLOR_CARD, COLOR_TEXT) {
            a.cancel()
            finish()
        }, params(top = 8))
    }

    // MARK: - Attempt

    private fun start(body: (Attempt) -> Unit) {
        attempt?.cancel()
        val a = Attempt()
        attempt = a
        a.run(body)
    }

    /** One pairing attempt: one background thread, one socket at a time, always closed at the end. */
    private inner class Attempt {
        @Volatile var cancelled = false
        @Volatile private var confirmed = false
        @Volatile private var connecting: Socket? = null
        @Volatile private var connected: SSLSocket? = null

        fun run(body: (Attempt) -> Unit) {
            Thread({
                try {
                    body(this)
                } catch (e: Exception) {
                    if (!cancelled) fail("Pairing failed", e.message ?: e.javaClass.simpleName)
                } finally {
                    closeAll()
                }
            }, "bounce-pair").apply {
                isDaemon = true
                start()
            }
        }

        /** Stops the attempt. Once connected, the background thread sends `ok:false` and closes. */
        fun cancel() {
            cancelled = true
            // A raw socket still connecting can be closed from any thread; a TLS socket is
            // closed by the background thread, which polls [cancelled].
            if (connected == null) try { connecting?.close() } catch (_: Exception) {}
        }

        fun decide() {
            confirmed = true
        }

        fun ui(block: () -> Unit) {
            main.post { if (attempt === this && !isDestroyed) block() }
        }

        fun fail(title: String, detail: String) = ui {
            showFailure(title, detail, retry = { begin(intent) })
        }

        fun connect(
            host: String,
            port: Int,
            pinned: ByteArray?,
            onLeaf: (ByteArray) -> Unit = {},
            timeoutMs: Int = CONNECT_TIMEOUT_MS,
        ): SSLSocket {
            val socket = try {
                Tls.socket(host, port, pinned = pinned, onLeaf = onLeaf, timeoutMs = timeoutMs, onConnecting = {
                    connecting = it
                    if (cancelled) it.close()
                })
            } finally {
                connecting = null
            }
            connected = socket
            if (cancelled) throw IllegalStateException("Cancelled")
            return socket
        }

        /**
         * Sends [first] and reads the Mac's replies until `paired`, a failure, Cancel or a timeout.
         * The first reply must arrive by [replyDeadline] (QR: the attempt's one overall deadline).
         * Code mode has no cap while the user reads the code (the Mac's 120 s window governs),
         * then [REPLY_TIMEOUT_MS] once both sides confirmed. On success, [storeHosts] become the
         * Mac's lastHosts (never loopback).
         *
         * Code mode ([codeFlow] non-null, [first] is its `pair` with the commit): the flow decides
         * the order — reveal Np only after `pair_code`, show the code only after the reveal,
         * ignore later `pair_code`s, confirm only after the code was shown.
         */
        fun converse(
            socket: SSLSocket,
            macFp: ByteArray,
            first: String,
            codeFlow: CodePairingFlow?,
            fallbackName: String,
            replyDeadline: Long,
            storeHosts: List<String>,
        ) {
            val out = socket.getOutputStream()
            val input = socket.getInputStream()
            val lines = LineSplitter()
            val buffer = ByteArray(8192)
            socket.soTimeout = POLL_MS
            write(out, first)
            var deadline: Long? = replyDeadline
            var macConfirmed = false
            // Code mode: a Mac that closes or goes silent before `pair_code` may be Bounce 1.x.
            var sawPairCode = false
            fun early(detail: String) = PairingWire.codeFailureDetail(detail, codeFlow != null && !sawPairCode)
            while (true) {
                if (cancelled) {
                    if (codeFlow?.codeShown == true) try { write(out, PairingWire.confirm(false)) } catch (_: Exception) {}
                    return
                }
                val confirmLine = if (confirmed) codeFlow?.confirm() else null
                if (confirmLine != null) {
                    write(out, confirmLine)
                    deadline = if (macConfirmed) System.currentTimeMillis() + REPLY_TIMEOUT_MS else null
                }
                val limit = deadline
                if (limit != null && System.currentTimeMillis() > limit) {
                    fail("Pairing failed", early("The Mac didn't answer in time."))
                    return
                }
                val n = try {
                    input.read(buffer)
                } catch (_: SocketTimeoutException) {
                    continue
                }
                if (n < 0) {
                    fail("Pairing failed", early("The Mac closed the connection. Open Pair a phone on your Mac and try again."))
                    return
                }
                for (line in lines.feed(buffer, n)) {
                    when (val reply = PairingWire.parse(line)) {
                        is PairingWire.Reply.Code -> {
                            sawPairCode = true
                            // Null (ignored) in QR mode and for any pair_code after the first.
                            val reveal = codeFlow?.onPairCode(reply.macNonce)
                            if (reveal != null) {
                                // Reveal Np first: the Mac shows its code only after checking it.
                                write(out, reveal)
                                val shown = codeFlow.onRevealSent() ?: throw IllegalStateException("No code")
                                deadline = null
                                ui { showCode(this, shown) }
                            }
                        }
                        PairingWire.Reply.MacConfirmed -> {
                            macConfirmed = true
                            if (codeFlow?.confirmed == true) deadline = System.currentTimeMillis() + REPLY_TIMEOUT_MS
                            ui { macConfirmedView.visibility = View.VISIBLE }
                        }
                        is PairingWire.Reply.Paired -> {
                            if (codeFlow != null && !codeFlow.confirmed) {
                                // The phone's user must confirm too; a Mac that skips that is not trusted.
                                fail("Pairing failed", "The Mac paired before this phone confirmed.")
                                return
                            }
                            val name = reply.name.ifBlank { fallbackName }.ifBlank { "Mac" }
                            prefs.pairedMacs().add(PairedMac(Pairing.hex(macFp), name,
                                storeHosts, System.currentTimeMillis()))
                            BounceService.reconnect()
                            ui { showSuccess(name) }
                            return
                        }
                        is PairingWire.Reply.Failed -> {
                            fail("Pairing failed", reply.message)
                            return
                        }
                        null -> Unit
                    }
                }
            }
        }

        private fun write(out: OutputStream, line: String) {
            out.write((line + "\n").toByteArray(Charsets.UTF_8))
            out.flush()
        }

        private fun closeAll() {
            try { connecting?.close() } catch (_: Exception) {}
            try { connected?.close() } catch (_: Exception) {}
            connected = null
        }
    }

    // MARK: - UI

    private fun buildUi() {
        val scroll = ScrollView(this).apply {
            setBackgroundColor(COLOR_BG)
            isFillViewport = true
        }
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(28), dp(20), dp(28))
        }
        scroll.addView(root, ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
        setContentView(scroll)

        titleView = TextView(this).apply {
            setTextColor(COLOR_TEXT)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 22f)
            typeface = Typeface.create("sans-serif", Typeface.BOLD)
        }
        detailView = TextView(this).apply {
            setTextColor(COLOR_MUTED)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            setPadding(0, dp(6), 0, 0)
            setLineSpacing(dp(2).toFloat(), 1f)
        }
        codeView = TextView(this).apply {
            setTextColor(COLOR_TEXT)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 44f)
            typeface = Typeface.create(Typeface.MONOSPACE, Typeface.BOLD)
            letterSpacing = 0.15f
            gravity = Gravity.CENTER
            background = rounded(COLOR_CARD, 16)
            setPadding(dp(16), dp(20), dp(16), dp(20))
            visibility = View.GONE
        }
        codeLabel = TextView(this).apply {
            text = "Pair only if your Mac shows the same code"
            setTextColor(COLOR_WARN)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            gravity = Gravity.CENTER
            visibility = View.GONE
        }
        macConfirmedView = TextView(this).apply {
            text = "Confirmed on Mac"
            setTextColor(COLOR_ACCENT)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            gravity = Gravity.CENTER
            visibility = View.GONE
        }
        actions = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }

        root.addView(titleView)
        root.addView(detailView)
        root.addView(codeView, params(top = 24))
        root.addView(codeLabel, params(top = 10))
        root.addView(macConfirmedView, params(top = 6))
        root.addView(actions, params(top = 8))
    }

    private fun showProgress(title: String, detail: String) {
        titleView.text = title
        titleView.setTextColor(COLOR_TEXT)
        detailView.text = detail
        detailView.visibility = if (detail.isEmpty()) View.GONE else View.VISIBLE
        codeView.visibility = View.GONE
        codeLabel.visibility = View.GONE
        macConfirmedView.visibility = View.GONE
    }

    private fun showCancelOnly() {
        actions.removeAllViews()
        actions.addView(button("Cancel", COLOR_CARD, COLOR_TEXT) {
            attempt?.cancel()
            attempt = null
            finish()
        }, params(top = 16))
    }

    private fun showSuccess(name: String) {
        showProgress("Paired with $name", "Bounce now connects to this Mac over USB or Wi-Fi.")
        titleView.setTextColor(COLOR_ACCENT)
        actions.removeAllViews()
        actions.addView(button("Done", COLOR_ACCENT, COLOR_BG) {
            startActivity(Intent(this, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP))
            finish()
        }, params(top = 16))
    }

    private fun showFailure(title: String, detail: String, retry: (() -> Unit)?) {
        attempt = null
        showProgress(title, detail)
        titleView.setTextColor(COLOR_WARN)
        actions.removeAllViews()
        if (retry != null) {
            actions.addView(button("Try again", COLOR_BUTTON, COLOR_TEXT) { retry() }, params(top = 16))
        }
        actions.addView(button("Close", COLOR_CARD, COLOR_TEXT) { finish() }, params(top = 8))
    }

    private fun button(label: String, background: Int, textColor: Int, monospace: Boolean = false, onClick: () -> Unit): Button =
        Button(this).apply {
            text = label
            isAllCaps = false
            setTextColor(textColor)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            typeface = if (monospace) Typeface.MONOSPACE else Typeface.create("sans-serif-medium", Typeface.NORMAL)
            this.background = rounded(background, 12)
            stateListAnimator = null
            minHeight = 0
            minimumHeight = 0
            setPadding(dp(14), dp(12), dp(14), dp(12))
            setOnClickListener { onClick() }
        }

    private fun rounded(color: Int, radiusDp: Int): GradientDrawable =
        GradientDrawable().apply {
            setColor(color)
            cornerRadius = dp(radiusDp).toFloat()
        }

    private fun params(top: Int = 0): LinearLayout.LayoutParams =
        LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
            topMargin = dp(top)
        }

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density).toInt()
}
