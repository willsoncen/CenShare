# CenShare Relay — a1-01 部署记录 (2026-12-02)

状态：已部署并验证，未对外暴露，需用户完成 Tailscale 批准后才可经 Tailscale 访问。

## 服务器
- 主机：a1-01，161.33.36.142，ubuntu
- 代码：`~/censhare-relay/`（从 `~/workspace/censhare/server/` 复制，排除了 node_modules/dist）
- 镜像：`censhare-relay:latest`（本地 Docker 构建成功）
- 容器：`censhare-relay`，`--restart unless-stopped`
- 端口：`-p 127.0.0.1:3000:3000` —— **只绑 loopback，公网 161.33.36.142:3000 不通（已验证 curl 返回 000）**
- 环境：`RELAY_PUBLIC_URL=http://127.0.0.1:3000`（Tailscale 加入后改为 `http://<100.x>:3000`，需重启容器）
- 健康检查：`curl http://127.0.0.1:3000/health` →
  `{"ok":true,"service":"censhare-relay","version":"1.0.0","onlineDevices":0}`
- 本地构建验证：`npm run build` 通过；冒烟测试 18/18 通过（PORT=3100）

## 未做的事
- 未配置 Nginx Proxy Manager，未配域名/HTTPS（用户未提供域名）
- 未部署 PairDrop 或其他服务
- 未改动服务器上已有的其他容器

## Tailscale（待用户操作）
- a1-01 已装 Tailscale 1.104.7，当前 Logged out，未加入任何 tailnet
- 最新登录链接（2026-12-02 12:51 UTC 生成，`sudo tailscale up --hostname=a1-01`）：
  `https://login.tailscale.com/a/g7f66063c79deb653`
- 用户打开链接批准后，执行 `sudo tailscale status` / `sudo tailscale ip` 确认 100.x 地址，
  再把容器环境变量改为 `RELAY_PUBLIC_URL=http://<100.x>:3000` 并重启容器，
  然后在服务器上验证 `curl http://<100.x>:3000/health`。

## Tailscale IP 池（同一 /24，便于自动发现）
在 Tailscale Admin → Access Controls 里添加（需用户在后台操作）：

```json
{
  "nodeAttrs": [
    {"target": ["autogroup:member"], "ipPool": ["100.64.0.0/24"]}
  ]
}
```

保存后，把四台设备从 tailnet 移除再重新加入（或等其重新获取地址），
使 nova14pro / MatePad / Pixel9Pro / Windows 都落在 100.64.0.0/24 内。
不同意或不做这一步也可以，客户端可用手动填 100.x + 53317 的方式添加收藏设备。

## 客户端下一步
- App 名：CenShare（已确认）
- 接收策略：默认手动点“接收”（已确认，自动接收为 Phase 2）
- 鸿蒙签名：先用 DevEco Studio 调试签名在真机测试；正式华为开发者账号签名以后再定
