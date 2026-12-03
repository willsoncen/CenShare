package cn.cen.censhare.util

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import android.text.format.Formatter
import androidx.core.app.NotificationCompat
import cn.cen.censhare.R
import cn.cen.censhare.service.TransferActionReceiver
import cn.cen.censhare.ui.MainActivity
import java.util.concurrent.atomic.AtomicInteger

/**
 * 通知集中管理：渠道、来文件邀请、接收完成、中转断开提醒。
 * 渠道在发通知前调 createChannels 兜底建好，避免通知发到不存在的
 * 渠道被系统静默丢掉（API 26+）。
 * 两个渠道：
 *  - CHANNEL_ID（文件传输，LOW）：TransferService / ReceiverService 的常驻前台通知。
 *  - CHANNEL_RECEIVE（文件接收提醒，HIGH）：来文件邀请、接收完成、中转断开，
 *    需要在锁屏/后台引起注意，所以用 HIGH。
 */
object NotificationHelper {
    /** 与 TransferService 共用的传输渠道 */
    const val CHANNEL_ID = "censhare_transfer"
    /** 接收提醒渠道（来文件邀请 / 接收完成 / 中转断开） */
    const val CHANNEL_RECEIVE = "censhare_receive"

    /** 通知操作：接受 / 拒绝来文件（TransferActionReceiver 处理） */
    const val ACTION_ACCEPT_TRANSFER = "cn.cen.censhare.action.ACCEPT_TRANSFER"
    const val ACTION_REJECT_TRANSFER = "cn.cen.censhare.action.REJECT_TRANSFER"
    /** 前台接收服务通知上的“停止” */
    const val ACTION_STOP_RECEIVER = "cn.cen.censhare.action.STOP_RECEIVER"

    const val EXTRA_TRANSFER_ID = "transferId"
    const val EXTRA_FROM_DEVICE_ID = "fromDeviceId"
    const val EXTRA_FROM_DEVICE_NAME = "fromDeviceName"
    const val EXTRA_FILE_NAME = "fileName"
    const val EXTRA_FILE_SIZE = "fileSize"
    const val EXTRA_SHA256 = "sha256"
    const val EXTRA_CHUNK_COUNT = "chunkCount"

    private const val NOTIFICATION_ID_RELAY_DISCONNECTED = 3001
    private val receivedIdCounter = AtomicInteger(2000)

    /** 同一条传输的邀请通知 id：接受/拒绝方按 transferId 算出同一个 id 来取消 */
    fun offerNotificationId(transferId: String): Int = transferId.hashCode()

    fun createChannels(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val nm = context.getSystemService(NotificationManager::class.java) ?: return
        nm.createNotificationChannel(
            NotificationChannel(
                CHANNEL_ID,
                context.getString(R.string.notification_channel_name),
                NotificationManager.IMPORTANCE_LOW,
            ).apply { description = context.getString(R.string.notification_channel_desc) },
        )
        nm.createNotificationChannel(
            NotificationChannel(
                CHANNEL_RECEIVE,
                context.getString(R.string.notification_channel_receive_name),
                NotificationManager.IMPORTANCE_HIGH,
            ).apply { description = context.getString(R.string.notification_channel_receive_desc) },
        )
    }

    private fun openMainActivityIntent(context: Context): PendingIntent {
        val intent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        return PendingIntent.getActivity(
            context, 0, intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    /** 来文件邀请通知：点“接受”/“拒绝”直接在后台处理，不依赖 Activity 在前台。
     * 点通知正文打开 MainActivity（不自动取消，接受/拒绝/划掉前一直留着，
     * 免得误触正文就丢了接受入口）。 */
    fun showTransferOffer(
        context: Context,
        transferId: String,
        fromDeviceId: String,
        fromDeviceName: String,
        fileName: String,
        fileSize: Long,
        sha256: String,
        chunkCount: Int,
    ) {
        createChannels(context)
        val sizeText = Formatter.formatShortFileSize(context, fileSize)
        val acceptIntent = Intent(context, TransferActionReceiver::class.java).apply {
            action = ACTION_ACCEPT_TRANSFER
            putExtra(EXTRA_TRANSFER_ID, transferId)
            putExtra(EXTRA_FROM_DEVICE_ID, fromDeviceId)
            putExtra(EXTRA_FROM_DEVICE_NAME, fromDeviceName)
            putExtra(EXTRA_FILE_NAME, fileName)
            putExtra(EXTRA_FILE_SIZE, fileSize)
            putExtra(EXTRA_SHA256, sha256)
            putExtra(EXTRA_CHUNK_COUNT, chunkCount)
        }
        val rejectIntent = Intent(context, TransferActionReceiver::class.java).apply {
            action = ACTION_REJECT_TRANSFER
            putExtra(EXTRA_TRANSFER_ID, transferId)
        }
        // requestCode 按 transferId 区分：两条邀请的 PendingIntent 不能互相覆盖 extras
        val acceptPending = PendingIntent.getBroadcast(
            context, transferId.hashCode(), acceptIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val rejectPending = PendingIntent.getBroadcast(
            context, transferId.hashCode() + 1, rejectIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val notification = NotificationCompat.Builder(context, CHANNEL_RECEIVE)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setContentTitle(context.getString(R.string.receive_offer_title))
            .setContentText(
                context.getString(
                    R.string.receive_offer_notify_text,
                    fromDeviceName, fileName, sizeText,
                ),
            )
            .setContentIntent(openMainActivityIntent(context))
            .setAutoCancel(false)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .addAction(0, context.getString(R.string.receive), acceptPending)
            .addAction(0, context.getString(R.string.reject), rejectPending)
            .build()
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.notify(offerNotificationId(transferId), notification)
    }

    fun cancelOfferNotification(context: Context, transferId: String) {
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.cancel(offerNotificationId(transferId))
    }

    /** 收到文件后提醒：后台收完也能看到，不只靠 Toast */
    fun showFileReceived(context: Context, fileName: String) {
        createChannels(context)
        val notification = NotificationCompat.Builder(context, CHANNEL_RECEIVE)
            .setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setContentTitle(context.getString(R.string.app_name))
            .setContentText(context.getString(R.string.receive_done_notify, fileName))
            .setContentIntent(openMainActivityIntent(context))
            .setAutoCancel(true)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .build()
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.notify(receivedIdCounter.incrementAndGet(), notification)
    }

    /** 中转未连接：通知上的“接受”发不出去时提醒用户点开应用重连后重试。
     * 点通知正文直接打开 MainActivity（content intent 不是 trampoline，
     * 不会被 Android 12+ 拦截）。 */
    fun showRelayDisconnected(context: Context) {
        createChannels(context)
        val notification = NotificationCompat.Builder(context, CHANNEL_RECEIVE)
            .setSmallIcon(android.R.drawable.stat_sys_warning)
            .setContentTitle(context.getString(R.string.relay_disconnected_title))
            .setContentText(context.getString(R.string.relay_disconnected_text))
            .setContentIntent(openMainActivityIntent(context))
            .setAutoCancel(true)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .build()
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.notify(NOTIFICATION_ID_RELAY_DISCONNECTED, notification)
    }
}
