package cn.cen.censhare.net

import android.content.Context
import android.net.wifi.WifiManager
import android.util.Log
import cn.cen.censhare.model.Device
import cn.cen.censhare.model.DeviceRegistry
import cn.cen.censhare.model.DiscoverySource
import cn.cen.censhare.model.Protocol
import cn.cen.censhare.util.NetUtil
import org.json.JSONObject
import java.net.DatagramPacket
import java.net.InetAddress
import java.net.MulticastSocket
import java.util.concurrent.ConcurrentHashMap

/**
 * 三路发现合并（协议 §2.1）：
 *  A. 局域网组播 224.0.0.167:53317（UDP，TTL=1）
 *  B. Tailscale IP：手动添加的收藏设备（自动 IP 池发现见 PROTOCOL §4.5，MVP 只做手动）
 *  C. Relay WebSocket 注册（见 RelayClient）
 * 三路合并、按 deviceId 去重，优先保留信息最全的一条。
 */
class Discovery(
    private val context: Context,
    private val registry: DeviceRegistry,
    private val relayClient: RelayClient,
) {
    interface Listener {
        fun onDevicesChanged(devices: List<Device>)
    }

    var listener: Listener? = null

    /** 合并后的设备表：deviceId -> Device */
    private val devices = ConcurrentHashMap<String, Device>()

    private var multicastThread: Thread? = null
    private var announceThread: Thread? = null
    private var tailscaleThread: Thread? = null
    @Volatile private var running = false
    @Volatile private var inForeground = true
    @Volatile private var multicastLock: WifiManager.MulticastLock? = null
    @Volatile private var cachedProxyPort = -1
    @Volatile private var cachedProxyClient: okhttp3.OkHttpClient? = null
    private val probing = java.util.concurrent.atomic.AtomicBoolean(false)
    private val lastReplyAnnounceMs = java.util.concurrent.atomic.AtomicLong(0L)
    private val probeDirectClient: okhttp3.OkHttpClient by lazy {
        okhttp3.OkHttpClient.Builder()
            .connectTimeout(2, java.util.concurrent.TimeUnit.SECONDS)
            .readTimeout(2, java.util.concurrent.TimeUnit.SECONDS)
            .build()
    }
    private val probeExecutor = java.util.concurrent.Executors.newFixedThreadPool(4)

    /** 前后台切换：退后台时释放 MulticastLock 并降低发现轮询频率，大幅省电（接收服务仍常驻） */
    fun setForeground(fg: Boolean) {
        if (inForeground == fg) return
        inForeground = fg
        val lock = multicastLock
        if (fg) {
            runCatching { if (lock != null && !lock.isHeld) lock.acquire() }
            triggerTailscaleProbe()
        } else {
            runCatching { if (lock != null && lock.isHeld) lock.release() }
        }
    }

    fun start() {
        if (running) return
        running = true
        // C 路：Relay 发现
        relayClient.listener = relayListener
        relayClient.connect()
        // B 路：手动收藏设备先放进列表
        registry.manualDevices().forEach {
            devices[it.deviceId] = it.copy(manual = true, paired = registry.isPaired(it.deviceId), online = true)
        }
        // A 路：组播收发
        startMulticastListener()
        startAnnounce()
        startTailscaleProbe()
        pushUpdate()
    }

    fun stop() {
        running = false
        multicastThread?.interrupt()
        announceThread?.interrupt()
        tailscaleThread?.interrupt()
        multicastThread = null
        announceThread = null
        tailscaleThread = null
        relayClient.disconnect()
    }

    fun triggerTailscaleProbe() {
        if (!running || !probing.compareAndSet(false, true)) return
        Thread {
            try {
                runCatching { probeTailscaleOnce() }
            } finally {
                probing.set(false)
            }
        }.apply {
            name = "censhare-ts-probe-trigger"
            isDaemon = true
            start()
        }
    }

    /** 当前合并去重后的设备列表（按在线、层级、名字排序） */
    fun currentDevices(): List<Device> = devices.values
        .sortedWith(
            compareByDescending<Device> { it.online }
                .thenBy { it.bestTier().ordinal }
                .thenBy { it.deviceName },
        )

    /** 手动添加一台 Tailscale 设备（填 100.x IP + 端口 53317） */
    fun addManualDevice(device: Device) {
        registry.addManualDevice(device)
        registry.markPaired(device.deviceId)
        devices[device.deviceId] = device.copy(
            manual = true,
            paired = true,
            online = true,
            source = DiscoverySource.MANUAL,
        )
        pushUpdate()
    }

    fun removeManualDevice(deviceId: String) {
        registry.removeManualDevice(deviceId)
        devices.remove(deviceId)
        pushUpdate()
    }

    private fun pushUpdate() {
        listener?.onDevicesChanged(currentDevices())
    }

    /** 取消配对/配对后刷新列表：以本地 Registry 为唯一依据。 */
    fun refreshPairing() {
        var changed = false
        devices.forEach { (id, d) ->
            val shouldBePaired = registry.isPaired(id)
            if (d.paired != shouldBePaired) {
                devices[id] = d.copy(paired = shouldBePaired)
                changed = true
            }
        }
        if (changed) pushUpdate()
    }

    private fun sourceRank(s: DiscoverySource): Int = when (s) {
        DiscoverySource.LAN -> 0
        DiscoverySource.TAILSCALE -> 1
        DiscoverySource.MANUAL -> 1
        DiscoverySource.RELAY -> 2
    }

    /** 合并一条新发现的设备：同 deviceId 时优先保留更优来源与地址并集，且仅 UI 可见字段变化时刷新 */
    private fun merge(device: Device) {
        if (device.deviceId.isBlank() || device.deviceId == registry.deviceId) return
        val now = System.currentTimeMillis()
        val existing = devices[device.deviceId]
        val merged = if (existing == null) {
            device.copy(online = true, lastSeenMs = now)
        } else {
            val betterSource = if (sourceRank(device.source) < sourceRank(existing.source)) {
                device.source
            } else {
                existing.source
            }
            existing.copy(
                deviceName = device.deviceName.ifBlank { existing.deviceName },
                platform = device.platform.ifBlank { existing.platform },
                model = device.model.ifBlank { existing.model },
                osVersion = device.osVersion.ifBlank { existing.osVersion },
                appVersion = device.appVersion.ifBlank { existing.appVersion },
                addresses = mergeAddresses(existing.addresses, device.addresses),
                source = if (existing.manual && betterSource == DiscoverySource.RELAY) DiscoverySource.MANUAL else betterSource,
                online = true,
                lastSeenMs = now,
            )
        }
        val withPair = merged.copy(paired = registry.isPaired(device.deviceId))
        devices[device.deviceId] = withPair
        val uiChanged = existing == null ||
            existing.deviceName != withPair.deviceName ||
            existing.platform != withPair.platform ||
            existing.model != withPair.model ||
            existing.source != withPair.source ||
            existing.online != withPair.online ||
            existing.paired != withPair.paired ||
            existing.addresses != withPair.addresses
        if (uiChanged) {
            pushUpdate()
        }
    }

    private fun sweepOfflinePeers() {
        if (!inForeground) return
        val now = System.currentTimeMillis()
        var changed = false
        devices.forEach { (id, d) ->
            if (d.online && !d.manual && d.source != DiscoverySource.RELAY && now - d.lastSeenMs > 35_000L) {
                devices[id] = d.copy(online = false)
                changed = true
            }
        }
        if (changed) pushUpdate()
    }

    private fun mergeAddresses(
        a: List<cn.cen.censhare.model.DeviceAddress>,
        b: List<cn.cen.censhare.model.DeviceAddress>,
    ) = (a + b).distinctBy { it.kind to it.ip }

    // ---------- C 路：Relay ----------
    private val relayListener = object : RelayClient.Listener {
        override fun onDeviceList(list: List<Device>) {
            list.forEach { merge(it) }
            val relayIds = list.map { it.deviceId }.toSet()
            var changed = false
            devices.forEach { (id, d) ->
                if (d.source == DiscoverySource.RELAY && id !in relayIds && d.online) {
                    devices[id] = d.copy(online = false)
                    changed = true
                }
            }
            if (changed) pushUpdate()
        }

        override fun onTransferOffer(transferId: String, from: Device, file: cn.cen.censhare.model.FileMeta) {
            transferOfferListener?.invoke(transferId, from, file)
        }

        override fun onPairOffer(from: Device, code: String) {
            pairOfferListener?.invoke(from, code)
        }

        override fun onPairCode(code: String) {
            pairCodeListener?.invoke(code)
        }

        override fun onPairResult(ok: Boolean, pairedDeviceId: String?) {
            pairResultListener?.invoke(ok, pairedDeviceId)
        }

        override fun onTransferToken(transferId: String, token: String, relayUrl: String) {
            transferTokenListener?.invoke(transferId, token, relayUrl)
        }

        override fun onTransferAccept(
            transferId: String,
            accepted: Boolean,
            token: String?,
            relayUrl: String?,
        ) {
            transferAcceptListener?.invoke(transferId, accepted, token, relayUrl)
        }

        override fun onConnectionChanged(connected: Boolean) {
            if (!connected) {
                var changed = false
                devices.forEach { (id, d) ->
                    if (d.source == DiscoverySource.RELAY && d.online) {
                        devices[id] = d.copy(online = false)
                        changed = true
                    }
                }
                if (changed) pushUpdate()
            }
            relayConnectedListener?.invoke(connected)
        }
    }

    var transferOfferListener: ((String, Device, cn.cen.censhare.model.FileMeta) -> Unit)? = null
    var pairOfferListener: ((Device, String) -> Unit)? = null
    var pairCodeListener: ((String) -> Unit)? = null
    var pairResultListener: ((Boolean, String?) -> Unit)? = null
    var transferTokenListener: ((String, String, String) -> Unit)? = null
    var transferAcceptListener: ((String, Boolean, String?, String?) -> Unit)? = null
    var relayConnectedListener: ((Boolean) -> Unit)? = null

    // ---------- A 路：局域网组播 ----------
    private fun announceJson(): JSONObject = JSONObject().apply {
        put("type", "announce")
        put("deviceId", registry.deviceId)
        put("deviceName", registry.deviceName)
        put("platform", "android")
        put("model", android.os.Build.MODEL)
        put("osVersion", "Android ${android.os.Build.VERSION.RELEASE}")
        put("appVersion", Protocol.VERSION)
        val addrs = org.json.JSONArray()
        NetUtil.myAddresses(context, registry.tailscaleIp).forEach { addrs.put(it.toJson()) }
        put("addresses", addrs)
        put("timestampMs", System.currentTimeMillis())
    }

    /** 前台每 8 秒、后台每 45 秒发一次公告，用临时发送端口避免与监听套接字抢占 53317 */
    private fun startAnnounce() {
        announceThread = Thread {
            var socket: MulticastSocket? = null
            try {
                val group = InetAddress.getByName(Protocol.MULTICAST_GROUP)
                socket = MulticastSocket().apply {
                    timeToLive = Protocol.MULTICAST_TTL
                }
                while (running && !Thread.currentThread().isInterrupted) {
                    runCatching {
                        val data = announceJson().toString().toByteArray(Charsets.UTF_8)
                        socket.send(DatagramPacket(data, data.size, group, Protocol.MULTICAST_PORT))
                    }
                    sweepOfflinePeers()
                    Thread.sleep(if (inForeground) 8_000L else 45_000L)
                }
            } catch (_: InterruptedException) {
                // 正常退出
            } catch (e: Exception) {
                Log.w(TAG, "组播公告失败: ${e.message}")
            } finally {
                runCatching { socket?.close() }
            }
        }.apply {
            name = "censhare-announce"
            isDaemon = true
            start()
        }
    }

    /** 监听组播公告，收到后合并进设备表，并限频（3秒内至多一次）回发公告避免风暴 */
    private fun startMulticastListener() {
        multicastThread = Thread {
            var socket: MulticastSocket? = null
            var lock: WifiManager.MulticastLock? = null
            try {
                val wm = context.applicationContext
                    .getSystemService(Context.WIFI_SERVICE) as WifiManager
                lock = wm.createMulticastLock("censhare-discovery").apply {
                    setReferenceCounted(false)
                    if (inForeground) acquire()
                }
                multicastLock = lock
                val group = InetAddress.getByName(Protocol.MULTICAST_GROUP)
                socket = MulticastSocket(Protocol.MULTICAST_PORT).apply {
                    reuseAddress = true
                    joinGroup(group)
                    soTimeout = 2000
                }
                val buf = ByteArray(4096)
                while (running && !Thread.currentThread().isInterrupted) {
                    try {
                        val packet = DatagramPacket(buf, buf.size)
                        socket.receive(packet)
                        val text = String(packet.data, 0, packet.length, Charsets.UTF_8)
                        val json = runCatching { JSONObject(text) }.getOrNull() ?: continue
                        if (json.optString("type") != "announce") continue
                        val devJson = json.optJSONObject("device") ?: json
                        if (devJson.optString("deviceId") == registry.deviceId) continue
                        merge(Device.fromJson(devJson, DiscoverySource.LAN))
                        val now = System.currentTimeMillis()
                        val prev = lastReplyAnnounceMs.get()
                        if (now - prev >= 3_000L && lastReplyAnnounceMs.compareAndSet(prev, now)) {
                            val data = announceJson().toString().toByteArray(Charsets.UTF_8)
                            socket.send(DatagramPacket(data, data.size, group, Protocol.MULTICAST_PORT))
                        }
                    } catch (_: java.net.SocketTimeoutException) {
                        // 超时继续循环
                    }
                }
            } catch (_: InterruptedException) {
                // 正常退出
            } catch (e: Exception) {
                Log.w(TAG, "组播监听失败: ${e.message}")
            } finally {
                try { socket?.close() } catch (_: Exception) { }
                try { if (lock?.isHeld == true) lock.release() } catch (_: Exception) { }
                multicastLock = null
            }
        }.apply {
            name = "censhare-multicast"
            isDaemon = true
            start()
        }
    }

    private fun startTailscaleProbe() {
        tailscaleThread = Thread {
            try {
                while (running) {
                    if (probing.compareAndSet(false, true)) {
                        try {
                            runCatching { probeTailscaleOnce() }
                        } finally {
                            probing.set(false)
                        }
                    }
                    Thread.sleep(if (inForeground) 15_000L else 60_000L)
                }
            } catch (_: InterruptedException) {
            }
        }.apply {
            name = "censhare-ts-probe"
            isDaemon = true
            start()
        }
    }

    private fun getOrCreateProxyClient(proxyPort: Int): okhttp3.OkHttpClient {
        val existing = cachedProxyClient
        if (existing != null && cachedProxyPort == proxyPort) return existing
        val created = probeDirectClient.newBuilder()
            .proxy(java.net.Proxy(java.net.Proxy.Type.HTTP, java.net.InetSocketAddress("127.0.0.1", proxyPort)))
            .build()
        cachedProxyPort = proxyPort
        cachedProxyClient = created
        return created
    }

    private fun probeTailscaleOnce() {
        val proxyPort = TsnetBridge.instance?.currentProxyPort() ?: 0
        if (proxyPort <= 0) return
        val myTsIp = TsnetBridge.instance?.currentIp()
        val proxyClient = getOrCreateProxyClient(proxyPort)

        val peersReq = okhttp3.Request.Builder()
            .url("http://127.0.0.1:$proxyPort/peers")
            .build()
        val peersJson = probeDirectClient.newCall(peersReq).execute().use { resp ->
            if (!resp.isSuccessful) return
            JSONObject(resp.body?.string() ?: return)
        }
        val arr = peersJson.optJSONArray("peers") ?: return
        val ips = mutableListOf<String>()
        for (i in 0 until arr.length()) {
            val ip = arr.optJSONObject(i)?.optString("ip").orEmpty()
            if (ip.isNotBlank() && ip != myTsIp) ips += ip
        }
        if (ips.isEmpty()) return
        val latch = java.util.concurrent.CountDownLatch(ips.size)
        for (ip in ips) {
            probeExecutor.execute {
                try {
                    val idReq = okhttp3.Request.Builder()
                        .url("http://$ip:${Protocol.PORT}/identify")
                        .build()
                    proxyClient.newCall(idReq).execute().use { idResp ->
                        if (!idResp.isSuccessful) return@use
                        val info = JSONObject(idResp.body?.string() ?: return@use)
                        val deviceId = info.optString("deviceId")
                        if (deviceId.isBlank() || deviceId == registry.deviceId) return@use
                        val device = Device(
                            deviceId = deviceId,
                            deviceName = info.optString("deviceName").ifBlank { ip },
                            platform = info.optString("platform", ""),
                            model = info.optString("model", ""),
                            osVersion = info.optString("osVersion", ""),
                            appVersion = info.optString("appVersion", Protocol.VERSION),
                            addresses = listOf(
                                cn.cen.censhare.model.DeviceAddress(
                                    cn.cen.censhare.model.AddressKind.TAILSCALE,
                                    ip,
                                    Protocol.PORT,
                                )
                            ),
                            online = true,
                            lastSeenMs = System.currentTimeMillis(),
                            source = DiscoverySource.TAILSCALE,
                            paired = registry.isPaired(deviceId),
                        )
                        merge(device)
                    }
                } catch (_: Exception) {
                    // peer not running CenShare
                } finally {
                    latch.countDown()
                }
            }
        }
        runCatching { latch.await(5, java.util.concurrent.TimeUnit.SECONDS) }
    }

    companion object {
        private const val TAG = "Discovery"
    }
}
