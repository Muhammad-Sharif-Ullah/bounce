package com.bounce.app

import android.Manifest
import android.app.Activity
import android.app.AlertDialog
import android.content.ComponentName
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.net.Uri
import android.provider.Settings
import android.text.InputType
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast

class MainActivity : Activity() {
    companion object {
        internal const val COLOR_BG = 0xFF0B0F14.toInt()
        internal const val COLOR_CARD = 0xFF151B23.toInt()
        internal const val COLOR_TEXT = 0xFFE6EDF3.toInt()
        internal const val COLOR_MUTED = 0xFF8B98A5.toInt()
        internal const val COLOR_ACCENT = 0xFF3DDC84.toInt()
        internal const val COLOR_WARN_BG = 0xFF2A2214.toInt()
        internal const val COLOR_WARN = 0xFFF2C14E.toInt()
        internal const val COLOR_BUTTON = 0xFF1E2630.toInt()
        private const val REQUEST_PERMISSIONS = 100
    }

    private lateinit var prefs: Prefs
    private lateinit var statusDot: View
    private lateinit var statusTitle: TextView
    private lateinit var statusDetail: TextView
    private lateinit var hostInput: EditText
    private lateinit var portInput: EditText
    private lateinit var startButton: Button
    private lateinit var stopButton: Button
    private lateinit var permissionCard: LinearLayout
    private lateinit var notificationAccessText: TextView
    private lateinit var batteryText: TextView
    private lateinit var logView: TextView
    private lateinit var pairedList: LinearLayout
    /** The paired-Mac JSON the list was last built from; rebuilt only when it changes. */
    private var shownPaired: String? = null

    private val askedPermissions = mutableSetOf<String>()
    private val handler = Handler(Looper.getMainLooper())
    private val tick = object : Runnable {
        override fun run() {
            refresh()
            handler.postDelayed(this, 1000)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        prefs = Prefs(this)
        window.statusBarColor = COLOR_BG
        window.navigationBarColor = COLOR_BG
        buildUi()

        if (hasPhonePermission()) {
            BounceService.start(this)
        } else {
            requestPermissions(missingPermissions().toTypedArray(), REQUEST_PERMISSIONS)
        }
    }

    override fun onResume() {
        super.onResume()
        refresh()
        promptForMissingPermissions()
        handler.removeCallbacks(tick)
        handler.post(tick)
    }

    /** Ask once per missing permission, without blocking the bridge. */
    private fun promptForMissingPermissions() {
        if (!hasPhonePermission()) return
        val missing = (missingPermissions() + optionalPermissions())
            .filter { it !in askedPermissions }
        if (missing.isEmpty()) return
        askedPermissions += missing
        requestPermissions(missing.toTypedArray(), REQUEST_PERMISSIONS)
    }

    override fun onPause() {
        handler.removeCallbacks(tick)
        super.onPause()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQUEST_PERMISSIONS) {
            if (hasPhonePermission()) {
                BounceService.start(this)
            } else {
                toast("Phone permission is required to detect calls")
            }
            refresh()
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

        root.addView(TextView(this).apply {
            text = "Bounce"
            setTextColor(COLOR_TEXT)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 26f)
            typeface = Typeface.create("sans-serif", Typeface.BOLD)
        })
        root.addView(TextView(this).apply {
            text = "Call alerts from your phone to your Mac."
            setTextColor(COLOR_MUTED)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            setPadding(0, dp(4), 0, 0)
        })

        root.addView(statusCard(), params(top = 20))
        root.addView(sectionLabel("Paired Macs"), params(top = 22))
        root.addView(pairedCard(), params(top = 10))
        root.addView(sectionLabel("Connection"), params(top = 22))
        root.addView(hostField(), params(top = 10))
        root.addView(portField(), params(top = 8))
        root.addView(buttonRow(), params(top = 12))
        root.addView(testButton(), params(top = 8))
        root.addView(permissionCardView(), params(top = 12))
        root.addView(notificationAccessCard(), params(top = 12))
        root.addView(batteryCard(), params(top = 12))

        root.addView(sectionLabel("Activity"), params(top = 22))
        logView = TextView(this).apply {
            setTextColor(0xFF9FB0C0.toInt())
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 10.5f)
            typeface = Typeface.MONOSPACE
            background = rounded(COLOR_CARD, 12)
            setPadding(dp(12), dp(12), dp(12), dp(12))
            text = "Waiting for events…"
            setTextIsSelectable(true)
        }
        root.addView(logView, params(top = 8))

        root.addView(TextView(this).apply {
            text = "Pair once: on your Mac open Pair a phone, then scan its QR code with the camera or tap Pair with code.\n" +
                "USB: adb reverse tcp:8765 tcp:8765\n" +
                "Wi-Fi: phone and Mac on the same network; paired Macs are found automatically."
            setTextColor(COLOR_MUTED)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 10.5f)
            setPadding(0, dp(16), 0, 0)
            setLineSpacing(dp(2).toFloat(), 1f)
        })
    }

    private fun statusCard(): LinearLayout {
        val card = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = rounded(COLOR_CARD, 16)
            setPadding(dp(16), dp(14), dp(16), dp(14))
        }
        val row = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        statusDot = View(this).apply {
            background = dot(COLOR_MUTED)
            layoutParams = LinearLayout.LayoutParams(dp(9), dp(9)).apply { rightMargin = dp(9) }
        }
        statusTitle = TextView(this).apply {
            text = "Idle"
            setTextColor(COLOR_TEXT)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
        }
        row.addView(statusDot)
        row.addView(statusTitle)
        statusDetail = TextView(this).apply {
            text = "Not connected"
            setTextColor(COLOR_MUTED)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            setPadding(0, dp(7), 0, 0)
        }
        card.addView(row)
        card.addView(statusDetail)
        return card
    }

    private fun pairedCard(): LinearLayout {
        val card = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = rounded(COLOR_CARD, 12)
            setPadding(dp(14), dp(12), dp(14), dp(12))
        }
        pairedList = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        card.addView(pairedList)
        card.addView(actionButton("Pair with code", COLOR_BUTTON, COLOR_TEXT) {
            startActivity(Intent(this, PairActivity::class.java)
                .putExtra(PairActivity.EXTRA_MODE, PairActivity.MODE_CODE))
        }, params(top = 10))
        card.addView(TextView(this).apply {
            text = "Or scan the QR code in Pair a phone on your Mac with the camera app."
            setTextColor(COLOR_MUTED)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 10.5f)
            setPadding(0, dp(8), 0, 0)
        })
        return card
    }

    private fun refreshPaired() {
        val store = prefs.pairedMacs()
        val json = store.toJson()
        if (json == shownPaired) return
        shownPaired = json
        pairedList.removeAllViews()
        val macs = store.all().sortedByDescending { it.lastUsed }
        if (macs.isEmpty()) {
            pairedList.addView(TextView(this).apply {
                text = "Not paired yet. Bounce only connects to Macs you pair with."
                setTextColor(COLOR_WARN)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            })
            return
        }
        macs.forEachIndexed { index, mac ->
            val row = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
            }
            val text = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
            text.addView(TextView(this).apply {
                this.text = mac.name.ifBlank { "Mac" }
                setTextColor(COLOR_TEXT)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
                typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            })
            text.addView(TextView(this).apply {
                this.text = (listOf(mac.fingerprint.take(16)) + mac.lastHosts.take(1)).joinToString(" · ")
                setTextColor(COLOR_MUTED)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 10.5f)
                typeface = Typeface.MONOSPACE
                setPadding(0, dp(2), 0, 0)
            })
            row.addView(text, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            row.addView(actionButton("Forget", COLOR_BUTTON, COLOR_WARN) { confirmForget(mac) },
                LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT))
            pairedList.addView(row, params(top = if (index == 0) 0 else 10))
        }
    }

    private fun confirmForget(mac: PairedMac) {
        val name = mac.name.ifBlank { "this Mac" }
        AlertDialog.Builder(this)
            .setTitle("Forget $name?")
            .setMessage("Bounce stops connecting to this Mac until you pair with it again.")
            .setPositiveButton("Forget") { _, _ ->
                prefs.pairedMacs().remove(mac.fingerprint)
                if (prefs.usbFingerprint == mac.fingerprint) prefs.usbFingerprint = ""
                BounceService.reconnect()
                refresh()
            }
            .setNegativeButton("Cancel", null)
            .show()
    }

    private fun hostField(): EditText = EditText(this).apply {
        hint = "Mac IP (optional) — fallback if a paired Mac isn't found"
        setText(prefs.host)
        setTextColor(COLOR_TEXT)
        setHintTextColor(COLOR_MUTED)
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
        inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
        background = rounded(COLOR_CARD, 12)
        setPadding(dp(14), dp(12), dp(14), dp(12))
        isSingleLine = true
        hostInput = this
    }

    private fun portField(): EditText = EditText(this).apply {
        hint = "Port"
        setText(prefs.port.toString())
        setTextColor(COLOR_TEXT)
        setHintTextColor(COLOR_MUTED)
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
        inputType = InputType.TYPE_CLASS_NUMBER
        background = rounded(COLOR_CARD, 12)
        setPadding(dp(14), dp(12), dp(14), dp(12))
        isSingleLine = true
        portInput = this
    }

    private fun buttonRow(): LinearLayout {
        val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        startButton = actionButton("Start bridge", COLOR_ACCENT, COLOR_BG) {
            startBridge()
        }
        stopButton = actionButton("Stop", COLOR_CARD, COLOR_TEXT) {
            BounceService.stop(this)
            refresh()
        }
        row.addView(startButton, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
            rightMargin = dp(5)
        })
        row.addView(stopButton, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
            leftMargin = dp(5)
        })
        return row
    }

    private fun testButton(): Button = actionButton("Send test alert", COLOR_CARD, COLOR_TEXT) {
        val service = BounceService.instance
        if (service == null) {
            toast("Start the bridge first")
        } else {
            service.sendTestAlert()
        }
    }

    private fun notificationAccessCard(): LinearLayout {
        val card = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = rounded(COLOR_CARD, 12)
            setPadding(dp(14), dp(12), dp(14), dp(12))
        }
        card.addView(TextView(this).apply {
            text = "App notifications"
            setTextColor(COLOR_TEXT)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
        })
        notificationAccessText = TextView(this).apply {
            text = "Checking notification access…"
            setTextColor(COLOR_MUTED)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
            setPadding(0, dp(4), 0, 0)
        }
        card.addView(notificationAccessText)
        card.addView(actionButton("Open notification access", COLOR_BUTTON, COLOR_TEXT) {
            openNotificationSettings()
        }, params(top = 8))
        card.addView(TextView(this).apply {
            text = "Mirrors WhatsApp, Messenger and other app alerts to your Mac."
            setTextColor(COLOR_MUTED)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 10.5f)
            setPadding(0, dp(8), 0, 0)
        })
        return card
    }

    private fun batteryCard(): LinearLayout {
        val card = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = rounded(COLOR_CARD, 12)
            setPadding(dp(14), dp(12), dp(14), dp(12))
        }
        card.addView(TextView(this).apply {
            text = "Background connection"
            setTextColor(COLOR_TEXT)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
        })
        batteryText = TextView(this).apply {
            text = "Checking battery settings…"
            setTextColor(COLOR_MUTED)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
            setPadding(0, dp(4), 0, 0)
        }
        card.addView(batteryText)
        card.addView(actionButton("Allow background running", COLOR_BUTTON, COLOR_TEXT) {
            openBatterySettings()
        }, params(top = 8))
        card.addView(TextView(this).apply {
            text = "Keeps the Wi-Fi link alive when the screen is off. OPPO, Xiaomi and Samsung also need Bounce allowed in their own battery settings."
            setTextColor(COLOR_MUTED)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 10.5f)
            setPadding(0, dp(8), 0, 0)
        })
        return card
    }

    private fun permissionCardView(): LinearLayout {
        val card = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = rounded(COLOR_WARN_BG, 12)
            setPadding(dp(14), dp(12), dp(14), dp(12))
            visibility = View.GONE
        }
        card.addView(TextView(this).apply {
            text = "Phone permission is needed to read call state and caller numbers."
            setTextColor(COLOR_WARN)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.5f)
        })
        card.addView(actionButton("Grant permissions", COLOR_WARN, COLOR_BG) {
            requestPermissions(missingPermissions().toTypedArray(), REQUEST_PERMISSIONS)
        }, params(top = 8))
        permissionCard = card
        return card
    }

    // MARK: - Actions

    private fun startBridge() {
        val missing = missingPermissions()
        if (missing.isNotEmpty()) {
            requestPermissions(missing.toTypedArray(), REQUEST_PERMISSIONS)
            return
        }
        prefs.host = hostInput.text.toString()
        prefs.port = portInput.text.toString().toIntOrNull()?.coerceIn(1, 65535) ?: 8765
        portInput.setText(prefs.port.toString())
        BounceService.start(this)
        refresh()
    }

    private fun refresh() {
        statusTitle.text = BounceState.status
        val parts = mutableListOf<String>()
        parts += if (BounceState.connected) "Mac ${BounceState.host}" else "No Mac link"
        parts += BounceState.device
        if (BounceState.transport != "—") parts += BounceState.transport.uppercase()
        statusDetail.text = parts.joinToString(" · ")

        (statusDot.background as? GradientDrawable)?.setColor(
            if (BounceState.connected) COLOR_ACCENT else COLOR_MUTED
        )

        startButton.isEnabled = !BounceState.running
        stopButton.isEnabled = BounceState.running
        logView.text = BounceState.tail(12)
        refreshPaired()
        permissionCard.visibility =
            if (missingPermissions().isEmpty()) View.GONE else View.VISIBLE

        val notificationsOn = notificationAccessEnabled()
        notificationAccessText.text = if (notificationsOn) {
            "On — app alerts mirror to your Mac."
        } else {
            "Off — enable notification access in system settings."
        }
        notificationAccessText.setTextColor(if (notificationsOn) COLOR_ACCENT else COLOR_WARN)

        val power = getSystemService(PowerManager::class.java)
        val unrestricted = power?.isIgnoringBatteryOptimizations(packageName) == true
        batteryText.text = if (unrestricted) {
            "Unrestricted — the link stays up with the screen off."
        } else {
            "Optimized — Android may drop the Wi-Fi link when the screen sleeps."
        }
        batteryText.setTextColor(if (unrestricted) COLOR_ACCENT else COLOR_WARN)
    }

    private fun missingPermissions(): List<String> {
        val wanted = mutableListOf(
            Manifest.permission.READ_PHONE_STATE,
            Manifest.permission.READ_CALL_LOG,
            Manifest.permission.ANSWER_PHONE_CALLS,
            Manifest.permission.CALL_PHONE
        )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            wanted += Manifest.permission.POST_NOTIFICATIONS
        }
        return wanted.filter { checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
    }

    private fun optionalPermissions(): List<String> =
        listOf(Manifest.permission.READ_CONTACTS)

    private fun notificationAccessEnabled(): Boolean {
        val flat = Settings.Secure.getString(contentResolver, "enabled_notification_listeners") ?: return false
        val component = ComponentName(this, NotificationRelayService::class.java)
        return flat.split(":").any { ComponentName.unflattenFromString(it) == component }
    }

    private fun openBatterySettings() {
        val request = Intent(
            Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
            Uri.parse("package:$packageName")
        )
        try {
            startActivity(request)
        } catch (_: Exception) {
            try {
                startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
            } catch (_: Exception) {
                startActivity(Intent(Settings.ACTION_SETTINGS))
            }
        }
    }

    private fun openNotificationSettings() {
        try {
            startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
        } catch (_: Exception) {
            startActivity(Intent(Settings.ACTION_SETTINGS))
        }
    }

    private fun hasPhonePermission(): Boolean =
        checkSelfPermission(Manifest.permission.READ_PHONE_STATE) == PackageManager.PERMISSION_GRANTED

    // MARK: - Helpers

    private fun actionButton(label: String, background: Int, textColor: Int, onClick: () -> Unit): Button =
        Button(this).apply {
            text = label
            isAllCaps = false
            setTextColor(textColor)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            this.background = rounded(background, 12)
            stateListAnimator = null
            minHeight = 0
            minimumHeight = 0
            setPadding(dp(14), dp(12), dp(14), dp(12))
            setOnClickListener { onClick() }
        }

    private fun sectionLabel(text: String): TextView = TextView(this).apply {
        this.text = text.uppercase()
        setTextColor(COLOR_MUTED)
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 10f)
        letterSpacing = 0.12f
        typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
    }

    private fun rounded(color: Int, radiusDp: Int): GradientDrawable =
        GradientDrawable().apply {
            setColor(color)
            cornerRadius = dp(radiusDp).toFloat()
        }

    private fun dot(color: Int): GradientDrawable =
        GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(color)
        }

    private fun params(top: Int = 0, bottom: Int = 0): LinearLayout.LayoutParams =
        LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
            topMargin = dp(top)
            bottomMargin = dp(bottom)
        }

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density).toInt()

    private fun toast(text: String) {
        Toast.makeText(this, text, Toast.LENGTH_SHORT).show()
    }
}
