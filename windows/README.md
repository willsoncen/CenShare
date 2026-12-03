# CenShare — Windows 客户端（Flutter）

> 工作名：CenShare（待用户确认正式名）
> 中文 UI · CenShare Protocol v1 · 状态：**MVP 骨架，未在真实 Windows 上编译/测试**
>
> 设计见 `../DESIGN.md`，协议见 `../protocol/PROTOCOL.md`。

## 这是什么

Windows 笔记本上的 CenShare 客户端：一次发送流程——应用内选文件（或把文件拖到窗口上）→ 选一台目标设备 → 文件原样到达（不压缩、原画质）。与华为 nova 14 Pro / MatePad（HarmonyOS 7）、Pixel 9 Pro（Android）互相发送。

**三层传输优先级（必须按顺序，任何一步成功即停，绝不跳级）：**

| 优先级 | 方式 | 什么时候用 | UI 标识 |
|---|---|---|---|
| 1（最高） | 局域网直连 | 同一 WiFi / 同一局域网 | `局域网` |
| 2 | Tailscale 直连 | 同一个 tailnet（100.x），不在同一局域网 | `Tailscale` |
| 3（兜底） | a1-01 中转 | 以上两种直连都不可用 | `中转` |

发现也是三路并行、合并去重：局域网组播（`224.0.0.167:53317` UDP）+ Tailscale IP（手动添加 100.x 为保底）+ Relay WebSocket 注册。设备列表里每台设备旁显示层级标识，传输中显示当前层级与进度，传完在本地历史里记一笔走了哪层。

## 浮岛（Dynamic Island，默认主界面）

启动后默认不是大窗口，而是一个贴在屏幕边缘的小胶囊（默认上边中间）：

- **平时**：胶囊显示 `CenShare · N 台设备`，圆点绿色表示中转已连接、灰色表示未连。点一下胶囊打开完整窗口。
- **拖文件**：把文件从资源管理器拖到胶囊（或屏幕边缘）上，胶囊展开成设备列表；松开鼠标，文件暂存到浮岛上。
- **悬停发送**：鼠标在一台设备上停满 0.6 秒（有蓝色进度条提示），文件就发过去，不用再点一下。误碰不会发：鼠标移开就取消。多文件一次拖多个，会按顺序挨个发。
- **状态**：发送中 / 成功 / 失败 / 收到文件都在胶囊上显示（失败后文件还在，可再悬停一台设备重试）。
- **位置**：设置 → 浮岛，可选上边 / 下边 / 左边 / 右边中间，实时生效；也可以关掉浮岛，下次启动直接进完整窗口。
- **完整窗口**：原来的设备 / 历史 / 设置三标签页都在，设备页有“收起为浮岛”按钮。需要弹框的事件（接收确认、配对码）会自动切回完整窗口再弹。

实现方式（没有引入任何插件）：`windows/runner/island_bridge.{h,cpp}` 用纯 Win32/COM 实现——`IDropTarget` + `RegisterDragDrop` 检测文件拖拽（拖入/拖走/松开）、`SetWindowPos` + `SetWindowLongPtr` + `SetWindowRgn` 实现无边框置顶胶囊窗口和四边定位，`flutter::MethodChannel`（`censhare/island`）和 Dart 通信。Dart 侧是 `lib/native/window_bridge.dart` + `lib/ui/island.dart`，`lib/main.dart` 的 `_Shell` 常驻处理配对/接收/发送事件（两种模式下都能接），发送复用 `TransferManager.sendFile`，传输逻辑没动。

**如果原生桥编不过**（正常不应该，用的都是 VS2019 自带的老 API）：删掉 `windows/runner/island_bridge.h`、`island_bridge.cpp`，从 `windows/runner/CMakeLists.txt` 里删掉 `"island_bridge.cpp"` 这一行，从 `windows/runner/flutter_window.{h,cpp}` 里删掉 `island_` 相关代码，并把 `windows/runner/main.cpp` 的初始窗口改回 `Point origin(10, 10); Size size(1280, 720);`。Dart 侧的调用会返回 false（不崩溃），浮岛变成大窗口里的一个小条，点它能打开完整窗口，拖拽功能不可用，其他功能正常。

## 为什么选 Flutter Windows（选型理由，见 DESIGN.md §6.2）

1. Dart 一套 UI + 协议客户端，开发最快，MVP 一周内可跑通；与 Android（Kotlin）协议完全一致，只是实现语言不同。
2. `file_picker`、`window_manager`、`web_socket_channel` 生态成熟，拖拽、文件选择、窗口管理都好做。
3. 以后如需把 Android 也迁到 Flutter，协议客户端（Dart）可直接复用。
4. Tauri 更轻但要同时写 Rust + Web UI，MVP 成本更高；WinUI 3 最原生但只能跑 Windows，且分享菜单集成同样要原生扩展。Flutter 是 MVP 的折中。

## 目录结构

```
windows/
  pubspec.yaml                  # 依赖：file_picker / window_manager /
                                #   web_socket_channel / crypto /
                                #   shared_preferences / desktop_drop
  analysis_options.yaml
  lib/
    main.dart                   # 入口：窗口初始化，按顺序启动各服务
    models/device.dart          # 设备、地址、三层层级、文件元数据、UUID v4
    relay_client.dart           # Relay 信令：WSS 注册、心跳、设备列表、
                                #   配对、发送请求（协议 §4）
    protocol/
      discovery.dart            # 发现 A+B：局域网组播 + Tailscale 手动添加，
                                #   三路合并去重
      pairing.dart              # 配对：6 位码格式校验、过期判断
      transfer_manager.dart     # 发送方：三层顺序尝试，1 MiB 分块 + SHA-256
      receive_server.dart       # 接收方：监听 53317，收块、校验、落盘到
                                #   下载/CenShare/
    services/
      settings_service.dart     # 设备 ID/设备名/Relay 地址/信任设备/
                                #   手动添加设备（本机持久化）
      history_service.dart      # 本地传输历史（本机 JSON，不上传）
    ui/home_page.dart           # 中文 UI：设备 / 历史 / 设置三页，
                                #   拖拽发送、接收确认、配对输入、手动添加设备
  windows/
    CMakeLists.txt              # 顶层 CMake（标准 flutter create 模板）
    runner/                     # Win32 runner：main.cpp / flutter_window /
                                #   win32_window / utils / Runner.rc
```

## 如何构建（Windows 11）

前置：Windows 11、[Flutter SDK](https://docs.flutter.dev/get-started/install/windows)（stable，≥3.22）、Visual Studio 2022（含 **Desktop development with C++** 工作负载，含 Windows 10/11 SDK）、Git。

```powershell
cd ~/workspace/censhare/windows   # 把 censhare 目录拷到 Windows 机器上
flutter pub get
flutter analyze
flutter run -d windows            # 调试运行
flutter build windows --release   # 发布构建
```

构建产物在 `build\windows\x64\runner\Release\censhare.exe`，连同同目录的 `flutter_windows.dll`、`data\` 一起分发（直接拷整个 `Release\` 文件夹即可，不用安装）。

> `windows/flutter/` 目录（`flutter/CMakeLists.txt`、`generated_plugin_registrant.cc` 等）由 Flutter 工具在 `flutter pub get` / 首次构建时自动生成，本仓库不提交；若 runner 文件与本地 Flutter 版本对不上，在本目录跑一次 `flutter create . --platforms=windows --project-name censhare` 重新生成 runner，再把 `lib/` 拷回来即可。

## 如何运行

1. 首次启动：应用在后台做三件事——向局域网组播发公告、监听 53317 端口收文件、连 Relay（默认 `wss://relay.example.com/ws`，公网中转，2026-12-02 已上线）。
2. 发送：点「选择文件」（或把文件拖到窗口上）→ 在设备列表点一台设备的「发送」。
3. 接收：对方发来文件时弹「接收 / 拒绝」；点接收后文件落到 `%USERPROFILE%\Downloads\`（下载根目录），文件名冲突自动加 `(1)`、`(2)`。
4. 首次发送给一台设备需要先配对：由对方发起配对，你在弹出的对话框输入对方显示的 6 位配对码（10 分钟有效）；配对后双方互存信任，以后直接发送。
5. 跨网（不在同一局域网、没有 Relay 时）：在「设置」页手动添加对方设备——填对方 Tailscale IP（100.x）+ 端口 53317，保存后直接出现在设备列表，走 Tailscale 直连。

## 权限 / 防火墙（重要）

- **必须放行入站 TCP 53317**：直连接收要监听本机 53317 端口。首次启动时 Windows 防火墙会弹提示，点「允许访问」；或手动放行：
  ```powershell
  # 以管理员身份运行 PowerShell
  New-NetFirewallRule -DisplayName "CenShare" -Direction Inbound `
    -Protocol TCP -LocalPort 53317 -Action Allow -Profile Private
  ```
  只在「专用」网络放行即可；公用网络建议保持拦截，走 Tailscale 或中转。
- **组播发现**：局域网发现用 UDP 组播 `224.0.0.167:53317`，TTL=1 不出子网。AP 隔离、访客网络、不同 VLAN 会挡住组播，此时自动降级到 Tailscale 手动添加或 Relay 发现。
- **Relay 地址**：公网中转已上线：`https://relay.example.com`（NPM + HTTPS），WSS 信令默认 `wss://relay.example.com/ws`，Tailscale 内网地址 `http://100.67.229.47:3000` 仍可作备用（设置页可改）。Relay 未连接时，标题栏显示「中转：未连接」，局域网与 Tailscale 直连不受影响。
- **中转接收拉取未实现（重要）**：Windows 发文件走中转已实现，但**收文件走中转还没做**——接收服务只接直连两层（局域网 / Tailscale）。Pixel → Windows 跨网（直连都失败）时对方会一直等不到文件，这是已知缺口，不是网络问题。先在同一局域网下测 Pixel ↔ Windows（走直连），中转接收是 Phase 1.1 待办。
- **Tailscale**：Windows 上装官方 Tailscale 客户端并加入同一 tailnet，即可用 100.x 直连；Tailscale 上组播不可靠，跨网发现靠手动添加或 Relay。

## 已知与协议的差异（诚实说明）

- **直连目前是 HTTP，不是 HTTPS**：协议 §5.1 要求直连走 HTTPS + 自签设备证书；MVP 先用 HTTP（局域网 / WireGuard 隧道内本身已隔离），一次性 Token 仍按协议校验。直连 TLS（自签证书）是 Phase 1.1 待办，见下。
- **中转接收拉取未实现**：第 3 层发送（POST 到 Relay）已实现；Relay 中转时接收方由 Relay 经 WebSocket 通知后主动拉取的逻辑是 Phase 1.1 待办（需 Relay 先上线，见 `../server/`）。

## 未在 MVP 内（Phase 2，见 DESIGN.md §8）

- 右键资源管理器「发送到 CenShare」（需注册表 + 原生 Shell 扩展）
- 断点续传（MVP 只有分块 + SHA-256 校验，失败整传重发）
- 托盘常驻与自动接收（目前接收要前台弹确认；信任设备自动接收可在设置里开，但仍需应用在前台运行）
- 直连 TLS（自签设备证书）、中转接收拉取（Phase 1.1）
- 文件夹批量发送、剪贴板同步（用户明确不要同步）

## 未测试声明

**本骨架未在真实 Windows 上编译或运行。** 开发机是 Linux 云 VM，无 Flutter/Dart 工具链、无 Windows 环境：`flutter pub get` / `flutter analyze` / `flutter build windows` 均未跑过。代码按 CenShare Protocol v1 与 Flutter 3.22+ API 手写，需在 Windows 11 真机上按上面步骤构建验证，重点验证：依赖版本解析、Win32 runner 编译、53317 端口监听与防火墙放行、局域网组播发现、三层切换。
