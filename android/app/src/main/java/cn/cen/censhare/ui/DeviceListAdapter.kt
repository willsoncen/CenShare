package cn.cen.censhare.ui

import android.view.LayoutInflater
import android.view.View
import android.view.ViewGroup
import android.widget.BaseAdapter
import android.widget.TextView
import cn.cen.censhare.R
import cn.cen.censhare.model.Device

/** 设备列表适配器：每台设备显示名字、平台/在线状态、传输层级标识（局域网 / Tailscale / 中转） */
class DeviceListAdapter(
    private var devices: List<Device> = emptyList(),
) : BaseAdapter() {

    fun update(newDevices: List<Device>) {
        devices = newDevices
        notifyDataSetChanged()
    }

    override fun getCount(): Int = devices.size
    override fun getItem(position: Int): Device = devices[position]
    override fun getItemId(position: Int): Long = position.toLong()

    override fun getView(position: Int, convertView: View?, parent: ViewGroup): View {
        val view = convertView ?: LayoutInflater.from(parent.context)
            .inflate(R.layout.item_device, parent, false)
        val device = getItem(position)
        val name = view.findViewById<TextView>(R.id.tv_device_name)
        val sub = view.findViewById<TextView>(R.id.tv_device_sub)
        val tier = view.findViewById<TextView>(R.id.tv_device_tier)

        name.text = device.deviceName
        val onlineText = if (device.online) "在线" else "离线"
        val pairedText = if (device.paired) " · 已配对" else " · 未配对"
        sub.text = "${device.model.ifBlank { device.platform }} · $onlineText$pairedText"
        tier.text = "经由：${device.bestTier().label}（${device.source.label}发现）"
        return view
    }
}
