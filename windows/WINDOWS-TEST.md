# CenShare Windows — 笔记本构建 + 测试清单

> 生成时间：2026-12-03。**本客户端未在真实 Windows 上编译或运行过**——
> 云端 VM 是 Linux，没有 Flutter / Windows 工具链，`flutter pub get` /
> `flutter analyze` / `flutter build windows` 均未跑过。以下步骤需在
> 用户的 Windows 11 笔记本上完成（就是装了 DevEco Studio 那台）。

## 1. 本次更新（2026-12-03，已改好）

| 项目 | 值 |
|---|---|
| 默认中转 | `wss://censhare.arm.202237.xyz/ws`（公网，NPM + HTTPS，2026-12-02 已上线） |
| 中转 HTTP 根地址 | `https://censhare.arm.202237.xyz`（由 WSS 地址推导，**无端口**） |
| 改了什么 | `lib/services/settings_service.dart` 默认地址由 `ws://127.0.0.1:3000/ws` 改成公网地址；`lib/protocol/transfer_manager.dart` 的 `_relayHttpUrl()` 修正了一个 bug：原来没显式端口时会补 `:3000`，公网 3000 并不对外暴露，补了反而连不上，现在无端口时不补；设置页提示文案与 `README.md` 同步更新 |
| 未改的 | 局域网直连（53317）、Tailscale 手动添加、三层顺序、配对逻辑 |

## 2. 前置（Windows 11 笔记本上）

- [ ] Flutter SDK stable（≥ 3.22），已加到 PATH，`flutter doctor` 无红叉
- [ ] Visual Studio 2022，装了 **Desktop development with C++** 工作负载（含 Windows 10/11 SDK）
- [ ] Git（Flutter 工具链需要）
- [ ] 电脑联网（第一次 `flutter pub get` 要下载依赖）

## 3. 构建

把随附的 `censhare-windows.zip` 解压到笔记本上（例如 `C:\Users\willson\Desktop\censhare-windows\`），
在该目录打开 PowerShell：

```powershell
flutter pub get
flutter analyze
flutter run -d windows            # 先调试跑一次，看能不能起来
flutter build windows --release   # 发布构建
```

构建产物在 `build\windows\x64\runner\Release\censhare.exe`，**连同同目录的
`flutter_windows.dll` 和 `data\` 一起用**——直接拷整个 `Release\` 文件夹即可，不用安装。

> 如果 `flutter pub get` 报 runner 文件与本地 Flutter 版本对不上，在本目录跑一次
> `flutter create . --platforms=windows --project-name censhare` 重新生成 runner，
> 再把 `lib\` 拷回来即可（见 README）。

## 4. 首次启动（重点：防火墙）

1. 双击 `censhare.exe`，Windows 防火墙第一次会弹提示，点**「允许访问」**。
   直连接收要监听本机 **TCP 53317**，不放行就收不到直连文件（但仍可经中转发文件）。
   也可以管理员 PowerShell 手动放行（只放「专用」网络）：
   ```powershell
   New-NetFirewallRule -DisplayName "CenShare" -Direction Inbound `
     -Protocol TCP -LocalPort 53317 -Action Allow -Profile Private
   ```
2. 打开 CenShare，标题栏应显示 **「中转：已连接」**。
   若显示「中转：未连接」：先确认电脑联网，再在浏览器打开
   `https://censhare.arm.202237.xyz/health`，应返回 `{"ok":true,...}`；
   电脑上也可以直接测 WSS 是否通。
3. 设置页确认：本机设备名（默认 `Windows`，可改）、Relay 地址已默认填好
   `wss://censhare.arm.202237.xyz/ws`，不用手动改。
4. （可选）装官方 Tailscale 客户端并加入同一 tailnet：
   Windows 就能拿到 100.x 地址，跨网时走 Tailscale 直连；不装也可以，
   跨网时走公网中转兜底。

## 5. 测试清单（按顺序做，逐项记录）

### A. 中转注册

- [ ] Windows 打开 CenShare 后，Pixel 9 Pro 的 CenShare 设备列表里出现 Windows
      （或反过来：Windows 列表里出现 Pixel9Pro）。
      —— 中转注册成功的标志；Pixel 已验证可注册（2026-12-02 曾在线）。
- [ ] 若两边都开着但互相看不到：先确认两边都显示「中转：已连接」，
      再看 Relay 是否在线（浏览器打开上面那个 `/health`）。

### B. 局域网发现（同一 WiFi 下）

- [ ] Windows 与 Pixel 连同一 WiFi 时，设备列表里对方标注为「局域网」来源。
- [ ] 若组播被 AP 隔离挡住：对方可能只显示「中转」来源——可接受，记下来即可。

### C. 发文件：Windows → Pixel

- [ ] Windows 里点「选择文件」（或把文件拖到窗口上）→ 选 Pixel9Pro → 发送。
- [ ] 首次发送会走配对：按提示在另一台设备输入 6 位配对码。
- [ ] 发送页显示进度与通道（期望：同一 WiFi 下走「局域网直连」）。
- [ ] Pixel 收到邀请 → 点「接收」→ 文件保存到 Pixel 的 `下载/CenShare/`。

### D. 收文件：Pixel → Windows（同一 WiFi 下）

- [ ] Pixel 上同样流程发一个文件给 Windows。
- [ ] Windows 弹出接收确认 → 点「接收」→ 文件保存到
      `%USERPROFILE%\Downloads\`（下载根目录）。
- [ ] 检查收到文件的大小与内容与原文件一致（原样，不压缩）。

### E. 跨网兜底（可选）

- [ ] 让 Pixel 切 4G/5G（离开局域网），Windows 再发一次文件：
      应自动走「中转」通道完成（速度慢于直连，正常）。
      —— 注意：**反方向（Pixel → Windows）跨网时中转接收还没做**，
      Windows 收不到经中转来的文件，这是已知缺口（见第 6 节），
      不是网络问题；跨网先只测 Windows → Pixel。

## 6. 已知限制（测试时遇到以下情况是预期的，请如实记录）

1. **中转接收拉取未实现**：Windows 发文件走中转已实现，但收文件走中转还没做
   （接收服务只接直连两层）。Pixel → Windows 只有在局域网直连或 Tailscale
   直连通时才能收到；直连都失败时发不过去。这是 Phase 1.1 待办。
2. **直连是 HTTP，不是 HTTPS**：协议要求直连走 HTTPS + 自签证书，MVP 先用 HTTP
   （局域网 / WireGuard 隧道内本身已隔离），一次性 Token 仍按协议校验。
   直连 TLS 是 Phase 1.1 待办。
3. **Relay 连接状态显示的小毛病**：`RelayClient.connect()` 会在握手完成前先
   置为「已连接」，若握手失败会在几秒内变回「未连接」并自动重连（5 秒退避）。
   以稳定几秒后的状态为准。
4. **无断点续传**：失败整传重发；锁屏/关应用后传输会中断，测试时保持应用在前台。
5. **无右键菜单**：资源管理器右键「发送到 CenShare」是 Phase 2，目前只能在
   应用内选文件或拖拽发送。

## 7. 回报内容（测完后把以下信息发回）

- 每项打勾结果（成功/失败 + 实际走的通道：局域网 / Tailscale / 中转）。
- `flutter analyze` / `flutter build windows --release` 是否一次通过，
  失败时的完整错误文字（截图或原样复制，不要只写“失败了”）。
- 设备列表截图（Windows 与 Pixel 各一张）。
- 失败时 Windows 防火墙是否弹过提示、是否点了允许。
