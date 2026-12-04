/**
 * 接收页：显示待确认的传输邀请（接收 / 拒绝），以及接收进度。
 * 默认每次接收都要点“接收”；“信任设备后自动接收”默认关，
 * 在设置里打开后，配对过的设备发来的文件才自动接收。
 */
import { AppState } from '../common/AppState';
import { FileMeta, PendingOffer, ReceiveHistoryRow, TransferHistoryItem } from '../protocol/Types';
import { getTrustedAutoReceive, getHistory } from '../protocol/DeviceStore';

@Entry
@Component
struct ReceivePage {
  @State offer: PendingOffer | null = null;
  @State status: string = '等待对方发送…';
  @State progress: number = 0;
  @State autoReceive: boolean = false;
  @State history: ReceiveHistoryRow[] = [];

  private offerHandler = (offer: PendingOffer | null): void => {
    this.offer = offer;
  };

  private reloadHistory(): void {
    this.history = getHistory()
      .filter((h) => h.direction === 'receive')
      .slice(0, 20)
      .map((h: TransferHistoryItem): ReceiveHistoryRow => ({
        fileName: h.fileName,
        peerName: h.peerName || '未知设备',
        tier: h.tier === 'lan' ? '局域网' : h.tier === 'tailscale' ? 'Tailscale' : '中转',
        ok: h.ok,
        time: new Date(h.timestampMs).toLocaleString()
      }));
  }

  aboutToAppear(): void {
    this.offer = AppState.pendingOffer;
    this.autoReceive = getTrustedAutoReceive();
    this.reloadHistory();
    AppState.onPendingOffer(this.offerHandler);
    AppState.receiveServer?.setCallbacks({
      onChunk: (_transferId: string, receivedBytes: number, totalBytes: number) => {
        this.progress = totalBytes > 0 ? Math.round((receivedBytes / totalBytes) * 100) : 0;
        this.status = `接收中 ${this.progress}%`;
      },
      onComplete: (meta: FileMeta, ok: boolean, savedPath: string) => {
        this.status = ok ? `已保存到 下载/CenShare/${meta.fileName}` : '接收失败：校验未通过';
        this.progress = ok ? 100 : 0;
        AppState.setPendingOffer(null);
        this.reloadHistory();
        void savedPath;
      }
    });
  }

  aboutToDisappear(): void {
    AppState.offPendingOffer(this.offerHandler);
    AppState.receiveServer?.clearPageCallbacks();
  }

  accept(accepted: boolean): void {
    if (!this.offer) {
      return;
    }
    const id = this.offer.transferId;
    AppState.resolveOffer(id, accepted);
    if (accepted) {
      this.status = '已接受，等待文件传输…';
    } else {
      this.status = '已拒绝';
      this.offer = null;
    }
  }

  formatSize(bytes: number): string {
    if (bytes < 1024) {
      return `${bytes} B`;
    }
    if (bytes < 1024 * 1024) {
      return `${(bytes / 1024).toFixed(1)} KB`;
    }
    return `${(bytes / 1024 / 1024).toFixed(1)} MB`;
  }

  build(): void {
    Navigation() {
      Column({ space: 14 }) {
        if (this.offer) {
          Column({ space: 8 }) {
            Text(`${this.offer.fromDeviceName} 想发来文件`)
              .fontSize(16)
              .fontWeight(FontWeight.Bold)
              .fontColor('#92400E')
              .width('100%')
            Text(this.offer.file.fileName)
              .fontSize(14.5)
              .fontColor('#1E293B')
              .width('100%')
            Text(`${this.formatSize(this.offer.file.fileSize)} · ${this.offer.file.chunkCount} 块 · SHA-256 校验`)
              .fontSize(12.5)
              .fontColor('#64748B')
              .width('100%')
            Row({ space: 10 }) {
              Button('接收', { type: ButtonType.Capsule })
                .layoutWeight(1)
                .height(42)
                .backgroundColor('#2563EB')
                .onClick(() => this.accept(true))
              Button('拒绝', { type: ButtonType.Capsule })
                .layoutWeight(1)
                .height(42)
                .fontColor('#475569')
                .backgroundColor('#FFFFFF')
                .border({ width: 1, color: '#D5DCE7', radius: 21 })
                .onClick(() => this.accept(false))
            }
            .width('100%')
          }
          .width('100%')
          .padding(14)
          .backgroundColor('#FFFBEB')
          .border({ width: 1, color: '#FDE68A', radius: 16 })
        }

        Column({ space: 8 }) {
          Text(this.status)
            .fontSize(14.5)
            .fontWeight(FontWeight.Medium)
            .fontColor('#0F172A')
            .width('100%')
          Progress({ value: this.progress, total: 100, type: ProgressType.Linear })
            .color('#2563EB')
            .width('100%')
          Text(this.autoReceive ? '已开启：已配对设备自动接收' : '已关闭自动接收：每次接收需手动确认（可在设置中开启）')
            .fontSize(12)
            .fontColor('#64748B')
            .width('100%')
        }
        .width('100%')
        .padding(14)
        .backgroundColor('#FFFFFF')
        .border({ width: 1, color: '#E5EAF2', radius: 16 })

        Text('接收记录（仅本机）')
          .fontSize(14.5)
          .fontWeight(FontWeight.Bold)
          .fontColor('#334155')
          .width('100%')
        if (this.history.length === 0) {
          Column() {
            Text('暂无接收记录')
              .fontSize(13.5)
              .fontColor('#94A3B8')
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else {
          List({ space: 8 }) {
            ForEach(this.history, (h: ReceiveHistoryRow) => {
              ListItem() {
                Row() {
                  Column({ space: 3 }) {
                    Text(h.fileName)
                      .fontSize(14.5)
                      .fontWeight(FontWeight.Medium)
                      .fontColor('#0F172A')
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(`${h.peerName} · ${h.time}`)
                      .fontSize(12)
                      .fontColor('#64748B')
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                  Text(h.tier)
                    .fontSize(11)
                    .fontWeight(FontWeight.Medium)
                    .fontColor('#047857')
                    .backgroundColor('#ECFDF5')
                    .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                    .borderRadius(8)
                  Text(h.ok ? '成功' : '失败')
                    .fontSize(11)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(h.ok ? '#059669' : '#DC2626')
                    .backgroundColor(h.ok ? '#ECFDF5' : '#FEF2F2')
                    .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                    .borderRadius(8)
                    .margin({ left: 6 })
                }
                .width('100%')
                .padding(12)
                .backgroundColor('#FFFFFF')
                .border({ width: 1, color: '#E5EAF2', radius: 14 })
              }
            }, (h: ReceiveHistoryRow, index: number) => `${h.fileName}-${h.time}-${index}`)
          }
          .width('100%')
          .layoutWeight(1)
        }
      }
      .width('100%')
      .height('100%')
      .padding({ left: 16, right: 16, top: 12, bottom: 16 })
      .backgroundColor('#F4F6FA')
    }
    .title('接收')
    .titleMode(NavigationTitleMode.Mini)
  }
}
