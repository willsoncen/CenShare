# CenShare 网页版（临时客户端）

不用安装，浏览器打开就能和 Pixel 互传文件。走中转，文件原样传输，不压缩，
中转不存文件。

## 文件

- `index.html` — 单文件客户端（HTML + CSS + JS，无构建步骤），默认中转
  `wss://censhare.arm.202237.xyz/ws` / `https://censhare.arm.202237.xyz`。

## 在工作电脑上打开（二选一）

**A. 直接双击打开（最快）：** 下载 `index.html`，双击用 Chrome/Edge 打开
（`file://` 也能用，WSS + SHA-256 都正常）。

**B. 本地起个静态服务：** `python3 -m http.server` 后打开
`http://localhost:8000/index.html`。

**C. 挂到服务器上（推荐长期用，需部署）：** 把 `index.html` 放到任一 HTTPS
静态托管（如 a1-01 的 homepage/NPM 静态站、GitHub Pages），用 HTTPS 打开。
注意：本页必须经 HTTPS（或 localhost / file://）打开，`crypto.subtle`
才可用；已内置纯 JS SHA-256 兜底，万一不可用也能算校验值。

## 使用步骤

1. 设备名默认 `Work-PC`（可改），点“连接”，看到“已连接中转”。
2. Pixel 上的 CenShare 也要打开并显示“已连接中转”，这里才会出现 Pixel9Pro。
3. 第一次互发要点“配对”：网页上点配对后会显示 6 位码，Pixel 上点确认
   （或按 Pixel 提示输入码），配对成功后以后直接发。
4. “发给”里选 Pixel9Pro，拖文件进来或点选文件，等 Pixel 点“接收”，
   自动走中转上传，进度条可见。
5. Pixel 发文件过来时，本页会弹窗，点“接收”后自动下载到浏览器下载目录。

## 重要：中转补丁没部署前，文件传不过去

2026-12-03 实测确认了中转的两个缺口（见 `../server/RELAY_WEB_PATCH.patch`）：

1. **CORS**：浏览器发跨域请求会先做 OPTIONS 预检，中转目前不回
   `Access-Control-Allow-Origin`（实测只回 `Allow: POST`），浏览器直接拦截。
2. **接收方令牌**：中转收到 `transfer_accept` 后只把一次性 Token 发给发送方，
   接收方拿不到 Token，打不开下载流；块在内存里最多排 4 块就 503 卡死。
   当前没有任何客户端消费过这条下载流。

补丁（`RELAY_WEB_PATCH.patch`，只改 `server/src/index.ts` 两处：加 CORS
中间件 + 接受时同时给接收方发 `transfer_token`）已在本地验证通过
（`patch` 干净应用 + `tsc` 通过 + 补丁版中转全流程测试通过），但**未部署
到 a1-01**。部署需用户批准，按补丁文件头的步骤走。

补丁部署前，网页版只能做到：连接、注册、看到 Pixel、配对、发请求；
对方一点“接收”，发送会卡在“对方还没接上中转流”重试，最终失败。
本页在这种情况下会明确报错，不会静默卡住。

## 已知限制

- 网页版只走中转，不走直连：浏览器无法向对方 53317 端口直连（对方接收
  服务无 CORS 头；HTTPS 页面还会拦 mixed-content 的 http 直连）。
- 收文件走中转需要补丁里的 `transfer_token`（见上）。
- 配对关系存在中转内存里，中转重启后要重新配对。
- 单文件 ≤ 2 GB，1 MiB 分块，SHA-256 校验。
