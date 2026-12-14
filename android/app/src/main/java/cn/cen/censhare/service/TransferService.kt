package cn.cen.censhare.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import cn.cen.censhare.CenShareApp
import cn.cen.censhare.R
import cn.cen.censhare.model.TransferTier

/**
 * 传输前台服务：发送大文件时保活，锁屏也能传完。
 * 通知显示当前进度与传输层级（直连中 / 经中转）。
 */
class TransferService : Service() {

    private val handler = android.os.Handler(android.os.Looper.getMainLooper())
    private val stopRunnable = Runnable {
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }
    private val transferListener = object : cn.cen.censhare.net.TransferManager.Listener {
        override fun onProgress(transferId: String, sentBytes: Long, totalBytes: Long, tier: TransferTier) {
            handler.removeCallbacks(stopRunnable)
            val pct = if (totalBytes > 0) (sentBytes * 100 / totalBytes).toInt() else 100
            val tierText = when (tier) {
                TransferTier.LAN -> "局域网直连中"
                TransferTier.TAILSCALE -> "Tailscale 直连中"
                TransferTier.RELAY -> "经中转传输中"
                TransferTier.UNKNOWN -> "传输中"
            }
            updateNotification("$tierText · $pct%")
        }

        override fun onDone(transferId: String, tier: TransferTier, ok: Boolean, error: String?) {
            updateNotification(if (ok) "发送完成（${tier.label}）" else "发送失败：${error ?: "未知错误"}")
            handler.removeCallbacks(stopRunnable)
            handler.postDelayed(stopRunnable, 3000L)
        }
    }

    override fun onCreate() {
        super.onCreate()
        createChannel()
        val app = application as CenShareApp
        app.transferManager.addListener(transferListener)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        handler.removeCallbacks(stopRunnable)
        startForeground(NOTIFICATION_ID, buildNotification("准备发送…"))
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        handler.removeCallbacks(stopRunnable)
        val app = application as CenShareApp
        app.transferManager.removeListener(transferListener)
        super.onDestroy()
    }

    private fun createChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                getString(R.string.notification_channel_name),
                NotificationManager.IMPORTANCE_LOW,
            ).apply { description = getString(R.string.notification_channel_desc) }
            getSystemService(NotificationManager::class.java)?.createNotificationChannel(channel)
        }
    }

    private fun buildNotification(text: String): Notification =
        NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_upload)
            .setContentTitle(getString(R.string.app_name))
            .setContentText(text)
            .setOngoing(true)
            .build()

    private fun updateNotification(text: String) {
        val nm = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
        nm.notify(NOTIFICATION_ID, buildNotification(text))
    }

    override fun onBind(intent: Intent?): IBinder? = null

    companion object {
        const val CHANNEL_ID = "censhare_transfer"
        const val NOTIFICATION_ID = 1001
    }
}
