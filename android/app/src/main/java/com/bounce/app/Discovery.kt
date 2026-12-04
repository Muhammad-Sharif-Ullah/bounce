package com.bounce.app

import android.content.Context
import android.net.wifi.WifiManager
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.SocketTimeoutException

/** UDP broadcast probe used to find the Mac on the local network. */
object Discovery {
    const val PORT = 8766

    /** Reply format: `BOUNCE:<port>:<first 16 hex chars of the Mac's certificate fingerprint>`. */
    private val REPLY = Regex("^BOUNCE:\\d+:([0-9a-fA-F]{16})$")

    /** The fingerprint prefix (lowercase hex) of a discovery reply, or null if it is not one. */
    fun parseReply(text: String): String? =
        REPLY.matchEntire(text.trim())?.groupValues?.get(1)?.lowercase()

    /** Every Mac that answered the probe, as (host, fingerprint prefix), in reply order. */
    fun findMacs(context: Context): List<Pair<String, String>> {
        val found = LinkedHashMap<String, String>()
        var socket: DatagramSocket? = null
        try {
            socket = DatagramSocket().apply {
                broadcast = true
                soTimeout = 400
            }
            val probe = "BOUNCE?".toByteArray()
            val targets = linkedSetOf(InetAddress.getByName("255.255.255.255"))
            subnetBroadcast(context)?.let { targets.add(it) }
            for (address in targets) {
                socket.send(DatagramPacket(probe, probe.size, address, PORT))
            }

            val buffer = ByteArray(128)
            var deadline = System.currentTimeMillis() + 1600
            while (System.currentTimeMillis() < deadline) {
                val packet = DatagramPacket(buffer, buffer.size)
                try {
                    socket.receive(packet)
                } catch (_: SocketTimeoutException) {
                    continue
                }
                val prefix = parseReply(String(packet.data, 0, packet.length, Charsets.UTF_8)) ?: continue
                val host = packet.address.hostAddress ?: continue
                if (found.isEmpty()) {
                    // Other Macs on the network answer at about the same time; don't wait the full window.
                    deadline = minOf(deadline, System.currentTimeMillis() + 300)
                    socket.soTimeout = 150
                }
                found.putIfAbsent(host, prefix)
            }
        } catch (_: Exception) {
            // Discovery is best effort.
        } finally {
            socket?.close()
        }
        return found.map { it.key to it.value }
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
