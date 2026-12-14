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
        val etTsnetControlUrl = findViewById<EditText>(R.id.et_tsnet_control_url)
        val etTsnetAuthKey = findViewById<EditText>(R.id.et_tsnet_auth_key)
        val cbAutoAccept = findViewById<CheckBox>(R.id.cb_auto_accept)

        etName.setText(registry.deviceName)
        etRelayWs.setText(registry.relayWsUrl)
        etRelayHttp.setText(registry.relayHttpUrl)
        etRelayToken.setText(registry.relayToken)
        etTailscaleIp.setText(registry.tailscaleIp)
        cbTsnetEnabled.isChecked = registry.tailscaleEnabled
        etTsnetControlUrl.setText(registry.tailscaleControlUrl)
        etTsnetAuthKey.setText(registry.tailscaleAuthKey)
        cbAutoAccept.isChecked = registry.autoAcceptTrusted

        val renderTsnet: (cn.cen.censhare.net.TsnetBridge.Status) -> Unit = { st ->
            tvTsnetStatus.text = "内嵌 Tailscale：${st.label()}"
            if (st.state == "needs_auth" && !st.authUrl.isNullOrBlank()) {
                btnTsnetAuth.visibility = View.VISIBLE
                btnTsnetAuth.setOnClickListener {
                    startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(st.authUrl)))
                }
            } else {
                btnTsnetAuth.visibility = View.GONE
            }
        }
        renderTsnet(app.tsnetBridge.latestStatus)
        app.tsnetBridge.onStatusChanged = { st ->
            runOnUiThread { if (!isFinishing && !isDestroyed) renderTsnet(st) }
        }

        findViewById<Button>(R.id.btn_save).setOnClickListener {
            val newRelayWs = etRelayWs.text.toString().trim()
            val newRelayToken = etRelayToken.text.toString().trim()
            val relayChanged = registry.relayWsUrl != newRelayWs || registry.relayToken != newRelayToken
            registry.deviceName = etName.text.toString().trim().ifBlank { registry.deviceName }
            registry.relayWsUrl = newRelayWs
            registry.relayHttpUrl = etRelayHttp.text.toString().trim()
            registry.relayToken = newRelayToken
            registry.tailscaleIp = etTailscaleIp.text.toString().trim()
            val newControlUrl = etTsnetControlUrl.text.toString().trim()
            val newAuthKey = etTsnetAuthKey.text.toString().trim()
            val tsChanged = registry.tailscaleEnabled != cbTsnetEnabled.isChecked ||
                registry.tailscaleControlUrl != newControlUrl ||
                registry.tailscaleAuthKey != newAuthKey
            registry.tailscaleEnabled = cbTsnetEnabled.isChecked
            registry.tailscaleControlUrl = newControlUrl
            registry.tailscaleAuthKey = newAuthKey
            registry.autoAcceptTrusted = cbAutoAccept.isChecked
            if (tsChanged) {
                Thread { runCatching { app.tsnetBridge.start() } }.start()
            }
            if (relayChanged) {
                if (newRelayWs.isBlank()) app.relayClient.disconnect() else app.relayClient.connect()
            } else {
                app.relayClient.refreshAddresses()
            }
            Toast.makeText(this, R.string.settings_saved, Toast.LENGTH_SHORT).show()
            finish()
        }

        findViewById<Button>(R.id.btn_clear_history).setOnClickListener {
            app.history.clear()
            Toast.makeText(this, "历史已清空", Toast.LENGTH_SHORT).show()
        }

        val btnCheckUpdate = findViewById<Button>(R.id.btn_check_update)
        val tvUpdateStatus = findViewById<TextView>(R.id.tv_update_status)
        val btnDoUpdate = findViewById<Button>(R.id.btn_do_update)
        var latestUrl: String? = null

        btnCheckUpdate.setOnClickListener {
            btnCheckUpdate.isEnabled = false
            tvUpdateStatus.text = "正在检查更新…"
            Thread {
                val info = cn.cen.censhare.net.UpdateManager.checkForUpdate()
                runOnUiThread {
                    btnCheckUpdate.isEnabled = true
                    if (info == null) {
                        val err = cn.cen.censhare.net.UpdateManager.lastError
                        tvUpdateStatus.text = if (!err.isNullOrBlank()) {
                            "检查失败：$err"
                        } else {
                            "检查失败，请确认可访问 GitHub"
                        }
                    } else if (info.hasUpdate) {
                        latestUrl = info.downloadUrl
                        tvUpdateStatus.text = "发现新版本 ${info.tagName}（可在线更新）"
                        btnDoUpdate.visibility = View.VISIBLE
                    } else {
                        tvUpdateStatus.text = "当前已是最新版本（${info.tagName}）"
                        btnDoUpdate.visibility = View.GONE
                    }
                }
            }.start()
        }

        btnDoUpdate.setOnClickListener {
            val url = latestUrl ?: return@setOnClickListener
            btnDoUpdate.isEnabled = false
            btnCheckUpdate.isEnabled = false
            tvUpdateStatus.text = "正在下载安装包…"
            Thread {
                try {
                    cn.cen.censhare.net.UpdateManager.downloadAndInstall(this, url) { pct ->
                        runOnUiThread { tvUpdateStatus.text = "正在下载：$pct%" }
                    }
                    runOnUiThread {
                        tvUpdateStatus.text = "下载完成，已调起系统安装器"
                        btnDoUpdate.isEnabled = true
                        btnCheckUpdate.isEnabled = true
                    }
                } catch (e: Exception) {
                    runOnUiThread {
                        tvUpdateStatus.text = "下载失败：${e.message}"
                        btnDoUpdate.isEnabled = true
                        btnCheckUpdate.isEnabled = true
                    }
                }
            }.start()
        }
    }

    override fun onDestroy() {
        app.tsnetBridge.onStatusChanged = null
        super.onDestroy()
    }
}
