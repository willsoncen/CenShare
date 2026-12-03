package cn.cen.censhare.ui

import android.os.Bundle
import android.widget.Button
import android.widget.EditText
import android.widget.TextView
import android.widget.Toast
import androidx.appcompat.app.AppCompatActivity
import cn.cen.censhare.CenShareApp
import cn.cen.censhare.R
import cn.cen.censhare.net.Pairing

/**
 * 配对页：输入对方给的 6 位配对码并确认。
 * 配对成功后双方本地保存对方 deviceId，以后直接发，无需再输码。
 * （配对码由 Relay 生成并推给另一方，10 分钟有效，一次有效。）
 */
class PairingActivity : AppCompatActivity() {

    private lateinit var app: CenShareApp

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_pairing)
        app = application as CenShareApp

        val peerId = intent.getStringExtra(EXTRA_PEER_ID).orEmpty()
        val peerName = intent.getStringExtra(EXTRA_PEER_NAME).orEmpty()
        findViewById<TextView>(R.id.tv_pairing_peer).text =
            if (peerName.isNotBlank()) "正在与 $peerName 配对" else "输入配对码"

        app.discovery.pairResultListener = { ok, _ ->
            runOnUiThread {
                if (ok) {
                    Toast.makeText(this, R.string.pair_success, Toast.LENGTH_SHORT).show()
                    finish()
                } else {
                    Toast.makeText(this, R.string.pair_failed, Toast.LENGTH_LONG).show()
                }
            }
        }

        findViewById<Button>(R.id.btn_confirm).setOnClickListener {
            val code = findViewById<EditText>(R.id.et_code).text.toString().trim()
            if (!Pairing.isValidCode(code)) {
                Toast.makeText(this, R.string.pair_invalid_code, Toast.LENGTH_SHORT).show()
                return@setOnClickListener
            }
            if (!Pairing.confirmPair(app.relayClient, peerId, code)) {
                Toast.makeText(this, R.string.pair_invalid_code, Toast.LENGTH_SHORT).show()
            }
        }
    }

    companion object {
        const val EXTRA_PEER_ID = "peer_id"
        const val EXTRA_PEER_NAME = "peer_name"
    }
}
