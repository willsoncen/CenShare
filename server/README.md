# CenShare Relay / Discovery Server

轻量中转 + 发现服务（CenShare Protocol v1）。Node.js 20 + TypeScript，
`express` + `ws`，**无数据库、无文件存储**——内存注册表，重启即清空；
中转的字节只在内存里转发，永不落盘。

> **定位：第三层兜底。** 客户端传输优先级是
> **局域网直连 > Tailscale 直连（100.x）> 本服务器中转**。
> 本服务只做发现兜底（Relay 注册）和中转兜底，绝不是传输首选。

## 快速开始（本地）

```bash
cd ~/workspace/censhare/server
npm install
npm run dev          # 开发：tsx watch，改代码自动重启，端口 3000
# 或
npm run build && npm start
```

检查：

```bash
curl http://127.0.0.1:3000/health
# {"ok":true,"service":"censhare-relay","version":"1.0.0",...}
```

冒烟测试（需另开一个终端先跑起服务器，端口 3100）：

```bash
PORT=3100 npm run dev
# 另一个终端：
CEN_RELAY_WS=ws://127.0.0.1:3100/ws CEN_RELAY_HTTP=http://127.0.0.1:3100 npm run smoke
```

冒烟覆盖：注册 + `device_list`、6 位配对码配对、未配对拒绝（`not_paired`）、
`transfer_offer`/`transfer_accept`（一次性 Token + 直连地址排序 lan → tailscale）、
中转流式转发一整块并校验字节、传完后 Token 作废、ping/pong 心跳。

## Docker（本地验证）

```bash
docker build -t censhare-relay:latest .
docker run --rm -p 3000:3000 censhare-relay:latest
# 或
docker compose up --build
```

## 接口

### WebSocket 信令 `ws://<host>:3000/ws`（生产用 `wss://`）

| 客户端 → Relay | Relay → 客户端 |
|---|---|
| `register`（`{device, timestampMs}`） | `registered` + `device_list`（在线设备） |
| `ping`（每 15 秒） | `pong` |
| `pair_request`（`{fromDeviceId, toDeviceName\|toDeviceId}`） | `pair_offer`（给目标，含 6 位码）+ `pair_code`（给请求方显示） |
| `pair_confirm`（`{fromDeviceId, toDeviceId, code}`） | `pair_result`（双方，`ok` / `reason`） |
| `request_transfer`（`{transferId, fromDeviceId, toDeviceId, file}`） | `transfer_offer`（给接收方） |
| `transfer_accept`（`{transferId, accepted}`，接收方发） | `transfer_accept`（给发送方，含 `oneTimeToken`、`directAddresses`（lan → tailscale 顺序）、`relayUrl`） |
| `transfer_done` / `transfer_cancel` | 转发给对方 |

规则：

- 只认 `appVersion: "1.0.0"`，否则回 `version_unsupported`。
- 30 秒收不到任何消息视为离线，从列表移除并广播新 `device_list`。
- 未配对设备发 `request_transfer` 回 `not_paired`；目标离线回 `device_offline`。
- 配对码 6 位数字、10 分钟、一次有效；确认时无论对错都消耗掉，错了要重新 `pair_request`。
- `pair_code` 是相对 PROTOCOL.md 的小补充：协议只定义了给目标的 `pair_offer`，
  请求方也需要拿到码来显示，所以 Relay 同时给请求方发 `pair_code`。

### HTTP 中转（第 3 层，仅当直连两层都失败时）

```
POST https://<relay>/relay/<transferId>?token=<oneTimeToken>&chunkIndex=0
  Content-Type: application/octet-stream，Body 为原始块字节（1 MiB）
  → {"ok":true,"chunkIndex":0,"receivedBytes":1048576,"forwarded":true}

GET https://<relay>/relay/<transferId>/stream?token=<oneTimeToken>
  接收方长连拉流；每块为一帧：
    [uint32BE chunkIndex][uint32BE length][原始字节]
  chunkIndex 为 0xFFFFFFFF 且 length 为 0 的帧 = 流结束（传完/取消/过期）。
```

- 一次性 Token：绑定一个 `transferId`，15 分钟有效，传完/取消/过期即作废。
  （“一次”指一次传输，不是每块一个 Token——否则多块文件无法传输。）
- 接收方还没拉流时，块最多在内存里排队 4 块（4 MiB）；排满后发送方收到
  HTTP 503 `receiver_not_ready`，重试该块。
- 块长度必须与元数据完全一致（最后一块除外），否则 400 `invalid_chunk`。

### HTTP 其他

- `GET /health` — 存活 + 在线设备数 + 中转统计。
- `GET /api/devices` — 在线设备列表（与 `device_list` 同形）。
- `GET /` — 服务信息。

## 配置（`.env`，见 `.env.example`）

| 变量 | 默认 | 说明 |
|---|---|---|
| `PORT` / `HOST` | `3000` / `0.0.0.0` | 监听 |
| `RELAY_PUBLIC_URL` | `http://localhost:3000` | 生成 `relayUrl` 用的公开地址；**生产必须设为 HTTPS 域名** |
| `LOG_LEVEL` | `info` | `debug` / `info` / `warn` / `error` |
| `DEVICE_TIMEOUT_MS` | `30000` | 离线判定 |
| `TOKEN_TTL_MS` | `900000` | Token 15 分钟 |
| `PAIR_CODE_TTL_MS` | `600000` | 配对码 10 分钟 |

## 隐私 / 安全

- 不存文件、不存历史；注册表和传输会话全在内存里，重启清空。
- 日志只记设备名、时间、字节数；**不记文件名、不记 Token、不记配对码**。
- 生产必须经 HTTPS/WSS 访问，不可裸 HTTP（见下）。

## 部署到 a1-01（待用户再次确认后才能执行，本任务不部署）

拟定方案（**未执行，等确认**）：

```bash
# 在 a1-01 上（经用户确认后）：
docker build -t censhare-relay:latest .
docker run -d --name censhare-relay --restart unless-stopped \
  -p 127.0.0.1:3000:3000 \
  -e RELAY_PUBLIC_URL=https://<待定域名> \
  censhare-relay:latest
```

- **Nginx Proxy Manager + HTTPS**：拟在 NPM 里建一个 Proxy Host，
  域名 → `http://127.0.0.1:3000`，申请 Let's Encrypt 证书，强制 HTTPS，
  并把 WebSocket 支持打开（NPM 默认支持 `Upgrade` 头；需确认 `wss://域名/ws` 能连通）。
  3000 端口**不直接对外暴露**（只绑 `127.0.0.1`，走 NPM 反代）。
- 也可以 `docker compose up -d`（仓库里已有 `docker-compose.yml`），效果等价。

### 上线前必须由用户确认的清单

- [ ] **域名**：用哪个域名指向 a1-01（如 `censhare.<域名>`）？目前待定，`RELAY_PUBLIC_URL` 无法最终确定。
- [ ] **HTTPS**：确认经 Nginx Proxy Manager 反代 + Let's Encrypt 证书，强制 HTTPS/WSS。
- [ ] **端口暴露**：3000 只绑 `127.0.0.1` 走 NPM 反代，还是直接对外暴露 3000？拟只走 NPM，不直接暴露。
- [ ] **Tailscale-only 还是公网可达**：Relay 是否只允许 tailnet 内访问（更私密，但外出无 Tailscale 时不可用），还是公网可达（任意网络都能中转）？拟公网可达（经 NPM + HTTPS），待确认。
- [ ] **日志保留**：日志只记设备名/时间/字节数；保留多久、是否轮转（拟 Docker 默认 json-file + 轮转，待确认具体天数/大小）。
- [ ] **镜像名与容器名**：拟 `censhare-relay:latest` / `censhare-relay`，确认无冲突。
- [ ] **正式应用名**：CenShare 只是工作名，是否沿用？（影响域名与镜像名以外的文案，不影响本次部署。）

以上任何一项未确认前，**不得**在 a1-01 上 `docker run` / `docker compose up`。

## 目录结构

```
server/
  package.json / tsconfig.json / Dockerfile / docker-compose.yml / .env.example
  src/
    index.ts    # 入口：Express + WebSocket 信令路由 + HTTP 中转路由
    registry.ts # 内存设备注册表、心跳/离线、配对码
    relay.ts    # 传输会话、一次性 Token、内存中转流式转发
    types.ts    # 协议类型与常量
    logger.ts   # JSON 日志（只记设备名/时间/字节数）
  scripts/
    smoke-test.mjs  # 本地冒烟测试
```
