package cn.cen.censhare.net

import android.content.Context
import android.os.Build
import android.util.Log
import cn.cen.censhare.model.Device
import cn.cen.censhare.model.DeviceRegistry
import cn.cen.censhare.model.FileMeta
import cn.cen.censhare.model.Protocol
import cn.cen.censhare.util.NetUtil
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONObject
import java.net.URLEncoder
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Relay 信令客户端：WSS 长连（协议 §4）。
 * 职责：注册本机、收在线设备列表、心跳、配对、传输请求/应答。
 * 未配 Relay 地址时保持离线状态，不报错、不重试刷屏。
 */
class RelayClient(
    private val context: Context,
    private val registry: DeviceRegistry,
) {
    interface Listener {
        /** Relay 推来的在线设备列表 */
        fun onDeviceList(devices: List<Device>)
        /** 收到传输邀请（对方要发文件给我） */
        fun onTransferOffer(transferId: String, from: Device, file: FileMeta)
        /** 收到配对邀请（对方发来 6 位码） */
        fun onPairOffer(from: Device, code: String)
        /** 本机发起配对后 Relay 回的 6 位码，本机展示给对方核对。
         * 之前漏了这个处理：pair_code 被当成未知信令忽略，发起方永远看不到码，
         * 两边都只剩“输入码”的框，没人展示码，配对走不下去。 */
        fun onPairCode(code: String)
        /** 配对结果 */
        fun onPairResult(ok: Boolean, pairedDeviceId: String?)
        /** 接收方接受传输后 Relay 发来的一次性 Token（transfer_token），
         * 凭它打开 GET /relay/:id/stream 拉块。
         * 之前没处理：接收方永远拿不到 Token，中转块只能在内存里排 4 块，
         * 之后发送方收到 503，跨网传输卡死，文件永远到不了接收方。 */
        fun onTransferToken(transferId: String, token: String, relayUrl: String)
        /** 对方已接受/拒绝我的发送请求 */
        fun onTransferAccept(transferId: String, accepted: Boolean, token: String?, relayUrl: String?)
        /** 连接状态变化（用于 UI 显示“已连接中转 / 未连接”） */
        fun onConnectionChanged(connected: Boolean)
    }

    var listener: Listener? = null

    private val client = OkHttpClient.Builder()
        .pingInterval(Protocol.HEARTBEAT_INTERVAL_MS, TimeUnit.MILLISECONDS)
        .build()

    private var socket: WebSocket? = null
    private val connected = AtomicBoolean(false)
    private val shouldReconnect = AtomicBoolean(false)
    private val connGen = java.util.concurrent.atomic.AtomicInteger(0)
    private var heartbeatThread: Thread? = null
    private var reconnectThread: Thread? = null
    @Volatile private var reconnectDelayMs = 5_000L

    val isConnected: Boolean get() = connected.get()
    val isConfigured: Boolean get() = registry.relayWsUrl.isNotBlank()

    fun connect(): Boolean {
        shouldReconnect.set(true)
        reconnectThread?.interrupt()
        reconnectThread = null
        heartbeatThread?.interrupt()
        heartbeatThread = null
        socket?.close(1000, "reconnect")
        socket = null
        connected.set(false)

        if (registry.relayWsUrl.isBlank()) {
            Log.i(TAG, "未配置 Relay 地址，跳过中转发现")
            shouldReconnect.set(false)
            return false
        }
        val url = withAuthToken(registry.relayWsUrl, registry.relayToken)
        if (url.isBlank()) {
            shouldReconnect.set(false)
            return false
        }
        val myGen = connGen.incrementAndGet()
        val request = Request.Builder().url(url).build()
        socket = client.newWebSocket(request, object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                if (connGen.get() != myGen) {
                    webSocket.close(1000, "stale")
                    return
                }
                reconnectDelayMs = 5_000L
                connected.set(true)
                listener?.onConnectionChanged(true)
                sendRegister()
                startHeartbeat()
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                if (connGen.get() == myGen) handleMessage(text)
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                if (connGen.get() != myGen) return
                heartbeatThread?.interrupt()
                heartbeatThread = null
                connected.set(false)
                listener?.onConnectionChanged(false)
                scheduleReconnect()
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                if (connGen.get() != myGen) return
                Log.w(TAG, "Relay 连接失败: ${t.message}")
                heartbeatThread?.interrupt()
                heartbeatThread = null
                connected.set(false)
                listener?.onConnectionChanged(false)
                scheduleReconnect()
            }
        })
        return true
    }

    private fun scheduleReconnect() {
        if (!shouldReconnect.get() || registry.relayWsUrl.isBlank()) return
        val delayMs = reconnectDelayMs
        reconnectDelayMs = (reconnectDelayMs * 2).coerceAtMost(30_000L)
        reconnectThread?.interrupt()
        reconnectThread = Thread {
            try {
                Thread.sleep(delayMs)
                if (shouldReconnect.get()) connect()
            } catch (_: InterruptedException) {
            }
        }.apply {
            name = "censhare-relay-reconnect"
            isDaemon = true
            start()
        }
    }

    fun disconnect() {
        shouldReconnect.set(false)
        connGen.incrementAndGet()
        reconnectThread?.interrupt()
        reconnectThread = null
        heartbeatThread?.interrupt()
        heartbeatThread = null
        socket?.close(1000, "app closed")
        socket = null
        connected.set(false)
    }

    fun refreshAddresses() {
        if (connected.get()) sendRegister()
    }

    /** 注册本机（协议 §4.1） */
    private fun sendRegister() {
        val device = JSONObject().apply {
            put("deviceId", registry.deviceId)
            put("deviceName", registry.deviceName)
            put("platform", "android")
            put("model", Build.MODEL)
            put("osVersion", "Android ${Build.VERSION.RELEASE}")
            put("appVersion", Protocol.VERSION)
            val addrs = org.json.JSONArray()
            NetUtil.myAddresses(context, registry.tailscaleIp)
                .forEach { addrs.put(it.toJson()) }
            put("addresses", addrs)
        }
        send(JSONObject().apply {
            put("type", "register")
            put("device", device)
            put("timestampMs", System.currentTimeMillis())
        })
    }

    private fun startHeartbeat() {
        heartbeatThread?.interrupt()
        heartbeatThread = Thread {
            try {
                while (!Thread.currentThread().isInterrupted) {
                    Thread.sleep(Protocol.HEARTBEAT_INTERVAL_MS)
                    send(JSONObject().apply {
                        put("type", "ping")
                        put("timestampMs", System.currentTimeMillis())
                    })
                }
            } catch (_: InterruptedException) {
                // 正常退出
            }
        }.also { it.start() }
    }

    private fun handleMessage(text: String) {
        val json = runCatching { JSONObject(text) }.getOrNull() ?: return
        when (json.optString("type")) {
            "device_list" -> {
                val devices = mutableListOf<Device>()
                val arr = json.optJSONArray("devices") ?: return
                for (i in 0 until arr.length()) {
                    val d = arr.getJSONObject(i)
                    if (d.optString("deviceId") == registry.deviceId) continue // 跳过本机
                    devices += Device.fromJson(d, cn.cen.censhare.model.DiscoverySource.RELAY)
                }
                listener?.onDeviceList(devices)
            }
            "transfer_offer" -> {
                val from = Device.fromJson(
                    json.optJSONObject("fromDevice") ?: JSONObject().apply {
                        put("deviceId", json.optString("fromDeviceId"))
                        put("deviceName", json.optString("fromDeviceName"))
                    },
                    cn.cen.censhare.model.DiscoverySource.RELAY,
                )
                val file = FileMeta.fromJson(
                    json.optString("transferId"),
                    json.optJSONObject("file") ?: JSONObject(),
                )
                listener?.onTransferOffer(json.optString("transferId"), from, file)
            }
            "pair_offer" -> {
                val from = Device(
                    deviceId = json.optString("fromDeviceId"),
                    deviceName = json.optString("fromDeviceName"),
                    platform = "android",
                )
                listener?.onPairOffer(from, json.optString("code"))
            }
            "pair_code" -> {
                listener?.onPairCode(json.optString("code"))
            }
            "transfer_token" -> {
                listener?.onTransferToken(
                    json.optString("transferId"),
                    json.optString("oneTimeToken"),
                    json.optString("relayUrl"),
                )
            }
            "pair_result" -> {
                val ok = json.optBoolean("ok", false)
                val id = json.optString("pairedDeviceId").ifBlank { null }
                if (ok && id != null) registry.markPaired(id)
                listener?.onPairResult(ok, id)
            }
            "transfer_accept" -> {
                listener?.onTransferAccept(
                    json.optString("transferId"),
                    json.optBoolean("accepted", false),
                    json.optString("oneTimeToken").ifBlank { null },
                    json.optString("relayUrl").ifBlank { null },
                )
            }
            "pong" -> { /* 心跳回包，无需处理 */ }
            else -> Log.d(TAG, "忽略未知信令: ${json.optString("type")}")
        }
    }

    /** 发起配对：请对方输入 6 位码（协议 §4.3） */
    fun requestPair(toDeviceName: String) {
        send(JSONObject().apply {
            put("type", "pair_request")
            put("fromDeviceId", registry.deviceId)
            put("toDeviceName", toDeviceName)
        })
    }

    /** 确认配对：输入对方给的 6 位码 */
    fun confirmPair(fromDeviceId: String, code: String) {
        send(JSONObject().apply {
            put("type", "pair_confirm")
            put("fromDeviceId", fromDeviceId)
            put("toDeviceId", registry.deviceId)
            put("code", code)
        })
    }

    /** 发送传输请求（协议 §4.4） */
    fun requestTransfer(toDeviceId: String, file: FileMeta) {
        send(JSONObject().apply {
            put("type", "request_transfer")
            put("transferId", file.transferId)
            put("fromDeviceId", registry.deviceId)
            put("toDeviceId", toDeviceId)
            put("file", file.toJson())
            put("timestampMs", System.currentTimeMillis())
        })
    }

    /** 回应传输邀请 */
    fun respondTransfer(transferId: String, accepted: Boolean) {
        send(JSONObject().apply {
            put("type", "transfer_accept")
            put("transferId", transferId)
            put("accepted", accepted)
        })
    }

    /** 传输完成 / 取消通知 */
    fun notifyTransferDone(transferId: String, sha256: String, ok: Boolean) {
        send(JSONObject().apply {
            put("type", "transfer_done")
            put("transferId", transferId)
            put("sha256", sha256)
            put("ok", ok)
        })
    }

    fun notifyTransferCancel(transferId: String, reason: String = "user_cancelled") {
        send(JSONObject().apply {
            put("type", "transfer_cancel")
            put("transferId", transferId)
            put("reason", reason)
        })
    }

    private fun send(json: JSONObject): Boolean {
        val ws = socket ?: return false
        if (!connected.get()) return false
        return ws.send(json.toString())
    }

    companion object {
        private const val TAG = "RelayClient"

        /** 中转口令拼到连接 URL 上：?token=<口令>（URL 编码）。口令为空时原样返回，不崩。 */
        fun withAuthToken(url: String, token: String = ""): String {
            if (token.isBlank()) return url
            val sep = if (url.contains('?')) "&" else "?"
            return "$url${sep}token=${URLEncoder.encode(token, "UTF-8")}"
        }
    }
}
