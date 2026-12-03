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

    override fun onCreate() {
        super.onCreate()
        registry = DeviceRegistry(this)
        tsnetBridge = TsnetBridge(this, registry)
        TsnetBridge.instance = tsnetBridge
        relayClient = RelayClient(this, registry)
        tsnetBridge.onConnectedIp = { relayClient.refreshAddresses() }
        discovery = Discovery(this, registry, relayClient)
        transferManager = TransferManager(this, relayClient)
        receiverServer = ReceiverServer(this)
        history = HistoryStore(this)
        tsnetBridge.start()
    }
}
