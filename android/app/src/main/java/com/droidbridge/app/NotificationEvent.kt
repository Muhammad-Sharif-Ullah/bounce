package com.droidbridge.app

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
        payload.put("v", 1)
        payload.put("type", "notification")
        payload.put("app", app)
        payload.put("package", packageName)
        payload.put("title", title)
        payload.put("body", body)
        payload.put("key", key)
        payload.put("canReply", canReply)
        if (icon != null) payload.put("icon", icon)
        payload.put("ts", postedAt / 1000.0)
        return payload.toString()
    }
}
