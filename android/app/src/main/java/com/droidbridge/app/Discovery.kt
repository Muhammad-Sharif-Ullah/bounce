package com.droidbridge.app

import android.content.Context
import android.net.wifi.WifiManager
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.SocketTimeoutException

/** UDP broadcast probe used to find the Mac on the local network. */
object Discovery {
    const val PORT = 8766

    fun findMac(context: Context): String? {
        var socket: DatagramSocket? = null
        try {
            socket = DatagramSocket().apply {
                broadcast = true
                soTimeout = 400
            }
            val probe = "DROIDBRIDGE?".toByteArray()
            val targets = linkedSetOf(InetAddress.getByName("255.255.255.255"))
            subnetBroadcast(context)?.let { targets.add(it) }
            for (address in targets) {
                socket.send(DatagramPacket(probe, probe.size, address, PORT))
            }

            val buffer = ByteArray(128)
            val deadline = System.currentTimeMillis() + 1600
            while (System.currentTimeMillis() < deadline) {
                val packet = DatagramPacket(buffer, buffer.size)
                try {
                    socket.receive(packet)
                } catch (_: SocketTimeoutException) {
                    continue
                }
                val text = String(packet.data, 0, packet.length).trim()
                if (text.startsWith("DROIDBRIDGE:")) {
                    return packet.address.hostAddress
                }
            }
        } catch (_: Exception) {
            // Discovery is best effort.
        } finally {
            socket?.close()
        }
        return null
    }

    @Suppress("DEPRECATION")
    private fun subnetBroadcast(context: Context): InetAddress? {
        return try {
            val wifi = context.applicationContext.getSystemService(WifiManager::class.java) ?: return null
            val info = wifi.dhcpInfo ?: return null
            if (info.ipAddress == 0 || info.netmask == 0) return null
            val broadcast = (info.ipAddress and info.netmask) or info.netmask.inv()
            InetAddress.getByAddress(
                byteArrayOf(
                    (broadcast and 0xff).toByte(),
                    ((broadcast shr 8) and 0xff).toByte(),
                    ((broadcast shr 16) and 0xff).toByte(),
                    ((broadcast shr 24) and 0xff).toByte()
                )
            )
        } catch (_: Exception) {
            null
        }
    }
}
