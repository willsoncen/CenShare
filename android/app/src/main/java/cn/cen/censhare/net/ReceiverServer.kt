package cn.cen.censhare.net

import android.content.ContentValues
import android.content.Context
import android.media.MediaScannerConnection
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.util.Log
import cn.cen.censhare.model.Protocol
import cn.cen.censhare.model.TransferTier
import cn.cen.censhare.util.HashUtil
import cn.cen.censhare.util.NetUtil
import fi.iki.elonen.NanoHTTPD
import org.json.JSONObject
import java.io.EOFException
import java.io.File
import java.util.Collections
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * 本机接收服务：53317 端口 HTTP 接收（直连第 1、2 层共用同一接口，协议 §5.1）。
 *  - POST /transfer?transferId=…&token=…&chunkIndex=…
 *  - Android 10+ 使用 MediaStore.Downloads 写入系统“下载”目录，无需存储权限且完全兼容 Scoped Storage；
 *  - 全部块到齐后在后台线程校验 SHA-256 并落盘，避免长校验阻塞最后一块 HTTP 200 导致发送方超时。
 */
class ReceiverServer(
    context: Context,
    port: Int = Protocol.PORT,
) : NanoHTTPD(port) {

    private val appContext = context.applicationContext

    private data class PendingTransfer(
        val fileName: String,
        val fileSize: Long,
        val mimeType: String,
        val sha256: String,
        val chunkCount: Int,
        val token: String,
        val fromDeviceName: String,
        @Volatile var tier: TransferTier = TransferTier.UNKNOWN,
        val finalizing: AtomicBoolean = AtomicBoolean(false),
    )

    private val pending = ConcurrentHashMap<String, PendingTransfer>()
    private val receivedChunks = ConcurrentHashMap<String, MutableSet<Int>>()
    private val tempFiles = ConcurrentHashMap<String, File>()
    private val finalizeExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "censhare-finalize").apply { isDaemon = true }
    }
    private val recentClipboardIds: MutableSet<String> =
        Collections.synchronizedSet(object : LinkedHashSet<String>() {
            override fun add(element: String): Boolean {
                if (size >= 64) {
                    val it = iterator()
                    if (it.hasNext()) {
                        it.next()
                        it.remove()
                    }
                }
                return super.add(element)
            }
        })

    /** 接收完成回调：写盘成功后通知 UI */
    var onFileReceived: ((fileName: String, fileSize: Long, fromDeviceName: String, tier: TransferTier) -> Unit)? = null
    var onReceiveFailed: ((transferId: String, reason: String) -> Unit)? = null
    var onDirectOffer: ((
        transferId: String,
        fromDeviceId: String,
        fromDeviceName: String,
        file: cn.cen.censhare.model.FileMeta,
        respond: (Boolean) -> Unit,
    ) -> Unit)? = null
    var onDirectPair: ((
        fromDeviceId: String,
        fromDeviceName: String,
        code: String,
        respond: (Boolean) -> Unit,
    ) -> Unit)? = null
    var onClipboardReceived: ((
        fromDeviceId: String,
        fromDeviceName: String,
        text: String,
        respond: (Boolean) -> Unit,
    ) -> Unit)? = null
    var onUnpairReceived: ((
        fromDeviceId: String,
        fromDeviceName: String,
    ) -> Unit)? = null

    fun registerPendingTransfer(
        transferId: String,
        fileName: String,
        fileSize: Long,
        sha256: String,
        chunkCount: Int,
        token: String,
        fromDeviceName: String,
        mimeType: String = "application/octet-stream",
        tier: TransferTier = TransferTier.UNKNOWN,
    ) {
        pending[transferId] = PendingTransfer(
            fileName = sanitizeFileName(fileName),
            fileSize = fileSize,
            mimeType = mimeType.ifBlank { "application/octet-stream" },
            sha256 = sha256,
            chunkCount = maxOf(1, chunkCount),
            token = token,
            fromDeviceName = fromDeviceName,
            tier = tier,
        )
    }

    fun cancelPendingTransfer(transferId: String) {
        pending.remove(transferId)
        receivedChunks.remove(transferId)
        tempFiles.remove(transferId)?.delete()
    }

    override fun serve(session: IHTTPSession): Response {
        if (session.method == Method.GET && session.uri == "/identify") {
            val reg = cn.cen.censhare.model.DeviceRegistry(appContext)
            val json = JSONObject().apply {
                put("deviceId", reg.deviceId)
                put("deviceName", reg.deviceName)
                put("platform", "android")
                put("model", android.os.Build.MODEL)
                put("osVersion", "Android ${android.os.Build.VERSION.RELEASE}")
                put("appVersion", Protocol.VERSION)
            }
            return newFixedLengthResponse(Response.Status.OK, "application/json", json.toString())
        }
        if (session.method == Method.POST && session.uri == "/pair") {
            return handlePair(session)
        }
        if (session.method == Method.POST && session.uri == "/unpair") {
            return handleUnpair(session)
        }
        if (session.method == Method.POST && session.uri == "/clipboard") {
            return handleClipboard(session)
        }
        if (session.method == Method.POST && session.uri == "/offer") {
            return handleOffer(session)
        }
        if (session.method != Method.POST || session.uri != "/transfer") {
            return newFixedLengthResponse(
                Response.Status.NOT_FOUND, "application/json",
                JSONObject().apply { put("ok", false); put("error", "not_found") }.toString(),
            )
        }
        return handleChunk(session)
    }

    private fun detectTier(session: IHTTPSession): TransferTier {
        val ip = session.remoteIpAddress.orEmpty()
        return when {
            ip == "127.0.0.1" || ip == "::1" || NetUtil.isTailscaleIp(ip) -> TransferTier.TAILSCALE
            ip.isNotBlank() -> TransferTier.LAN
            else -> TransferTier.UNKNOWN
        }
    }

    /** 兼容 Content-Length 与 chunked/无长度 JSON POST 请求体 */
    private fun readRequestBody(session: IHTTPSession, maxBytes: Long): ByteArray? {
        val clHeader = session.headers["content-length"]
        if (clHeader != null) {
            val len = clHeader.toLongOrNull() ?: return null
            if (len < 0 || len > maxBytes) return null
            return runCatching { readFully(session.inputStream, len) }.getOrNull()
        }
        return runCatching {
            val files = mutableMapOf<String, String>()
            session.parseBody(files)
            val postData = files["postData"] ?: ""
            val bytes = postData.toByteArray(Charsets.UTF_8)
            if (bytes.size.toLong() > maxBytes) null else bytes
        }.getOrNull()
    }

    private fun handleUnpair(session: IHTTPSession): Response {
        val body = readRequestBody(session, 64 * 1024)
            ?: return jsonError(Response.Status.BAD_REQUEST, "invalid_content_length")
        val json = runCatching { JSONObject(String(body, Charsets.UTF_8)) }.getOrNull()
            ?: return jsonError(Response.Status.BAD_REQUEST, "bad_json")

        val fromDeviceId = json.optString("fromDeviceId")
        val fromDeviceName = json.optString("fromDeviceName").ifBlank { "对方设备" }
        if (fromDeviceId.isBlank()) {
            return jsonError(Response.Status.BAD_REQUEST, "invalid_unpair")
        }
        val reg = cn.cen.censhare.model.DeviceRegistry(appContext)
        reg.removePaired(fromDeviceId)
        onUnpairReceived?.invoke(fromDeviceId, fromDeviceName)
        return newFixedLengthResponse(
            Response.Status.OK,
            "application/json",
            JSONObject().apply { put("ok", true) }.toString(),
        )
    }

    private fun handleClipboard(session: IHTTPSession): Response {
        val body = readRequestBody(session, 1024 * 1024)
            ?: return jsonError(Response.Status.BAD_REQUEST, "invalid_content_length")
        val json = runCatching { JSONObject(String(body, Charsets.UTF_8)) }.getOrNull()
            ?: return jsonError(Response.Status.BAD_REQUEST, "bad_json")

        val msgId = json.optString("id")
        val fromDeviceId = json.optString("fromDeviceId")
        val fromDeviceName = json.optString("fromDeviceName").ifBlank { "未知设备" }
        val text = json.optString("text")
        if (text.isEmpty()) {
            return jsonError(Response.Status.BAD_REQUEST, "empty_clipboard")
        }
        if (msgId.isNotBlank() && !recentClipboardIds.add(msgId)) {
            return newFixedLengthResponse(
                Response.Status.OK,
                "application/json",
                JSONObject().apply { put("ok", true); put("accepted", true) }.toString(),
            )
        }
        var accepted = false
        val cb = onClipboardReceived
        if (cb != null) {
            val latch = java.util.concurrent.CountDownLatch(1)
            val decision = AtomicBoolean(false)
            cb.invoke(fromDeviceId, fromDeviceName, text) { ok ->
                decision.set(ok)
                latch.countDown()
            }
            runCatching { latch.await(60, java.util.concurrent.TimeUnit.SECONDS) }
            accepted = decision.get()
        }
        return newFixedLengthResponse(
            Response.Status.OK,
            "application/json",
            JSONObject().apply {
                put("ok", true)
                put("accepted", accepted)
            }.toString(),
        )
    }

    private fun handlePair(session: IHTTPSession): Response {
        val body = readRequestBody(session, 64 * 1024)
            ?: return jsonError(Response.Status.BAD_REQUEST, "invalid_content_length")
        val json = runCatching { JSONObject(String(body, Charsets.UTF_8)) }.getOrNull()
            ?: return jsonError(Response.Status.BAD_REQUEST, "bad_json")

        val fromDeviceId = json.optString("fromDeviceId")
        val fromDeviceName = json.optString("fromDeviceName").ifBlank { "未知设备" }
        val code = json.optString("code")
        if (fromDeviceId.isBlank() || code.isBlank()) {
            return jsonError(Response.Status.BAD_REQUEST, "invalid_pair")
        }
        var accepted = false
        val cb = onDirectPair
        if (cb != null) {
            val latch = java.util.concurrent.CountDownLatch(1)
            val decision = AtomicBoolean(false)
            cb.invoke(fromDeviceId, fromDeviceName, code) { ok ->
                decision.set(ok)
                latch.countDown()
            }
            runCatching { latch.await(60, java.util.concurrent.TimeUnit.SECONDS) }
            accepted = decision.get()
        }
        val reg = cn.cen.censhare.model.DeviceRegistry(appContext)
        return newFixedLengthResponse(
            Response.Status.OK,
            "application/json",
            JSONObject().apply {
                put("ok", true)
                put("accepted", accepted)
                if (accepted) put("deviceId", reg.deviceId)
            }.toString(),
        )
    }

    private fun handleOffer(session: IHTTPSession): Response {
        val body = readRequestBody(session, 64 * 1024)
            ?: return jsonError(Response.Status.BAD_REQUEST, "invalid_content_length")
        val json = runCatching { JSONObject(String(body, Charsets.UTF_8)) }.getOrNull()
            ?: return jsonError(Response.Status.BAD_REQUEST, "bad_json")

        val transferId = json.optString("transferId")
        val fromDeviceId = json.optString("fromDeviceId")
        val fromDeviceName = json.optString("fromDeviceName").ifBlank { "未知设备" }
        val fileName = sanitizeFileName(json.optString("fileName"))
        val fileSize = json.optLong("fileSize", 0L)
        val mimeType = json.optString("mimeType", "application/octet-stream")
        val sha256 = json.optString("sha256")
        val chunkCount = json.optInt("chunkCount", 0)
        if (transferId.isBlank() || chunkCount <= 0) {
            return jsonError(Response.Status.BAD_REQUEST, "invalid_offer")
        }

        val reg = cn.cen.censhare.model.DeviceRegistry(appContext)
        var accepted = reg.autoAcceptTrusted && reg.isPaired(fromDeviceId)
        if (!accepted) {
            val cb = onDirectOffer
            if (cb != null) {
                val latch = java.util.concurrent.CountDownLatch(1)
                val decision = AtomicBoolean(false)
                val meta = cn.cen.censhare.model.FileMeta(
                    transferId = transferId,
                    fileName = fileName,
                    fileSize = fileSize,
                    mimeType = mimeType,
                    sha256 = sha256,
                )
                cb.invoke(transferId, fromDeviceId, fromDeviceName, meta) { ok ->
                    decision.set(ok)
                    latch.countDown()
                }
                runCatching { latch.await(60, java.util.concurrent.TimeUnit.SECONDS) }
                accepted = decision.get()
            }
        }
        if (accepted) {
            registerPendingTransfer(
                transferId = transferId,
                fileName = fileName,
                fileSize = fileSize,
                sha256 = sha256,
                chunkCount = chunkCount,
                token = "",
                fromDeviceName = fromDeviceName,
                mimeType = mimeType,
                tier = detectTier(session),
            )
        }
        return newFixedLengthResponse(
            Response.Status.OK,
            "application/json",
            JSONObject().apply {
                put("ok", true)
                put("accepted", accepted)
            }.toString(),
        )
    }

    private fun handleChunk(session: IHTTPSession): Response {
        val transferId = session.parameters["transferId"]?.firstOrNull().orEmpty()
        val token = session.parameters["token"]?.firstOrNull().orEmpty()
        val chunkIndex = session.parameters["chunkIndex"]?.firstOrNull()?.toIntOrNull() ?: -1
        val headerIndex = session.headers["x-censhare-chunk-index"]?.toIntOrNull() ?: chunkIndex

        val pendingTransfer = pending[transferId]
        if (pendingTransfer == null || headerIndex < 0 ||
            (pendingTransfer.token.isNotBlank() && pendingTransfer.token != token)
        ) {
            Log.w(TAG, "拒绝未登记或 Token 不符的块: $transferId")
            return jsonError(Response.Status.FORBIDDEN, "token_expired")
        }
        if (pendingTransfer.tier == TransferTier.UNKNOWN) {
            pendingTransfer.tier = detectTier(session)
        }

        if (!session.headers.containsKey("content-length")) {
            Log.w(TAG, "拒绝缺少 Content-Length 的块: $transferId")
            return jsonError(Response.Status.BAD_REQUEST, "missing_content_length")
        }
        return try {
            val contentLength = session.headers["content-length"]?.toLongOrNull() ?: -1L
            if (contentLength < 0 || contentLength > 2L * 1024 * 1024) {
                return jsonError(Response.Status.BAD_REQUEST, "invalid_content_length")
            }
            val body = readFully(session.inputStream, contentLength)
            ingestChunk(transferId, headerIndex, body)

            newFixedLengthResponse(
                Response.Status.OK, "application/json",
                JSONObject().apply {
                    put("ok", true)
                    put("chunkIndex", headerIndex)
                    put("receivedBytes", body.size)
                }.toString(),
            )
        } catch (e: Exception) {
            Log.e(TAG, "接收块失败: ${e.message}", e)
            jsonError(Response.Status.INTERNAL_ERROR, "transfer_failed")
        }
    }

    fun ingestChunk(transferId: String, chunkIndex: Int, body: ByteArray) {
        val pendingTransfer = pending[transferId] ?: return
        if (chunkIndex < 0 || chunkIndex >= pendingTransfer.chunkCount) return
        val shouldFinalize: Boolean
        synchronized(pendingTransfer) {
            val received = receivedChunks.getOrPut(transferId) { mutableSetOf() }
            if (chunkIndex in received) return
            val tmp = tempFiles.getOrPut(transferId) {
                File(appContext.cacheDir, "censhare-$transferId.tmp")
            }
            java.io.RandomAccessFile(tmp, "rw").use { raf ->
                raf.seek(chunkIndex.toLong() * Protocol.CHUNK_SIZE)
                raf.write(body)
            }
            received += chunkIndex
            shouldFinalize = received.size >= pendingTransfer.chunkCount &&
                pendingTransfer.finalizing.compareAndSet(false, true)
        }
        if (shouldFinalize) {
            finalizeExecutor.execute {
                finishTransfer(transferId, pendingTransfer)
            }
        }
    }

    fun startRelayStream(relayUrl: String, transferId: String, token: String) {
        val pt = pending[transferId] ?: return
        if (token.isBlank() || relayUrl.isBlank()) return
        pt.tier = TransferTier.RELAY
        Thread {
            var conn: java.net.HttpURLConnection? = null
            try {
                val url = java.net.URL(
                    "$relayUrl/stream?token=${java.net.URLEncoder.encode(token, "UTF-8")}",
                )
                conn = (url.openConnection() as java.net.HttpURLConnection).apply {
                    connectTimeout = 15000
                    readTimeout = 60000
                    requestMethod = "GET"
                }
                if (conn.responseCode != 200) {
                    Log.w(TAG, "中转流打开失败: HTTP ${conn.responseCode}")
                    return@Thread
                }
                val input = java.io.DataInputStream(
                    java.io.BufferedInputStream(conn.inputStream),
                )
                input.use {
                    while (true) {
                        val index = try {
                            it.readInt()
                        } catch (_: EOFException) {
                            break
                        }
                        val len = it.readInt()
                        if (index == -1 && len == 0) break // EOF 帧 0xFFFFFFFF
                        if (index < 0 || len < 0 || len > 2 * 1024 * 1024) break
                        val payload = ByteArray(len)
                        it.readFully(payload)
                        ingestChunk(transferId, index, payload)
                        if (pending[transferId] == null) break
                    }
                }
            } catch (e: Exception) {
                Log.w(TAG, "中转流中断: ${e.message}")
                if (pending[transferId]?.finalizing?.get() == false) {
                    cancelPendingTransfer(transferId)
                    onReceiveFailed?.invoke(transferId, "relay_stream_error")
                }
            } finally {
                conn?.disconnect()
            }
        }.apply {
            name = "censhare-relay-stream-$transferId"
            isDaemon = true
        }.start()
    }

    private fun finishTransfer(transferId: String, pendingTransfer: PendingTransfer) {
        val tmp = tempFiles[transferId]
        try {
            if (tmp == null || !tmp.exists()) {
                onReceiveFailed?.invoke(transferId, "missing_temp_file")
                return
            }
            if (pendingTransfer.sha256.isNotBlank()) {
                val actualSha = tmp.inputStream().use { HashUtil.sha256Hex(it) }
                if (!actualSha.equals(pendingTransfer.sha256, ignoreCase = true)) {
                    Log.e(TAG, "SHA-256 校验失败: $transferId")
                    onReceiveFailed?.invoke(transferId, "checksum_mismatch")
                    return
                }
            }
            val savedName = saveToDownloads(tmp, pendingTransfer.fileName, pendingTransfer.mimeType)
            onFileReceived?.invoke(
                savedName,
                pendingTransfer.fileSize,
                pendingTransfer.fromDeviceName,
                pendingTransfer.tier,
            )
        } catch (e: Exception) {
            Log.e(TAG, "保存接收文件失败: ${e.message}", e)
            onReceiveFailed?.invoke(transferId, e.message ?: "save_failed")
        } finally {
            tmp?.delete()
            pending.remove(transferId)
            receivedChunks.remove(transferId)
            tempFiles.remove(transferId)
        }
    }

    /** Android 10+ 走 MediaStore.Downloads（免存储权限，彻底解决 Scoped Storage EACCES），旧系统回退公共目录 */
    private fun saveToDownloads(tmp: File, fileName: String, mimeType: String): String {
        val safeName = sanitizeFileName(fileName)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val resolver = appContext.contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, safeName)
                put(MediaStore.Downloads.MIME_TYPE, mimeType.ifBlank { "application/octet-stream" })
                put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS)
                put(MediaStore.Downloads.IS_PENDING, 1)
            }
            val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                ?: throw IllegalStateException("无法写入系统下载目录")
            try {
                resolver.openOutputStream(uri)?.use { out ->
                    tmp.inputStream().use { input -> input.copyTo(out, 64 * 1024) }
                } ?: throw IllegalStateException("无法打开下载输出流")
                val ready = ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }
                resolver.update(uri, ready, null, null)
            } catch (e: Exception) {
                runCatching { resolver.delete(uri, null, null) }
                throw e
            }
            return safeName
        }
        @Suppress("DEPRECATION")
        val destDir = Environment.getExternalStoragePublicDirectory(
            Environment.DIRECTORY_DOWNLOADS,
        ).apply { mkdirs() }
        val dest = uniqueFile(destDir, safeName)
        if (!tmp.renameTo(dest)) {
            tmp.copyTo(dest, overwrite = true)
        }
        MediaScannerConnection.scanFile(appContext, arrayOf(dest.absolutePath), null, null)
        return dest.name
    }

    private fun sanitizeFileName(raw: String): String {
        val base = raw.substringAfterLast('/').substringAfterLast('\\').trim()
        if (base.isEmpty() || base == "." || base == "..") return "censhare-file"
        return base
    }

    private fun uniqueFile(dir: File, name: String): File {
        val safeName = sanitizeFileName(name)
        var file = File(dir, safeName)
        if (!file.exists()) return file
        val dot = safeName.lastIndexOf('.')
        val base = if (dot > 0) safeName.substring(0, dot) else safeName
        val ext = if (dot > 0) safeName.substring(dot) else ""
        var i = 1
        while (file.exists()) {
            file = File(dir, "$base ($i)$ext")
            i++
        }
        return file
    }

    private fun readFully(input: java.io.InputStream, length: Long): ByteArray {
        val out = java.io.ByteArrayOutputStream(length.toInt().coerceIn(0, 2 * 1024 * 1024))
        val buf = ByteArray(64 * 1024)
        var remaining = length
        while (remaining > 0) {
            val n = input.read(buf, 0, minOf(buf.size.toLong(), remaining).toInt())
            if (n < 0) throw EOFException("unexpected EOF with $remaining bytes remaining")
            out.write(buf, 0, n)
            remaining -= n
        }
        return out.toByteArray()
    }

    private fun jsonError(status: Response.Status, error: String): Response =
        newFixedLengthResponse(
            status, "application/json",
            JSONObject().apply { put("ok", false); put("error", error) }.toString(),
        )

    companion object {
        private const val TAG = "ReceiverServer"
    }
}
