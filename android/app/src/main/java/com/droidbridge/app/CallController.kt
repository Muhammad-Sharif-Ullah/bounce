package com.droidbridge.app

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.telecom.TelecomManager

/** Answers and ends calls on behalf of the Mac remote. */
object CallController {
    fun answer(context: Context): String? {
        if (!hasPermission(context)) return "Phone permission missing — grant it in the app"
        val telecom = context.getSystemService(TelecomManager::class.java)
            ?: return "Telecom service unavailable"
        return try {
            telecom.acceptRingingCall()
            null
        } catch (error: SecurityException) {
            "Android blocked the answer: ${error.message ?: "permission"}"
        } catch (error: Exception) {
            error.message ?: "No ringing call to answer"
        }
    }

    fun hangUp(context: Context): String? {
        if (!hasPermission(context)) return "Phone permission missing — grant it in the app"
        val telecom = context.getSystemService(TelecomManager::class.java)
            ?: return "Telecom service unavailable"
        return try {
            telecom.endCall()
            null
        } catch (error: SecurityException) {
            "Android blocked the hang-up: ${error.message ?: "permission"}"
        } catch (error: Exception) {
            error.message ?: "Hang-up failed"
        }
    }

    /** Places an outgoing call. Falls back to the dialer if calling is blocked. */
    fun dial(context: Context, number: String): String? {
        val uri = Uri.fromParts("tel", number.filter { it.isDigit() || it == '+' || it == '*' || it == '#' }, null)
        if (context.checkSelfPermission(Manifest.permission.CALL_PHONE) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            val call = Intent(Intent.ACTION_CALL, uri).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            try {
                context.startActivity(call)
                return null
            } catch (_: SecurityException) {
                // Blocked by the system — open the dialer instead.
            } catch (error: Exception) {
                return error.message ?: "Could not place the call"
            }
        }
        return try {
            context.startActivity(
                Intent(Intent.ACTION_DIAL, uri).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            )
            "Opened the dialer — tap the call button on the phone"
        } catch (error: Exception) {
            error.message ?: "Could not open the dialer"
        }
    }

    private fun hasPermission(context: Context): Boolean =
        context.checkSelfPermission(Manifest.permission.ANSWER_PHONE_CALLS) ==
            PackageManager.PERMISSION_GRANTED
}
