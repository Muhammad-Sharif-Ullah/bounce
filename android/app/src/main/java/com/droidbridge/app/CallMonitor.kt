package com.droidbridge.app

import android.content.Context
import android.telephony.PhoneStateListener
import android.telephony.TelephonyManager

/** Turns telephony state changes into ringing / answered / missed / ended events. */
class CallMonitor(
    private val context: Context,
    private val onEvent: (CallEvent) -> Unit
) {
    private val telephony = context.getSystemService(TelephonyManager::class.java)
    private var lastState = TelephonyManager.CALL_STATE_IDLE
    private var answeredAt = 0L
    private var ringNumber: String? = null
    private var answered = false
    private var started = false

    @Suppress("DEPRECATION")
    private val listener = object : PhoneStateListener() {
        override fun onCallStateChanged(state: Int, phoneNumber: String?) {
            if (!started) return
            handle(state, phoneNumber)
        }
    }

    fun start() {
        if (started) return
        started = true
        @Suppress("DEPRECATION")
        telephony.listen(listener, PhoneStateListener.LISTEN_CALL_STATE)
        BridgeState.log("Call monitoring active")
    }

    fun stop() {
        if (!started) return
        started = false
        @Suppress("DEPRECATION")
        telephony.listen(listener, PhoneStateListener.LISTEN_NONE)
    }

    private fun handle(state: Int, rawNumber: String?) {
        val number = rawNumber?.takeIf { it.isNotBlank() } ?: ringNumber

        when (state) {
            TelephonyManager.CALL_STATE_RINGING -> {
                if (lastState == TelephonyManager.CALL_STATE_RINGING) return
                ringNumber = number
                answered = false
                answeredAt = 0L
                BridgeState.log("Incoming call ${number ?: "(unknown)"}")
                val contact = ContactLookup.lookup(context, number)
                onEvent(
                    CallEvent(
                        state = "ringing",
                        number = number,
                        name = contact.name,
                        photo = contact.photo
                    )
                )
            }

            TelephonyManager.CALL_STATE_OFFHOOK -> {
                if (lastState == TelephonyManager.CALL_STATE_RINGING) {
                    answered = true
                    answeredAt = System.currentTimeMillis()
                    BridgeState.log("Call answered ${number ?: ""}".trim())
                    val contact = ContactLookup.lookup(context, number)
                    onEvent(
                        CallEvent(
                            state = "answered",
                            number = number,
                            name = contact.name,
                            photo = contact.photo
                        )
                    )
                }
            }

            TelephonyManager.CALL_STATE_IDLE -> {
                when {
                    lastState == TelephonyManager.CALL_STATE_RINGING && !answered -> {
                        BridgeState.log("Missed call ${number ?: ""}".trim())
                        val contact = ContactLookup.lookup(context, number)
                        onEvent(
                            CallEvent(
                                state = "missed",
                                number = number,
                                name = contact.name,
                                photo = contact.photo
                            )
                        )
                    }
                    lastState == TelephonyManager.CALL_STATE_OFFHOOK -> {
                        val duration = if (answeredAt > 0) {
                            ((System.currentTimeMillis() - answeredAt) / 1000).toInt()
                        } else {
                            0
                        }
                        BridgeState.log("Call ended ${number ?: ""} (${duration}s)".trim())
                        onEvent(CallEvent("ended", number, duration))
                    }
                }
                ringNumber = null
                answered = false
                answeredAt = 0L
            }
        }
        lastState = state
    }
}
