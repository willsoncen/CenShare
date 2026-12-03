# CenShare Protocol v1

> 版本：1.0.0（MVP，2026-12-02 晚更新：三层优先级）
> 语言：中文 UI，协议字段为英文（便于跨平台）
> 传输：信令 WebSocket（WSS），文件 HTTPS
> 原则：无账号、无同步、不存文件、配对码配对、一次性 Token、SHA-256 校验
> **传输优先级：局域网直连 > Tailscale 直连 > a1-01 中转（兜底）**

完整设计见 `../DESIGN.md`。

## 1. 角色

- **Relay / Discovery Server**：轻量中转 + 发现，不存文件，不存历史。
  默认地址（部署后）：`wss://<relay-host>:3000/ws`，`https://<relay-host>:3000`
  本地开发：`ws://127.0.0.1:3000/ws`
- **Device（设备）**：nova14pro / MatePad / Pixel9Pro / Windows，任意两台互发。
- **Sender（发送方）**、**Receiver（接收方）**：一次传输中的角色，可互换。

## 2. 通用约定

- 所有 JSON 字段用 `camelCase`。
- 时间：Unix 毫秒 `timestampMs`。
- ID：`transferId`、`deviceId`、`pairingCode` 均为字符串；`deviceId` 为 UUID v4，首次生成后本地保存，不变。
- 块大小：`chunkSize = 1048576`（1 MiB），最后一块可小于此值。
- 文件大小限制：MVP 单文件 ≤ 2 GiB。
- 超时：每层直连尝试 3 秒，Relay 中转单块 30 秒，整传无硬性上限（大文件可分块慢慢传）。
- 传输优先级：**局域网直连 > Tailscale 直连 > a1-01 中转**。发送方必须按此顺序试，任何一步成功即停，不跳级。

## 2.1 发现机制（三路并行，合并去重）

| 方式 | 适用 | 机制 |
|---|---|---|
| A. 局域网组播 | 同一局域网 | 启动时向 `224.0.0.167:53317`（UDP）发 JSON 公告；收到者回 `register`。组播 TTL=1，不出子网；AP 隔离/访客网/不同 VLAN 会挡住，自动降级到 B/C。 |
| B. Tailscale IP | 同一 tailnet | 上报 `tailscale` 地址（100.x）。组播不走 WireGuard，故 Tailscale 上不依赖组播：① 自动——若 Tailscale IP 池把设备划到同一 /24（如 `100.64.0.0/24`，见 §4.5），按子网单播发现；② 手动——应用内“添加设备”填对方 Tailscale IP + 端口 53317，保存为收藏设备。手动是跨网保底，必须实现。 |
| C. Relay 注册 | 任意网络 | WebSocket 长连到 a1-01 Relay 注册（§4.1），Relay 推在线列表。C 只解决“看到对方”，不决定“怎么传”。 |

客户端启动时三路同时跑，合并去重后显示一个设备列表，每台设备标注来源：`局域网` / `Tailscale` / `中转`。

## 3. 设备

```json
{
  "deviceId": "550e8400-e29b-41d4-a716-446655440000",
  "deviceName": "nova14pro",
  "platform": "harmonyos",
  "model": "nova 14 Pro",
  "osVersion": "HarmonyOS 7",
  "appVersion": "1.0.0",
  "addresses": [
    {"kind": "lan", "ip": "192.168.1.23", "port": 53317},
    {"kind": "tailscale", "ip": "100.64.0.10", "port": 53317}
  ]
}
```

`platform` 枚举：`harmonyos | android | windows`
`kind` 枚举：`lan | tailscale | public`
默认设备名：`nova14pro`、`MatePad`、`Pixel9Pro`、`Windows`（用户可在设置里改）。

## 4. 信令（WebSocket，JSON 帧）

### 4.1 注册

客户端 → Relay：

```json
{"type":"register","device":{"deviceId":"…","deviceName":"Pixel9Pro","platform":"android","model":"Pixel 9 Pro","osVersion":"Android 16","appVersion":"1.0.0","addresses":[{"kind":"lan","ip":"192.168.1.42","port":53317}]},"timestampMs":1796212900000}
```

Relay → 客户端：

```json
{"type":"registered","deviceId":"…","relayTimeMs":1796212900100}
{"type":"device_list","devices":[ {"deviceId":"…","deviceName":"nova14pro","platform":"harmonyos","online":true,"lastSeenMs":1796212900000} ]}
```

Relay 只推在线设备；设备断开 30 秒后视为离线，从列表移除。

### 4.2 心跳

每 15 秒客户端发 `{"type":"ping","timestampMs":…}`，Relay 回 `{"type":"pong","timestampMs":…}`。

### 4.3 配对（首次，6 位码）

```
A（发送方）→ Relay: {"type":"pair_request","fromDeviceId":"…","toDeviceName":"nova14pro"}
Relay → B: {"type":"pair_offer","fromDeviceId":"…","fromDeviceName":"Pixel9Pro","code":"482917","expiresMs":600000}
B 输入 6 位码 → Relay: {"type":"pair_confirm","fromDeviceId":"…","toDeviceId":"…","code":"482917"}
Relay → A,B: {"type":"pair_result","ok":true,"pairedDeviceId":"…"}
```

配对后双方本地保存对方 `deviceId` + 指纹，以后直接发，无需再输码。
配对码 10 分钟有效，一次有效。

### 4.4 发送请求

发送方 → Relay：

```json
{
  "type":"request_transfer",
  "transferId":"uuid",
  "fromDeviceId":"…",
  "toDeviceId":"…",
  "file":{"fileName":"报告.pdf","fileSize":1234567,"mimeType":"application/pdf","sha256":"abc…","chunkSize":1048576,"chunkCount":2},
  "timestampMs":1796212900000
}
```

Relay → 接收方：

```json
{"type":"transfer_offer","transferId":"uuid","fromDeviceId":"…","fromDeviceName":"Pixel9Pro","file":{…同上…}}
```

接收方 → Relay：`{"type":"transfer_accept","transferId":"uuid","accepted":true}` 或 `accepted:false`。

Relay → 发送方：

```json
{"type":"transfer_accept","transferId":"uuid","accepted":true,"oneTimeToken":"tok_…","directAddresses":[{"kind":"lan","ip":"192.168.1.23","port":53317},{"kind":"tailscale","ip":"100.64.0.10","port":53317}],"relayUrl":"https://<relay>/relay/<transferId>"}
```

`oneTimeToken`：15 分钟有效，只能用一次。
`directAddresses`：接收方上报的地址，**必须按 `lan` → `tailscale` 顺序尝试**（局域网最快，Tailscale 次之），两层都 3 秒超时后才走 `relayUrl`。

### 4.5 Tailscale IP 池（可选，用于自动发现）

在 Tailscale Admin → Access Controls 里可配 IP 池，让新设备自动落到同一 /24（示例，需用户确认）：

```json
{
  "nodeAttrs": [
    {"target": ["autogroup:member"], "ipPool": ["100.64.0.0/24"]}
  ]
}
```

不配 IP 池时，Tailscale 地址可能分散在不同 /24，自动发现不可靠，必须用手动填 100.x IP 的方式。客户端不得假设 Tailscale 自动发现一定成功。

### 4.6 传输完成 / 取消

```json
{"type":"transfer_done","transferId":"uuid","sha256":"abc…","ok":true}
{"type":"transfer_cancel","transferId":"uuid","reason":"user_cancelled"}
```

## 5. 文件传输（HTTPS）——三层切换

发送方按以下顺序试，每步 3 秒超时即降级：

1. **局域网直连**：`POST https://<对方局域网 IP>:53317/transfer?...`
2. **Tailscale 直连**：`POST https://<对方 100.x IP>:53317/transfer?...`
3. **a1-01 中转**：`POST https://<relay>/relay/<transferId>?...`

### 5.1 直连（第 1、2 层，共用同一接口）

```
POST https://<receiver-ip>:53317/transfer?transferId=<uuid>&token=<oneTimeToken>&chunkIndex=0
Headers:
  Content-Type: application/octet-stream
  X-CenShare-Chunk-Index: 0
  X-CenShare-Chunk-Count: 2
  X-CenShare-File-Sha256: abc…
Body: 原始字节（1 MiB，不压缩，不加密再包一层——TLS 已加密）
Response: {"ok":true,"chunkIndex":0,"receivedBytes":1048576}
```

逐块发，`chunkIndex` 从 0 开始。接收方逐块写临时文件，全部到齐后校验整文件 SHA-256，通过后移动到 `下载/CenShare/<fileName>`，失败则删临时文件并回 `transfer_done.ok=false`。

### 5.2 Relay 中转（第 3 层，仅当 1、2 层都失败时）

```
POST https://<relay>/relay/<transferId>?token=<oneTimeToken>&chunkIndex=0
Headers: 同直连
Body: 同直连
```

Relay 不落盘，只把收到的块转发给接收方的已建立连接（WebSocket 通知 + HTTPS 拉取，或 Relay 保持接收方长连转发）。中转块同样逐块校验。

### 5.3 接收端目录

- Android：`Download/CenShare/`
- Windows：`%USERPROFILE%\Downloads\CenShare\`
- HarmonyOS：应用沙箱 `Download/CenShare/`（需用户授权下载目录权限；MVP 先写沙箱 + 提示用户用文件管理器查看）

文件名冲突：自动加后缀 `(1)`、`(2)`，不覆盖。

## 6. 安全

- 信令与文件全程 TLS（WSS/HTTPS），本地开发除外。
- 一次性 Token：15 分钟，一次有效，用完即废。
- 配对码：6 位数字，10 分钟，一次有效。
- 未配对设备不能直接发，必须先配对。
- Relay 不存文件、不存历史，内存注册表重启即清空；日志只记设备名、时间、字节数，不记文件名内容。
- 接收方每次都要点“接收”（默认）；“信任设备后自动接收”默认关，用户可在设置里开。

## 7. 错误码

| code | 含义 |
|---|---|
| `ok` | 成功 |
| `device_offline` | 目标设备不在线 |
| `not_paired` | 未配对，先配对 |
| `token_expired` | 一次性 Token 过期/已用 |
| `checksum_mismatch` | SHA-256 校验失败，重传该块 |
| `transfer_cancelled` | 对方取消 |
| `timeout` | 直连 3 秒超时，切中转 |

## 8. 版本协商

握手时带 `appVersion`。MVP 只认 `1.0.0`；以后大版本变化时 Relay 拒绝旧版并提示升级。
