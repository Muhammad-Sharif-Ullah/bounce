package com.bounce.app

import org.json.JSONObject

data class NotificationEvent(
    val app: String,
    val packageName: String,
    val title: String,
    val body: String,
    val key: String,
    val postedAt: Long,
    val canReply: Boolean = false,
    val icon: String? = null
) {
    fun json(): String {
        val payload = JSONObject()
        payload.put("v", 2)
        payload.put("type", "notification")
        payload.put("app", app.take(OutboundQueue.MAX_TEXT))
        payload.put("package", packageName)
        payload.put("title", title.take(OutboundQueue.MAX_TEXT))
        payload.put("body", body.take(OutboundQueue.MAX_TEXT))
        payload.put("key", key)
        payload.put("canReply", canReply)
        if (icon != null) payload.put("icon", icon)
        payload.put("ts", postedAt / 1000.0)
        return payload.toString()
    }
}
