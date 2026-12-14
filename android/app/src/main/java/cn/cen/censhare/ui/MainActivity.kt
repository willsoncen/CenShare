package cn.cen.censhare.ui

import android.Manifest
import android.app.AlertDialog
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Typeface
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.text.format.Formatter
import android.view.Gravity
import android.view.LayoutInflater
import android.view.View
import android.view.ViewGroup
import android.widget.BaseAdapter
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ListView
import android.widget.TextView
import android.widget.Toast
import androidx.appcompat.app.AppCompatActivity
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import cn.cen.censhare.CenShareApp
import cn.cen.censhare.R
import cn.cen.censhare.model.AddressKind
import cn.cen.censhare.model.Device
import cn.cen.censhare.model.DeviceAddress
import cn.cen.censhare.model.DiscoverySource
import cn.cen.censhare.model.FileMeta
import cn.cen.censhare.model.TransferRecord
import cn.cen.censhare.model.TransferTier
import cn.cen.censhare.net.Pairing
import cn.cen.censhare.service.ReceiverService
import cn.cen.censhare.util.NotificationHelper
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.UUID

/**
 * 主界面：我的设备、在线设备、发送历史、设置。
 * 启动时：开前台接收服务（53317 监听，常驻保活）+ 三路发现；
 * 收到传输邀请弹接收确认，并同时发一条带“接受”/“拒绝”的通知，
 * 锁屏/后台也能接。
 */
class MainActivity : AppCompatActivity() {

    private lateinit var app: CenShareApp
    private lateinit var deviceAdapter: DeviceListAdapter
    private lateinit var historyAdapter: HistoryAdapter

    private var relayConnected = false
    /** Activity 是否在前台：后台时来文件只发通知，不弹对话框 */
    private var activityResumed = false
    /** 本机发起配对后弹的 6 位码弹窗：配对成功自动发文件时顺手关掉 */
    private var pairCodeDialog: AlertDialog? = null
    /** 点未配对设备后记下的待发送设备：配对成功后自动打开文件选择器 */
    private var pendingPairDevice: Device? = null
    private val pendingSendMeta = java.util.concurrent.ConcurrentHashMap<String, Pair<FileMeta, Device>>()
    private val uiScope = kotlinx.coroutines.CoroutineScope(
        kotlinx.coroutines.Dispatchers.Main + kotlinx.coroutines.SupervisorJob(),
    )
    private val transferListener = object : cn.cen.censhare.net.TransferManager.Listener {
        override fun onProgress(transferId: String, sentBytes: Long, totalBytes: Long, tier: TransferTier) {}
        override fun onDone(transferId: String, tier: TransferTier, ok: Boolean, error: String?) {
            val pair = pendingSendMeta.remove(transferId) ?: return
            val (file, target) = pair
            runOnUiThread {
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
                if (!isFinishing && !isDestroyed) {
                    refreshHistory()
                    Toast.makeText(
                        this@MainActivity,
                        if (ok) "发送完成（${tier.label}）" else "发送失败：${error ?: "未知错误"}",
                        Toast.LENGTH_LONG,
                    ).show()
                }
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_main)
        app = application as CenShareApp
        app.transferManager.addListener(transferListener)

        val crashFile = java.io.File(filesDir, "last-crash.txt")
        if (crashFile.exists()) {
            val trace = runCatching { crashFile.readText() }.getOrNull()
            crashFile.delete()
            if (!trace.isNullOrBlank()) {
                AlertDialog.Builder(this)
                    .setTitle("上次运行异常详情")
                    .setMessage(trace.take(3000))
                    .setPositiveButton("确定", null)
                    .show()
            }
        }

        requestNotificationPermission()

        // 本机信息
        findViewById<TextView>(R.id.tv_my_device).text =
            "${app.registry.deviceName}（${android.os.Build.MODEL}）"
        updateRelayStatus()

        // 设备列表
        deviceAdapter = DeviceListAdapter(onSendClipboard = { device -> sendClipboard(device) })
        val lvDevices = findViewById<ListView>(R.id.lv_devices)
        lvDevices.adapter = deviceAdapter
        lvDevices.setOnItemClickListener { _, _, position, _ ->
            val device = deviceAdapter.getItem(position)
            onDeviceClicked(device)
        }
        lvDevices.setOnItemLongClickListener { _, _, position, _ ->
            val device = deviceAdapter.getItem(position)
            if (Pairing.isPaired(app.registry, device)) {
                AlertDialog.Builder(this)
                    .setTitle(device.deviceName)
                    .setMessage("取消与这台设备的配对？取消后下次发送需要重新配对。")
                    .setPositiveButton("取消配对") { _, _ ->
                        app.registry.removePaired(device.deviceId)
                        app.discovery.refreshPairing()
                        uiScope.launch {
                            val synced = app.transferManager.sendUnpair(device)
                            if (!isFinishing && !isDestroyed) {
                                Toast.makeText(
                                    this@MainActivity,
                                    if (synced) "已与 ${device.deviceName} 同步取消配对" else "已取消配对（对方离线，下次可重新配对）",
                                    Toast.LENGTH_SHORT,
                                ).show()
                            }
                        }
                    }
                    .setNegativeButton("保留", null)
                    .show()
            } else {
                Toast.makeText(this, "这台设备还没配对", Toast.LENGTH_SHORT).show()
            }
            true
        }

        // 发送历史
        historyAdapter = HistoryAdapter()
        findViewById<ListView>(R.id.lv_history).adapter = historyAdapter
        refreshHistory()

        findViewById<Button>(R.id.btn_add_device).setOnClickListener { showAddDeviceDialog() }
        findViewById<Button>(R.id.btn_refresh).setOnClickListener {
            app.discovery.triggerTailscaleProbe()
            app.discovery.refreshPairing()
            refreshHistory()
            updateRelayStatus()
            Toast.makeText(this, "已刷新设备与历史", Toast.LENGTH_SHORT).show()
        }
        findViewById<Button>(R.id.btn_settings).setOnClickListener {
            startActivity(Intent(this, SettingsActivity::class.java))
        }

        // 发现回调
        app.discovery.listener = object : cn.cen.censhare.net.Discovery.Listener {
            override fun onDevicesChanged(devices: List<Device>) {
                runOnUiThread {
                    if (isFinishing || isDestroyed) return@runOnUiThread
                    deviceAdapter.update(devices)
                    findViewById<TextView>(R.id.tv_empty_devices).visibility =
                        if (devices.isEmpty()) View.VISIBLE else View.GONE
                }
            }
        }
        app.discovery.transferOfferListener = { transferId, from, file ->
            runOnUiThread { onTransferOffer(transferId, from, file) }
        }
        app.discovery.pairOfferListener = { from, code ->
            runOnUiThread { onPairOffer(from, code) }
        }
        app.discovery.pairCodeListener = { code ->
            runOnUiThread { onPairCode(code) }
        }
        app.discovery.transferTokenListener = { transferId, token, relayUrl ->
            app.receiverServer.startRelayStream(relayUrl, transferId, token)
        }
        app.discovery.pairResultListener = { ok, pairedDeviceId ->
            runOnUiThread { onPairResult(ok, pairedDeviceId) }
        }
        app.discovery.relayConnectedListener = { connected ->
            relayConnected = connected
            runOnUiThread { if (!isFinishing && !isDestroyed) updateRelayStatus() }
        }

        // 接收完成回调
        app.receiverServer.onFileReceived = { fileName, fileSize, fromName, tier ->
            app.history.add(
                TransferRecord(
                    transferId = UUID.randomUUID().toString(),
                    fileName = fileName,
                    fileSize = fileSize,
                    peerName = fromName,
                    direction = "receive",
                    tier = tier,
                    ok = true,
                ),
            )
            NotificationHelper.showFileReceived(applicationContext, fileName)
            runOnUiThread {
                if (!isFinishing && !isDestroyed) {
                    refreshHistory()
                    Toast.makeText(this, getString(R.string.receive_done, fileName), Toast.LENGTH_LONG).show()
                }
            }
        }
        app.receiverServer.onReceiveFailed = { _, reason ->
            runOnUiThread {
                if (!isFinishing && !isDestroyed) {
                    Toast.makeText(this, getString(R.string.receive_failed, reason), Toast.LENGTH_LONG).show()
                }
            }
        }
        app.receiverServer.onDirectOffer = { _, fromDeviceId, fromDeviceName, file, respond ->
            if (app.registry.autoAcceptTrusted && app.registry.isPaired(fromDeviceId)) {
                respond(true)
            } else {
                runOnUiThread {
                    if (!activityResumed || isFinishing || isDestroyed) {
                        respond(false)
                    } else {
                        val sizeText = Formatter.formatShortFileSize(this, file.fileSize)
                        val dlg = AlertDialog.Builder(this)
                            .setTitle(R.string.receive_offer_title)
                            .setMessage(getString(R.string.receive_offer_message, fromDeviceName, file.fileName, sizeText))
                            .setPositiveButton(R.string.receive) { _, _ -> respond(true) }
                            .setNegativeButton(R.string.reject) { _, _ -> respond(false) }
                            .setCancelable(false)
                            .show()
                        window.decorView.postDelayed({ if (dlg.isShowing) dlg.dismiss() }, 60_000L)
                    }
                }
            }
        }
        app.receiverServer.onDirectPair = { fromDeviceId, fromDeviceName, code, respond ->
            runOnUiThread {
                if (!activityResumed || isFinishing || isDestroyed) {
                    respond(false)
                } else {
                    val dlg = AlertDialog.Builder(this)
                        .setTitle(R.string.pair_offer_title)
                        .setMessage(getString(R.string.pair_offer_message, fromDeviceName, code))
                        .setPositiveButton(R.string.pair_confirm) { _, _ ->
                            app.registry.markPaired(fromDeviceId)
                            app.discovery.refreshPairing()
                            Toast.makeText(this, R.string.pair_success, Toast.LENGTH_SHORT).show()
                            respond(true)
                        }
                        .setNegativeButton("取消") { _, _ -> respond(false) }
                        .setCancelable(false)
                        .show()
                    window.decorView.postDelayed({ if (dlg.isShowing) dlg.dismiss() }, 60_000L)
                }
            }
        }
        app.receiverServer.onClipboardReceived = { fromDeviceId, fromDeviceName, text, respond ->
            val autoAccept = app.registry.autoAcceptTrusted && app.registry.isPaired(fromDeviceId)
            if (autoAccept) {
                app.applyClipboardText(fromDeviceName, text)
                respond(true)
                runOnUiThread {
                    if (activityResumed && !isFinishing && !isDestroyed) {
                        val preview = text.replace(Regex("\\s+"), " ").trim().let {
                            if (it.length > 24) it.take(24) + "…" else it
                        }
                        Toast.makeText(this, "已复制来自 $fromDeviceName 的剪贴板：$preview", Toast.LENGTH_LONG).show()
                    }
                }
            } else {
                runOnUiThread {
                    if (!activityResumed || isFinishing || isDestroyed) {
                        respond(false)
                    } else {
                        val preview = if (text.length > 200) text.take(200) + "…" else text
                        val dlg = AlertDialog.Builder(this)
                            .setTitle("$fromDeviceName 发来剪贴板")
                            .setMessage(preview)
                            .setPositiveButton("复制") { _, _ ->
                                writeToSystemClipboard(fromDeviceName, text)
                                respond(true)
                            }
                            .setNegativeButton("忽略") { _, _ -> respond(false) }
                            .setCancelable(false)
                            .show()
                        window.decorView.postDelayed({ if (dlg.isShowing) dlg.dismiss() }, 60_000L)
                    }
                }
            }
        }

        app.receiverServer.onUnpairReceived = { _, fromDeviceName ->
            runOnUiThread {
                app.discovery.refreshPairing()
                if (!isFinishing && !isDestroyed) {
                    Toast.makeText(this, "$fromDeviceName 已取消与本机的配对", Toast.LENGTH_SHORT).show()
                }
            }
        }

        ContextCompat.startForegroundService(this, Intent(this, ReceiverService::class.java))
        app.discovery.start()
    }

    override fun onResume() {
        super.onResume()
        activityResumed = true
        app.discovery.setForeground(true)
        app.tsnetBridge.onStatusChanged = {
            runOnUiThread { if (!isFinishing && !isDestroyed) updateRelayStatus() }
        }
        if (app.pendingClipboardApply && app.lastClipboardText.isNotEmpty()) {
            app.pendingClipboardApply = false
            writeToSystemClipboard(app.lastClipboardFrom, app.lastClipboardText)
        }
        app.discovery.pairCodeListener = { code ->
            runOnUiThread { onPairCode(code) }
        }
        app.discovery.transferTokenListener = { transferId, token, relayUrl ->
            app.receiverServer.startRelayStream(relayUrl, transferId, token)
        }
        app.discovery.pairOfferListener = { from, code ->
            runOnUiThread { onPairOffer(from, code) }
        }
        app.discovery.pairResultListener = { ok, pairedDeviceId ->
            runOnUiThread { onPairResult(ok, pairedDeviceId) }
        }
        app.discovery.listener = object : cn.cen.censhare.net.Discovery.Listener {
            override fun onDevicesChanged(devices: List<Device>) {
                runOnUiThread {
                    if (isFinishing || isDestroyed) return@runOnUiThread
                    deviceAdapter.update(devices)
                    findViewById<TextView>(R.id.tv_empty_devices).visibility =
                        if (devices.isEmpty()) View.VISIBLE else View.GONE
                }
            }
        }
        app.discovery.start()
        val cur = app.discovery.currentDevices()
        deviceAdapter.update(cur)
        findViewById<TextView>(R.id.tv_empty_devices).visibility =
            if (cur.isEmpty()) View.VISIBLE else View.GONE
        findViewById<TextView>(R.id.tv_my_device).text =
            "${app.registry.deviceName}（${android.os.Build.MODEL}）"
        refreshHistory()
        updateRelayStatus()
    }

    override fun onPause() {
        activityResumed = false
        app.tsnetBridge.onStatusChanged = null
        app.discovery.setForeground(false)
        super.onPause()
    }

    override fun onDestroy() {
        app.transferManager.removeListener(transferListener)
        uiScope.cancel()
        pairCodeDialog?.dismiss()
        pairCodeDialog = null
        super.onDestroy()
    }

    private fun onDeviceClicked(device: Device) {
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
                        uiScope.launch {
                            val peerId = app.transferManager.sendDirectPair(device, code)
                            if (!isFinishing && !isDestroyed) {
                                onPairResult(peerId != null, peerId)
                            }
                        }
                    } else {
                        Pairing.requestPair(app.relayClient, device)
                        Toast.makeText(this, R.string.pair_request_sent, Toast.LENGTH_LONG).show()
                    }
                }
                .setNegativeButton("取消", null)
                .show()
            return
        }
        openFilePicker(device)
    }

    private fun openFilePicker(device: Device) {
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
        }
        pendingSendTarget = device
        pickFileLauncher.launch(intent)
    }

    private fun onPairResult(ok: Boolean, pairedDeviceId: String?) {
        pairCodeDialog?.dismiss()
        pairCodeDialog = null
        if (ok && !pairedDeviceId.isNullOrBlank()) {
            app.registry.markPaired(pairedDeviceId)
            app.discovery.refreshPairing()
        }
        if (isFinishing || isDestroyed) return
        Toast.makeText(
            this,
            if (ok) R.string.pair_success else R.string.pair_failed,
            Toast.LENGTH_SHORT,
        ).show()
        val pending = pendingPairDevice
        pendingPairDevice = null
        if (!ok || pending == null) return
        if (pairedDeviceId == null || pairedDeviceId == pending.deviceId) {
            openFilePicker(pending)
        }
    }

    private fun writeToSystemClipboard(fromDeviceName: String, text: String) {
        val cm = getSystemService(CLIPBOARD_SERVICE) as android.content.ClipboardManager
        cm.setPrimaryClip(android.content.ClipData.newPlainText("CenShare", text))
        val preview = text.replace(Regex("\\s+"), " ").trim().let {
            if (it.length > 24) it.take(24) + "…" else it
        }
        Toast.makeText(this, "已复制来自 $fromDeviceName 的剪贴板：$preview", Toast.LENGTH_LONG).show()
    }

    private fun sendClipboard(target: Device) {
        val cm = getSystemService(CLIPBOARD_SERVICE) as android.content.ClipboardManager
        val clip = cm.primaryClip
        val text = if (clip != null && clip.itemCount > 0) {
            clip.getItemAt(0).coerceToText(this)?.toString().orEmpty()
        } else {
            ""
        }
        if (text.isEmpty()) {
            Toast.makeText(this, "本机剪贴板为空（仅支持文本）", Toast.LENGTH_SHORT).show()
            return
        }
        Toast.makeText(this, "正在发送剪贴板给 ${target.deviceName}…", Toast.LENGTH_SHORT).show()
        uiScope.launch {
            val (tier, err) = app.transferManager.sendClipboard(target, text)
            if (!isFinishing && !isDestroyed) {
                if (tier != null) {
                    Toast.makeText(this@MainActivity, "剪贴板已发给 ${target.deviceName}（${tier.label}）", Toast.LENGTH_SHORT).show()
                } else {
                    Toast.makeText(this@MainActivity, "发送剪贴板失败：${err ?: "未知错误"}", Toast.LENGTH_LONG).show()
                }
            }
        }
    }

    private var pendingSendTarget: Device? = null

    private val pickFileLauncher = registerForActivityResult(
        androidx.activity.result.contract.ActivityResultContracts.StartActivityForResult(),
    ) { result ->
        val uri: Uri? = result.data?.data
        val target = pendingSendTarget
        if (result.resultCode == RESULT_OK && uri != null && target != null) {
            sendFile(uri, target)
        }
        pendingSendTarget = null
    }

    /** 应用内发送：在 IO 线程算 SHA-256 避免大文件 ANR，使用前台服务保活 */
    private fun sendFile(uri: Uri, target: Device) {
        Toast.makeText(this, "正在准备文件…", Toast.LENGTH_SHORT).show()
        uiScope.launch {
            val file = app.transferManager.prepareFileAsync(uri)
            if (isFinishing || isDestroyed) return@launch
            if (file == null) {
                Toast.makeText(this@MainActivity, "无法读取该文件", Toast.LENGTH_SHORT).show()
                return@launch
            }
            pendingSendMeta[file.transferId] = file to target
            ContextCompat.startForegroundService(
                this@MainActivity,
                Intent(this@MainActivity, cn.cen.censhare.service.TransferService::class.java),
            )
            val hasDirect = target.addresses.any {
                it.kind == AddressKind.LAN || it.kind == AddressKind.TAILSCALE
            }
            if (!app.relayClient.isConnected || (hasDirect && target.source != DiscoverySource.RELAY)) {
                app.transferManager.sendDirect(uri, target, file)
                Toast.makeText(this@MainActivity, "正在直连发送…", Toast.LENGTH_SHORT).show()
                return@launch
            }
            app.discovery.transferAcceptListener = { transferId, accepted, token, relayUrl ->
                if (transferId == file.transferId) {
                    if (accepted && token != null) {
                        app.transferManager.sendWithToken(uri, target, file, token, relayUrl)
                    } else {
                        pendingSendMeta.remove(file.transferId)
                        runOnUiThread {
                            if (!isFinishing && !isDestroyed) {
                                Toast.makeText(this@MainActivity, R.string.share_rejected, Toast.LENGTH_SHORT).show()
                            }
                        }
                    }
                }
            }
            app.relayClient.requestTransfer(target.deviceId, file)
            Toast.makeText(this@MainActivity, R.string.share_wait_accept, Toast.LENGTH_SHORT).show()
        }
    }

    private fun onTransferOffer(transferId: String, from: Device, file: FileMeta) {
        if (app.registry.autoAcceptTrusted && Pairing.isPaired(app.registry, from)) {
            acceptOffer(transferId, from, file)
            return
        }
        NotificationHelper.showTransferOffer(
            this,
            transferId = transferId,
            fromDeviceId = from.deviceId,
            fromDeviceName = from.deviceName,
            fileName = file.fileName,
            fileSize = file.fileSize,
            sha256 = file.sha256,
            chunkCount = file.chunkCount,
        )
        if (!activityResumed || isFinishing || isDestroyed) return
        val sizeText = Formatter.formatShortFileSize(this, file.fileSize)
        AlertDialog.Builder(this)
            .setTitle(R.string.receive_offer_title)
            .setMessage(getString(R.string.receive_offer_message, from.deviceName, file.fileName, sizeText))
            .setPositiveButton(R.string.receive) { _, _ -> acceptOffer(transferId, from, file) }
            .setNegativeButton(R.string.reject) { _, _ ->
                NotificationHelper.cancelOfferNotification(this, transferId)
                app.relayClient.respondTransfer(transferId, false)
            }
            .setCancelable(false)
            .show()
    }

    private fun acceptOffer(transferId: String, from: Device, file: FileMeta) {
        NotificationHelper.cancelOfferNotification(this, transferId)
        app.receiverServer.registerPendingTransfer(
            transferId = transferId,
            fileName = file.fileName,
            fileSize = file.fileSize,
            sha256 = file.sha256,
            chunkCount = file.chunkCount,
            token = "",
            fromDeviceName = from.deviceName,
            mimeType = file.mimeType,
        )
        app.relayClient.respondTransfer(transferId, true)
    }

    private fun onPairCode(code: String) {
        if (code.isBlank() || !activityResumed || isFinishing || isDestroyed) return
        pairCodeDialog?.dismiss()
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
        val tip = TextView(this).apply {
            text = "配对码 10 分钟内有效。对方确认后，这个窗口会自动关闭。"
            textSize = 14f
            gravity = Gravity.CENTER
        }
        layout.addView(hint)
        layout.addView(codeView)
        layout.addView(tip)
        pairCodeDialog = AlertDialog.Builder(this)
            .setTitle("配对码")
            .setView(layout)
            .setPositiveButton("关闭", null)
            .setCancelable(false)
            .show()
    }

    private fun onPairOffer(from: Device, code: String) {
        if (!activityResumed || isFinishing || isDestroyed) return
        AlertDialog.Builder(this)
            .setTitle(R.string.pair_offer_title)
            .setMessage(getString(R.string.pair_offer_message, from.deviceName, code))
            .setPositiveButton(R.string.pair_confirm) { _, _ ->
                Pairing.confirmPair(app.relayClient, from.deviceId, code)
            }
            .setNegativeButton("取消", null)
            .setCancelable(false)
            .show()
    }

    /** 手动添加设备：填对方 Tailscale IP + 端口（跨网保底） */
    private fun showAddDeviceDialog() {
        val view = LayoutInflater.from(this).inflate(R.layout.dialog_add_device, null)
        val etName = view.findViewById<EditText>(R.id.et_add_name)
        val etIp = view.findViewById<EditText>(R.id.et_add_ip)
        val etPort = view.findViewById<EditText>(R.id.et_add_port)
        AlertDialog.Builder(this)
            .setTitle(R.string.add_device_title)
            .setView(view)
            .setPositiveButton(R.string.add_device_save) { _, _ ->
                val name = etName.text.toString().trim()
                val ip = etIp.text.toString().trim()
                val port = etPort.text.toString().toIntOrNull() ?: 53317
                if (name.isBlank() || !isValidIp(ip)) {
                    Toast.makeText(this, R.string.add_device_invalid, Toast.LENGTH_SHORT).show()
                    return@setPositiveButton
                }
                val device = Device(
                    deviceId = "manual-$ip-$port",
                    deviceName = name,
                    platform = "android",
                    addresses = listOf(DeviceAddress(AddressKind.TAILSCALE, ip, port)),
                    source = DiscoverySource.MANUAL,
                    paired = true,
                    manual = true,
                )
                app.discovery.addManualDevice(device)
                Toast.makeText(this, getString(R.string.add_device_saved, name), Toast.LENGTH_SHORT).show()
            }
            .setNegativeButton("取消", null)
            .show()
    }

    private fun isValidIp(ip: String): Boolean {
        val parts = ip.split(".")
        if (parts.size != 4) return false
        return parts.all { it.toIntOrNull() in 0..255 }
    }

    private fun updateRelayStatus() {
        val lanIp = cn.cen.censhare.util.NetUtil.lanIp(this)
        val tvLan = findViewById<TextView>(R.id.tv_lan_status)
        tvLan.text = if (lanIp != null) "局域网：已开启（$lanIp）" else "局域网：未连接 WiFi"

        val tsStatus = app.tsnetBridge.latestStatus
        val tvTs = findViewById<TextView>(R.id.tv_tsnet_status)
        tvTs.text = if (tsStatus.state == "needs_auth" && !tsStatus.authUrl.isNullOrBlank()) {
            "Tailscale：需要授权（点此打开浏览器登录）"
        } else {
            "Tailscale：${tsStatus.label()}"
        }
        if (tsStatus.state == "needs_auth" && !tsStatus.authUrl.isNullOrBlank()) {
            tvTs.setOnClickListener {
                startActivity(Intent(Intent.ACTION_VIEW, android.net.Uri.parse(tsStatus.authUrl)))
            }
        } else {
            tvTs.setOnClickListener(null)
        }

        // 直接读 RelayClient 的实时状态，不要只信 relayConnected 变量：
        // 前台服务可能在 MainActivity 设监听之前就已经连上中转，
        // 那次 onConnectionChanged(true) 会被错过，变量一直是 false。
        relayConnected = app.relayClient.isConnected
        val tv = findViewById<TextView>(R.id.tv_relay_status)
        tv.text = when {
            !app.relayClient.isConfigured -> getString(R.string.relay_not_configured)
            relayConnected -> getString(R.string.relay_connected)
            else -> getString(R.string.relay_not_connected)
        }
    }

    private fun refreshHistory() {
        historyAdapter.update(app.history.all())
    }

    private fun requestNotificationPermission() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS)
                != PackageManager.PERMISSION_GRANTED
        ) {
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                1001,
            )
        }
    }

    /** 发送历史适配器 */
    inner class HistoryAdapter(
        private var records: List<TransferRecord> = emptyList(),
    ) : BaseAdapter() {
        fun update(newRecords: List<TransferRecord>) {
            records = newRecords
            notifyDataSetChanged()
        }

        override fun getCount(): Int = records.size
        override fun getItem(position: Int): TransferRecord = records[position]
        override fun getItemId(position: Int): Long = position.toLong()

        override fun getView(position: Int, convertView: View?, parent: ViewGroup): View {
            val view = convertView ?: LayoutInflater.from(parent.context)
                .inflate(R.layout.item_history, parent, false)
            val record = getItem(position)
            val name = view.findViewById<TextView>(R.id.tv_file_name)
            val detail = view.findViewById<TextView>(R.id.tv_history_detail)
            name.text = record.fileName
            val direction = if (record.direction == "send") "发送给 ${record.peerName}" else "收到来自 ${record.peerName}"
            val size = Formatter.formatShortFileSize(parent.context, record.fileSize)
            val time = SimpleDateFormat("MM-dd HH:mm", Locale.getDefault())
                .format(Date(record.timeMs))
            val result = if (record.ok) "成功" else "失败${record.error?.let { "：$it" } ?: ""}"
            detail.text = "$direction · $size · ${record.tier.label} · $result · $time"
            return view
        }
    }
}
