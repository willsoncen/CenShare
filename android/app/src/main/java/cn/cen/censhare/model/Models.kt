package cn.cen.censhare.model

import org.json.JSONArray
import org.json.JSONObject

/** 地址类型：lan 局域网 / tailscale Tailscale 直连 / public 公网观测地址 */
enum class AddressKind(val value: String) {
    LAN("lan"),
    TAILSCALE("tailscale"),
    PUBLIC("public");

    companion object {
        fun from(value: String): AddressKind =
            entries.firstOrNull { it.value == value } ?: LAN
    }
}

/** 一台设备的一个可达地址 */
data class DeviceAddress(
    val kind: AddressKind,
    val ip: String,
    val port: Int = Protocol.PORT,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("kind", kind.value)
        put("ip", ip)
        put("port", port)
    }

    fun baseUrl(): String = "https://$ip:$port"

    companion object {
        fun fromJson(json: JSONObject): DeviceAddress = DeviceAddress(
            kind = AddressKind.from(json.optString("kind", "lan")),
            ip = json.optString("ip", ""),
            port = json.optInt("port", Protocol.PORT),
        )
    }
}

/** 传输层级：局域网直连 > Tailscale 直连 > 中转 */
enum class TransferTier(val label: String) {
    LAN("局域网"),
    TAILSCALE("Tailscale"),
    RELAY("中转"),
    UNKNOWN("未知"),
}

/** 设备发现来源：决定列表里显示的标识 */
enum class DiscoverySource(val label: String) {
    LAN("局域网"),
    TAILSCALE("Tailscale"),
    RELAY("中转"),
    MANUAL("手动添加"),
}

/** 一台对端设备（本机除外） */
data class Device(
    val deviceId: String,
    val deviceName: String,
    val platform: String,          // harmonyos | android | windows
    val model: String = "",
    val osVersion: String = "",
    val appVersion: String = "",
    val addresses: List<DeviceAddress> = emptyList(),
    val online: Boolean = true,
    val lastSeenMs: Long = System.currentTimeMillis(),
    val source: DiscoverySource = DiscoverySource.RELAY,
    val paired: Boolean = false,   // 是否已配对（配对后才可直接发）
    val manual: Boolean = false,   // 是否手动添加（Tailscale IP 收藏）
) {
    /** 局域网地址（第 1 层） */
    fun lanAddress(): DeviceAddress? = addresses.firstOrNull { it.kind == AddressKind.LAN }

    /** Tailscale 地址（第 2 层） */
    fun tailscaleAddress(): DeviceAddress? =
        addresses.firstOrNull { it.kind == AddressKind.TAILSCALE }

    /** 当前最优可达层级：用于列表标识 */
    fun bestTier(): TransferTier = when {
        lanAddress() != null -> TransferTier.LAN
        tailscaleAddress() != null -> TransferTier.TAILSCALE
        else -> TransferTier.RELAY
    }

    fun toJson(): JSONObject = JSONObject().apply {
        put("deviceId", deviceId)
        put("deviceName", deviceName)
        put("platform", platform)
        put("model", model)
        put("osVersion", osVersion)
        put("appVersion", appVersion)
        put("addresses", JSONArray(addresses.map { it.toJson() }))
    }

    companion object {
        fun fromJson(json: JSONObject, source: DiscoverySource): Device {
            val addrs = mutableListOf<DeviceAddress>()
            val arr = json.optJSONArray("addresses")
            if (arr != null) {
                for (i in 0 until arr.length()) addrs += DeviceAddress.fromJson(arr.getJSONObject(i))
            }
            return Device(
                deviceId = json.optString("deviceId"),
                deviceName = json.optString("deviceName"),
                platform = json.optString("platform", "android"),
                model = json.optString("model", ""),
                osVersion = json.optString("osVersion", ""),
                appVersion = json.optString("appVersion", ""),
                addresses = addrs,
                online = json.optBoolean("online", true),
                lastSeenMs = json.optLong("lastSeenMs", System.currentTimeMillis()),
                source = source,
            )
        }
    }
}

/** 待传输的文件元数据（协议 §4.4） */
data class FileMeta(
    val transferId: String,
    val fileName: String,
    val fileSize: Long,
    val mimeType: String,
    val sha256: String,
    val chunkSize: Int = Protocol.CHUNK_SIZE,
) {
    val chunkCount: Int
        get() = if (fileSize == 0L) 0 else ((fileSize + chunkSize - 1) / chunkSize).toInt()

    fun toJson(): JSONObject = JSONObject().apply {
        put("fileName", fileName)
        put("fileSize", fileSize)
        put("mimeType", mimeType)
        put("sha256", sha256)
        put("chunkSize", chunkSize)
        put("chunkCount", chunkCount)
    }

    companion object {
        fun fromJson(transferId: String, json: JSONObject): FileMeta = FileMeta(
            transferId = transferId,
            fileName = json.optString("fileName"),
            fileSize = json.optLong("fileSize"),
            mimeType = json.optString("mimeType", "application/octet-stream"),
            sha256 = json.optString("sha256"),
            chunkSize = json.optInt("chunkSize", Protocol.CHUNK_SIZE),
        )
    }
}

/** 本地发送/接收历史（只存本机，不上传） */
data class TransferRecord(
    val transferId: String,
    val fileName: String,
    val fileSize: Long,
    val peerName: String,
    val direction: String,         // send | receive
    val tier: TransferTier,
    val ok: Boolean,
    val timeMs: Long = System.currentTimeMillis(),
    val error: String? = null,
)
