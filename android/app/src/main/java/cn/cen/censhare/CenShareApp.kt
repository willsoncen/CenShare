package cn.cen.censhare

import android.app.Application
import cn.cen.censhare.model.DeviceRegistry
import cn.cen.censhare.net.Discovery
import cn.cen.censhare.net.ReceiverServer
import cn.cen.censhare.net.RelayClient
import cn.cen.censhare.net.TransferManager
import cn.cen.censhare.net.TsnetBridge
import cn.cen.censhare.storage.HistoryStore

/**
 * 应用单例：集中持有协议层对象（Relay、发现、传输、接收服务、历史），
 * MainActivity 与 ShareActivity 共用同一份，避免重复建连。
 */
class CenShareApp : Application() {
    lateinit var registry: DeviceRegistry
        private set
    lateinit var relayClient: RelayClient
        private set
    lateinit var discovery: Discovery
        private set
    lateinit var transferManager: TransferManager
        private set
    lateinit var receiverServer: ReceiverServer
        private set
    lateinit var history: HistoryStore
        private set
    lateinit var tsnetBridge: TsnetBridge
        private set

    @Volatile var lastClipboardFrom: String = ""
    @Volatile var lastClipboardText: String = ""
    @Volatile var pendingClipboardApply: Boolean = false

    fun applyClipboardText(fromDeviceName: String, text: String) {
        lastClipboardFrom = fromDeviceName
        lastClipboardText = text
        val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())
        mainHandler.post {
            val ok = runCatching {
                val cm = getSystemService(CLIPBOARD_SERVICE) as android.content.ClipboardManager
                cm.setPrimaryClip(android.content.ClipData.newPlainText("CenShare", text))
            }.isSuccess
            pendingClipboardApply = !ok
        }
    }

    override fun onCreate() {
        super.onCreate()
        val prevHandler = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, throwable ->
            runCatching {
                val sw = java.io.StringWriter()
                throwable.printStackTrace(java.io.PrintWriter(sw))
                java.io.File(filesDir, "last-crash.txt").writeText(sw.toString())
            }
            prevHandler?.uncaughtException(thread, throwable)
        }
        registry = DeviceRegistry(this)
        tsnetBridge = TsnetBridge(this, registry)
        TsnetBridge.instance = tsnetBridge
        relayClient = RelayClient(this, registry)
        discovery = Discovery(this, registry, relayClient)
        tsnetBridge.onConnectedIp = {
            relayClient.refreshAddresses()
            discovery.triggerTailscaleProbe()
        }
        transferManager = TransferManager(this, relayClient)
        receiverServer = ReceiverServer(this)
        receiverServer.onClipboardReceived = { fromDeviceId, fromDeviceName, text, respond ->
            if (registry.autoAcceptTrusted && registry.isPaired(fromDeviceId)) {
                applyClipboardText(fromDeviceName, text)
                respond(true)
            } else {
                respond(false)
            }
        }
        history = HistoryStore(this)
        discovery.transferTokenListener = { transferId, token, relayUrl ->
            receiverServer.startRelayStream(relayUrl, transferId, token)
        }
        receiverServer.onFileReceived = { fileName, fileSize, fromName, tier ->
            history.add(
                cn.cen.censhare.model.TransferRecord(
                    transferId = java.util.UUID.randomUUID().toString(),
                    fileName = fileName,
                    fileSize = fileSize,
                    peerName = fromName,
                    direction = "receive",
                    tier = tier,
                    ok = true,
                ),
            )
            cn.cen.censhare.util.NotificationHelper.showFileReceived(this, fileName)
        }
        Thread {
            runCatching { Thread.sleep(500) }
            runCatching { tsnetBridge.start() }
        }.apply {
            name = "censhare-tsnet-boot"
            isDaemon = true
            start()
        }
    }
}
