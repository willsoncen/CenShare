package cn.cen.censhare.net

import android.content.Context
import android.content.Intent
import androidx.core.content.FileProvider
import cn.cen.censhare.BuildConfig
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONObject
import java.io.File
import java.time.Instant
import java.util.concurrent.TimeUnit

/**
 * 在线更新：查询 GitHub Releases 最新版，下载 app-debug.apk 并调起系统安装器。
 */
object UpdateManager {
    private const val LATEST_API =
        "https://api.github.com/repos/willsoncen/CenShare/releases/latest"

    data class UpdateInfo(
        val tagName: String,
        val downloadUrl: String,
        val hasUpdate: Boolean,
    )

    private val client = OkHttpClient.Builder()
        .connectTimeout(15, TimeUnit.SECONDS)
        .readTimeout(120, TimeUnit.SECONDS)
        .build()

    fun checkForUpdate(): UpdateInfo? {
        return try {
            val req = Request.Builder()
                .url(LATEST_API)
                .header("Accept", "application/vnd.github+json")
                .header("User-Agent", "CenShare-Android")
                .build()
            client.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) return null
                val json = JSONObject(resp.body?.string() ?: return null)
                val tag = json.optString("tag_name")
                val assets = json.optJSONArray("assets") ?: return null
                var downloadUrl = ""
                var updatedAtStr = ""
                for (i in 0 until assets.length()) {
                    val a = assets.getJSONObject(i)
                    if (a.optString("name") == "app-debug.apk") {
                        downloadUrl = a.optString("browser_download_url")
                        updatedAtStr = a.optString("updated_at")
                        break
                    }
                }
                if (downloadUrl.isBlank()) return null
                val builtAt = runCatching {
                    if (BuildConfig.BUILD_TIME.isBlank()) null
                    else Instant.parse(BuildConfig.BUILD_TIME)
                }.getOrNull()
                val remoteAt = runCatching { Instant.parse(updatedAtStr) }.getOrNull()
                val hasUpdate = if (builtAt == null || remoteAt == null) {
                    true
                } else {
                    remoteAt.isAfter(builtAt.plusSeconds(180))
                }
                UpdateInfo(tag, downloadUrl, hasUpdate)
            }
        } catch (_: Exception) {
            null
        }
    }

    fun downloadAndInstall(
        context: Context,
        downloadUrl: String,
        onProgress: (Int) -> Unit,
    ) {
        val dir = File(context.cacheDir, "updates").apply { mkdirs() }
        val apkFile = File(dir, "censhare-update.apk")
        if (apkFile.exists()) apkFile.delete()

        val req = Request.Builder()
            .url(downloadUrl)
            .header("User-Agent", "CenShare-Android")
            .build()
        client.newCall(req).execute().use { resp ->
            if (!resp.isSuccessful) throw IllegalStateException("HTTP ${resp.code}")
            val body = resp.body ?: throw IllegalStateException("empty body")
            val total = body.contentLength()
            var readTotal = 0L
            val buf = ByteArray(16 * 1024)
            body.byteStream().use { input ->
                apkFile.outputStream().use { output ->
                    while (true) {
                        val n = input.read(buf)
                        if (n < 0) break
                        output.write(buf, 0, n)
                        readTotal += n
                        if (total > 0) {
                            onProgress(((readTotal * 100) / total).toInt().coerceIn(0, 100))
                        }
                    }
                }
            }
        }

        val uri = FileProvider.getUriForFile(
            context,
            "${context.packageName}.fileprovider",
            apkFile,
        )
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(intent)
    }
}
