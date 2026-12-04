package com.droidbridge.app

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.net.Uri
import android.provider.ContactsContract

/** Resolves a caller number to a contact name and photo, when allowed. */
object ContactLookup {
    data class Contact(val name: String?, val photo: String?)

    private val empty = Contact(null, null)
    private val cache = LinkedHashMap<String, Contact>()

    fun lookup(context: Context, number: String?): Contact {
        if (number.isNullOrBlank()) return empty
        if (context.checkSelfPermission(Manifest.permission.READ_CONTACTS) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            return empty
        }

        synchronized(cache) { cache[number]?.let { return it } }

        val contact = query(context, number) ?: empty
        synchronized(cache) {
            cache[number] = contact
            while (cache.size > 200) {
                val oldest = cache.entries.firstOrNull() ?: break
                cache.remove(oldest.key)
            }
        }
        return contact
    }

    private fun query(context: Context, number: String): Contact? {
        val uri = Uri.withAppendedPath(
            ContactsContract.PhoneLookup.CONTENT_FILTER_URI,
            Uri.encode(number)
        )
        val projection = arrayOf(
            ContactsContract.PhoneLookup.DISPLAY_NAME,
            ContactsContract.PhoneLookup.PHOTO_THUMBNAIL_URI,
            ContactsContract.PhoneLookup.PHOTO_URI
        )
        return try {
            context.contentResolver.query(uri, projection, null, null, null)?.use { cursor ->
                if (!cursor.moveToFirst()) return@use null
                val name = cursor.getString(0)?.trim()?.takeIf { it.isNotEmpty() }
                val photoUri = (cursor.getString(1) ?: cursor.getString(2))
                    ?.takeIf { it.isNotEmpty() }
                Contact(
                    name = name,
                    photo = photoUri?.let { Images.fromUri(context, Uri.parse(it)) }
                )
            }
        } catch (_: Exception) {
            null
        }
    }
}
