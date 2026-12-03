package cn.cen.censhare.model

import android.content.Context
import android.content.SharedPreferences
import java.util.UUID

/**
 * 协议常量（CenShare Protocol v1，见 ../protocol/PROTOCOL.md）
 */
object Protocol {
    const val VERSION = "1.0.0"
    const val PORT = 53317                       // 直连接收端口
    const val CHUNK_SIZE = 1024 * 1024          // 1 MiB
    const val MAX_FILE_SIZE = 2L * 1024 * 1024 * 1024  // 单文件 ≤ 2 GiB
    const val DIRECT_TIMEOUT_MS = 3000L         // 每层直连尝试 3 秒
    const val RELAY_CHUNK_TIMEOUT_MS = 30_000L  // 中转单块 30 秒
    const val HEARTBEAT_INTERVAL_MS = 15_000L   // 心跳 15 秒
    const val MULTICAST_GROUP = "224.0.0.167"   // 局域网组播地址
    const val MULTICAST_PORT = 53317
    const val MULTICAST_TTL = 1
    const val PAIR_CODE_TTL_MS = 10 * 60 * 1000L   // 配对码 10 分钟
    const val ONE_TIME_TOKEN_TTL_MS = 15 * 60 * 1000L // 一次性 Token 15 分钟
    // 中转默认地址：缺省为空串，用户在设置里自己填（存在本地设置里）。
    // 不写死真实中转地址，也不用占位地址当缺省值。
    const val DEFAULT_RELAY_WS_URL: String = ""
    const val DEFAULT_RELAY_HTTP_URL: String = ""
    const val DEFAULT_RELAY_HOST: String = ""
}

/** 本机设备身份与设置（SharedPreferences 持久化） */
class DeviceRegistry(context: Context) {
    private val prefs: SharedPreferences =
        context.getSharedPreferences("censhare", Context.MODE_PRIVATE)

    /** 本机 deviceId：首次生成后不变 */
    val deviceId: String
        get() {
            var id = prefs.getString("device_id", null)
            if (id.isNullOrBlank()) {
                id = UUID.randomUUID().toString()
                prefs.edit().putString("device_id", id).apply()
            }
            return id
        }

    var deviceName: String
        get() = prefs.getString("device_name", defaultDeviceName()) ?: defaultDeviceName()
        set(value) { prefs.edit().putString("device_name", value).apply() }

    /** 默认设备名：按机型给 Pixel9Pro；用户可在设置里改 */
    private fun defaultDeviceName(): String = "Pixel9Pro"

    /** Relay 地址，缺省为空串；用户在设置里自己填 */
    var relayWsUrl: String
        get() = prefs.getString("relay_ws_url", Protocol.DEFAULT_RELAY_WS_URL)
            ?: Protocol.DEFAULT_RELAY_WS_URL
        set(value) { prefs.edit().putString("relay_ws_url", value).apply() }

    /** Relay HTTPS 根地址，缺省为空串；由 relayWsUrl 推导或单独填 */
    var relayHttpUrl: String
        get() = prefs.getString("relay_http_url", Protocol.DEFAULT_RELAY_HTTP_URL)
            ?: Protocol.DEFAULT_RELAY_HTTP_URL
        set(value) { prefs.edit().putString("relay_http_url", value).apply() }

    /** 中转口令：只存在本地 SharedPreferences 里，用户在设置里填；缺省为空串 */
    var relayToken: String
        get() = prefs.getString("relay_token", "") ?: ""
        set(value) { prefs.edit().putString("relay_token", value).apply() }

    /** 我的 Tailscale IP（100.x）。Pixel 走官方 Tailscale 客户端时由系统读取；
     *  读不到时用户可在设置里手动填一次。 */
    var tailscaleIp: String
        get() = prefs.getString("tailscale_ip", "") ?: ""
        set(value) { prefs.edit().putString("tailscale_ip", value).apply() }

    /** 是否启用内嵌 Tailscale（userspace tsnet，默认开） */
    var tailscaleEnabled: Boolean
        get() = prefs.getBoolean("tailscale_enabled", true)
        set(value) { prefs.edit().putBoolean("tailscale_enabled", value).apply() }

    /** 可选：内嵌 Tailscale Auth Key（留空则走浏览器登录一次） */
    var tailscaleAuthKey: String
        get() = prefs.getString("tailscale_auth_key", "") ?: ""
        set(value) { prefs.edit().putString("tailscale_auth_key", value).apply() }

    /** 可选：Tailscale 控制服务器地址（Headscale）。留空走官方。 */
    var tailscaleControlUrl: String
        get() = prefs.getString("tailscale_control_url", "") ?: ""
        set(value) { prefs.edit().putString("tailscale_control_url", value).apply() }

    /** 信任设备后自动接收（默认关：每次接收都要点“接收”） */
    var autoAcceptTrusted: Boolean
        get() = prefs.getBoolean("auto_accept_trusted", false)
        set(value) { prefs.edit().putBoolean("auto_accept_trusted", value).apply() }

    /** 已配对设备 deviceId 集合 */
    fun pairedDeviceIds(): Set<String> =
        prefs.getStringSet("paired_devices", emptySet()) ?: emptySet()

    fun markPaired(deviceId: String) {
        val set = pairedDeviceIds().toMutableSet()
        set += deviceId
        prefs.edit().putStringSet("paired_devices", set).apply()
    }

    /** 取消配对：之前没有这个操作，配对状态一旦记下就清不掉。
     * 一边已配对、一边没记上的时候（比如配对成功只回了一边），
     * 没有删除入口就再也进不了配对流程，只能清应用数据。 */
    fun removePaired(deviceId: String) {
        val set = pairedDeviceIds().toMutableSet()
        set -= deviceId
        prefs.edit().putStringSet("paired_devices", set).apply()
    }

    fun isPaired(deviceId: String): Boolean = deviceId in pairedDeviceIds()

    /** 手动添加的收藏设备（Tailscale IP 保底）：存 JSON 字符串集合 */
    fun manualDevices(): List<Device> {
        val raw = prefs.getStringSet("manual_devices", emptySet()) ?: emptySet()
        return raw.mapNotNull {
            runCatching {
                Device.fromJson(org.json.JSONObject(it), DiscoverySource.MANUAL)
                    .copy(manual = true, paired = true)
            }.getOrNull()
        }
    }

    fun addManualDevice(device: Device) {
        val set = manualDevices().toMutableList()
        set.removeAll { it.deviceId == device.deviceId }
        set += device.copy(manual = true)
        prefs.edit().putStringSet(
            "manual_devices",
            set.map { it.toJson().toString() }.toSet(),
        ).apply()
    }

    fun removeManualDevice(deviceId: String) {
        val set = manualDevices().filterNot { it.deviceId == deviceId }
        prefs.edit().putStringSet(
            "manual_devices",
            set.map { it.toJson().toString() }.toSet(),
        ).apply()
    }
}
