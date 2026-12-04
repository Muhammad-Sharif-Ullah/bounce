package com.droidbridge.app

import android.Manifest
import android.app.Activity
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
        private const val COLOR_BG = 0xFF0B0F14.toInt()
        private const val COLOR_CARD = 0xFF151B23.toInt()
        private const val COLOR_TEXT = 0xFFE6EDF3.toInt()
        private const val COLOR_MUTED = 0xFF8B98A5.toInt()
        private const val COLOR_ACCENT = 0xFF3DDC84.toInt()
        private const val COLOR_WARN_BG = 0xFF2A2214.toInt()
        private const val COLOR_WARN = 0xFFF2C14E.toInt()
        private const val COLOR_BUTTON = 0xFF1E2630.toInt()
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
            BridgeService.start(this)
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
                BridgeService.start(this)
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
            text = "DroidBridge"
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
            text = "USB: adb reverse tcp:8765 tcp:8765\n" +
                "Wi-Fi: phone and Mac on the same network, no setup needed."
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

    private fun hostField(): EditText = EditText(this).apply {
        hint = "Mac IP — leave blank for auto-discovery"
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
            BridgeService.stop(this)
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
        val service = BridgeService.instance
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
            text = "Keeps the Wi-Fi link alive when the screen is off. OPPO, Xiaomi and Samsung also need DroidBridge allowed in their own battery settings."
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
        BridgeService.start(this)
        refresh()
    }

    private fun refresh() {
        statusTitle.text = BridgeState.status
        val parts = mutableListOf<String>()
        parts += if (BridgeState.connected) "Mac ${BridgeState.host}" else "No Mac link"
        parts += BridgeState.device
        if (BridgeState.transport != "—") parts += BridgeState.transport.uppercase()
        statusDetail.text = parts.joinToString(" · ")

        (statusDot.background as? GradientDrawable)?.setColor(
            if (BridgeState.connected) COLOR_ACCENT else COLOR_MUTED
        )

        startButton.isEnabled = !BridgeState.running
        stopButton.isEnabled = BridgeState.running
        logView.text = BridgeState.tail(12)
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
