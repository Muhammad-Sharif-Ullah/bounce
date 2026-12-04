package com.bounce.app

import org.json.JSONObject

data class CallEvent(
    val state: String,
    val number: String?,
    val durationSec: Int? = null,
    val name: String? = null,
    val photo: String? = null
) {
    fun json(): String {
        val payload = JSONObject()
        payload.put("v", 2)
        payload.put("type", "call")
        payload.put("state", state)
        payload.put("number", (number ?: "").take(OutboundQueue.MAX_TEXT))
        payload.put("ts", System.currentTimeMillis() / 1000.0)
        if (durationSec != null) payload.put("durationSec", durationSec)
        if (!name.isNullOrEmpty()) payload.put("name", name.take(OutboundQueue.MAX_TEXT))
        if (!photo.isNullOrEmpty()) payload.put("photo", photo)
        return payload.toString()
    }
}
