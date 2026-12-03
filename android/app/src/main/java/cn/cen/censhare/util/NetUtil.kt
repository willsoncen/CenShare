package cn.cen.censhare.util

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.wifi.WifiManager
import cn.cen.censhare.model.AddressKind
import cn.cen.censhare.model.DeviceAddress
import java.net.Inet4Address
import java.net.NetworkInterface

/** 本机地址探测：局域网 IP 与 Tailscale IP（100.x） */
object NetUtil {

    /** 当前 WiFi 的局域网 IPv4（如 192.168.1.42），拿不到返回 null */
    @Suppress("DEPRECATION")
    fun lanIp(context: Context): String? {
        val wm = context.applicationContext
            .getSystemService(Context.WIFI_SERVICE) as? WifiManager ?: return null
        val ipInt = wm.connectionInfo?.ipAddress ?: return null
        if (ipInt == 0) return null
        // WifiInfo.ipAddress 是小端序
        val ip = "%d.%d.%d.%d".format(
            ipInt and 0xFF,
            (ipInt shr 8) and 0xFF,
            (ipInt shr 16) and 0xFF,
            (ipInt shr 24) and 0xFF,
        )
        return if (ip == "0.0.0.0") null else ip
    }

    /** Tailscale 接口（tailscale0）上的 100.x 地址；Pixel 走官方 Tailscale 客户端时可读到 */
    fun tailscaleIp(): String? {
        return try {
            val ifaces = NetworkInterface.getNetworkInterfaces() ?: return null
            while (ifaces.hasMoreElements()) {
                val iface = ifaces.nextElement()
                if (!iface.isUp || iface.isLoopback) continue
                val addrs = iface.inetAddresses
                while (addrs.hasMoreElements()) {
                    val addr = addrs.nextElement()
                    if (addr is Inet4Address && addr.hostAddress?.startsWith("100.") == true) {
                        return addr.hostAddress
                    }
                }
            }
            null
        } catch (_: Exception) {
            null
        }
    }

    /** 本机全部上报地址：局域网 + Tailscale（内嵌 tsnet 优先，其次系统接口/手填） */
    fun myAddresses(context: Context, manualTailscaleIp: String): List<DeviceAddress> {
        val list = mutableListOf<DeviceAddress>()
        lanIp(context)?.let { list += DeviceAddress(AddressKind.LAN, it) }
        val ts = cn.cen.censhare.net.TsnetBridge.instance?.currentIp()
            ?: tailscaleIp()
            ?: manualTailscaleIp.ifBlank { null }
        ts?.let { list += DeviceAddress(AddressKind.TAILSCALE, it) }
        return list
    }

    /** 是否联网（任意传输方式） */
    fun isOnline(context: Context): Boolean {
        val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            ?: return false
        val net = cm.activeNetwork ?: return false
        val caps = cm.getNetworkCapabilities(net) ?: return false
        return caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
    }
}
