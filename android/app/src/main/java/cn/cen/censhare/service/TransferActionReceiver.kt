package cn.cen.censhare.service

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log
import cn.cen.censhare.CenShareApp
import cn.cen.censhare.util.NotificationHelper

/**
 * 来文件邀请通知的操作入口（通知上的“接受”/“拒绝”按钮）。
 * 在后台处理，不依赖 MainActivity 在前台，走 MainActivity.acceptOffer
 * 的同一条接受路径：登记待接收传输 + 回 transfer_accept；随后
 * transfer_token 到达后，ReceiverServer.startRelayStream 在后台拉流。
 * 中转断了（进程被杀过、连接已断）时接受发不出去，不静默失败：
 * 取消邀请通知，改发一条“中转未连接，点一下打开 CenShare”提醒，
 * 让用户回应用重连后重试。
 * 注意：Android 12+ 会拦截通知触发的广播里直接 startActivity
 * （notification trampoline），所以这里不直接起 MainActivity，
 * 而是用带 content intent 的通知让用户点开。
 */
class TransferActionReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        val transferId = intent.getStringExtra(NotificationHelper.EXTRA_TRANSFER_ID).orEmpty()
        if (transferId.isEmpty()) return
        NotificationHelper.cancelOfferNotification(context, transferId)
        val app = context.applicationContext as CenShareApp

        if (intent.action == NotificationHelper.ACTION_REJECT_TRANSFER) {
            // 中转断了也无妨：respondTransfer 在未连接时是空操作，对方等超时即可
            app.relayClient.respondTransfer(transferId, false)
            return
        }
        if (intent.action != NotificationHelper.ACTION_ACCEPT_TRANSFER) return

        if (!app.relayClient.isConnected) {
            Log.w(TAG, "接受来文件失败：中转未连接 $transferId")
            NotificationHelper.showRelayDisconnected(context)
            return
        }
        val fileName = intent.getStringExtra(NotificationHelper.EXTRA_FILE_NAME).orEmpty()
        val chunkCount = intent.getIntExtra(NotificationHelper.EXTRA_CHUNK_COUNT, 0)
        if (fileName.isEmpty() || chunkCount <= 0) {
            Log.w(TAG, "接受来文件失败：通知参数不完整 $transferId")
            return
        }
        app.receiverServer.registerPendingTransfer(
            transferId = transferId,
            fileName = fileName,
            fileSize = intent.getLongExtra(NotificationHelper.EXTRA_FILE_SIZE, 0L),
            sha256 = intent.getStringExtra(NotificationHelper.EXTRA_SHA256).orEmpty(),
            chunkCount = chunkCount,
            token = "", // 与 MainActivity.acceptOffer 同理：Token 由 Relay 发给发送方，接收方按 transferId 登记
            fromDeviceName = intent.getStringExtra(NotificationHelper.EXTRA_FROM_DEVICE_NAME).orEmpty(),
        )
        app.relayClient.respondTransfer(transferId, true)
    }

    companion object {
        private const val TAG = "TransferActionReceiver"
    }
}
