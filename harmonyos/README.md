# CenShare · HarmonyOS 客户端（ArkTS 骨架，MVP）

> 工作名：CenShare（待用户确认正式名）
> 目标设备：华为 nova 14 Pro / MatePad（HarmonyOS 7），API 12+
> 协议：CenShare Protocol v1（见 `../protocol/PROTOCOL.md`）
> **状态（2026-12-02 更新）：HAP 已在云端 VM 编译成功（未签名，不可直接安装），未在真机上测试。**
> 产物：`CenShare-1.0.0-unsigned.hap`（290,751 字节，SHA-256 见下文“构建产物”）。
> 默认中转 `wss://censhare.arm.202237.xyz/ws` 已 baked in。安装前必须先签名（见签名一节）。

## 一句话

一次发送流程：手机上选一个文件 → 分享 → 选一台目标设备 → 文件原样到达。
四台设备互相都能发（nova 14 Pro、MatePad、Pixel 9 Pro、Windows），不一定在同一局域网，
文档、图片优先，原画质、不压缩，不做同步。

## 目录结构

```
harmonyos/
  README.md                     # 本文件
  AppScope/app.json5            # 应用包名 com.cen.censhare，版本 1.0.0
  AppScope/resources/base/element/string.json
  build-profile.json5           # 工程级构建配置（API 12）
  hvigorfile.ts                 # hvigor 构建入口
  oh-package.json5 / package.json
  entry/
    build-profile.json5
    src/main/module.json5       # HAP 配置：EntryAbility + ShareExtensionAbility、
                                # 权限（INTERNET / GET_NETWORK_INFO / GET_WIFI_INFO /
                                # READ_MEDIA / WRITE_MEDIA / KEEP_BACKGROUND_RUNNING）
    src/main/resources/base/profile/main_pages.json
    src/main/ets/
      entryability/EntryAbility.ets   # 启动：初始化存储、三路发现、接收服务
      share/ShareExtensionAbility.ets # 系统分享面板入口（sendData）
      common/AppState.ets             # 应用级单例（各管理器共享实例）
      protocol/
        Types.ets             # 协议 v1 类型、常量、三层枚举、错误码
        DeviceStore.ets       # deviceId（UUID v4）、设备名、Relay 地址、
                              # Tailscale IP、配对表、手动设备、本地历史（Preferences）
        CryptoUtil.ets        # SHA-256（cryptoFramework）、6 位配对码生成
        RelayClient.ets       # WebSocket 信令：注册、心跳、配对、传输请求/接受
        DiscoveryManager.ets  # 三路发现：局域网组播 + Tailscale IP + Relay
        TransferManager.ets   # 三层传输：局域网 > Tailscale > 中转，1 MiB 分块
        ReceiveServer.ets     # 接收端：TCPSocketServer 监听 53317，收块、校验、落盘
        PairingManager.ets    # 6 位配对码，10 分钟有效，一次有效
      pages/
        Index.ets             # 首页：设备列表（局域网 / Tailscale / 中转标识）
        SendPage.ets          # 发送页：选文件 → 发送，实时显示当前通道与进度
        ReceivePage.ets       # 接收页：接收/拒绝、接收进度、接收记录
        SettingsPage.ets      # 设置：设备名、Relay 地址、Tailscale IP、
                              # 手动添加设备、信任设备自动接收
        PairPage.ets          # 配对页：显示 6 位码 / 输入对方的码
```

## 三层传输优先级（已在代码里实现）

发送方按顺序试，每步 3 秒超时即降级，绝不跳级，任何一步成功即停：

| 优先级 | 方式 | 代码位置 |
|---|---|---|
| 1 | **局域网直连** `POST https://<对方 lan IP>:53317/transfer` | `TransferManager.sendFile` 第 1 段 |
| 2 | **Tailscale 直连** `POST https://<对方 100.x IP>:53317/transfer` | 同上第 2 段 |
| 3（兜底） | **a1-01 中转** `POST https://<relay>/relay/<transferId>` | 同上第 3 段 |

UI 上看得到走的是哪一层：设备列表每台设备旁显示 `局域网 / Tailscale / 中转`；
发送中显示 `局域网直连中 / Tailscale 直连中 / 经中转传输中`；传完在本地历史里记一笔走了哪层。

## 发现（三路并行，合并去重）

| 方式 | 机制 | 代码位置 |
|---|---|---|
| A. 局域网组播 | 向 `224.0.0.167:53317`（UDP）发 JSON 公告，TTL=1 | `DiscoveryManager.startLanDiscovery` |
| B. Tailscale IP | 自动（同 /24 单播发现，需 Tailscale Admin 配 ipPool）+ **手动**（设置里填对方 Tailscale IP + 53317，跨网保底） | `DiscoveryManager.scanTailscaleSubnet` / `loadManualDevices` |
| C. Relay 注册 | WebSocket 长连到 Relay，Relay 推在线设备列表 | `RelayClient` + `DiscoveryManager.mergeRelayDevices` |

**Tailscale 在鸿蒙上的特殊情况（重要）：** 鸿蒙上 Tailscale 由 ClashBox 出站提供，
应用无法直接读取 ClashBox 的 Tailscale 接口地址。因此本机 Tailscale IP（100.x）
需用户在设置里填一次；对方的 Tailscale IP 用“手动添加设备”填。已在设置页写明。

## 在 DevEco Studio 里打开与构建

1. 安装 DevEco Studio（NEXT 版本，支持 API 12+）与 HarmonyOS SDK。
2. 打开本目录 `harmonyos/` 为工程（File → Open → 选本目录）。
3. 同步依赖：DevEco 会按 `oh-package.json5` / `hvigorfile.ts` 解析（无第三方依赖）。
4. 构建 HAP：
   - 命令行：`hvigorw assembleHap --mode debug`（调试）或 `--mode release`（发布）
   - 或 DevEco 菜单：Build → Build Hap(s)。
   - 产物在 `entry/build/default/outputs/default/entry-default-*.hap`。
   - **云端 VM 已验证的命令行构建**（2026-12-02，hvigor 5.17.2 + SDK 5.0.5/API 17，
     需 Java 17，`openjdk-17-jre-headless`）：
     ```bash
     cd harmonyos
     ./.sdk/command-line-tools/bin/hvigorw assembleHap --mode module -p product=default -p buildMode=debug --no-daemon
     ```
     ArkTS 编译 0 错（仅 6 条已废弃 API 警告：`getLinkedInfo`/`ipAddress`、
     `PhotoViewPicker`，功能可用）。

## 构建产物（2026-12-02）

| 产物 | 说明 |
|---|---|
| `CenShare-1.0.0-unsigned.hap` | 调试版 **未签名** HAP，290,751 字节，SHA-256 `ea68b88bfbfe20547b87b2db97764edccabf2899720b4ce97f18828092948660`，包名 `com.cen.censhare`，版本 1.0.0，phone + tablet。编译产物内已确认含 `wss://censhare.arm.202237.xyz/ws` 与 `https://censhare.arm.202237.xyz`，无 localhost / Tailscale 内网地址。 |

5. 真机调试前，先在 `设置` 里填好 Relay 地址（wss://…，部署细节待用户最终确认）
   与本机 Tailscale IP，否则只能用局域网组播发现。

## ⚠️ 签名：HAP 不能直接装到真机（必读）

**未签名的 HAP 无法安装到 HarmonyOS 7 真机上。本骨架只提供源码，不提供证书，
不声称可直接安装。** 要装到 nova 14 Pro / MatePad 上，必须先解决签名，三选一：

| 方式 | 做法 |
|---|---|
| 1. 华为开发者账号正式签名（推荐） | 注册华为开发者账号，在 AppGallery Connect 申请证书（`.p12`）与 Profile 文件，在 DevEco Studio → File → Project Structure → Signing Configs 里配置后构建签名 HAP。 |
| 2. DevEco Studio 真机调试 | 用数据线 / 无线调试连接设备，DevEco 会用调试签名自动安装调试版 HAP（仍需登录华为账号，调试证书有有效期）。 |
| 4. 命令行手动签名（有 .p12 + Profile 时） | 本 VM 已装 Java 17 与 `hap-sign-tool.jar`（`.sdk/.../toolchains/lib/hap-sign-tool.jar`），拿到 AppGallery Connect 的证书 `.p12` 与 Profile `.p7b` 后可直接对未签名 HAP 签名，见 `MATEPAD-TEST.md`。 |

**需要用户下一步决定：** 是否提供华为开发者账号走正式签名，还是接受自签安装流程。
在决定之前，不要声称这个应用“能装”或“已装好”。

## 后台任务限制（HarmonyOS）

HarmonyOS 后台限制严格，MVP 只保证**前台传输稳定**：

- 传输进行中：`module.json5` 已声明 `ohos.permission.KEEP_BACKGROUND_RUNNING`，
  传输开始时应配合 `backgroundTaskManager.startBackgroundRunning` 申请连续任务 +
  通知保活（代码待在 TransferManager 里接上，见下节）。
- 锁屏后长传、大文件后台续传：Phase 2 做。当前骨架不承诺锁屏后不断传。
- 不做同步：没有文件夹监听，没有自动同步，没有后台常驻同步服务。

## 已知待完善点（真机联调清单）

以下不是占位 TODO，而是已在代码里标注、需在真机上验证/落实的点：

1. **直连 HTTPS 自签证书**（`TransferManager.ets` 末尾注释）：接收方设备用自签证书
   提供 `https://<ip>:53317/transfer`，HarmonyOS 默认证书校验会拒绝。联调时二选一：
   (a) 在 HttpRequest 里配 caPath 信任对方设备证书（配对时交换指纹）；
   (b) 直连改走明文 HTTP + 一次性 Token + 块级 SHA-256（局域网/Tailscale 内网本身已加密），
   仅 Relay 中转强制 HTTPS。不要无条件关闭证书校验。
2. **接收端 HTTP 解析**（`ReceiveServer.ets`）：用 TCPSocketServer 自行解析 HTTP，
   当前骨架只处理“一个连接一个 POST”的情形；Keep-Alive 复用、分包到达需按真机
   TCPSocket 回调行为补全。
3. **UDP 组播 API**（`DiscoveryManager.ets`，2026-12-02 已落实）：`addMembership` 不在
   `UDPSocket` 上，在其子类 `MulticastSocket` 上（`constructMulticastSocketInstance()`），
   签名 `addMembership(NetAddress): Promise<void>`。代码已改用 MulticastSocket，
   编译通过；真机上仍需验证组播在 MatePad / nova 上的实际收发。
4. **Tailscale 同 /24 单播扫描**（`scanTailscaleSubnet`）：自动发现需 Tailscale Admin
   配 ipPool；不配时只用手动添加。扫描实现待与接收端 UDP 回包配合完善。
5. **后台连续任务**：传输开始时调用 `backgroundTaskManager.startBackgroundRunning`
   并在传输结束时停止；通知栏进度与保活是 Phase 2 的一部分。
6. **分享 URI 字段**：`ShareExtensionAbility` 里对 `uri / uris` 做了兼容读取，
   不同来源应用（图库、文件管理器）的实际字段名需在真机上逐个验证。
7. **Relay 地址**：默认已填公网中转 `wss://censhare.arm.202237.xyz/ws`
   （见 `DeviceStore.getRelayUrl()` 的 `DEFAULT_RELAY_WS_URL`，2026-12-02 已上线，
   NPM 反代 + HTTPS + WebSocket 已开；Pixel 真机已验证可注册）。中转 HTTP 根地址
   `https://censhare.arm.202237.xyz`（`DEFAULT_RELAY_HTTP_URL`）。

## 未声称事项

- ❌ 未在真机上测试（HAP 已编译成功，但没有已签名的真机安装环境）。
- ❌ 不可直接安装（未签名，见签名一节）。
- ❌ 未连接任何服务器，未部署任何东西。
- ❌ 不承诺锁屏后后台长传（Phase 2）。
