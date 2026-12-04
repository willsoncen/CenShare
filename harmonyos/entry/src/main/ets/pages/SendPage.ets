/**
 * 发送页：选目标设备 → 选文件或发送剪贴板 → 发送。
 * 发送时按三层顺序试：局域网直连（3 秒超时）→ Tailscale 直连（3 秒超时）
 * → a1-01 中转；界面实时显示当前走的是哪一层与进度。
 */
import router from '@ohos.router';
import picker from '@ohos.file.picker';
import pasteboard from '@ohos.pasteboard';
import { AppState } from '../common/AppState';
import { DiscoveredDevice, FileMeta, TransferTier, tierStatusLabel } from '../protocol/Types';
import { SendResult } from '../protocol/TransferManager';

@Entry
@Component
struct SendPage {
  @State devices: DiscoveredDevice[] = [];
  @State target: DiscoveredDevice | null = null;
  @State fileName: string = '';
  @State filePath: string = '';
  @State fileSize: number = 0;
  @State mimeType: string = 'application/octet-stream';
  @State status: string = '未开始';
  @State progress: number = 0;
  @State currentTier: TransferTier | null = null;
  @State sending: boolean = false;

  private deviceListHandler = (list: DiscoveredDevice[]): void => {
    this.devices = list;
    if (this.target) {
      const updated = list.find((d: DiscoveredDevice) => d.deviceId === this.target?.deviceId);
      if (updated) {
        this.target = updated;
      }
    } else if (list.length > 0) {
      const preferred = list.find((d: DiscoveredDevice) => d.paired && d.online) ?? list[0];
      this.target = preferred;
      AppState.selectedTarget = preferred;
    }
  };

  aboutToAppear(): void {
    this.devices = AppState.discovery.getDevices();
    this.target = AppState.selectedTarget;
    if (!this.target && this.devices.length > 0) {
      const preferred = this.devices.find((d: DiscoveredDevice) => d.paired && d.online) ?? this.devices[0];
      this.target = preferred;
      AppState.selectedTarget = preferred;
    }
    AppState.discovery.onDeviceList(this.deviceListHandler);
    // 从分享入口进来时，AppState.pendingShareFiles 已有文件
    const shared = AppState.pendingShareFiles[0];
    if (shared) {
      this.fileName = shared.fileName;
      this.filePath = shared.uri;
      this.mimeType = shared.mimeType;
    }
  }

  aboutToDisappear(): void {
    AppState.discovery.offDeviceList(this.deviceListHandler);
  }

  async pickFile(): Promise<void> {
    try {
      const docPicker = new picker.DocumentViewPicker();
      const uris = await docPicker.select({ maxSelectNumber: 1 });
      if (uris && uris.length > 0) {
        this.filePath = uris[0];
        this.fileName = uris[0].split('/').pop() ?? '文件';
      }
    } catch {
      this.status = '未选择文件';
    }
  }

  async pickImage(): Promise<void> {
    try {
      const photoPicker = new picker.PhotoViewPicker();
      const result = await photoPicker.select({ MIMEType: picker.PhotoViewMIMETypes.IMAGE_TYPE, maxSelectNumber: 1 });
      if (result.photoUris && result.photoUris.length > 0) {
        this.filePath = result.photoUris[0];
        this.fileName = result.photoUris[0].split('/').pop() ?? '图片';
        this.mimeType = 'image/*';
      }
    } catch {
      this.status = '未选择图片';
    }
  }

  private extractPasteboardTextSync(): string {
    try {
      const data = pasteboard.getSystemPasteboard().getDataSync();
      const plain = data.getPrimaryText() ?? '';
      if (plain.length > 0) {
        return plain;
      }
      const html = data.getPrimaryHtml() ?? '';
      if (html.length > 0) {
        return html.replace(/<[^>]+>/g, '').trim();
      }
      const uri = data.getPrimaryUri() ?? '';
      if (uri.length > 0) {
        return uri;
      }
    } catch {
      // ignore
    }
    return '';
  }

  private async sendClipboardTextToCurrent(text: string): Promise<void> {
    if (!this.target) {
      this.status = '请先选择目标设备';
      return;
    }
    if (!this.target.paired) {
      AppState.pendingPairDevice = this.target;
      router.pushUrl({ url: 'pages/PairPage', params: { deviceId: this.target.deviceId, deviceName: this.target.deviceName } });
      return;
    }
    if (!text) {
      this.status = '本机剪贴板为空（仅支持文本）';
      return;
    }
    this.status = '正在发送剪贴板…';
    const res = await AppState.transfer.sendClipboard(this.target, text);
    if (res.ok) {
      this.status = `剪贴板发送成功（${res.tier === 'lan' ? '局域网' : 'Tailscale'}）`;
    } else {
      this.status = `剪贴板发送失败：${res.message ?? '未知错误'}`;
    }
  }

  async send(): Promise<void> {
    if (!this.target || !this.filePath || this.sending) {
      return;
    }
    if (!this.target.paired) {
      AppState.pendingPairDevice = this.target;
      router.pushUrl({ url: 'pages/PairPage', params: { deviceId: this.target.deviceId, deviceName: this.target.deviceName } });
      return;
    }
    this.sending = true;
    this.status = '正在准备…';
    this.progress = 0;
    try {
      const meta: FileMeta = await AppState.transfer.buildFileMeta(this.filePath, this.fileName, this.mimeType);
      AppState.transfer.setTierChangeHandler((tier: TransferTier) => {
        this.currentTier = tier;
        this.status = tierStatusLabel(tier);
      });
      AppState.transfer.setProgressHandler((p) => {
        this.progress = Math.round((p.sentBytes / p.fileSize) * 100);
        this.status = `${tierStatusLabel(p.tier)} ${this.progress}%`;
      });

      const relay = AppState.relay;
      const hasDirect = this.target.addresses.length > 0;
      let result: SendResult = hasDirect
        ? await AppState.transfer.sendFile(this.filePath, this.target, meta, '', '')
        : { ok: false, tier: 'relay', error: 'timeout', message: '' };

      if (!result.ok && result.error !== 'transfer_cancelled' && relay && relay.isConnected()) {
        this.status = '直连未通，尝试经中转请求…';
        relay.requestTransfer(meta.transferId, this.target.deviceId, meta);
        const accept = await relay.waitForAccept(meta.transferId, 60000);
        if (accept && !accept.accepted) {
          this.status = '对方拒绝了传输';
          this.sending = false;
          return;
        }
        if (accept && accept.accepted) {
          result = await AppState.transfer.sendFile(this.filePath, this.target, meta, accept.token, accept.relayUrl);
        } else {
          this.status = '对方未接受或超时';
          this.sending = false;
          return;
        }
      }
      if (result.ok) {
        this.status = `发送成功（${result.tier === 'lan' ? '局域网' : result.tier === 'tailscale' ? 'Tailscale' : '中转'}）`;
        this.progress = 100;
        AppState.pendingShareFiles = [];
      } else {
        this.status = `发送失败：${result.message ?? result.error}`;
      }
    } catch (e) {
      this.status = `发送出错：${(e as Error).message ?? '未知错误'}`;
    }
    this.sending = false;
  }

  build(): void {
    Navigation() {
      Column({ space: 14 }) {
        // 目标设备（支持页内快选切换）
        Column({ space: 8 }) {
          Text('发送给')
            .fontSize(14)
            .fontColor('#888888')
            .width('100%')
          if (this.devices.length === 0) {
            Text('附近暂无设备，请返回首页检查网络')
              .fontSize(15)
              .fontColor('#999999')
              .width('100%')
          } else {
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(this.devices, (d: DiscoveredDevice) => {
                Text(`${d.deviceName}${d.paired ? '' : '（未配对）'}`)
                  .fontSize(13)
                  .fontColor(this.target?.deviceId === d.deviceId ? '#FFFFFF' : '#333333')
                  .backgroundColor(this.target?.deviceId === d.deviceId ? '#0B5FFF' : '#F0F2F5')
                  .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                  .borderRadius(14)
                  .margin({ right: 8, bottom: 8 })
                  .onClick(() => {
                    this.target = d;
                    AppState.selectedTarget = d;
                  })
              }, (d: DiscoveredDevice) => d.deviceId)
            }
            .width('100%')
          }
        }
        .width('100%')
        .padding(14)
        .backgroundColor('#FFFFFF')
        .borderRadius(10)

        // 文件或剪贴板选择
        Column({ space: 8 }) {
          Text('文件 / 剪贴板')
            .fontSize(14)
            .fontColor('#888888')
            .width('100%')
          Text(this.fileName || '未选择文件')
            .fontSize(16)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
          Row({ space: 10 }) {
            Button('选文档')
              .height(36)
              .onClick(() => this.pickFile())
            Button('选图片')
              .height(36)
              .onClick(() => this.pickImage())
            PasteButton({ text: PasteDescription.PASTE, buttonType: ButtonType.Capsule })
              .height(36)
              .fontSize(13)
              .onClick((_event: ClickEvent, result: PasteButtonOnClickResult) => {
                if (result === PasteButtonOnClickResult.SUCCESS) {
                  const text = this.extractPasteboardTextSync();
                  this.sendClipboardTextToCurrent(text);
                } else {
                  this.status = '未获得剪贴板授权';
                }
              })
          }
        }
        .width('100%')
        .padding(14)
        .backgroundColor('#FFFFFF')
        .borderRadius(10)

        // 传输状态
        Column({ space: 8 }) {
          Text(this.status)
            .fontSize(15)
            .width('100%')
          if (this.currentTier) {
            Text(`当前通道：${this.currentTier === 'lan' ? '局域网直连' : this.currentTier === 'tailscale' ? 'Tailscale 直连' : 'a1-01 中转'}（按 局域网 > Tailscale > 中转 顺序自动切换）`)
              .fontSize(12)
              .fontColor('#888888')
              .width('100%')
          }
          Progress({ value: this.progress, total: 100, type: ProgressType.Linear })
            .width('100%')
        }
        .width('100%')
        .padding(14)
        .backgroundColor('#FFFFFF')
        .borderRadius(10)

        Blank()

        Button(this.sending ? '发送中…' : '发送文件', { type: ButtonType.Capsule })
          .width('100%')
          .height(48)
          .enabled(!!this.target && !!this.filePath && !this.sending)
          .onClick(() => this.send())

        Button('取消', { type: ButtonType.Capsule })
          .width('100%')
          .height(48)
          .enabled(this.sending)
          .onClick(() => {
            AppState.transfer.cancel();
            this.status = '已取消';
            this.sending = false;
          })
      }
      .width('100%')
      .height('100%')
      .padding({ left: 16, right: 16, top: 12, bottom: 16 })
      .backgroundColor('#F5F5F5')
    }
    .title('发送')
    .titleMode(NavigationTitleMode.Mini)
  }
}
