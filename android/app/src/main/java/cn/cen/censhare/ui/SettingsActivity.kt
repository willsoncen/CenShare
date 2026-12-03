package cn.cen.censhare.ui

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.view.View
import android.widget.Button
import android.widget.CheckBox
import android.widget.EditText
import android.widget.TextView
import android.widget.Toast
import androidx.appcompat.app.AppCompatActivity
import cn.cen.censhare.CenShareApp
import cn.cen.censhare.R

/**
 * 设置：设备名、中转地址（WSS/HTTPS）、我的 Tailscale IP、内嵌 Tailscale、自动接收、清空历史。
 * 改中转地址后需重启应用重连（下次启动生效）。
 */
class SettingsActivity : AppCompatActivity() {

    private lateinit var app: CenShareApp

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_settings)
        app = application as CenShareApp
        val registry = app.registry

        val etName = findViewById<EditText>(R.id.et_device_name)
        val etRelayWs = findViewById<EditText>(R.id.et_relay_ws)
        val etRelayHttp = findViewById<EditText>(R.id.et_relay_http)
        val etRelayToken = findViewById<EditText>(R.id.et_relay_token)
        val etTailscaleIp = findViewById<EditText>(R.id.et_tailscale_ip)
        val cbTsnetEnabled = findViewById<CheckBox>(R.id.cb_tsnet_enabled)
        val tvTsnetStatus = findViewById<TextView>(R.id.tv_tsnet_status)
        val btnTsnetAuth = findViewById<Button>(R.id.btn_tsnet_auth)
        val etTsnetAuthKey = findViewById<EditText>(R.id.et_tsnet_auth_key)
        val cbAutoAccept = findViewById<CheckBox>(R.id.cb_auto_accept)

        etName.setText(registry.deviceName)
        etRelayWs.setText(registry.relayWsUrl)
        etRelayHttp.setText(registry.relayHttpUrl)
        etRelayToken.setText(registry.relayToken)
        etTailscaleIp.setText(registry.tailscaleIp)
        cbTsnetEnabled.isChecked = registry.tailscaleEnabled
        etTsnetAuthKey.setText(registry.tailscaleAuthKey)
        cbAutoAccept.isChecked = registry.autoAcceptTrusted

        val st = app.tsnetBridge.latestStatus
        tvTsnetStatus.text = "内嵌 Tailscale：${st.label()}"
        if (st.state == "needs_auth" && !st.authUrl.isNullOrBlank()) {
            btnTsnetAuth.visibility = View.VISIBLE
            btnTsnetAuth.setOnClickListener {
                startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(st.authUrl)))
            }
        }

        findViewById<Button>(R.id.btn_save).setOnClickListener {
            registry.deviceName = etName.text.toString().trim().ifBlank { registry.deviceName }
            registry.relayWsUrl = etRelayWs.text.toString().trim()
            registry.relayHttpUrl = etRelayHttp.text.toString().trim()
            registry.relayToken = etRelayToken.text.toString().trim()
            registry.tailscaleIp = etTailscaleIp.text.toString().trim()
            val tsChanged = registry.tailscaleEnabled != cbTsnetEnabled.isChecked ||
                registry.tailscaleAuthKey != etTsnetAuthKey.text.toString().trim()
            registry.tailscaleEnabled = cbTsnetEnabled.isChecked
            registry.tailscaleAuthKey = etTsnetAuthKey.text.toString().trim()
            registry.autoAcceptTrusted = cbAutoAccept.isChecked
            if (tsChanged) {
                app.tsnetBridge.start()
            }
            Toast.makeText(this, R.string.settings_saved, Toast.LENGTH_SHORT).show()
            finish()
        }

        findViewById<Button>(R.id.btn_clear_history).setOnClickListener {
            app.history.clear()
            Toast.makeText(this, "历史已清空", Toast.LENGTH_SHORT).show()
        }
    }
}
