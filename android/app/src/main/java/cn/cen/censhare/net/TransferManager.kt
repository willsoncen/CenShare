package cn.cen.censhare.net

import android.content.ContentResolver
import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import android.util.Log
import cn.cen.censhare.model.Device
import cn.cen.censhare.model.FileMeta
import cn.cen.censhare.model.Protocol
import cn.cen.censhare.model.TransferTier
import cn.cen.censhare.util.HashUtil
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import java.io.InputStream
import java.net.InetSocketAddress
import java.net.Proxy
import java.util.UUID
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

/**
 * 传输管理器：发送方核心。
 * 三层优先级（协议 §5，必须按顺序试，任何一步成功即停，不跳级）：
 *   1. 局域网直连：POST https://<对方局域网 IP>:53317/transfer（3 秒超时）
 *   2. Tailscale 直连：POST https://<对方 100.x IP>:53317/transfer（3 秒超时）
 *   3. a1-01 中转：POST https://<relay>/relay/<transferId>（单块 30 秒）
 * 文件分 1 MiB 块，逐块发，接收方逐块校验，全部到齐后校验整文件 SHA-256。
 *
 * 注意：直连走 HTTPS 需要对端证书。MVP 阶段：
 *  - 局域网 / Tailscale 直连使用自签证书，OkHttp 需配置信任本机证书；
 *    这里用宽松的 HostnameVerifier + 信任所有自签证书的 TrustManager，
 *    仅限直连到已配对设备（配对时已校验对方身份），生产应改为证书 pinning。
 *  - Relay 中转走正规 CA 证书，不走宽松校验。
 */
class TransferManager(
    private val context: Context,
    private val relayClient: RelayClient,
) {
    interface Listener {
        /** 进度：已发字节 / 总字节 / 当前层级 */
        fun onProgress(transferId: String, sentBytes: Long, totalBytes: Long, tier: TransferTier)
        /** 传输完成（成功或失败） */
        fun onDone(transferId: String, tier: TransferTier, ok: Boolean, error: String?)
    }

    var listener: Listener? = null

    private val scope = CoroutineScope(Dispatchers.IO + Job())

    /** 直连用：信任自签证书（仅限已配对设备直连） */
    private val directClient: OkHttpClient by lazy {
        val trustAll = TrustAllCerts.create()
        OkHttpClient.Builder()
            .sslSocketFactory(trustAll.socketFactory, trustAll.trustManager)
            .hostnameVerifier { _, _ -> true }
            .connectTimeout(Protocol.DIRECT_TIMEOUT_MS, TimeUnit.MILLISECONDS)
            .readTimeout(15_000L, TimeUnit.MILLISECONDS)
            .writeTimeout(15_000L, TimeUnit.MILLISECONDS)
            .build()
    }

    /** 中转用：正规 CA 校验，单块 30 秒 */
    private val relayHttpClient: OkHttpClient by lazy {
        OkHttpClient.Builder()
            .connectTimeout(Protocol.RELAY_CHUNK_TIMEOUT_MS, TimeUnit.MILLISECONDS)
            .readTimeout(Protocol.RELAY_CHUNK_TIMEOUT_MS, TimeUnit.MILLISECONDS)
            .writeTimeout(Protocol.RELAY_CHUNK_TIMEOUT_MS, TimeUnit.MILLISECONDS)
            .build()
    }

    /**
     * 发送一个文件给目标设备。
     * 流程：算 SHA-256 → 向 Relay 发 request_transfer → 等对方接受（拿一次性 Token）
     * → 按三层顺序逐块发。对方接受的回调由调用方在拿到 token 后调 [sendWithToken]。
     */
    fun prepareFile(uri: Uri): FileMeta? {
        val resolver = context.contentResolver
        val name = queryDisplayName(resolver, uri) ?: "未命名文件"
        val mime = resolver.getType(uri) ?: "application/octet-stream"
        val size = querySize(resolver, uri)
        if (size < 0 || size > Protocol.MAX_FILE_SIZE) return null
        val sha256 = resolver.openInputStream(uri)?.use { HashUtil.sha256Hex(it) } ?: return null
        return FileMeta(
            transferId = UUID.randomUUID().toString(),
            fileName = name,
            fileSize = size,
            mimeType = mime,
            sha256 = sha256,
        )
    }

    /** 对方接受后，用一次性 Token 开始三层传输 */
    fun sendWithToken(
        uri: Uri,
        target: Device,
        file: FileMeta,
        token: String,
        relayUrl: String?,
    ) {
        scope.launch {
            val result = runTransfer(uri, target, file, token, relayUrl)
            withContext(Dispatchers.Main) {
                listener?.onDone(file.transferId, result.tier, result.ok, result.error)
            }
        }
    }

    /** 无 Relay 时直接走局域网 / Tailscale（先 POST /offer 握手，再传块） */
    fun sendDirect(
        uri: Uri,
        target: Device,
        file: FileMeta,
    ) {
        scope.launch {
            val result = runTransfer(uri, target, file, "", null)
            withContext(Dispatchers.Main) {
                listener?.onDone(file.transferId, result.tier, result.ok, result.error)
            }
        }
    }

    private data class TransferResult(val tier: TransferTier, val ok: Boolean, val error: String?)

    private suspend fun runTransfer(
        uri: Uri,
        target: Device,
        file: FileMeta,
        token: String,
        relayUrl: String?,
    ): TransferResult {
        // 每层尝试都重新打开输入流：上一层可能已读走部分字节，流无法回退
        // 1. 局域网直连
        target.lanAddress()?.let { addr ->
            val offerOk = if (token.isBlank()) sendDirectOffer(directClient, addr.baseUrl(), file) else true
            if (offerOk == false) {
                return TransferResult(TransferTier.LAN, false, "对方拒绝接收")
            }
            if (offerOk == true) {
                context.contentResolver.openInputStream(uri)?.use { stream ->
                    val r = sendChunks(stream, file, token, addr.baseUrl(), TransferTier.LAN, directClient)
                    if (r.ok) return r
                    Log.i(TAG, "局域网直连失败，降级: ${r.error}")
                } ?: return TransferResult(TransferTier.LAN, false, "无法打开文件")
            }
        }
        // 2. Tailscale 直连（优先走内嵌 tsnet 本地代理，与谷歌 VPN 共存）
        target.tailscaleAddress()?.let { addr ->
            val proxyPort = TsnetBridge.instance?.currentProxyPort() ?: 0
            val tsClient = if (proxyPort > 0) {
                directClient.newBuilder()
                    .proxy(Proxy(Proxy.Type.HTTP, InetSocketAddress("127.0.0.1", proxyPort)))
                    .build()
            } else {
                directClient
            }
            val offerOk = if (token.isBlank()) sendDirectOffer(tsClient, addr.baseUrl(), file) else true
            if (offerOk == false) {
                return TransferResult(TransferTier.TAILSCALE, false, "对方拒绝接收")
            }
            if (offerOk == true) {
                context.contentResolver.openInputStream(uri)?.use { stream ->
                    val r = sendChunks(stream, file, token, addr.baseUrl(), TransferTier.TAILSCALE, tsClient)
                    if (r.ok) return r
                    Log.i(TAG, "Tailscale 直连失败，降级: ${r.error}")
                } ?: return TransferResult(TransferTier.TAILSCALE, false, "无法打开文件")
            }
        }
        // 3. Relay 中转（兜底）：地址来自 transfer_accept 回包的 relayUrl
        val relayBase = relayUrl?.substringBefore("/relay/")
        if (relayBase.isNullOrBlank()) {
            return TransferResult(TransferTier.UNKNOWN, false, "直连失败且未收到中转地址")
        }
        context.contentResolver.openInputStream(uri)?.use { stream ->
            return sendChunks(
                stream, file, token,
                "$relayBase/relay/${file.transferId}",
                TransferTier.RELAY, relayHttpClient,
            )
        }
        return TransferResult(TransferTier.UNKNOWN, false, "无法打开文件")
    }

    /** 直连握手：向目标 :53317/offer 发元信息，返回 true=接受，false=拒绝，null=不可达 */
    private fun sendDirectOffer(
        client: OkHttpClient,
        baseUrl: String,
        file: FileMeta,
    ): Boolean? {
        val reg = cn.cen.censhare.model.DeviceRegistry(context)
        val offerUrl = baseUrl.replace("/transfer", "/offer")
        val payload = JSONObject().apply {
            put("transferId", file.transferId)
            put("fromDeviceId", reg.deviceId)
            put("fromDeviceName", reg.deviceName)
            put("fileName", file.fileName)
            put("fileSize", file.fileSize)
            put("mimeType", file.mimeType)
            put("sha256", file.sha256)
            put("chunkCount", file.chunkCount)
        }.toString()
        val offerClient = client.newBuilder()
            .readTimeout(65_000L, TimeUnit.MILLISECONDS)
            .build()
        val req = Request.Builder()
            .url(offerUrl)
            .post(payload.toRequestBody("application/json; charset=utf-8".toMediaType()))
            .build()
        return try {
            offerClient.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) return null
                val json = runCatching { JSONObject(resp.body?.string() ?: "") }.getOrNull() ?: return null
                if (!json.optBoolean("ok", false)) return null
                json.optBoolean("accepted", false)
            }
        } catch (e: Exception) {
            Log.w(TAG, "直连 /offer 失败 ($offerUrl): ${e.message}")
            null
        }
    }

    /** 直连双向配对：向目标 :53317/pair 发 6 位码，返回对方 deviceId 表示确认，null 表示拒绝/失败 */
    suspend fun sendDirectPair(
        target: Device,
        code: String,
    ): String? = withContext(Dispatchers.IO) {
        val reg = cn.cen.censhare.model.DeviceRegistry(context)
        val payload = JSONObject().apply {
            put("fromDeviceId", reg.deviceId)
            put("fromDeviceName", reg.deviceName)
            put("code", code)
        }.toString()
        val proxyPort = TsnetBridge.instance?.currentProxyPort() ?: 0
        val tsClient = if (proxyPort > 0) {
            directClient.newBuilder()
                .proxy(Proxy(Proxy.Type.HTTP, InetSocketAddress("127.0.0.1", proxyPort)))
                .build()
        } else {
            directClient
        }
        val candidates = mutableListOf<Pair<cn.cen.censhare.model.DeviceAddress, OkHttpClient>>()
        target.addresses.firstOrNull { it.kind == cn.cen.censhare.model.AddressKind.LAN }?.let {
            candidates.add(it to directClient)
        }
        target.addresses.firstOrNull { it.kind == cn.cen.censhare.model.AddressKind.TAILSCALE }?.let {
            candidates.add(it to tsClient)
        }
        for ((addr, client) in candidates) {
            val pairUrl = "http://${addr.ip}:${addr.port}/pair"
            val pairClient = client.newBuilder()
                .readTimeout(65_000L, TimeUnit.MILLISECONDS)
                .build()
            val req = Request.Builder()
                .url(pairUrl)
                .post(payload.toRequestBody("application/json; charset=utf-8".toMediaType()))
                .build()
            try {
                val res = pairClient.newCall(req).execute().use { resp ->
                    if (!resp.isSuccessful) {
                        null
                    } else {
                        val json = runCatching { JSONObject(resp.body?.string() ?: "") }.getOrNull()
                        if (json != null && json.optBoolean("ok", false)) {
                            if (json.optBoolean("accepted", false)) {
                                json.optString("deviceId").ifBlank { target.deviceId }
                            } else {
                                ""
                            }
                        } else {
                            null
                        }
                    }
                }
                if (res != null) {
                    return@withContext res.ifBlank { null }
                }
            } catch (e: Exception) {
                Log.w(TAG, "直连 /pair 失败 ($pairUrl): ${e.message}")
            }
        }
        null
    }

    /** 直连发送剪贴板文本：按 LAN → Tailscale 顺序 POST /clipboard。返回 (tier, error) */
    suspend fun sendClipboard(
        target: Device,
        text: String,
    ): Pair<TransferTier?, String?> = withContext(Dispatchers.IO) {
        val reg = cn.cen.censhare.model.DeviceRegistry(context)
        val payload = JSONObject().apply {
            put("id", UUID.randomUUID().toString())
            put("fromDeviceId", reg.deviceId)
            put("fromDeviceName", reg.deviceName)
            put("text", text)
            put("timestampMs", System.currentTimeMillis())
        }.toString()
        val proxyPort = TsnetBridge.instance?.currentProxyPort() ?: 0
        val tsClient = if (proxyPort > 0) {
            directClient.newBuilder()
                .proxy(Proxy(Proxy.Type.HTTP, InetSocketAddress("127.0.0.1", proxyPort)))
                .build()
        } else {
            directClient
        }
        val candidates = mutableListOf<Triple<cn.cen.censhare.model.DeviceAddress, OkHttpClient, TransferTier>>()
        val lan = target.addresses.firstOrNull { it.kind == cn.cen.censhare.model.AddressKind.LAN }
        val ts = target.addresses.firstOrNull { it.kind == cn.cen.censhare.model.AddressKind.TAILSCALE }
        if (target.source == cn.cen.censhare.model.DiscoverySource.TAILSCALE) {
            ts?.let { candidates.add(Triple(it, tsClient, TransferTier.TAILSCALE)) }
            lan?.let { candidates.add(Triple(it, directClient, TransferTier.LAN)) }
        } else {
            lan?.let { candidates.add(Triple(it, directClient, TransferTier.LAN)) }
            ts?.let { candidates.add(Triple(it, tsClient, TransferTier.TAILSCALE)) }
        }
        for ((addr, client, tier) in candidates) {
            val cbUrl = "http://${addr.ip}:${addr.port}/clipboard"
            val cbClient = client.newBuilder()
                .connectTimeout(2_000L, TimeUnit.MILLISECONDS)
                .readTimeout(15_000L, TimeUnit.MILLISECONDS)
                .build()
            for (attempt in 0 until 2) {
                val req = Request.Builder()
                    .url(cbUrl)
                    .post(payload.toRequestBody("application/json; charset=utf-8".toMediaType()))
                    .build()
                try {
                    val res = cbClient.newCall(req).execute().use { resp ->
                        if (!resp.isSuccessful) {
                            null
                        } else {
                            val json = runCatching { JSONObject(resp.body?.string() ?: "") }.getOrNull()
                            if (json != null && json.optBoolean("ok", false)) {
                                if (json.optBoolean("accepted", false)) {
                                    tier to null
                                } else {
                                    null to "对方拒绝接收剪贴板"
                                }
                            } else {
                                null
                            }
                        }
                    }
                    if (res != null) return@withContext res
                } catch (e: Exception) {
                    Log.w(TAG, "直连 /clipboard 失败 ($cbUrl, attempt=$attempt): ${e.message}")
                    if (attempt == 0) delay(150)
                }
            }
        }
        null to "直连不可达"
    }

    /** 直连同步取消配对：通知对方移除本机配对记录 */
    suspend fun sendUnpair(target: Device): Boolean = withContext(Dispatchers.IO) {
        val reg = cn.cen.censhare.model.DeviceRegistry(context)
        val payload = JSONObject().apply {
            put("fromDeviceId", reg.deviceId)
            put("fromDeviceName", reg.deviceName)
        }.toString()
        val proxyPort = TsnetBridge.instance?.currentProxyPort() ?: 0
        val tsClient = if (proxyPort > 0) {
            directClient.newBuilder()
                .proxy(Proxy(Proxy.Type.HTTP, InetSocketAddress("127.0.0.1", proxyPort)))
                .build()
        } else {
            directClient
        }
        val candidates = mutableListOf<Pair<cn.cen.censhare.model.DeviceAddress, OkHttpClient>>()
        target.addresses.firstOrNull { it.kind == cn.cen.censhare.model.AddressKind.LAN }?.let {
            candidates.add(it to directClient)
        }
        target.addresses.firstOrNull { it.kind == cn.cen.censhare.model.AddressKind.TAILSCALE }?.let {
            candidates.add(it to tsClient)
        }
        for ((addr, client) in candidates) {
            val unpairUrl = "http://${addr.ip}:${addr.port}/unpair"
            val req = Request.Builder()
                .url(unpairUrl)
                .post(payload.toRequestBody("application/json; charset=utf-8".toMediaType()))
                .build()
            try {
                client.newCall(req).execute().use { resp ->
                    if (resp.isSuccessful) return@withContext true
                }
            } catch (e: Exception) {
                Log.w(TAG, "直连 /unpair 失败 ($unpairUrl): ${e.message}")
            }
        }
        false
    }

    /** 4 路并发分块 POST，chunkIndex 从 0 开始；任一块失败即整层失败（由上层降级） */
    private suspend fun sendChunks(
        stream: InputStream,
        file: FileMeta,
        token: String,
        baseUrl: String,
        tier: TransferTier,
        client: OkHttpClient,
    ): TransferResult = coroutineScope {
        val channel = Channel<Pair<Int, ByteArray>>(capacity = MAX_CONCURRENT_CHUNKS)
        val failed = AtomicBoolean(false)
        val sentBytes = AtomicLong(0L)
        val failError = AtomicReference<String?>(null)

        val producer = launch(Dispatchers.IO) {
            try {
                val buf = ByteArray(Protocol.CHUNK_SIZE)
                var offset = 0L
                var index = 0
                while (offset < file.fileSize && !failed.get()) {
                    val toRead = minOf(Protocol.CHUNK_SIZE.toLong(), file.fileSize - offset).toInt()
                    var read = 0
                    while (read < toRead) {
                        val n = stream.read(buf, read, toRead - read)
                        if (n < 0) {
                            failError.compareAndSet(null, "读取文件失败")
                            failed.set(true)
                            return@launch
                        }
                        read += n
                    }
                    channel.send(index to buf.copyOf(read))
                    offset += read
                    index++
                }
            } finally {
                channel.close()
            }
        }

        val workerCount = minOf(MAX_CONCURRENT_CHUNKS, maxOf(1, file.chunkCount))
        val workers = List(workerCount) {
            async(Dispatchers.IO) {
                for ((index, chunk) in channel) {
                    if (failed.get()) break
                    val ok = postChunk(client, baseUrl, file, token, index, chunk, tier == TransferTier.RELAY)
                    if (!ok) {
                        failError.compareAndSet(null, "第 ${index + 1} 块发送失败")
                        failed.set(true)
                        break
                    }
                    val sentNow = sentBytes.addAndGet(chunk.size.toLong())
                    withContext(Dispatchers.Main) {
                        listener?.onProgress(file.transferId, sentNow, file.fileSize, tier)
                    }
                }
            }
        }

        workers.awaitAll()
        producer.cancel()
        if (failed.get()) {
            return@coroutineScope TransferResult(tier, false, failError.get() ?: "发送失败")
        }
        // 全部块发完，通知 Relay 完成
        relayClient.notifyTransferDone(file.transferId, file.sha256, true)
        TransferResult(tier, true, null)
    }

    /** 单块 POST（协议 §5.1 / §5.2），Relay 遇 503 receiver_not_ready 时短暂退避重试 */
    private suspend fun postChunk(
        client: OkHttpClient,
        baseUrl: String,
        file: FileMeta,
        token: String,
        chunkIndex: Int,
        chunk: ByteArray,
        retryOn503: Boolean,
    ): Boolean {
        val sep = if (baseUrl.contains("?")) "&" else "?"
        val url = "$baseUrl${sep}transferId=${file.transferId}&token=$token&chunkIndex=$chunkIndex"
        val maxAttempts = if (retryOn503) 20 else 1
        for (attempt in 0 until maxAttempts) {
            val body = chunk.toRequestBody("application/octet-stream".toMediaType())
            val request = Request.Builder()
                .url(url)
                .post(body)
                .header("X-CenShare-Chunk-Index", chunkIndex.toString())
                .header("X-CenShare-Chunk-Count", file.chunkCount.toString())
                .header("X-CenShare-File-Sha256", file.sha256)
                .build()
            val outcome = try {
                client.newCall(request).execute().use { resp ->
                    if (resp.code == 503 && retryOn503) {
                        null // retry
                    } else if (!resp.isSuccessful) {
                        false
                    } else {
                        val json = runCatching { JSONObject(resp.body?.string() ?: "") }.getOrNull()
                        json?.optBoolean("ok", false) == true &&
                            json.optInt("chunkIndex", -1) == chunkIndex
                    }
                }
            } catch (e: Exception) {
                Log.w(TAG, "块 $chunkIndex 发送失败: ${e.message}")
                false
            }
            if (outcome != null) return outcome
            delay(300)
        }
        return false
    }

    private fun queryDisplayName(resolver: ContentResolver, uri: Uri): String? {
        resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
            if (c.moveToFirst()) return c.getString(0)
        }
        return uri.lastPathSegment?.substringAfterLast('/')
    }

    private fun querySize(resolver: ContentResolver, uri: Uri): Long {
        resolver.query(uri, arrayOf(OpenableColumns.SIZE), null, null, null)?.use { c ->
            if (c.moveToFirst()) return c.getLong(0)
        }
        return -1
    }

    companion object {
        private const val TAG = "TransferManager"
        private const val MAX_CONCURRENT_CHUNKS = 4
    }
}
