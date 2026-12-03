# CenShare

一次发送、原样到达的文件分享：手机上选一个文件 → 分享 → 选一台目标设备 →
文件原样到达。**不要同步，不要文件夹自动同步。**

- 设备：华为 nova 14 Pro、华为 MatePad（HarmonyOS 7）、Pixel 9 Pro（Android）、
  Windows 笔记本，四台互相都能发。
- 文档、图片优先，原画质、不压缩。
- 设备不一定在同一个局域网，也要能发。

> **给接手的人（Gemini）看的状态说明**：这份 README 是 2026-12-03 晚上的交接版。
> 项目已经能用，但有几个已知问题没修完，优先级见文末“待办清单”。
> 源码以 GitHub 为准：https://github.com/willsoncen/CenShare（公开，main 分支）。
> 用户不在电脑上装 Flutter，Windows 客户端只走 GitHub Actions 构建，
> 用户直接下载 Release 用。不要让用户在本地装 Flutter、不要让用户在本地编。

## 三层传输优先级（设计不打折扣）

发送方按顺序试，每步超时即降级，绝不跳级，任何一步成功即停：

| 优先级 | 方式 | 什么时候用 |
|---|---|---|
| 1（最高） | **局域网直连** | 同一 WiFi / 同一局域网，3 秒超时 |
| 2 | **Tailscale 直连**（100.x，WireGuard） | 同一 tailnet，不在同一局域网，3 秒超时 |
| 3（兜底） | **a1-01 中转**（Relay） | 以上都不可用时才走服务器转发 |

设备列表里每台设备旁显示 `局域网` / `Tailscale` / `中转` 标识；
传输中显示 `直连中` / `经中转`；传完在本地历史里记一笔走了哪层。

发现也是三路并行、合并去重：局域网组播（A）+ Tailscale IP（B，手动填 100.x
保底）+ Relay 注册（C，任意网络兜底）。

完整设计见 [DESIGN.md](DESIGN.md)，协议见 [protocol/PROTOCOL.md](protocol/PROTOCOL.md)。

## 当前状态（2026-12-03 晚上，已验证的）

### 能用的
- **Pixel 9 Pro ↔ Windows 笔记本**：双向都能发（2026-12-03 白天实测通过）。
  手机发电脑、电脑发手机都走通过，中转日志有 `transfer done`。
- **Android 1.0.3**（versionCode 4）：已装在 Pixel 9 Pro 上，能安装、能连中转。
  含前台服务保活（后台也能收）、收到文件通知带接受/拒绝、文件存到系统
  下载根目录、收到图片后触发媒体库扫描（相册里马上能看到）。
- **中转服务器**：跑在 a1-01 上，健康检查正常，`https://censhare.arm.202237.xyz/health`
  返回在线设备数。WebSocket 需要口令（见“安全要点”）。
- **配对**：6 位数字码配对，双向都记信任；长按设备可取消配对；配对后一键发送，
  未配对点发送会自动发起配对、成功后自动发。

### 各端版本
| 端 | 版本 | 状态 |
|---|---|---|
| Android（Pixel 9 Pro） | 1.0.3（versionCode 4） | Release v1.0-20261203，可装可用 |
| Windows（Flutter） | 含灵动岛 UI + 原生启动日志 | GitHub Actions 构建成功，但 **Release exe 打不开**（见待办 1） |
| HarmonyOS（nova / MatePad） | 未签名 HAP | 只编出未签名 HAP，不可安装（见待办 3） |
| Web 客户端 | `web/index.html` | 备用，可用，传输 ID 缺陷已修，未复测 |
| Relay | Node 20 + TS，跑在 a1-01 Docker | 已部署，带口令验证 |

## 仓库布局

```
censhare/
  DESIGN.md               # 总体设计（含三层优先级、平台计划）
  README.md               # 本文件（交接版）
  protocol/
    PROTOCOL.md           # CenShare Protocol v1（信令 + 传输 + 安全）
  server/                 # Relay / Discovery Server（Node.js 20 + TypeScript）
  android/                # Pixel 9 Pro 客户端（Kotlin）
  windows/                # Windows 客户端（Flutter + 灵动岛 UI）
  harmonyos/              # 鸿蒙客户端（ArkTS，未签名）
  web/                    # 网页客户端（单文件 index.html，备用）
```

## 构建与发布（只走 GitHub Actions）

用户不在电脑上装 Flutter，**不要让用户在本地编**。两个 workflow：

- `.github/workflows/build-android.yml`：JDK 17 + Gradle 8.5，`assembleDebug`，
  产物 `CenShare-APK`。注意：构建前要先创建 debug keystore（workflow 里已有
  “Ensure debug keystore exists” 步骤），否则签名步骤会失败。
- `.github/workflows/build-windows.yml`：windows-latest + Flutter stable，
  `flutter build windows --release`，产物 `CenShare-Windows`。注意：仓库里
  没有 Flutter 生成的 `windows/flutter/` 目录，workflow 里必须先跑
  `flutter create . --platforms=windows` 再 `flutter pub get`，否则 CMake
  报错 `windows/flutter does not contain a CMakeLists.txt`。

两个 workflow 都把产物上传到当天唯一的 Release（tag `v1.0-YYYYMMDD`）。
当前 Release：https://github.com/willsoncen/CenShare/releases/tag/v1.0-20261203

推送方式：Muse GitHub App 对这个仓库没有写权限（多次 403），**用 PAT 推**。
helper：`~/workspace/custom-connectors/custom.github-pat/bin/push_censhare.py`
（`push` / `verify` / `contents` / `runs`）。manifest 在 `/tmp/censhare-push-manifest`，
若被清空按排除规则重生成：排除 build、dist、.gradle、.dart_tool、node_modules、
.hvigor、signing、.m2repo 等目录和 *.apk、*.hap、*.p12、*.p7b、*.cer、*.csr 等文件，
只推 UTF-8 文本文件。Android 改完要把 `app/build.gradle.kts` 里的 versionCode +1
（否则装不上），Windows 不用改版本。

## 中转服务器（a1-01）

- 服务器：a1-01，`161.33.36.142`，Ubuntu 24.04，ARM64（aarch64），用户 ubuntu。
  **在 a1-01 上装任何东西必须先经用户明确批准。**
- Relay 容器 `censhare-relay`，源码在服务器 `~/censhare-relay/`，
  `--network proxy-net`，端口只绑 `127.0.0.1:3000` 和 Tailscale IP `100.67.229.47:3000`，
  不直接对外暴露。
- 公网入口：Nginx Proxy Manager（容器 npm-app-1）反代 `censhare.arm.202237.xyz` →
  `censhare-relay:3000`，WebSockets 开，Force SSL 开，证书自动。
- 健康检查：`https://censhare.arm.202237.xyz/health`；
  Tailscale 内网：`http://100.67.229.47:3000/health`。
- Relay 不存文件、不存历史，内存注册表重启即清空；日志只记设备名、时间、字节数。

## 安全要点

- 无账号；首次配对用 6 位数字码（10 分钟、一次有效）。
- 每次传输用一次性 Token（15 分钟、一次传输有效）。
- **中转口令**：Relay 要求 WebSocket 连接带 `?token=` 参数，错/缺则关闭 4403。
  口令由用户持有，**不要写进任何公开文件、不要写进 README、不要写进代码**。
  各客户端的中转地址和口令默认值都是空，用户在每个 App 的设置里自己填，
  存在本地。公开仓库和 Release 里没有任何真实服务器地址和口令。
- 全程 TLS（WSS/HTTPS），生产不可裸 HTTP；分块（1 MiB）+ SHA-256 校验。
- GitHub 仓库里有两个没用的 Secrets（RELAY_PUBLIC_URL、RELAY_AUTH_TOKEN），
  是已废弃的编译时注入方案留下的，workflow 不读它们，可以删。

## 关键约束（不要违反）

- **Pixel 9 Pro 谷歌 VPN 一直开着**，安卓一次只能开一个 VPN，所以 Pixel
  不加入 Tailscale。Pixel 的快路径是局域网直连，跨网走中转。
- **不要在 a1-01 上未经批准装东西。**2026-12-02 未经批准装 PairDrop 被用户
  纠正并当场拆除，此后所有服务器操作都要先确认。
- **不要让用户在本地装 Flutter、不要让用户在本地编。**Windows 只走 GitHub
  Actions，用户下 Release 用。
- **公司的电脑不能私用。**用户白天在公司电脑上测过，但不要安排任何需要在
  公司电脑上装东西或跑构建的任务。
- **中转地址和口令不进公开仓库。**客户端默认值留空，用户自己填。
- 用户说中文；助手名 Edison；语音 Aria（已定，不用再问）。
- 用户正在准备 2027 四川省考，笔试 2026-12-05/06，CenShare 之余不要打扰备考。

## 待办清单（按优先级）

### 1. Windows Release exe 打不开（最高优）
现象：从 Release 下载 `CenShare-Windows.zip`，解压运行 `censhare.exe`，
没有任何窗口、任务管理器里没有进程、没有报错。Debug 模式
（`flutter run -d windows`）能正常打开。VC++ 2015-2022 Redistributable
x64 已装（14.44.35211），360 已排除，文件未被锁定（无解除锁定选项），
事件查看器里没有相关错误。本地编的 release exe 也打不开，
所以不是 GitHub 打包特有的问题，是 release 模式本身的问题。

已做的定位：2026-12-03 加了原生启动日志，runner 的 `main.cpp` /
`flutter_window.cpp` / `utils.{h,cpp}` 会把每一步写到
`%TEMP%\censhare-native-startup.log`；Dart 侧的启动日志在
`%TEMP%\censhare-startup.log`。让用户跑最新 Release 的 exe 后把
`%TEMP%\censhare-native-startup.log` 发回，看卡在哪一步，再针对性修。
相关文件：`windows/windows/runner/`（main.cpp、flutter_window.cpp、
win32_window.cpp、island_bridge.{h,cpp}、utils.{h,cpp}）。

### 2. 内嵌 Tailscale（设计要求，不打折扣）
目标：把 Tailscale 嵌进 App 里，传输优先级保持 局域网 > Tailscale > 中转兜底，
用户不用单独装 Tailscale。调研结论（2026-12-03，已有方案，未实施）：
统一用 userspace 模式——每个 App 进程内跑一个 Tailscale 节点（tsnet，
gVisor userspace 网络栈，不建 TUN、不要 root、不要 daemon），节点在
127.0.0.1 上开本地 HTTP 代理，传输层走 Tailscale 那一层时把发往对方
100.x:53317 的请求发给这个代理转发。这样可与 Pixel 上的谷歌 VPN 共存
（不占系统 VPN 位置）。认证两种：首次运行给登录 URL（浏览器授权一次，
state 持久化），或设置里填可复用的 auth key；节点挂了/没认证/代理不通时
Tailscale 那一层快速失败，自动降级到中转，不崩溃。
分平台路径：Windows 用 Go helper sidecar（tsnet 写个小 Go 程序，
GitHub Actions 里 windows-latest 自带 Go，编成 exe 打进 Release zip，
Dart 启动时拉起）；Android 用 tsnet 编成 c-shared .so（arm64），JNI 调用，
进程内跑节点；HarmonyOS 用社区项目 MeshArc（flypigJ/Tailscale-OHOS，
Tailscale 1.86.5 嵌进 HarmonyOS NEXT，OpenHarmony Go 工具链 star4277/ohos-go，
GOOS=openharmony，编 c-shared .so 再经 NAPI 桥给 ArkTS 用）。
**注意：鸿蒙不要复用 ClashBox，要直接内嵌，和安卓一个路子，一个软件搞定。**

### 3. HarmonyOS 签名与安装
现状：只编出未签名 HAP（`CenShare-1.0.0-unsigned.hap`，290,751 字节），
装不上 HarmonyOS 7 真机。用户有华为开发者账号，DevEco 自动签名文件
（.p12/.p7b/.cer/.csr）已发过一次，但助手侧签名失败（hap-sign-tool 报
keystore 密码不对，DevEco 加密的密码不是明文；hvigor 报签名材料目录缺失）。
下一步二选一：A）用户把整份 `C:\Users\willson\.ohos\config\material\`
文件夹发来，放到 `harmonyos/signing/material/` 再跑 hvigor 签名；
B）用户在 DevEco 里用已知密码重新生成签名，发新 .p12/.p7b + 密码
（走安全通道，不要放聊天里）。另外：当前 debug Profile（.p7b）里只有
2 个设备 UDID，nova 14 Pro 能装的前提是它的 UDID 在其中，否则要在
AppGallery Connect 里加 UDID 再重新签名。MatePad 无线调试地址
（2026-12-02 的，已过期）：192.168.43.27:39213，需重新获取。
HarmonyOS 的 GitHub Actions 构建还没开始（要签名材料做 Secrets，且
debug profile 只允许 2 个 UDID）。

### 4. 传输速度：中转慢，并行分块
实测中转约 3~5 Mbps（6.6 MB 约 11 秒，4.6 MB 约 8 秒）。慢的主因是
现在是一块一块串行发（1 MiB 一块，发完等回音再发下一块）。改进方向：
并行发块（多块并发上传），或加大块。局域网直连本身不慢，用户在家
同一 WiFi 下应优先走局域网直连。先让用户在家同一 WiFi 下复测直连速度，
再决定要不要做并行分块。

### 5. Windows 灵动岛 UI（已完成，待用户验收）
2026-12-03 已实现并推上 GitHub（commit 2c8b793f，Build Windows 成功）：
平时是屏幕边缘的小药丸（默认上边中间，绿点=中转已连），点一下打开完整窗口；
文件拖到药丸上展开设备列表，松开暂存，鼠标在设备上停 0.6 秒（蓝色进度条）
即发送；设置里可换四个位置（上/下/左/右中）与开关。实现没加插件，
用 runner 原生代码（`windows/runner/island_bridge.{h,cpp}`，
IDropTarget + RegisterDragDrop + SetWindowRgn 圆角裁剪），Dart 侧
`lib/native/window_bridge.dart`、`lib/ui/island.dart`。注意：用户本机是
VS2019，GitHub 构建用 VS2022，若用户那报 `island_bridge.cpp` 相关错误，
README（`windows/README.md`）里有降级办法。用户在家电脑上没有 Flutter，
所以只能用 Release 的 exe 验收——先修好待办 1 再验收灵动岛。

### 6. 其他收尾
- Android 状态显示：1.0.3 已修（`updateRelayStatus()` 直接读
  `RelayClient.isConnected` 实时值，不再只信可能错过初始事件的监听变量）。
  同款竞态 Windows 侧也修了（HomePage 初始化时先读 `relay.connected` 当前值）。
- 收到图片后触发媒体库扫描（Android 1.0.2+），相册里马上能看到。
- Web 客户端（`web/index.html`）的传输 ID 缺陷已修，未复测，作备用。
- Relay 的 transfer_token / CORS 补丁已部署且已同步到本地源码。
- 可选清理：删掉两个没用的 GitHub Secrets（见“安全要点”）；
  NPM 里 censhare 的 ssl_forced 还是 0（https 能用，http 不强制）。

## 传输协议速览

- 信令：JSON over WSS；文件：HTTPS 分块，1 MiB 一块，SHA-256 校验。
- 配对：6 位数字码，10 分钟有效；传输 Token：一次传输有效，15 分钟过期。
- Relay 帧格式（中转流）：`[u32BE index][u32BE len][bytes]`，EOF 帧
  index=0xFFFFFFFF len=0；Relay 只在首帧到达时才 flush 流头。
- 详见 [protocol/PROTOCOL.md](protocol/PROTOCOL.md)。
