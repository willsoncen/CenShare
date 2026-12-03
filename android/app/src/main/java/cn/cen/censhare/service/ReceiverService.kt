package cn.cen.censhare.service

import android.app.Notification
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat
import cn.cen.censhare.CenShareApp
import cn.cen.censhare.R
import cn.cen.censhare.util.NotificationHelper

/**
 * 接收服务：前台服务常驻（Phase 2），保持 53317 端口监听，
 * 让局域网 / Tailscale 直连随时能收到文件。
 * 注意：Android 8+ 后台服务会被系统限制，普通后台服务活不久；
 * 进程一死 Application 单例里的 Discovery/RelayClient 中转连接就断了，
 * 锁屏/后台就收不到文件——所以必须是前台服务 + 常驻通知。
 * 通知：“CenShare 运行中，随时可接收文件”，带“停止”操作，点后停掉服务。
 */
class ReceiverService : Service() {

    override fun onCreate() {
        super.onCreate()
        NotificationHelper.createChannels(this)
        val app = application as CenShareApp
        try {
            app.receiverServer.start()
            Log.i(TAG, "接收服务已启动，监听 53317 端口")
        } catch (e: Exception) {
            Log.e(TAG, "接收服务启动失败（端口可能被占用）: ${e.message}", e)
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == NotificationHelper.ACTION_STOP_RECEIVER) {
            // 通知上的“停止”：撤掉前台通知并停掉服务（onDestroy 里会停接收监听）
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
            return START_NOT_STICKY
        }
        // startForegroundService 要求 5 秒内调 startForeground
        startForeground(NOTIFICATION_ID, buildNotification())
        return START_STICKY
    }

    override fun onDestroy() {
        val app = application as CenShareApp
        try { app.receiverServer.stop() } catch (_: Exception) { }
        // 服务停了才断中转：用户点通知上的“停止”时，Discovery 在这里停。
        // 不要让 Activity.onDestroy 停它，否则划掉应用就收不到跨网文件了。
        try { app.discovery.stop() } catch (_: Exception) { }
        super.onDestroy()
    }

    private fun buildNotification(): Notification {
        val stopIntent = Intent(this, ReceiverService::class.java).apply {
            action = NotificationHelper.ACTION_STOP_RECEIVER
        }
        val stopPending = PendingIntent.getService(
            this, 0, stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return NotificationCompat.Builder(this, NotificationHelper.CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setContentTitle(getString(R.string.app_name))
            .setContentText(getString(R.string.receiver_running))
            .setOngoing(true)
            .addAction(0, getString(R.string.receiver_stop), stopPending)
            .build()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    companion object {
        private const val TAG = "ReceiverService"
        const val NOTIFICATION_ID = 1002
    }
}
