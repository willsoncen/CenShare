# CenShare Android — Pixel 9 Pro 测试清单

> APK：`app-debug.apk`（见仓库根目录说明，debug 版，未签名发布版，仅供测试）
> 默认中转：`https://censhare.arm.202237.xyz`（公网，NPM + HTTPS）
> 备用中转（Tailscale 内网）：`http://100.67.229.47:3000`
> **Pixel 不进 Tailscale**：Google VPN 一直开着，和 Tailscale 冲突（二者同占 Android 的 VPN 位）。
> Pixel 走：局域网直连（同一 WiFi 时）→ 公网中转。鸿蒙 / Windows 可走 Tailscale 直连。

## 0. 安装（手动安装，不用无线调试）

1. 把 `app-debug.apk` 传到 Pixel 上（微信文件传输 / 数据线 / 邮件都行）。
2. 在 Pixel 上点开 APK → 允许“安装未知应用” → 安装。
3. 打开 CenShare，允许通知权限（传输进度用）。
4. 打开 **设置**，确认：
   - 设备名：`Pixel9Pro`（默认就是）
   - 中转 WSS 地址：`wss://censhare.arm.202237.xyz/ws`（默认已填好，不用改）
   - 中转 HTTPS 地址：`https://censhare.arm.202237.xyz`（默认已填好，不用改）
   - 我的 Tailscale IP：留空（Pixel 不进 Tailscale）
5. 回主界面，看顶部中转状态是不是 **已连接中转**。
   - 如果显示“未连接中转”，先在 Pixel 浏览器打开
     `https://censhare.arm.202237.xyz/health`，应返回
     `{"ok":true,"service":"censhare-relay",...}`。
     浏览器能打开但 App 显示未连接 → 把 App 里的报错原样发回来。

## 1. 测公网中转是否通（先做这个）

1. Pixel 不连家里 WiFi，用流量（或连一个和电脑/平板不同的 WiFi）。
2. 打开 CenShare，主界面应显示 **已连接中转**。
3. 在浏览器里打开 `https://censhare.arm.202237.xyz/health`，确认能返回 ok。

## 2. 测分享发送（Pixel → 另一台设备）

前置：另一台设备（Windows 或 MatePad）上也装好 CenShare 并打开，
两台都在主界面，且都显示在线。

1. 在 Pixel 相册里选一张照片 → **分享** → 找到 **CenShare** → 点一台目标设备。
2. 目标设备上应弹出“接收 / 拒绝”，点 **接收**。
3. Pixel 上应显示传输进度，传完后目标设备 `下载/CenShare/` 里应有这张照片，
   **原画质、不压缩**（对比一下文件大小，和原图一致）。
4. 历史里应记一笔，标注走了哪一层（局域网 / Tailscale / 中转）。

## 3. 测局域网直连（同一 WiFi 时）

1. Pixel 和目标设备连同一个 WiFi。
2. 按第 2 步再发一张照片。
3. 历史里这一笔应标注 **局域网**（而不是“中转”），速度应明显比中转快。

## 4. 测接收（另一台 → Pixel）

1. 在另一台设备上选一个文件发给 Pixel9Pro。
2. Pixel 上应弹出接收提示，点 **接收**。
3. 文件应出现在 Pixel 的 `下载/CenShare/` 里，打开能正常看。

## 5. 测配对

1. 第一次给一台新设备发文件时，对方应要求输入 6 位配对码（10 分钟有效）。
2. 配对一次后，以后直接发，不用再输码。

## 如果失败，请把这些发回来

- 哪一步失败的（按上面编号，如“2. 分享后目标设备没弹窗”）
- App 里显示的错误文字原样（截图最好）
- 当时两台设备分别在什么网络（同一 WiFi / 不同 WiFi / 流量）
- 中转状态显示什么（已连接 / 未连接 / 未配置）
- 浏览器打开 `https://censhare.arm.202237.xyz/health` 的结果（截图或文字）

## 已知未做（不用报这些）

- 断点续传没做：中途失败要整个文件重发。
- 后台长传保活未优化：锁屏后大文件传输可能被系统杀掉；测试时尽量保持 App 在前台。
- 接收方一次性 Token 校验未做全（协议已知缺口）。
- Tailscale 自动发现没做：跨网靠中转发现 + 手动填 100.x IP。
