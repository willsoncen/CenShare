# CenShare HarmonyOS — MatePad / nova 14 Pro 测试清单

> 生成时间：2026-12-02（云端 VM 编译）。**本 HAP 未在真机上测试过**——VM 里没有
> HarmonyOS 设备，MatePad 无线调试地址（192.168.43.27:39213）是局域网地址，
> 云端 VM 连不上。以下步骤需在与 MatePad 同一局域网的电脑/设备上完成。

## 1. 构建产物（已验证）

| 项目 | 值 |
|---|---|
| HAP 文件 | `CenShare-1.0.0-unsigned.hap`（本目录下） |
| 大小 | 290,751 字节（~284 KiB） |
| SHA-256 | `ea68b88bfbfe20547b87b2db97764edccabf2899720b4ce97f18828092948660` |
| 包名 / 版本 | `com.cen.censhare` / 1.0.0（versionCode 1000000），debug 版 |
| 设备类型 | phone + tablet（MatePad 与 nova 14 Pro 均可） |
| 内置中转 | `wss://censhare.arm.202237.xyz/ws` 与 `https://censhare.arm.202237.xyz`（已从编译产物字节码确认；无 localhost、无 100.67.229.47） |
| 签名状态 | **未签名**（构建时提示 `No signingConfig found for product default`；HAP 内无签名文件） |
| 编译环境 | hvigor 5.17.2 + HarmonyOS SDK 5.0.5（API 17），ArkTS 编译 0 错误；仅 6 条已废弃 API 警告（`getLinkedInfo`/`ipAddress`、`PhotoViewPicker`，功能可用，见 README） |

## 2. 签名（必做：未签名 HAP 装不上 HarmonyOS 7 真机）

三选一，选好后把签名后的 HAP 再安装：

### 方式 A — DevEco Studio 真机调试（最省事，不用自己跑命令）

1. 在电脑上装 DevEco Studio（NEXT 版），登录华为开发者账号。
2. 打开本工程目录 `harmonyos/`，用数据线或无线调试连上 MatePad。
3. DevEco → Run：会自动用调试签名安装调试版 HAP（调试证书有有效期，过期需重新生成）。

### 方式 B — 华为开发者账号正式签名（推荐长期用）

1. 注册华为开发者账号，在 AppGallery Connect 里为 `com.cen.censhare` 申请
   调试/发布证书（`.p12`）与 Profile 文件（`.p7b`）。
2. 二选一：
   - DevEco Studio → File → Project Structure → Signing Configs，填入证书与
     Profile 后重新构建签名 HAP；或
   - 命令行手动签名（本 VM 已装 Java 17 与签名工具，
     `.sdk/command-line-tools/sdk/default/openharmony/toolchains/lib/hap-sign-tool.jar`；
     以下为官方文档模板，**未用真实证书跑通过**，参数以 AppGallery Connect 下发的为准）：
     ```bash
     java -jar hap-sign-tool.jar sign-app \
       -keyAlias "your-alias" -signAlg "SHA256withECDSA" -mode localSign \
       -keystoreFile "your-cert.p12" -keyPwd "证书密码" -keystorePwd "keystore密码" \
       -profileFile "your-profile.p7b" -profileSigned 1 \
       -inFile "CenShare-1.0.0-unsigned.hap" -outFile "CenShare-1.0.0-signed.hap"
     ```

### 方式 C — 社区自签工具

如“小白调试助手”等第三方自签工具。非官方流程，证书信任与后续更新需自行评估。

> **不要直接装未签名 HAP**：`hdc install CenShare-1.0.0-unsigned.hap` 会报签名错误，
> 这是预期的，不是 HAP 损坏。

## 3. 安装（需在与 MatePad 同一局域网的电脑上操作）

前置：MatePad 已开无线调试，地址 `192.168.43.27:39213`（2026-12-02 已启用；
若地址变了，在 MatePad「设置 → 系统和更新 → 开发人员选项 → 无线调试」里看当前地址）。
电脑上需有 `hdc`（DevEco Studio 自带，或本工程 `.sdk/.../toolchains/hdc`）。

```bash
hdc tconn 192.168.43.27:39213   # 连上 MatePad（同一 WiFi 下）
hdc list targets                 # 应看到 192.168.43.27:39213 已连接
hdc install -r CenShare-1.0.0-signed.hap   # 装签名后的 HAP（-r 覆盖安装）
```

- 若提示需要允许安装：在 MatePad 上允许本次安装 / 开启「允许安装未知来源应用」。
- 若 `hdc` 连不上：确认电脑与 MatePad 在同一 WiFi（192.168.43.x），MatePad 无线调试
  未断开；也可改用 USB 数据线连接后 `hdc list targets`。
- 云端 VM 装不了：192.168.43.x 是用户家里局域网，VM 不在该网段，不要在 VM 上试 `hdc tconn`。

## 4. 首次设置（装好后，在 MatePad 上）

1. 打开 CenShare，允许联网 / 读取媒体等权限。
2. 首页应显示设备名（默认 `MatePad`，可在设置里改）与中转状态：
   **确认不再显示「未连接中转」**——正常应为已连接 `wss://censhare.arm.202237.xyz/ws`。
   若仍显示未连接：检查 MatePad 是否联网，Relay 是否在线
   （电脑上 `curl https://censhare.arm.202237.xyz/health` 应返回 `{"ok":true,...}`）。
3. **填本机 Tailscale IP（重要）**：HarmonyOS 应用读不到 ClashBox 里的 Tailscale
   地址，必须手动填一次：设置 → Tailscale IP → 填 MatePad 在 ClashBox/Tailscale
   里的 100.x 地址（在 ClashBox 的 Tailscale 出站里查看，或 Tailscale 管理页查看）。
   不填也能用——局域网 + 公网中转不受影响，只影响 Tailscale 直连发现。

## 5. 测试清单（按顺序做，逐项打勾并记录结果）

### A. 中转注册

- [ ] MatePad 打开 CenShare 后，Pixel 9 Pro 的 CenShare 设备列表里出现 MatePad
      （或反过来：MatePad 列表里出现 Pixel9Pro）。
      —— 中转注册成功的标志；Pixel 已验证可注册（2026-12-02 曾在线，deviceId
      `d013c066-8f3b-43ed-8762-410227994639`）。
- [ ] 若两边都开着但互相看不到：先确认两边都显示「已连接中转」，再看
      Relay 是否在线（见上节 curl）。

### B. 局域网发现（同一 WiFi 下）

- [ ] MatePad（192.168.43.27）与 Pixel（192.168.43.32）连同一 WiFi 时，
      设备列表里对方标注为「局域网」来源。
- [ ] 若组播被 AP 隔离挡住：列表里对方可能只显示「中转」来源——可接受，
      记下来即可（后续看是否需要改发现方式）。

### C. 发照片：MatePad → Pixel

- [ ] MatePad 图库选一张照片 → 分享 → 选「CenShare」→ 选 Pixel9Pro → 发送。
- [ ] 发送页显示进度与通道（期望：同一 WiFi 下走「局域网直连」）。
- [ ] Pixel 收到邀请 → 点「接收」→ 照片保存到 Pixel 的 `下载/CenShare/`。

### D. 收照片：Pixel → MatePad

- [ ] Pixel 上同样流程发一张照片给 MatePad。
- [ ] MatePad 接收页出现邀请 → 点「接收」→ 保存到 MatePad 的 `下载/CenShare/`。
- [ ] 检查收到文件的大小与内容与原图一致（原图质量，不压缩）。

### E. 配对流程（首次互发）

- [ ] 首次发送时是否弹出 6 位配对码流程；按提示在另一台设备输入配对码。
- [ ] 配对成功后，第二次发送是否不再要求输码。

### F. 中转兜底（可选）

- [ ] 让一台设备离开局域网（例如 Pixel 切 4G/5G），再发一次文件：
      应自动走「中转」通道完成（速度慢于直连，正常）。

## 6. 已知限制（测试时遇到以下情况是预期的，请如实记录）

1. **直连 HTTPS 自签证书**：局域网/Tailscale 直连用接收方自签证书，HarmonyOS
   默认证书校验可能拒绝，发送端会自动降级走中转（能传成功，只是通道显示「中转」）。
   若直连失败但中转成功，请记录“直连失败、中转成功”，这是已知问题，见 README。
2. **接收端只处理单连接单 POST**：连续多块、Keep-Alive 复用可能解析不全；
   大文件（多块）传输失败时请记录文件大小与块数。
3. **停止接收服务不释放端口**：本 SDK 的 `TCPSocketServer` 没有 `close()` 方法，
   `stop()` 只丢弃引用，53317 端口随应用进程退出才释放；重启应用可恢复。
4. **后台/锁屏长传未优化**：锁屏后大文件可能中断，属 Phase 2 范围；测试时
   保持应用在前台。
5. **断点续传**：不支持；中断后需重发整个文件。

## 7. 回报内容（测完后把以下信息发回）

- 每项打勾结果（成功/失败 + 实际走的通道：局域网 / Tailscale / 中转）。
- 设备列表截图（MatePad 与 Pixel 各一张）。
- 失败时的完整错误文字（截图或原样复制，不要只写“失败了”）。
- 若应用闪退/卡住：电脑上执行 `hdc hilog > cenShare.log` 复现一次后
  把日志发回（或 `hdc shell hilog | grep -i censhare`）。
- 首次设置里填的 Tailscale IP 是否生效（对方是否显示 Tailscale 来源）。
