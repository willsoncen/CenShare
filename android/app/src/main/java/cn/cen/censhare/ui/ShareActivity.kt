package cn.cen.censhare.ui

import android.app.AlertDialog
import android.content.Intent
import android.graphics.Typeface
import android.net.Uri
import android.os.Bundle
import android.view.Gravity
import android.view.View
import android.widget.LinearLayout
import android.widget.ListView
import android.widget.ProgressBar
import android.widget.TextView
import android.widget.Toast
import androidx.appcompat.app.AppCompatActivity
import cn.cen.censhare.CenShareApp
import cn.cen.censhare.R
import cn.cen.censhare.model.Device
import cn.cen.censhare.model.FileMeta
import cn.cen.censhare.model.TransferRecord
import cn.cen.censhare.model.TransferTier
import cn.cen.censhare.net.Pairing
import cn.cen.censhare.service.TransferService

/**
 * 分享入口：系统分享菜单里的 CenShare。
 * 收到 ACTION_SEND / ACTION_SEND_MULTIPLE 后，显示待发送文件与设备列表，
 * 点一台设备即发送（未配对先提示配对）。支持一次发多个文件：逐个发。
 */
class ShareActivity : AppCompatActivity() {

    private lateinit var app: CenShareApp
    private lateinit var deviceAdapter: DeviceListAdapter

    private var uris: List<Uri> = emptyList()
    private var currentIndex = 0
    private var currentTarget: Device? = null
    private var currentFile: FileMeta? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_share)
        app = application as CenShareApp

        // 取分享进来的文件
        uris = when (intent?.action) {
            Intent.ACTION_SEND -> intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
                ?.let { listOf(it) } ?: emptyList()
            Intent.ACTION_SEND_MULTIPLE -> intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
                ?: emptyList()
            else -> emptyList()
        }

        val tvFiles = findViewById<TextView>(R.id.tv_files)
        if (uris.isEmpty()) {
            tvFiles.text = getString(R.string.share_no_file)
        } else {
            tvFiles.text = uris.joinToString("\n") { uri ->
                uri.lastPathSegment?.substringAfterLast('/') ?: uri.toString()
            }
        }

        deviceAdapter = DeviceListAdapter()
        val lvDevices = findViewById<ListView>(R.id.lv_devices)
        lvDevices.adapter = deviceAdapter
        lvDevices.setOnItemClickListener { _, _, position, _ ->
            onDeviceSelected(deviceAdapter.getItem(position))
        }
        // 长按设备：取消配对（与主界面一致；之前没有删除入口）
        lvDevices.setOnItemLongClickListener { _, _, position, _ ->
            val device = deviceAdapter.getItem(position)
            if (Pairing.isPaired(app.registry, device)) {
                AlertDialog.Builder(this)
                    .setTitle(device.deviceName)
                    .setMessage("取消与这台设备的配对？取消后下次发送需要重新配对。")
                    .setPositiveButton("取消配对") { _, _ ->
                        app.registry.removePaired(device.deviceId)
                        app.discovery.refreshPairing()
                        Thread {
                            val synced = kotlinx.coroutines.runBlocking {
                                app.transferManager.sendUnpair(device)
                            }
                            runOnUiThread {
                                Toast.makeText(
                                    this,
                                    if (synced) "已与 ${device.deviceName} 同步取消配对" else "已取消配对",
                                    Toast.LENGTH_SHORT,
                                ).show()
                            }
                        }.start()
                    }
                    .setNegativeButton("保留", null)
                    .show()
            } else {
                Toast.makeText(this, "这台设备还没配对", Toast.LENGTH_SHORT).show()
            }
            true
        }

        val updateDeviceList: (List<Device>) -> Unit = { devices ->
            runOnUiThread {
                deviceAdapter.update(devices)
                findViewById<TextView>(R.id.tv_empty_devices).visibility =
                    if (devices.isEmpty()) View.VISIBLE else View.GONE
            }
        }
        app.discovery.listener = object : cn.cen.censhare.net.Discovery.Listener {
            override fun onDevicesChanged(devices: List<Device>) {
                updateDeviceList(devices)
            }
        }
        app.discovery.start()
        updateDeviceList(app.discovery.currentDevices())
        app.discovery.triggerTailscaleProbe()

        // 配对：发起方展示 Relay 回的 6 位码；对方确认后 Toast 提示
        app.discovery.pairCodeListener = { code ->
            runOnUiThread { onPairCode(code) }
        }
        app.discovery.pairResultListener = { ok, _ ->
            runOnUiThread {
                Toast.makeText(
                    this,
                    if (ok) R.string.pair_success else R.string.pair_failed,
                    Toast.LENGTH_SHORT,
                ).show()
            }
        }

        // 对方接受后开始三层传输
        app.discovery.transferAcceptListener = { transferId, accepted, token, relayUrl ->
            val file = currentFile
            val target = currentTarget
            if (file != null && target != null && transferId == file.transferId) {
                if (accepted && token != null) {
                    val uri = uris[currentIndex]
                    app.transferManager.sendWithToken(uri, target, file, token, relayUrl)
                } else {
                    setStatus(getString(R.string.share_rejected))
                    Toast.makeText(this, R.string.share_rejected, Toast.LENGTH_SHORT).show()
                }
            }
        }
        app.transferManager.listener = object : cn.cen.censhare.net.TransferManager.Listener {
            override fun onProgress(transferId: String, sentBytes: Long, totalBytes: Long, tier: TransferTier) {
                runOnUiThread {
                    val bar = findViewById<ProgressBar>(R.id.progress_send)
                    bar.visibility = View.VISIBLE
                    bar.progress = if (totalBytes > 0) (sentBytes * 100 / totalBytes).toInt() else 0
                    val tierText = when (tier) {
                        TransferTier.LAN -> "局域网直连中"
                        TransferTier.TAILSCALE -> "Tailscale 直连中"
                        TransferTier.RELAY -> "经中转传输中"
                        TransferTier.UNKNOWN -> "传输中"
                    }
                    setStatus("$tierText · ${bar.progress}%")
                }
            }

            override fun onDone(transferId: String, tier: TransferTier, ok: Boolean, error: String?) {
                runOnUiThread {
                    val file = currentFile
                    val target = currentTarget
                    if (file != null && target != null) {
                        app.history.add(
                            TransferRecord(
                                transferId = transferId,
                                fileName = file.fileName,
                                fileSize = file.fileSize,
                                peerName = target.deviceName,
                                direction = "send",
                                tier = tier,
                                ok = ok,
                                error = error,
                            ),
                        )
                    }
                    if (ok) {
                        setStatus("发送完成（${tier.label}）")
                        sendNextOrFinish()
                    } else {
                        setStatus("发送失败：${error ?: "未知错误"}")
                        Toast.makeText(
                            this@ShareActivity,
                            getString(R.string.share_failed) + "：${error ?: "未知错误"}",
                            Toast.LENGTH_LONG,
                        ).show()
                    }
                }
            }
        }
    }

    override fun onDestroy() {
        // 注意：这里不要停 Discovery，原因同 MainActivity.onDestroy：
        // Discovery 的生命周期跟前台服务走，分享页关掉也不能断中转。
        super.onDestroy()
    }

    private var pairCodeDialog: AlertDialog? = null
    private var pendingPairDevice: Device? = null

    /** 点一台设备：未配对先配对（直连 /pair 或 Relay）；已配对则发当前文件 */
    private fun onDeviceSelected(device: Device) {
        if (uris.isEmpty()) {
            Toast.makeText(this, R.string.share_no_file, Toast.LENGTH_SHORT).show()
            return
        }
        val hasDirect = device.addresses.any {
            it.kind == cn.cen.censhare.model.AddressKind.LAN ||
                it.kind == cn.cen.censhare.model.AddressKind.TAILSCALE
        }
        if (!Pairing.isPaired(app.registry, device)) {
            AlertDialog.Builder(this)
                .setTitle(device.deviceName)
                .setMessage("这台设备还没配对。配对后才能直接发文件。")
                .setPositiveButton("去配对") { _, _ ->
                    pendingPairDevice = device
                    if (app.relayClient.isConnected && device.source == cn.cen.censhare.model.DiscoverySource.RELAY) {
                        Pairing.requestPair(app.relayClient, device)
                        Toast.makeText(this, R.string.pair_request_sent, Toast.LENGTH_LONG).show()
                    } else if (hasDirect) {
                        val code = ((100000..999999).random()).toString()
                        onPairCode(code)
                        Thread {
                            val peerId = kotlinx.coroutines.runBlocking {
                                app.transferManager.sendDirectPair(device, code)
                            }
                            runOnUiThread {
                                if (peerId != null) {
                                    app.registry.markPaired(peerId)
                                    app.discovery.refreshPairing()
                                    pairCodeDialog?.dismiss()
                                    pairCodeDialog = null
                                    Toast.makeText(this, R.string.pair_success, Toast.LENGTH_SHORT).show()
                                    currentTarget = device
                                    currentIndex = 0
                                    sendCurrent()
                                } else {
                                    Toast.makeText(this, R.string.pair_failed, Toast.LENGTH_SHORT).show()
                                }
                            }
                        }.start()
                    } else {
                        Pairing.requestPair(app.relayClient, device)
                        Toast.makeText(this, R.string.pair_request_sent, Toast.LENGTH_LONG).show()
                    }
                }
                .setNegativeButton("取消", null)
                .show()
            return
        }
        currentTarget = device
        currentIndex = 0
        sendCurrent()
    }

    /** 本机发起配对后展示 6 位码，让对方核对后点确认。 */
    private fun onPairCode(code: String) {
        if (code.isBlank()) return
        val layout = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(48, 24, 48, 8)
        }
        val hint = TextView(this).apply {
            text = "让对方核对下面这个 6 位码，一致就点确认配对："
            textSize = 16f
        }
        val codeView = TextView(this).apply {
            text = code
            textSize = 44f
            gravity = Gravity.CENTER
            typeface = Typeface.MONOSPACE
            setPadding(0, 24, 0, 8)
        }
        layout.addView(hint)
        layout.addView(codeView)
        pairCodeDialog = AlertDialog.Builder(this)
            .setTitle("配对码")
            .setView(layout)
            .setPositiveButton("关闭", null)
            .setCancelable(false)
            .show()
    }

    /** 发当前下标的文件：有直连地址优先直连，否则走 Relay request_transfer */
    private fun sendCurrent() {
        val target = currentTarget ?: return
        val uri = uris.getOrNull(currentIndex) ?: return
        val file = app.transferManager.prepareFile(uri)
        if (file == null) {
            Toast.makeText(this, "无法读取该文件", Toast.LENGTH_SHORT).show()
            return
        }
        currentFile = file
        startService(Intent(this, TransferService::class.java))
        val hasDirect = target.addresses.any {
            it.kind == cn.cen.censhare.model.AddressKind.LAN ||
                it.kind == cn.cen.censhare.model.AddressKind.TAILSCALE
        }
        if (!app.relayClient.isConnected || (hasDirect && target.source != cn.cen.censhare.model.DiscoverySource.RELAY)) {
            setStatus("正在直连发送…")
            app.transferManager.sendDirect(uri, target, file)
            return
        }
        setStatus(getString(R.string.share_wait_accept))
        app.relayClient.requestTransfer(target.deviceId, file)
    }

    /** 多个文件：发完一个发下一个；全部发完关闭本页 */
    private fun sendNextOrFinish() {
        currentIndex++
        if (currentIndex < uris.size) {
            sendCurrent()
        } else {
            Toast.makeText(this, R.string.share_sent, Toast.LENGTH_SHORT).show()
            finish()
        }
    }

    private fun setStatus(text: String) {
        findViewById<TextView>(R.id.tv_status).text = text
    }
}
