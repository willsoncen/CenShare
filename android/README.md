# CenShare Android 客户端（MVP）

工作名 CenShare，中文 UI。Pixel 9 Pro 优先；协议见 `../protocol/PROTOCOL.md`，总体设计见 `../DESIGN.md`。

> ⚠️ **未在真机上测试过。** 本目录代码是在没有 Android SDK 的机器上写的，
> 未经过编译、未在 Pixel 9 Pro 上安装运行。首次使用前必须在 Android Studio 里
> 编译通过，并在真机上实测发送 / 接收全流程。

## 功能（MVP 已实现）

- **主界面**：我的设备、在线设备（每台标注 `局域网 / Tailscale / 中转` 来源与最优层级）、发送历史（本地保存，记一笔走了哪层）、设置。
- **分享入口**：注册为系统分享目标（`ACTION_SEND` / `ACTION_SEND_MULTIPLE`，MIME `*/*`），
  在任意应用选文件 → 分享 → CenShare → 点一台设备即发送；多文件逐个发。
- **三层传输优先级**（`TransferManager`，按顺序试，任何一步成功即停，不跳级）：
  1. 局域网直连 `POST https://<对方局域网 IP>:53317/transfer`（3 秒超时）
  2. Tailscale 直连 `POST https://<对方 100.x IP>:53317/transfer`（3 秒超时）
  3. a1-01 中转 `POST https://<relay>/relay/<transferId>`（单块 30 秒，兜底）
  传输中通知与历史里都显示当前层级（局域网 / Tailscale / 中转）。
- **发现三路并行**（`Discovery`，合并去重后一个列表）：
  - A. 局域网组播 `224.0.0.167:53317`（UDP，TTL=1）
  - B. Tailscale IP：手动添加收藏设备（填 100.x IP + 端口 53317，跨网保底）；IP 池自动发现见协议 §4.5，MVP 未做
  - C. Relay WebSocket 注册（`RelayClient`），推在线设备列表
- **配对**：6 位数字码，10 分钟有效（`Pairing` + `PairingActivity`）；未配对设备不能直接发。
- **传输**：1 MiB 分块，逐块 POST，接收方逐块写临时文件，全部到齐后校验整文件 SHA-256，
  通过后移到 `下载/CenShare/`，文件名冲突自动加 `(1)`、`(2)`；不压缩，原画质。
- **接收服务**：本机 53317 端口 HTTP 接收（`ReceiverServer`，NanoHTTPD），接收方每次点“接收”
  （信任设备自动接收默认关，可在设置里开）。

## 构建

### 方式一：Android Studio（推荐）

1. 用 Android Studio 打开 `~/workspace/censhare/android/`（Gradle 项目）。
2. 首次打开会自动下载 Gradle 8.5 与 Android SDK 34（需联网）。
3. 点 `Build → Make Project`，通过后 `Build → Build App Bundle(s) / APK(s) → Build APK(s)`，
   生成 `app/build/outputs/apk/debug/app-debug.apk`。

### 方式二：命令行

```bash
cd ~/workspace/censhare/android
./gradlew assembleDebug
# 生成 app/build/outputs/apk/debug/app-debug.apk
```

> 注意：本仓库的 `gradlew` 是极简启动脚本，依赖 `gradle/wrapper/gradle-wrapper.jar`。
> 首次使用请在 Android Studio 里打开一次（会自动生成完整 wrapper），
> 或在已装 Gradle 8.5 的机器上跑 `gradle wrapper` 生成。

## 安装到 Pixel 9 Pro

1. 手机开启开发者选项 → 打开 USB 调试。
2. 数据线连电脑，电脑上跑：
   ```bash
   adb install -r app/build/outputs/apk/debug/app-debug.apk
   ```
   或把 APK 传到手机上直接点安装（需允许“安装未知应用”）。
3. 打开 CenShare，首次进入主界面即开始发现；到“设置”里填：
   - 设备名（默认 `Pixel9Pro`）
   - 中转 WebSocket 地址（如 `wss://<relay-host>:3000/ws`）与 HTTPS 地址
     （Relay 尚未部署——部署细节需用户最终确认，见 `../DESIGN.md` §9；
     **不填也能用局域网 / Tailscale 直连**）
   - 我的 Tailscale IP（100.x，读不到时手动填一次）

## 需要的权限

| 权限 | 用途 |
|---|---|
| `INTERNET` | 联网、直连、中转 |
| `ACCESS_NETWORK_STATE` / `ACCESS_WIFI_STATE` | 取局域网 IP、判断联网 |
| `CHANGE_WIFI_MULTICAST_STATE` | 局域网组播发现 |
| `FOREGROUND_SERVICE` / `FOREGROUND_SERVICE_DATA_SYNC` | 传输前台服务保活 |
| `POST_NOTIFICATIONS`（Android 13+） | 传输进度通知 |

不需要定位权限、不需要存储权限（文件经系统文件选择器 SAF 读取，
接收写 `下载/CenShare/` 用公共目录 API）。

## 目录结构

```
android/
  settings.gradle.kts / build.gradle.kts / gradle.properties
  app/
    build.gradle.kts            # Kotlin, SDK 26+, targetSdk 34, OkHttp, NanoHTTPD
    src/main/AndroidManifest.xml
    src/main/java/cn/cen/censhare/
      CenShareApp.kt            # 应用单例：Relay / 发现 / 传输 / 接收 / 历史
      model/Models.kt           # Device / FileMeta / TransferRecord
      model/Protocol.kt         # 协议常量 + DeviceRegistry（本机身份与设置）
      net/RelayClient.kt        # WSS 信令：注册、心跳、配对、传输请求/应答
      net/Discovery.kt          # 三路发现合并（组播 + 手动 + Relay）
      net/TransferManager.kt    # 三层传输：局域网 > Tailscale > 中转，分块 + SHA-256
      net/ReceiverServer.kt     # 本机 53317 端口 HTTP 接收
      net/Pairing.kt            # 6 位配对码
      net/TrustAllCerts.kt      # 直连自签证书信任（仅限已配对设备直连）
      service/TransferService.kt  # 传输前台服务（进度通知）
      service/ReceiverService.kt  # 接收服务（53317 监听）
      storage/HistoryStore.kt   # 本地发送/接收历史
      ui/MainActivity.kt        # 主界面：设备列表 / 历史 / 设置入口
      ui/ShareActivity.kt       # 分享入口
      ui/SettingsActivity.kt    # 设置
      ui/PairingActivity.kt     # 输入 6 位配对码
      ui/DeviceListAdapter.kt   # 设备列表适配器
      util/HashUtil.kt / NetUtil.kt
    src/main/res/               # 中文 strings、布局、启动图标
```

## 未做 / 已知缺口（Phase 2）

- **未在真机编译、测试**：最优先的下一步是在 Pixel 9 Pro 上实测。
- **断点续传**：MVP 只做分块 + 校验，续传未做（中途失败需重发整个文件）。
- **直连证书 pinning**：直连目前信任自签证书（`TrustAllCerts`，仅限已配对设备）；
  生产应改为配对时交换并 pinning 对方证书指纹。
- **接收方 Token 严格校验**：协议里一次性 Token 只在 `transfer_accept` 回包中发给发送方，
  接收方拿不到。MVP 里接收服务按 `transferId` 登记（空 token 时只校验 transferId）；
  加固方向是 Relay 在接受后也给接收方推一份 token，届时改为严格校验。
- **Tailscale IP 池自动发现**：未做，需用户确认是否在 Tailscale Admin 配 `ipPool`；
  目前跨网靠手动填 100.x IP。
- **后台长传保活优化**：接收服务目前是普通后台服务，Android 8+ 后台限制下
  长传可能被系统杀掉；Phase 2 改为前台服务 + 通知。
- **接收方在线但 Relay 未部署时**：发送方 `request_transfer` 走 Relay 信令，
  若 Relay 未部署、双方又只靠组播发现，发送请求无法送达——此时需直连信令
  （发送方直接向对方 53317 发 `transfer_offer`），Phase 2 补。
- 文件夹批量发送、剪贴板同步（用户明确不要同步，不做）。
