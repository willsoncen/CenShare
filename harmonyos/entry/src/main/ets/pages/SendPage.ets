/**
 * 发送页：选文件 → 选目标设备 → 发送。
 * 发送时按三层顺序试：局域网直连（3 秒超时）→ Tailscale 直连（3 秒超时）
 * → a1-01 中转；界面实时显示当前走的是哪一层（局域网直连中 /
 * Tailscale 直连中 / 经中转传输中）与进度。
 */
import router from '@ohos.router';
import picker from '@ohos.file.picker';
import { AppState } from '../common/AppState';
import { DiscoveredDevice, FileMeta, TransferTier, tierStatusLabel } from '../protocol/Types';
import { SendResult } from '../protocol/TransferManager';

@Entry
@Component
struct SendPage {
  @State target: DiscoveredDevice | null = null;
  @State fileName: string = '';
  @State filePath: string = '';
  @State fileSize: number = 0;
  @State mimeType: string = 'application/octet-stream';
  @State status: string = '未开始';
  @State progress: number = 0;
  @State currentTier: TransferTier | null = null;
  @State sending: boolean = false;

  aboutToAppear(): void {
    this.target = AppState.selectedTarget;
    // 从分享入口进来时，AppState.pendingShareFiles 已有文件
    const shared = AppState.pendingShareFiles[0];
    if (shared) {
      this.fileName = shared.fileName;
      this.filePath = shared.uri;
      this.mimeType = shared.mimeType;
    }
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

  async send(): Promise<void> {
    if (!this.target || !this.filePath || this.sending) {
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
      Column({ space: 16 }) {
        // 目标设备
        Column({ space: 4 }) {
          Text('发送给')
            .fontSize(14)
            .fontColor('#888888')
            .width('100%')
          Text(this.target ? `${this.target.deviceName}（${this.target.source === 'lan' ? '局域网' : this.target.source === 'tailscale' ? 'Tailscale' : '中转'}）` : '未选择设备，请返回首页点一台设备')
            .fontSize(17)
            .fontWeight(FontWeight.Medium)
            .width('100%')
        }
        .width('100%')
        .padding(14)
        .backgroundColor('#FFFFFF')
        .borderRadius(10)

        // 文件选择
        Column({ space: 8 }) {
          Text('文件')
            .fontSize(14)
            .fontColor('#888888')
            .width('100%')
          Text(this.fileName || '未选择文件')
            .fontSize(16)
            .width('100%')
          Row({ space: 12 }) {
            Button('选文档')
              .onClick(() => this.pickFile())
            Button('选图片')
              .onClick(() => this.pickImage())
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

        Button(this.sending ? '发送中…' : '发送', { type: ButtonType.Capsule })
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
    .title('发送文件')
    .titleMode(NavigationTitleMode.Mini)
  }
}
