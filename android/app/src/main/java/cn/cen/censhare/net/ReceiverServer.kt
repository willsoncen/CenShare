package cn.cen.censhare.net

import android.content.Context
import android.media.MediaScannerConnection
import android.os.Environment
import android.util.Log
import cn.cen.censhare.model.Protocol
import cn.cen.censhare.util.HashUtil
import fi.iki.elonen.NanoHTTPD
import org.json.JSONObject
import java.io.File
import java.security.MessageDigest

/**
 * 本机接收服务：53317 端口 HTTP 接收（直连第 1、2 层共用同一接口，协议 §5.1）。
 *  - POST /transfer?transferId=…&token=…&chunkIndex=…
 *    Headers: X-CenShare-Chunk-Index / X-CenShare-Chunk-Count / X-CenShare-File-Sha256
 *    Body: 原始字节（1 MiB，不压缩）
 *  - 逐块追加写临时文件，全部到齐后校验整文件 SHA-256，通过后移到 下载/；
 *    文件名冲突自动加 (1)、(2) 后缀，不覆盖。
 *  - Token 校验：MVP 只校验“token 非空且与待接收传输的 transferId 对得上”；
 *    完整的一次性 Token 校验（15 分钟、一次有效）由 Relay 下发时登记，
 *    见 [registerPendingTransfer]。未登记的 transferId 直接拒绝。
 */
class ReceiverServer(
    context: Context,
    port: Int = Protocol.PORT,
) : NanoHTTPD(port) {

    private val appContext = context.applicationContext

    /** 待接收的传输：transferId -> 待校验信息（由 Relay 的 transfer_accept 登记） */
    private data class PendingTransfer(
        val fileName: String,
        val fileSize: Long,
        val sha256: String,
        val chunkCount: Int,
        val token: String,
        val fromDeviceName: String,
    )

    private val pending = mutableMapOf<String, PendingTransfer>()
    private val receivedChunks = mutableMapOf<String, MutableSet<Int>>()
    private val tempFiles = mutableMapOf<String, File>()

    /** 接收完成回调：写盘成功后通知 UI */
    var onFileReceived: ((fileName: String, fileSize: Long, fromDeviceName: String) -> Unit)? = null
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

    /** 对方接受我的发送请求后，Relay 回包里带 token；接收方在点“接收”时登记 */
    fun registerPendingTransfer(
        transferId: String,
        fileName: String,
        fileSize: Long,
        sha256: String,
        chunkCount: Int,
        token: String,
        fromDeviceName: String,
    ) {
        pending[transferId] = PendingTransfer(fileName, fileSize, sha256, chunkCount, token, fromDeviceName)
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
            return newFixedLengthResponse(Response.Status.NOT_FOUND, "application/json",
                JSONObject().apply { put("ok", false); put("error", "not_found") }.toString())
        }
        return handleChunk(session)
    }

    private fun handleUnpair(session: IHTTPSession): Response {
        val contentLength = session.headers["content-length"]?.toLongOrNull() ?: -1L
        if (contentLength <= 0 || contentLength > 64 * 1024) {
            return jsonError(Response.Status.BAD_REQUEST, "invalid_content_length")
        }
        val json = runCatching {
            val body = readFully(session.inputStream, contentLength)
            JSONObject(String(body, Charsets.UTF_8))
        }.getOrNull() ?: return jsonError(Response.Status.BAD_REQUEST, "bad_json")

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
        val contentLength = session.headers["content-length"]?.toLongOrNull() ?: -1L
        if (contentLength <= 0 || contentLength > 1024 * 1024) {
            return jsonError(Response.Status.BAD_REQUEST, "invalid_content_length")
        }
        val json = runCatching {
            val body = readFully(session.inputStream, contentLength)
            JSONObject(String(body, Charsets.UTF_8))
        }.getOrNull() ?: return jsonError(Response.Status.BAD_REQUEST, "bad_json")

        val fromDeviceId = json.optString("fromDeviceId")
        val fromDeviceName = json.optString("fromDeviceName").ifBlank { "未知设备" }
        val text = json.optString("text")
        if (text.isEmpty()) {
            return jsonError(Response.Status.BAD_REQUEST, "empty_clipboard")
        }
        var accepted = false
        val cb = onClipboardReceived
        if (cb != null) {
            val latch = java.util.concurrent.CountDownLatch(1)
            val decision = java.util.concurrent.atomic.AtomicBoolean(false)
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
        val contentLength = session.headers["content-length"]?.toLongOrNull() ?: -1L
        if (contentLength <= 0 || contentLength > 64 * 1024) {
            return jsonError(Response.Status.BAD_REQUEST, "invalid_content_length")
        }
        val json = runCatching {
            val body = readFully(session.inputStream, contentLength)
            JSONObject(String(body, Charsets.UTF_8))
        }.getOrNull() ?: return jsonError(Response.Status.BAD_REQUEST, "bad_json")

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
            val decision = java.util.concurrent.atomic.AtomicBoolean(false)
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
        val contentLength = session.headers["content-length"]?.toLongOrNull() ?: -1L
        if (contentLength <= 0 || contentLength > 64 * 1024) {
            return jsonError(Response.Status.BAD_REQUEST, "invalid_content_length")
        }
        val json = runCatching {
            val body = readFully(session.inputStream, contentLength)
            JSONObject(String(body, Charsets.UTF_8))
        }.getOrNull() ?: return jsonError(Response.Status.BAD_REQUEST, "bad_json")

        val transferId = json.optString("transferId")
        val fromDeviceId = json.optString("fromDeviceId")
        val fromDeviceName = json.optString("fromDeviceName").ifBlank { "未知设备" }
        val fileName = File(json.optString("fileName")).name.ifBlank { "censhare-file" }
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
                val decision = java.util.concurrent.atomic.AtomicBoolean(false)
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
        // Token 校验：协议里 Token 由 Relay 在 transfer_accept 回包中只发给发送方，
        // 接收方拿不到 Token。MVP 做法：接收方点“接收”登记 transferId 后，
        // 若登记时 token 为空，则只校验 transferId（transferId 本身是随机 UUID，
        // 且接收方已显式接受本次传输）；若登记了非空 token，则必须匹配。
        // 加固方向：Relay 在接受后也给接收方推一份 token，届时改为严格校验。
        if (pendingTransfer == null || headerIndex < 0 ||
            (pendingTransfer.token.isNotBlank() && pendingTransfer.token != token)
        ) {
            Log.w(TAG, "拒绝未登记或 Token 不符的块: $transferId")
            return jsonError(Response.Status.FORBIDDEN, "token_expired")
        }

        // 发送方必须显式写 Content-Length：不写时（chunked 编码）NanoHTTPD
        // 读不到长度，body 会是空的，文件收下来是 0 字节，SHA 校验报
        // checksum_mismatch。宁可直接 400，也不要悄悄收个坏文件。
        if (!session.headers.containsKey("content-length")) {
            Log.w(TAG, "拒绝缺少 Content-Length 的块: $transferId")
            return jsonError(Response.Status.BAD_REQUEST, "missing_content_length")
        }
        return try {
            // 读请求体（原始字节）。不用 readNBytes（需 API 33+），手动按长度读满。
            val contentLength = session.headers["content-length"]?.toLongOrNull() ?: -1L
            if (contentLength < 0 || contentLength > 2L * 1024 * 1024) {
                return jsonError(Response.Status.BAD_REQUEST, "invalid_content_length")
            }
            val body = readFully(session.inputStream, contentLength)
            ingestChunk(transferId, headerIndex, body)

            newFixedLengthResponse(Response.Status.OK, "application/json",
                JSONObject().apply {
                    put("ok", true)
                    put("chunkIndex", headerIndex)
                    put("receivedBytes", body.size)
                }.toString())
        } catch (e: Exception) {
            Log.e(TAG, "接收块失败: ${e.message}", e)
            jsonError(Response.Status.INTERNAL_ERROR, "transfer_failed")
        }
    }

    /** 把一块字节写到临时文件的正确偏移（按块号，不按到达顺序追加），
     * 记已收块号，收齐后整文件校验并落盘。直连 POST 与中转流共用。
     * 直连与中转流可能并发调用，加锁保护临时文件与计数。 */
    @Synchronized
    fun ingestChunk(transferId: String, chunkIndex: Int, body: ByteArray) {
        val pendingTransfer = pending[transferId] ?: return
        if (chunkIndex < 0 || chunkIndex >= pendingTransfer.chunkCount) return
        val received = receivedChunks.getOrPut(transferId) { mutableSetOf() }
        if (chunkIndex in received) return // 重发的块：幂等，不重复写
        val tmp = tempFiles.getOrPut(transferId) {
            File(appContext.cacheDir, "censhare-$transferId.tmp")
        }
        // 按块号 seek 到正确偏移写；之前是追加写，块乱序到达会拼错文件。
        java.io.RandomAccessFile(tmp, "rw").use { raf ->
            raf.seek(chunkIndex.toLong() * Protocol.CHUNK_SIZE)
            raf.write(body)
        }
        received += chunkIndex
        // 全部块到齐：校验整文件 SHA-256，通过后移到 下载/
        if (received.size == pendingTransfer.chunkCount) {
            finishTransfer(transferId, pendingTransfer)
        }
    }

    /** 中转接收：打开 GET /relay/:id/stream，解析帧并喂给 ingestChunk。
     * 帧格式：[u32BE index][u32BE len][bytes]；EOF 帧 index=0xFFFFFFFF len=0。
     * 在后台线程跑；流由 Relay 在发送方报告完成（或取消）时先发 EOF 再关掉。 */
    fun startRelayStream(relayUrl: String, transferId: String, token: String) {
        if (pending[transferId] == null || token.isBlank() || relayUrl.isBlank()) return
        Thread {
            try {
                val url = java.net.URL(
                    "$relayUrl/stream?token=${java.net.URLEncoder.encode(token, "UTF-8")}")
                val conn = url.openConnection() as java.net.HttpURLConnection
                conn.connectTimeout = 15000
                conn.readTimeout = 60000
                conn.requestMethod = "GET"
                if (conn.responseCode != 200) {
                    Log.w(TAG, "中转流打开失败: HTTP ${conn.responseCode}")
                    conn.disconnect()
                    return@Thread
                }
                val input = java.io.DataInputStream(
                    java.io.BufferedInputStream(conn.inputStream))
                input.use {
                    while (true) {
                        val index = try {
                            it.readInt()
                        } catch (e: java.io.EOFException) {
                            break
                        }
                        val len = it.readInt()
                        if (index == -1 && len == 0) break // EOF 帧 0xFFFFFFFF
                        if (index < 0 || len < 0) break
                        val payload = ByteArray(len)
                        it.readFully(payload)
                        ingestChunk(transferId, index, payload)
                        if (pending[transferId] == null) break // 已完成收尾
                    }
                }
                conn.disconnect()
            } catch (e: Exception) {
                Log.w(TAG, "中转流中断: ${e.message}")
            }
        }.apply {
            name = "censhare-relay-stream-$transferId"
            isDaemon = true
        }.start()
    }

    private fun finishTransfer(transferId: String, pendingTransfer: PendingTransfer) {
        val tmp = tempFiles[transferId] ?: return
        val actualSha = tmp.inputStream().use { HashUtil.sha256Hex(it) }
        if (actualSha != pendingTransfer.sha256) {
            Log.e(TAG, "SHA-256 校验失败: $transferId")
            tmp.delete()
            pending.remove(transferId)
            receivedChunks.remove(transferId)
            tempFiles.remove(transferId)
            onReceiveFailed?.invoke(transferId, "checksum_mismatch")
            return
        }
        // 直接放系统“下载”根目录，不再建 CenShare 子目录：
        // 手机上找子目录麻烦，按系统习惯放根目录就好。
        val destDir = Environment.getExternalStoragePublicDirectory(
            Environment.DIRECTORY_DOWNLOADS,
        ).apply { mkdirs() }
        val dest = uniqueFile(destDir, pendingTransfer.fileName)
        if (!tmp.renameTo(dest)) {
            // renameTo 跨文件系统会失败，退回复制再删临时文件
            tmp.copyTo(dest, overwrite = true)
            tmp.delete()
        }

        pending.remove(transferId)
        receivedChunks.remove(transferId)
        tempFiles.remove(transferId)
        // 通知系统媒体库扫描新文件，这样图片马上就能在相册里看到，
        // 不用等系统自己发现。
        MediaScannerConnection.scanFile(
            appContext, arrayOf(dest.absolutePath), null, null)
        onFileReceived?.invoke(dest.name, pendingTransfer.fileSize, pendingTransfer.fromDeviceName)
    }

    /** 文件名冲突自动加 (1)、(2) 后缀 */
    private fun uniqueFile(dir: File, name: String): File {
        val safeName = File(name).name.ifBlank { "censhare-file" }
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

    /** 按指定长度读满输入流（块最大 1 MiB） */
    private fun readFully(input: java.io.InputStream, length: Long): ByteArray {
        val out = java.io.ByteArrayOutputStream()
        val buf = ByteArray(64 * 1024)
        var remaining = length
        while (remaining > 0) {
            val n = input.read(buf, 0, minOf(buf.size.toLong(), remaining).toInt())
            if (n < 0) break
            out.write(buf, 0, n)
            remaining -= n
        }
        return out.toByteArray()
    }

    private fun jsonError(status: Response.Status, error: String): Response =
        newFixedLengthResponse(status, "application/json",
            JSONObject().apply { put("ok", false); put("error", error) }.toString())

    companion object {
        private const val TAG = "ReceiverServer"
    }
}
