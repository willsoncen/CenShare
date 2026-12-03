package cn.cen.censhare.net

import cn.cen.censhare.model.Device
import cn.cen.censhare.model.DeviceRegistry
import cn.cen.censhare.model.Protocol

/**
 * 配对（协议 §4.3）：首次发送前，6 位数字码，10 分钟有效，一次有效。
 * 流程：
 *  1. 发送方点“配对”，Relay 生成 6 位码并推给接收方；
 *  2. 接收方在 PairingActivity 输入 6 位码并确认；
 *  3. Relay 回 pair_result，ok 后双方本地保存对方 deviceId，以后直接发。
 * 未配对设备不能直接发：TransferManager 会先检查配对状态。
 */
object Pairing {

    /** 生成 6 位数字配对码（本机展示用；Relay 也会生成，取 Relay 下发的为准） */
    fun generateCode(): String {
        val n = (100000..999999).random()
        return n.toString()
    }

    /** 校验用户输入的 6 位码格式 */
    fun isValidCode(code: String): Boolean =
        code.length == 6 && code.all { it.isDigit() }

    /** 配对码是否过期（按生成时间算，10 分钟） */
    fun isExpired(generatedAtMs: Long, nowMs: Long = System.currentTimeMillis()): Boolean =
        nowMs - generatedAtMs > Protocol.PAIR_CODE_TTL_MS

    /**
     * 向 Relay 发起配对请求。结果通过 RelayClient.Listener.onPairResult 回调。
     * @param target 目标设备（按设备名找对方；Relay 用 toDeviceName 路由）
     */
    fun requestPair(relay: RelayClient, target: Device) {
        relay.requestPair(target.deviceName)
    }

    /** 输入对方给的 6 位码并确认 */
    fun confirmPair(relay: RelayClient, fromDeviceId: String, code: String): Boolean {
        if (!isValidCode(code)) return false
        relay.confirmPair(fromDeviceId, code)
        return true
    }

    /** 本地是否已与该设备配对 */
    fun isPaired(registry: DeviceRegistry, device: Device): Boolean =
        device.paired || device.manual || registry.isPaired(device.deviceId)
}
