package cn.cen.censhare.storage

import android.content.Context
import cn.cen.censhare.model.TransferRecord
import cn.cen.censhare.model.TransferTier
import org.json.JSONArray
import org.json.JSONObject

/**
 * 本地发送/接收历史：只存本机 SharedPreferences，不上传、不同步。
 * 每条记录记一笔走了哪层（局域网 / Tailscale / 中转）。
 */
class HistoryStore(context: Context) {
    private val prefs = context.getSharedPreferences("censhare_history", Context.MODE_PRIVATE)

    fun add(record: TransferRecord) {
        val list = all().toMutableList()
        list.add(0, record)
        // 只保留最近 100 条
        val trimmed = list.take(100)
        prefs.edit().putString("records", JSONArray(trimmed.map { it.toJson() }).toString()).apply()
    }

    fun all(): List<TransferRecord> {
        val raw = prefs.getString("records", "[]") ?: "[]"
        val arr = runCatching { JSONArray(raw) }.getOrNull() ?: return emptyList()
        return (0 until arr.length()).mapNotNull {
            runCatching { recordFromJson(arr.getJSONObject(it)) }.getOrNull()
        }
    }

    fun clear() {
        prefs.edit().remove("records").apply()
    }
}

/** TransferRecord <-> JSON 互转（本文件内私有） */
private fun TransferRecord.toJson(): JSONObject = JSONObject().apply {
    put("transferId", transferId)
    put("fileName", fileName)
    put("fileSize", fileSize)
    put("peerName", peerName)
    put("direction", direction)
    put("tier", tier.name)
    put("ok", ok)
    put("timeMs", timeMs)
    put("error", error)
}

private fun recordFromJson(json: JSONObject): TransferRecord = TransferRecord(
    transferId = json.optString("transferId"),
    fileName = json.optString("fileName"),
    fileSize = json.optLong("fileSize"),
    peerName = json.optString("peerName"),
    direction = json.optString("direction"),
    tier = runCatching { TransferTier.valueOf(json.optString("tier")) }
        .getOrDefault(TransferTier.UNKNOWN),
    ok = json.optBoolean("ok", false),
    timeMs = json.optLong("timeMs", System.currentTimeMillis()),
    error = json.optString("error").ifBlank { null },
)
