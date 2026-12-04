package cn.cen.censhare.ui

import android.view.LayoutInflater
import android.view.View
import android.view.ViewGroup
import android.widget.BaseAdapter
import android.widget.Button
import android.widget.TextView
import cn.cen.censhare.R
import cn.cen.censhare.model.Device

/** 设备列表适配器：每台设备显示名字、平台/在线状态、传输层级标识（局域网 / Tailscale / 中转） */
class DeviceListAdapter(
    private var devices: List<Device> = emptyList(),
    private val onSendClipboard: ((Device) -> Unit)? = null,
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
        val badge = view.findViewById<TextView>(R.id.tv_platform_badge)
        val name = view.findViewById<TextView>(R.id.tv_device_name)
        val sub = view.findViewById<TextView>(R.id.tv_device_sub)
        val tier = view.findViewById<TextView>(R.id.tv_device_tier)
        val btnClip = view.findViewById<Button>(R.id.btn_send_clipboard)

        val (letter, bgColor, fgColor) = when (device.platform.lowercase()) {
            "windows" -> Triple("W", 0xFFEEF2FF.toInt(), 0xFF4F46E5.toInt())
            "harmonyos" -> Triple("H", 0xFFEFF6FF.toInt(), 0xFF2563EB.toInt())
            else -> Triple("A", 0xFFECFDF5.toInt(), 0xFF059669.toInt())
        }
        badge.text = letter
        badge.setTextColor(fgColor)
        badge.background = android.graphics.drawable.GradientDrawable().apply {
            shape = android.graphics.drawable.GradientDrawable.RECTANGLE
            cornerRadius = 12f * parent.context.resources.displayMetrics.density
            setColor(bgColor)
        }

        name.text = device.deviceName
        val onlineText = if (device.online) "在线" else "离线"
        val pairedText = if (device.paired) " · 已配对" else " · 未配对"
        sub.text = "${device.model.ifBlank { device.platform }} · $onlineText$pairedText"
        val paths = mutableListOf<String>()
        if (device.lanAddress() != null) paths += "局域网"
        if (device.tailscaleAddress() != null) paths += "Tailscale"
        if (device.source == cn.cen.censhare.model.DiscoverySource.RELAY) paths += "中转"
        if (paths.isEmpty()) paths += device.bestTier().label
        tier.text = "${device.bestTier().label}（${paths.joinToString(" > ")}）"
        if (onSendClipboard != null && device.paired && device.online) {
            btnClip.visibility = View.VISIBLE
            btnClip.setOnClickListener { onSendClipboard.invoke(device) }
        } else {
            btnClip.visibility = View.GONE
            btnClip.setOnClickListener(null)
        }
        return view
    }
}
