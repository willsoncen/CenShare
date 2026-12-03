# CenShare 设计文档（MVP）

> 工作名：CenShare（待用户确认正式名）
> 语言：中文 UI
> 日期：2026-12-02（2026-12-02 晚更新：三层传输优先级）
> 状态：MVP 设计 + 三端骨架，**未部署到服务器，未签名，未发布**
> 中转批准状态：用户已批准中转放在 a1-01 上（2026-12-02），但**实际部署上线前必须在最终回复里再次确认部署细节（端口、域名/HTTPS、是否对外暴露），不得擅自上线**。本任务不连接、不部署 a1-01。

## 1. 用户要什么（一句话）

不要同步，不要文件夹自动同步。
一次发送流程：手机上选一个文件 → 分享 → 选一台目标设备 → 文件原样到达。
四台设备互相都能发：华为 nova 14 Pro、华为 MatePad（HarmonyOS 7）、Pixel 9 Pro（Android）、Windows 笔记本。
设备不一定在同一个局域网，也要能发。
文档、图片优先，原画质、不压缩。

## 2. 为什么现成方案不够

| 方案 | 为什么不直接用 |
|---|---|
| 华为分享 | 只在华为设备之间 |
| Quick Share（谷歌） | 只在 Android + Windows，且 Windows 需装客户端，鸿蒙没有 |
| LocalSend / 简传 | 局域网自动发现，不在同一局域网就发现不了；跨网要手动填 IP，不稳定 |
| PairDrop（浏览器） | 不进系统分享菜单，体验不是用户要的“分享→选设备” |
| Tailscale Taildrop | Pixel/Windows 有分享入口，但鸿蒙经 ClashBox 的 Tailscale 出站没有 Taildrop 界面；Tailscale 本身不管剪贴板/文件 UI |
| Syncthing / Nextcloud | 是同步/网盘，不是“发一次就到” |

结论：需要一个自己的、统一的应用 + 一个轻量中转/发现服务。

## 3. 总体架构：一个中心 + 三个客户端

```
nova 14 Pro (HarmonyOS 7, ArkTS) ──┐
MatePad (HarmonyOS 7, ArkTS) ───────┤
Pixel 9 Pro (Android, Kotlin) ──────┤  第1层：局域网直连（组播发现）
Windows 笔记本 (Flutter Windows) ──┘  第2层：Tailscale 直连（100.x，WireGuard）
                                        第3层：a1-01 中转（Relay，仅兜底）
CenShare Relay / Discovery Server（轻量，已批准放 a1-01，待最终确认后部署）
    - 不存文件，传完即删（除非以后用户明确要求“暂存”）
    - 只做：设备注册、在线列表、配对、打洞信令、直连失败时中转
```

### 3.0 三层传输优先级（本次更新的核心）

**局域网直连 > Tailscale 直连 > a1-01 中转**

| 优先级 | 方式 | 什么时候用 | 速度 / 隐私 |
|---|---|---|---|
| 1（最高） | **局域网直连** | 同一 WiFi / 同一局域网 | 最快，流量不出局域网，不走中转 |
| 2 | **Tailscale 直连** | 同一个 tailnet（100.x），不在同一局域网 | WireGuard 点对点直连，加密，不走中转；华为走 ClashBox Tailscale 出站，Pixel/Windows 走官方 Tailscale |
| 3（兜底） | **a1-01 中转** | 以上两种直连都不可用：不同网络、没有 Tailscale、NAT 打洞失败 | 经服务器转发，速度取决于服务器带宽；Relay 不落盘，只转发内存中的块 |

切换逻辑（发送方按顺序试，每步超时即降级，绝不跳级）：

1. 试局域网地址（`lan`）：`POST https://<对方局域网 IP>:53317/transfer`，超时 3 秒。
2. 试 Tailscale 地址（`tailscale`）：`POST https://<对方 100.x IP>:53317/transfer`，超时 3 秒。
3. 切 a1-01 中转：`POST https://<relay>/relay/<transferId>`，Relay 把块转发给接收方。
4. 任何一步成功即停，不再试下一层；三步都失败回 `timeout` / `device_offline`，提示用户检查网络/Tailscale。

UI 上要让用户看得到当前走的是哪一层：设备列表里每台设备旁显示 `局域网` / `Tailscale` / `中转` 标识，传输中显示 `直连中` / `经中转`，传完在本地历史里记一笔走了哪层。

### 3.1 发现机制（三种，互补）

| 发现方式 | 适用 | 怎么做 |
|---|---|---|
| **A. 局域网组播发现** | 同一局域网 | 每台设备启动时向组播地址 `224.0.0.167:53317`（UDP）发 JSON 公告（含设备名、设备 ID、局域网 IP、端口）；收到公告的设备回 `POST /api/localsend/v2/register` 式注册（本协议为 `register`，见 PROTOCOL.md）。组播 TTL=1，不出子网。AP 隔离、访客网络、不同 VLAN 会挡住组播，此时自动降级到 B/C。 |
| **B. Tailscale IP 发现** | 同一个 tailnet | 设备上报 `tailscale` 地址（100.x）。组播不走 WireGuard，所以 Tailscale 上**不依赖组播自动发现**，分两种：<br>（1）**自动**：若 Tailscale 的 IP 池把四台设备划到同一个 /24（例如 `100.64.0.0/24`，需在 Tailscale Admin 的 ACL `ipPool` 里配，见 PROTOCOL.md §4.5），则按局域网方式做子网内单播发现；<br>（2）**手动**：在应用里“添加设备”填对方 Tailscale IP + 端口（53317），保存为收藏设备，以后直接在列表里选。手动添加是跨网时的保底，必须实现。华为经 ClashBox Tailscale 出站时，ClashBox 本身已是 tailnet 节点，应用只需读 ClashBox 暴露的 Tailscale IP（或让用户在设置里填一次）。 |
| **C. Relay 注册发现** | 任意网络（兜底） | 设备用 WebSocket 长连到 a1-01 Relay，注册设备名 + 全部地址（局域网 + Tailscale + 公网观测 IP），Relay 推在线设备列表。即使 A、B 都失败，C 也能让双方互相看到、发起传输（传输本身再按 3.0 的顺序试直连，最后才中转）。Relay 注册是发现的兜底，不是传输的首选。 |

三者关系：A 最快但只在局域网内有效；B 在不同网络但同 tailnet 时有效，需手动或 IP 池；C 在任何网络都有效，但只解决“看到对方”，不决定“怎么传”。客户端必须同时跑 A + B + C，三路合并去重后显示一个设备列表。

### 3.2 分层（更新）

1. **网络层（打通）**：设备上报多个地址：局域网 IP、Tailscale IP（100.x，如有）、公网 IP（经 Relay 观测）。按 3.0 顺序试。
2. **信令层（发现）**：WebSocket 长连到 Relay（C）+ 局域网组播（A）+ Tailscale IP（B），三路合并。
3. **传输层（发文件）**：局域网直连 → Tailscale 直连 → Relay 中转流式转发，按 3.0 切换。
4. **应用层（分享）**：各平台注册为系统分享目标，点分享 → 选设备 → 发。

### 3.2 不做同步

- 没有文件夹监听，没有自动同步，没有后台常驻同步服务。
- 每次发送都是一次显式用户动作。
- 接收端每次都要点“接收”（可设“信任此设备后自动接收”，默认关）。

## 4. 关键决策（已定）

| 决策 | 决定 | 理由 |
|---|---|---|
| 跨网方案 | 三层优先级：局域网直连 > Tailscale 直连 > a1-01 中转；发现三路并行（局域网组播 + Tailscale IP + Relay 注册） | 设备不一定在同一局域网是常态；组播只在局域网内可靠，Tailscale 组播不可靠需手动/IP 池，Relay 只做发现兜底和中转兜底，不做首选 |
| 服务器 | 轻量 Relay，Node.js + TypeScript，Docker 一条命令跑在 a1-01（**用户已批准放 a1-01，但上线前必须再次确认部署细节，不得擅自上线；本任务不部署**） | a1-01 已有 Docker；Node 迭代快；无数据库，内存注册表，重启即清空 |
| 账号 | 无账号 | 用户不要注册；用设备配对码 |
| 配对 | 6 位数字配对码 + 二维码 | 发送方出码，接收方首次输入一次即信任；以后直接在列表里选 |
| 存储 | 不存文件 | Relay 只转发字节流，不落盘；传完即删；不留历史记录在服务器 |
| 传输 | 分块 + SHA-256 校验 + 断点续传（MVP 先做分块+校验，续传 Phase 2） | 大文件、图片、文档都要完整到达；原画质 |
| 加密 | 全程 TLS（WSS/HTTPS）；直连时用 Relay 签发的一次性 Token + 自签设备证书校验 | 防中间人、防陌生设备冒充 |
| 命名 | 设备名默认：nova14pro、MatePad、Pixel9Pro、Windows；用户可改 | 与用户现有设备名一致 |

## 5. 协议：CenShare Protocol v1

完整规范见 `protocol/PROTOCOL.md`。这里是摘要，三个客户端必须共用同一份。

### 5.1 传输

- 信令：`wss://<relay>/ws`，JSON 帧。
- 文件：`https://<peer-or-relay>/transfer`，分块 `multipart` / 流式 `POST`，块大小 1 MiB。
- 发现：Relay 内存注册表，不持久化。

### 5.2 设备注册（WebSocket）

客户端 → Relay：

```json
{
  "type": "register",
  "deviceId": "uuid-v4，首次生成后本地保存",
  "deviceName": "nova14pro",
  "platform": "harmonyos | android | windows",
  "model": "nova 14 Pro",
  "addresses": [
    {"kind": "lan", "ip": "192.168.1.23", "port": 53317},
    {"kind": "tailscale", "ip": "100.64.0.10", "port": 53317}
  ],
  "publicKeyFingerprint": "ed25519 指纹，可选 MVP 先留空",
  "version": "1.0.0"
}
```

Relay → 客户端：`{ "type": "device_list", "devices": [...] }`，只推在线设备。

### 5.3 发送流程（一次发送）

1. 发送方在分享菜单 / 应用内选文件 → 选目标设备。
2. 发送方 → Relay：`request_transfer`（含文件元数据：文件名、大小、SHA-256、MIME、块数）。
3. Relay → 接收方：`transfer_offer`，接收方弹“接收 / 拒绝”。
4. 接收方接受 → Relay 回 `transfer_accept`（含一次性 Token、建议直连地址）。
5. 发送方按三层顺序试直连（见 §3.0）：先局域网 `POST https://<对方局域网 IP>:53317/transfer?token=...`（3 秒超时），再 Tailscale `POST https://<对方 100.x IP>:53317/transfer?token=...`（3 秒超时），最后切 Relay 中转 `POST https://<relay>/relay/<transferId>`。任何一步成功即停。
6. 分块上传，接收方逐块校验，全部到齐后校验整文件 SHA-256，写盘到 `下载/CenShare/`，通知用户。
7. Relay 不存盘，中转时只转发内存中的块。

### 5.4 文件元数据

```json
{
  "transferId": "uuid",
  "fileName": "报告.pdf",
  "fileSize": 1234567,
  "mimeType": "application/pdf",
  "sha256": "…",
  "chunkSize": 1048576,
  "chunkCount": 2
}
```

### 5.5 安全

- 首次配对：6 位码，10 分钟有效，一次有效；配对后双方互存设备指纹。
- 每次传输：一次性 Token，15 分钟有效，只能用一次。
- Relay 不看文件内容（中转时只转发加密流），不留日志中的文件名以外的敏感信息。
- 拒绝陌生设备：未配对设备不能直接发，必须先配对。

## 6. 平台计划

### 6.1 Android（Pixel 9 Pro，优先做）

- 语言：Kotlin，Android SDK 26+（Android 8.0+），targetSdk 34。
- 分享入口：`ACTION_SEND` / `ACTION_SEND_MULTIPLE`，`intent-filter` 注册为分享目标，MIME `*/*`（文档、图片优先，也支持其他类型）。
- 主界面：设备列表（在线/离线）、发送历史（本地，不上传）、设置（设备名、接收目录）。
- 文件选择：系统文件选择器（SAF）+ 图库，不复制、不压缩。
- 传输：OkHttp + WebSocket（okhttp-ws），前台 Service + 通知保活，锁屏也能传完。
- 目录：`~/workspace/censhare/android/`，见该目录 README。

### 6.2 Windows（Flutter Windows）

- **选型：Flutter Windows，理由**：
  1. Dart 一套 UI + 协议客户端，开发最快，MVP 一周内可跑通；与 Android（Kotlin）协议完全一致，只是实现语言不同。
  2. `file_picker`、`window_manager`、`web_socket_channel` 生态成熟，拖拽、文件选择、托盘都好做。
  3. 以后如需把 Android 也迁到 Flutter，协议客户端（Dart）可直接复用；现在 Android 先做 Kotlin 是因为 Pixel 上分享菜单集成最原生。
  4. Tauri 更轻但要同时写 Rust + Web UI，MVP 成本更高；WinUI 3 最原生但只能跑 Windows，且分享菜单集成同样要原生扩展。Flutter 是 MVP 的折中。
- MVP 范围：应用内发送 + 拖拽文件到窗口发送 + 设备列表 + 托盘接收通知。
- **不在 MVP 内**：右键资源管理器“发送到 CenShare”（需注册表 + 原生 Shell 扩展，Phase 2 做）。
- 目录：`~/workspace/censhare/windows/`，见该目录 README。

### 6.3 HarmonyOS（nova 14 Pro / MatePad，HarmonyOS 7）

- 语言：ArkTS，API 12+（HarmonyOS NEXT 架构），HAP 包。
- 分享入口：`ShareExtensionAbility` / 系统分享面板（`ohos.app.ability`），声明支持文档、图片。
- 主界面：与 Android/Windows 一致的设备列表（中文）、发送、接收。
- 传输：ArkTS `socket` / `http` + WebSocket，与协议 v1 一致。
- **签署说明（重要，未经签署不可安装）**：
  - HAP 不能直接装到真机。必须用华为开发者账号申请签名证书（`.p12` + Profile），或用“小白调试助手”等社区签名工具自签，或通过 DevEco Studio 真机调试。
  - 本任务只提供骨架源码 + `module.json5` + 分享 Ability 声明，**不提供证书，不声称可直接安装**。
  - 需要用户下一步决定：是否提供华为开发者账号 / 是否接受自签安装流程。
  - 另：鸿蒙后台限制严格，锁屏后长传需用系统连续任务 + 通知保活，MVP 先保证前台传输稳定，后台续传 Phase 2。
- 目录：`~/workspace/censhare/harmonyos/`，见该目录 README。

### 6.4 Relay Server（用户已批准放 a1-01，但本任务不部署，上线前须再次确认）

- 位置：`~/workspace/censhare/server/`，只有代码 + `Dockerfile` + `docker-compose.yml`，**不连接 a1-01，不安装**。
- 技术：Node.js 20 + TypeScript，`ws` + `express`，无数据库。
- 部署（待最终确认后，须经用户确认以下细节才能上线）：镜像名与端口（拟 `censhare-relay:3000`）、是否经 Nginx Proxy Manager 反代 + HTTPS（拟是，域名待定）、是否对外暴露 3000 端口还是只走 Tailscale 内网访问、日志保留策略。未确认前不得 `docker run` 到 a1-01。
- 端口：3000（信令 + 中转），需放行；生产必须 HTTPS/WSS，不可裸 HTTP。
- 职责：见 §3.0——只做发现兜底（C）和中转兜底（第 3 层），不做首选传输。

## 7. 文件清单

```
~/workspace/censhare/
  DESIGN.md               # 本文件
  README.md               # 总 README（待补）
  protocol/
    PROTOCOL.md           # 完整协议 v1
  android/                # Kotlin Android 客户端
  windows/                # Flutter Windows 客户端
  harmonyos/              # ArkTS HarmonyOS 客户端骨架
  server/                 # Relay Server 代码（不部署）
```

## 8. 不在 MVP 内（Phase 2）

- 文件夹批量发送、断点续传、剪贴板同步（用户明确不要同步，剪贴板不在本次范围）
- 右键资源管理器集成（Windows）、HarmonyOS 后台长传保活优化
- 设备间语音/视频、历史云端备份
- 多人同时发送、群组

## 9. 需要用户下一步决定的事

1. **正式应用名**：CenShare 只是工作名，是否用这个名？还是另起一个？
2. **Relay 上线确认（已批准放 a1-01，但须再次确认才能上线）**：拟部署细节——Docker 镜像 `censhare-relay`、端口 3000、经 Nginx Proxy Manager 反代 + HTTPS（域名待定）、是否对外暴露 3000 还是只走 Tailscale 内网、日志只记设备名/时间/字节数。请用户确认以上细节后才可上线；本任务不部署。
3. **鸿蒙签名**：是否接受自签 HAP 安装流程，还是提供华为开发者账号走正式签名？
4. **接收策略**：默认每次接收都要点“接收”，还是信任设备后自动接收？
5. **Tailscale IP 池**：是否同意在 Tailscale Admin 里把四台设备划到同一个 /24（如 `100.64.0.0/24`），以便 Tailscale 上自动发现？不同意则只用手动填 100.x IP 的方式。
