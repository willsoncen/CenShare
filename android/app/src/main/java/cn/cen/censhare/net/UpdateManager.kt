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
    private val MIRRORS = listOf(
        "",
        "https://gh-proxy.com/",
        "https://ghfast.top/",
    )

    data class UpdateInfo(
        val tagName: String,
        val downloadUrl: String,
        val hasUpdate: Boolean,
    )

    @Volatile
    var lastError: String? = null
        private set

    private val client = OkHttpClient.Builder()
        .connectTimeout(10, TimeUnit.SECONDS)
        .readTimeout(120, TimeUnit.SECONDS)
        .build()

    fun checkForUpdate(): UpdateInfo? {
        lastError = null
        for (prefix in MIRRORS) {
            val url = if (prefix.isEmpty()) LATEST_API else "$prefix$LATEST_API"
            try {
                val req = Request.Builder()
                    .url(url)
                    .header("Accept", "application/vnd.github+json")
                    .header("User-Agent", "CenShare-Android")
                    .build()
                client.newCall(req).execute().use { resp ->
                    if (!resp.isSuccessful) {
                        lastError = "HTTP ${resp.code}"
                        return@use
                    }
                    val json = JSONObject(resp.body?.string() ?: return@use)
                    val tag = json.optString("tag_name")
                    val assets = json.optJSONArray("assets") ?: return@use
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
                    if (downloadUrl.isBlank()) {
                        lastError = "Release 中未找到 app-debug.apk"
                        return null
                    }
                    val builtAt = runCatching {
                        if (BuildConfig.BUILD_TIME.isBlank()) null
                        else Instant.parse(BuildConfig.BUILD_TIME)
                    }.getOrNull()
                    val remoteAt = runCatching { Instant.parse(updatedAtStr) }.getOrNull()
                    val hasUpdate = if (builtAt == null || remoteAt == null) {
                        true
                    } else {
                        remoteAt.isAfter(builtAt.plusSeconds(300))
                    }
                    return UpdateInfo(tag, downloadUrl, hasUpdate)
                }
            } catch (e: Exception) {
                lastError = e.message ?: e.javaClass.simpleName
            }
        }
        return null
    }

    fun downloadAndInstall(
        context: Context,
        downloadUrl: String,
        onProgress: (Int) -> Unit,
    ) {
        if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.O &&
            !context.packageManager.canRequestPackageInstalls()
        ) {
            val permIntent = Intent(
                android.provider.Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                android.net.Uri.parse("package:${context.packageName}"),
            ).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            context.startActivity(permIntent)
            throw IllegalStateException("请先开启“允许安装未知应用”权限，再点更新")
        }

        val dir = File(context.cacheDir, "updates").apply { mkdirs() }
        val apkFile = File(dir, "censhare-update.apk")
        if (apkFile.exists()) apkFile.delete()

        var lastErr: Exception? = null
        var downloaded = false
        for (prefix in MIRRORS) {
            val url = if (prefix.isEmpty()) downloadUrl else "$prefix$downloadUrl"
            try {
                val req = Request.Builder()
                    .url(url)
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
                downloaded = true
                break
            } catch (e: Exception) {
                lastErr = e
                if (apkFile.exists()) apkFile.delete()
            }
        }
        if (!downloaded) {
            throw lastErr ?: IllegalStateException("下载失败")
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
