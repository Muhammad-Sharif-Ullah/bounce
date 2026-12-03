package com.droidbridge.app

import org.json.JSONObject

data class CallEvent(
    val state: String,
    val number: String?,
    val durationSec: Int? = null
) {
    fun json(): String {
        val payload = JSONObject()
        payload.put("v", 1)
        payload.put("type", "call")
        payload.put("state", state)
        payload.put("number", number ?: "")
        payload.put("ts", System.currentTimeMillis() / 1000.0)
        if (durationSec != null) payload.put("durationSec", durationSec)
        return payload.toString()
    }
}
