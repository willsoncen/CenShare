package cn.cen.censhare.net

import android.content.Context
import android.util.Log
import cn.cen.censhare.model.DeviceRegistry
import cn.cen.censhare.model.Protocol
import org.json.JSONObject
import java.io.File

/**
 * Android 内嵌 Tailscale 节点（userspace tsnet，JNI 调用 libtsnet.so）。
 * 不建系统 TUN、不占 Pixel 上的谷歌 VPN 位置。
 * - 出站：在 127.0.0.1 开本地 HTTP 代理，TransferManager 走 Tailscale 层时经此代理拨 100.x:53317。
 * - 入站：tsnet 监听 :53317 转发到本机 127.0.0.1:53317（ReceiverServer）。
 * 若 libtsnet.so 未加载或节点未就绪，快速返回 null/0，自动降级到中转，不崩溃。
 */
class TsnetBridge(
    private val context: Context,
    private val registry: DeviceRegistry,
) {
    data class Status(
        val state: String,
        val ip: String? = null,
        val proxyPort: Int = 0,
        val authUrl: String? = null,
        val error: String? = null,
    ) {
        fun label(): String = when (state) {
            "unavailable" -> "未内置节点库"
            "disabled" -> "已关闭"
            "starting" -> "正在连接 Tailscale…"
            "needs_auth" -> "需要浏览器授权登录"
            "connected" -> "已连接 (${ip.orEmpty()})"
            "error" -> "异常：${error.orEmpty()}"
            else -> "未连接"
        }
    }

    var onConnectedIp: ((String) -> Unit)? = null
    var onStatusChanged: ((Status) -> Unit)? = null

    @Volatile
    var latestStatus: Status = Status("stopped")
        private set

    private var pollThread: Thread? = null
    private var lastReportedIp: String? = null

    private external fun nativeSetInterfaces(interfacesJson: String)

    private external fun nativeStart(
        stateDir: String,
        hostname: String,
        authKey: String,
        controlUrl: String,
        forwardPort: Int,
    )

    private external fun nativeStop()

    private external fun nativeStatusJson(): String

    fun start() {
        stop()
        if (!nativeLoaded) {
            latestStatus = Status("unavailable")
            return
        }
        if (!registry.tailscaleEnabled) {
            latestStatus = Status("disabled")
            return
        }
        val stateDir = File(context.filesDir, "tsnet").apply { mkdirs() }.absolutePath
        latestStatus = Status("starting")
        try {
            runCatching { nativeSetInterfaces(collectInterfacesJson()) }
            nativeStart(
                stateDir,
                registry.deviceName,
                registry.tailscaleAuthKey,
                registry.tailscaleControlUrl,
                Protocol.PORT,
            )
        } catch (e: Throwable) {
            Log.w(TAG, "tsnet nativeStart failed: ${e.message}")
            latestStatus = Status("error", error = e.message)
            return
        }
        startPolling()
    }

    private fun collectInterfacesJson(): String {
        val arr = org.json.JSONArray()
        val ifaces = java.net.NetworkInterface.getNetworkInterfaces() ?: return "[]"
        while (ifaces.hasMoreElements()) {
            val iface = ifaces.nextElement()
            val addrs = org.json.JSONArray()
            for (ia in iface.interfaceAddresses) {
                val host = ia.address?.hostAddress?.substringBefore('%') ?: continue
                addrs.put("$host/${ia.networkPrefixLength}")
            }
            arr.put(JSONObject().apply {
                put("name", iface.name)
                put("index", iface.index)
                put("mtu", runCatching { iface.mtu }.getOrDefault(1500))
                put("up", runCatching { iface.isUp }.getOrDefault(true))
                put("loopback", runCatching { iface.isLoopback }.getOrDefault(false))
                put("multicast", runCatching { iface.supportsMulticast() }.getOrDefault(false))
                put("addrs", addrs)
            })
        }
        return arr.toString()
    }

    fun stop() {
        pollThread?.interrupt()
        pollThread = null
        if (nativeLoaded) {
            runCatching { nativeStop() }
        }
        latestStatus = Status("stopped")
    }

    fun currentIp(): String? = latestStatus.takeIf { it.state == "connected" }?.ip

    fun currentProxyPort(): Int =
        latestStatus.takeIf { it.state == "connected" }?.proxyPort ?: 0

    private fun startPolling() {
        pollThread = Thread {
            try {
                while (!Thread.currentThread().isInterrupted) {
                    val raw = runCatching { nativeStatusJson() }.getOrNull()
                    if (!raw.isNullOrBlank()) {
                        val json = runCatching { JSONObject(raw) }.getOrNull()
                        if (json != null) {
                            val st = Status(
                                state = json.optString("state", "stopped"),
                                ip = json.optString("ip").ifBlank { null },
                                proxyPort = json.optInt("proxyPort", 0),
                                authUrl = json.optString("authUrl").ifBlank { null },
                                error = json.optString("error").ifBlank { null },
                            )
                            val prev = latestStatus
                            latestStatus = st
                            if (st != prev) {
                                onStatusChanged?.invoke(st)
                            }
                            if (st.state == "connected" && st.ip != null && st.ip != lastReportedIp) {
                                lastReportedIp = st.ip
                                onConnectedIp?.invoke(st.ip)
                            }
                        }
                    }
                    Thread.sleep(1000)
                }
            } catch (_: InterruptedException) {
            }
        }.apply {
            name = "censhare-tsnet-poll"
            isDaemon = true
            start()
        }
    }

    companion object {
        private const val TAG = "TsnetBridge"

        @Volatile
        var instance: TsnetBridge? = null

        val nativeLoaded: Boolean = try {
            System.loadLibrary("tsnet")
            true
        } catch (_: UnsatisfiedLinkError) {
            Log.i(TAG, "libtsnet.so not bundled; embedded Tailscale disabled")
            false
        }
    }
}
