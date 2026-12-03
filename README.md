# CenShare

一次发送、原样到达的文件分享：手机上选一个文件 → 分享 → 选一台目标设备 →
文件原样到达。**不要同步，不要文件夹自动同步。**

- 设备：华为 nova 14 Pro、华为 MatePad（HarmonyOS 7）、Pixel 9 Pro（Android）、
  Windows 笔记本，四台互相都能发。
- 文档、图片优先，原画质、不压缩。
- 设备不一定在同一个局域网，也要能发。

## 三层传输优先级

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

## 仓库布局

```
censhare/
  DESIGN.md               # 总体设计（含三层优先级、平台计划）
  README.md               # 本文件
  protocol/
    PROTOCOL.md           # CenShare Protocol v1（信令 + 传输 + 安全）
  server/                 # Relay / Discovery Server（Node.js 20 + TypeScript）
  android/                # Pixel 9 Pro 客户端（Kotlin，MVP 已实现，未在真机测试）
  windows/                # Windows 客户端（Flutter，MVP 骨架，未在真实 Windows 编译/测试）
  harmonyos/              # 鸿蒙客户端（ArkTS 骨架，未真机测试、未签名）
```

## 各端构建

### Relay Server（已完成 MVP，可本地跑，未部署）

```bash
cd server
npm install
npm run dev              # http://127.0.0.1:3000/health
npm run smoke            # 冒烟测试（需服务器跑在 3100 端口，见 server/README.md）
docker compose up --build  # 或 Docker 方式
```

部署到 a1-01 **必须经用户再次确认部署细节后才能执行**（域名/HTTPS、
端口是否对外暴露、日志保留等），确认清单见 [server/README.md](server/README.md)。
本仓库只有代码，不连接、不部署 a1-01。

### Android（Pixel 9 Pro，优先做）

Kotlin，`ACTION_SEND` 分享入口，OkHttp + WebSocket，三层传输 + 三路发现 +
配对 + 分块传输均已实现（见 `android/README.md`）。**未在真机上测试过**，
首次使用前必须在 Android Studio 里编译通过，并在 Pixel 9 Pro 上实测全流程。

### Windows（Flutter Windows）

应用内发送 + 拖拽发送 + 设备列表 + 托盘接收通知，MVP 骨架已实现
（见 `windows/README.md`）。**未在真实 Windows 上编译/测试。**

### HarmonyOS（nova 14 Pro / MatePad）

ArkTS，`ShareExtensionAbility` 分享入口，骨架已实现（见 `harmonyos/README.md`）。
**未在真机上测试，未签名，不可直接安装**；HAP 需签名才能装真机，
证书方案待用户决定（正式签名 / 自签）。

## 安全要点

- 无账号；首次配对用 6 位数字码（10 分钟、一次有效）。
- 每次传输用一次性 Token（15 分钟、一次传输有效）。
- Relay 不存文件、不存历史，内存注册表重启即清空；日志只记设备名、时间、字节数。
- 全程 TLS（WSS/HTTPS），生产不可裸 HTTP；分块 + SHA-256 校验。

## 还没做的事

- 三个客户端均未在真机/真实系统上编译、安装、实测全流程（Android 需 Android Studio
  编译 + Pixel 9 Pro 实测；Windows 需真实 Windows 编译；鸿蒙需签名 + 真机调试）。
- Relay 未部署到 a1-01（待用户确认部署清单）；Dockerfile 未在有 Docker 的机器上验证构建。
- 断点续传、文件夹批量发送、剪贴板同步（Phase 2；剪贴板用户明确不要同步）。
- Windows 右键资源管理器集成、鸿蒙后台长传保活优化（Phase 2）。
- 正式应用名待定（CenShare 只是工作名）。
- Tailscale IP 池（同一 /24 自动发现）待用户确认是否配置。
