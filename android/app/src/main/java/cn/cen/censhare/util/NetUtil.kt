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

    /** 判断是否为 Tailscale CGNAT 网段 100.64.0.0/10（排除公网 100.x） */
    fun isTailscaleIp(ip: String?): Boolean {
        if (ip.isNullOrBlank()) return false
        val parts = ip.split('.')
        if (parts.size != 4) return false
        val a = parts[0].toIntOrNull() ?: return false
        val b = parts[1].toIntOrNull() ?: return false
        return a == 100 && b in 64..127
    }

    /** 当前 WiFi 的局域网 IPv4（如 192.168.1.42），拿不到返回 null */
    @Suppress("DEPRECATION")
    fun lanIp(context: Context): String? {
        // 优先从 ConnectivityManager 读取 Wi-Fi 网络的 LinkProperties（Android 12–16 与 VPN 共存时更准确）
        try {
            val cm = context.applicationContext
                .getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            if (cm != null) {
                for (net in cm.allNetworks) {
                    val caps = cm.getNetworkCapabilities(net) ?: continue
                    if (!caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) continue
                    val lp = cm.getLinkProperties(net) ?: continue
                    for (la in lp.linkAddresses) {
                        val addr = la.address
                        val host = addr.hostAddress ?: continue
                        if (addr is Inet4Address && !addr.isLoopbackAddress && !isTailscaleIp(host)) {
                            return host
                        }
                    }
                }
            }
        } catch (_: Exception) {
            // fallback below
        }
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

    /** Tailscale 接口（tailscale0/tun）上的 100.64.0.0/10 地址，排除蜂窝数据 CGNAT 接口 */
    fun tailscaleIp(): String? {
        return try {
            val ifaces = NetworkInterface.getNetworkInterfaces() ?: return null
            var fallback: String? = null
            while (ifaces.hasMoreElements()) {
                val iface = ifaces.nextElement()
                if (!iface.isUp || iface.isLoopback) continue
                val name = iface.name.lowercase()
                if (name.startsWith("rmnet") || name.startsWith("ccmni") || name.startsWith("pdp")) continue
                val addrs = iface.inetAddresses
                while (addrs.hasMoreElements()) {
                    val addr = addrs.nextElement()
                    val host = addr.hostAddress
                    if (addr is Inet4Address && isTailscaleIp(host)) {
                        if (name.contains("tailscale") || name.startsWith("tun")) {
                            return host
                        }
                        if (fallback == null) fallback = host
                    }
                }
            }
            fallback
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
