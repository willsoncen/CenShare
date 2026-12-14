/**
 * 首页：HarmonyOS NEXT 风格现代卡片布局。
 * 顶部本机身份与三路通道卡片 + 最近剪贴板卡片 + 附近设备卡片列表 + 底部浮动双操作栏。
 */
import router from '@ohos.router';
import pasteboard from '@ohos.pasteboard';
import { AppState } from '../common/AppState';
import { DiscoveredDevice, PendingOffer, Platform } from '../protocol/Types';
import { TsnetStatus } from '../protocol/TsnetBridge';
import { getDeviceName, getHistory, removePairedDevice } from '../protocol/DeviceStore';

@Entry
@Component
struct Index {
  @State devices: DiscoveredDevice[] = [];
  @State deviceName: string = '';
  @State relayOnline: boolean = false;
  @State tsnetLabel: string = 'Tailscale 未连接';
  @State tsnetConnected: boolean = false;
  @State lanLabel: string = '局域网 未就绪';
  @State lanReady: boolean = false;
  @State pendingOfferName: string = '';
  @State pendingOfferFile: string = '';
  @State lastClipFrom: string = '';
  @State lastClipText: string = '';
  @State quickClipText: string = '';
  @State historyCount: number = 0;

  private tsnetHandler = (_st: TsnetStatus): void => {
    this.refreshStatus();
  };
  private deviceListHandler = (list: DiscoveredDevice[]): void => {
    this.devices = list;
    this.refreshStatus();
  };
  private relayStatusHandler = (_connected: boolean): void => {
    this.refreshStatus();
  };
  private offerHandler = (offer: PendingOffer | null): void => {
    this.pendingOfferName = offer?.fromDeviceName ?? '';
    this.pendingOfferFile = offer?.file.fileName ?? '';
  };
  private clipHandler = (fromName: string, text: string): void => {
    this.lastClipFrom = fromName;
    this.lastClipText = text;
  };
  private storeReadyHandler = (): void => {
    this.devices = AppState.discovery.getDevices();
    this.refreshStatus();
  };

  aboutToAppear(): void {
    AppState.uiContext = this.getUIContext();
    this.deviceName = getDeviceName();
    this.devices = AppState.discovery.getDevices();
    this.historyCount = getHistory().length;
    this.lastClipFrom = AppState.lastClipboardFrom;
    this.lastClipText = AppState.lastClipboardText;
    this.refreshStatus();
    AppState.onStoreReady(this.storeReadyHandler);
    AppState.tsnet.addListener(this.tsnetHandler);
    AppState.discovery.onDeviceList(this.deviceListHandler);
    AppState.onRelayStatus(this.relayStatusHandler);
    AppState.onPendingOffer(this.offerHandler);
    AppState.onClipboard(this.clipHandler);
  }

  aboutToDisappear(): void {
    AppState.offStoreReady(this.storeReadyHandler);
    AppState.tsnet.removeListener(this.tsnetHandler);
    AppState.discovery.offDeviceList(this.deviceListHandler);
    AppState.offRelayStatus(this.relayStatusHandler);
    AppState.offPendingOffer(this.offerHandler);
    AppState.offClipboard(this.clipHandler);
  }

  onPageShow(): void {
    AppState.uiContext = this.getUIContext();
    this.devices = AppState.discovery.getDevices();
    this.historyCount = getHistory().length;
    this.pendingOfferName = AppState.pendingOffer?.fromDeviceName ?? '';
    this.pendingOfferFile = AppState.pendingOffer?.file.fileName ?? '';
    this.lastClipFrom = AppState.lastClipboardFrom;
    this.lastClipText = AppState.lastClipboardText;
    if (AppState.pendingClipboardApply && AppState.lastClipboardText) {
      try {
        const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, AppState.lastClipboardText);
        pasteboard.getSystemPasteboard().setDataSync(data);
        AppState.pendingClipboardApply = false;
      } catch {
        // retry on manual copy click
      }
    }
    this.refreshStatus();
  }

  refreshStatus(): void {
    const nextName = getDeviceName();
    if (this.deviceName !== nextName) {
      this.deviceName = nextName;
    }
    const lanIp = AppState.discovery.getLanIp();
    const nextLanReady = lanIp.length > 0;
    if (this.lanReady !== nextLanReady) {
      this.lanReady = nextLanReady;
    }
    const nextLanLabel = lanIp ? `局域网 ${lanIp}` : '局域网 未就绪';
    if (this.lanLabel !== nextLanLabel) {
      this.lanLabel = nextLanLabel;
    }
    const nextRelayOnline = AppState.relay?.isConnected() ?? false;
    if (this.relayOnline !== nextRelayOnline) {
      this.relayOnline = nextRelayOnline;
    }
    const nextHistCount = getHistory().length;
    if (this.historyCount !== nextHistCount) {
      this.historyCount = nextHistCount;
    }
    this.refreshTsnet();
  }

  refreshTsnet(): void {
    const st = AppState.tsnet.latestStatus;
    const nextConnected = st.state === 'connected';
    if (this.tsnetConnected !== nextConnected) {
      this.tsnetConnected = nextConnected;
    }
    const nextLabel = st.state === 'connected'
      ? `Tailscale ${st.ip ?? ''}`.trim()
      : `Tailscale ${AppState.tsnet.statusLabel()}`;
    if (this.tsnetLabel !== nextLabel) {
      this.tsnetLabel = nextLabel;
    }
  }

  private platformLetter(p: Platform): string {
    if (p === 'windows') {
      return 'W';
    }
    if (p === 'harmonyos') {
      return 'H';
    }
    return 'A';
  }

  private platformBg(p: Platform): string {
    if (p === 'windows') {
      return '#EEF2FF';
    }
    if (p === 'harmonyos') {
      return '#EFF6FF';
    }
    return '#ECFDF5';
  }

  private platformFg(p: Platform): string {
    if (p === 'windows') {
      return '#4F46E5';
    }
    if (p === 'harmonyos') {
      return '#2563EB';
    }
    return '#059669';
  }

  private confirmUnpair(d: DiscoveredDevice): void {
    this.getUIContext().getPromptAction().showDialog({
      title: d.deviceName,
      message: '取消与这台设备的配对？将同步通知对方取消，之后可随时重新配对。',
      buttons: [
        { text: '保留', color: '#64748B' },
        { text: '取消配对', color: '#DC2626' }
      ]
    }).then((res) => {
      if (res.index === 1) {
        removePairedDevice(d.deviceId);
        AppState.discovery.refreshPairedFlags();
        AppState.transfer.sendUnpair(d).then((synced) => {
          this.getUIContext().getPromptAction().showToast({
            message: synced ? `已与 ${d.deviceName} 同步取消配对` : `已取消与 ${d.deviceName} 的配对`
          });
        }).catch(() => {
          this.getUIContext().getPromptAction().showToast({
            message: `已取消与 ${d.deviceName} 的配对`
          });
        });
      }
    }).catch(() => {
      // ignore
    });
  }

  /** 在 PasteButton onClick 同步调用，第一时间消费鸿蒙临时剪贴板授权并兼容纯文本/HTML/URI */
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
      // ignore sync error
    }
    return '';
  }

  private async sendTextToTargets(text: string, targets: DiscoveredDevice[]): Promise<void> {
    if (targets.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: '没有在线的已配对设备' });
      return;
    }
    if (!text) {
      this.getUIContext().getPromptAction().showToast({ message: '本机剪贴板为空（仅支持文本）' });
      return;
    }
    const names: string[] = [];
    const tasks = targets.map(async (dev: DiscoveredDevice) => {
      const res = await AppState.transfer.sendClipboard(dev, text);
      if (res.ok) {
        names.push(dev.deviceName);
      }
    });
    await Promise.all(tasks);
    if (names.length > 0) {
      this.getUIContext().getPromptAction().showToast({
        message: `剪贴板已发送给 ${names.join('、')}`
      });
    } else {
      this.getUIContext().getPromptAction().showToast({ message: '发送剪贴板失败：直连不可达' });
    }
  }

  private async copyLastClipboard(): Promise<void> {
    if (!this.lastClipText) {
      return;
    }
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.lastClipText);
      pasteboard.getSystemPasteboard().setDataSync(data);
      AppState.pendingClipboardApply = false;
      this.getUIContext().getPromptAction().showToast({ message: '已再次复制到剪贴板' });
    } catch {
      this.getUIContext().getPromptAction().showToast({ message: '复制失败' });
    }
  }

  build(): void {
    Navigation() {
      Column() {
        // 顶部本机身份 + 三路通道卡片
        Column({ space: 10 }) {
          Row() {
            Column({ space: 2 }) {
              Text('CenShare')
                .fontSize(22)
                .fontWeight(FontWeight.Bold)
                .fontColor('#0F172A')
              Text(this.deviceName)
                .fontSize(13)
                .fontColor('#64748B')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            Button('设置')
              .fontSize(13)
              .fontColor('#334155')
              .backgroundColor('#FFFFFF')
              .border({ width: 1, color: '#D5DCE7', radius: 18 })
              .height(34)
              .padding({ left: 14, right: 14 })
              .onClick(() => router.pushUrl({ url: 'pages/SettingsPage' }))
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          // 三路状态药丸卡片
          Column() {
            Flex({ wrap: FlexWrap.Wrap }) {
              Text(this.lanLabel)
                .fontSize(11.5)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.lanReady ? '#047857' : '#64748B')
                .backgroundColor(this.lanReady ? '#ECFDF5' : '#F1F5F9')
                .padding({ left: 10, right: 10, top: 4, bottom: 4 })
                .borderRadius(10)
                .margin({ right: 6, bottom: 6 })
              Text(this.tsnetLabel)
                .fontSize(11.5)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.tsnetConnected ? '#4338CA' : '#64748B')
                .backgroundColor(this.tsnetConnected ? '#EEF2FF' : '#F1F5F9')
                .padding({ left: 10, right: 10, top: 4, bottom: 4 })
                .borderRadius(10)
                .margin({ right: 6, bottom: 6 })
              Text(this.relayOnline ? '中转 已连接' : '中转 未连接')
                .fontSize(11.5)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.relayOnline ? '#047857' : '#64748B')
                .backgroundColor(this.relayOnline ? '#ECFDF5' : '#F1F5F9')
                .padding({ left: 10, right: 10, top: 4, bottom: 4 })
                .borderRadius(10)
                .margin({ right: 6, bottom: 6 })
            }
            .width('100%')
          }
          .width('100%')
          .padding({ left: 12, right: 12, top: 10, bottom: 4 })
          .backgroundColor('#FFFFFF')
          .border({ width: 1, color: '#E5EAF2', radius: 16 })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 10, bottom: 8 })

        // 收到传输邀请横幅
        if (this.pendingOfferName) {
          Row({ space: 8 }) {
            Text(`${this.pendingOfferName} 想发来「${this.pendingOfferFile}」`)
              .fontSize(13.5)
              .fontColor('#92400E')
              .layoutWeight(1)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Button('查看')
              .fontSize(12)
              .height(30)
              .backgroundColor('#D97706')
              .padding({ left: 12, right: 12 })
              .onClick(() => router.pushUrl({ url: 'pages/ReceivePage' }))
          }
          .width('100%')
          .padding(12)
          .backgroundColor('#FFFBEB')
          .border({ width: 1, color: '#FDE68A', radius: 14 })
          .margin({ left: 16, right: 16, bottom: 8 })
        }

        // 最近收到的剪贴板卡片
        if (this.lastClipText) {
          Row({ space: 10 }) {
            Column({ space: 3 }) {
              Text(`剪贴板 · 来自 ${this.lastClipFrom}`)
                .fontSize(11.5)
                .fontWeight(FontWeight.Medium)
                .fontColor('#2563EB')
              Text(this.lastClipText)
                .fontSize(13)
                .fontColor('#1E293B')
                .maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            Button('复制')
              .fontSize(12)
              .fontColor('#2563EB')
              .backgroundColor('#FFFFFF')
              .border({ width: 1, color: '#BFDBFE', radius: 14 })
              .height(28)
              .padding({ left: 12, right: 12 })
              .onClick(() => {
                this.copyLastClipboard();
              })
          }
          .width('100%')
          .padding(12)
          .backgroundColor('#EFF6FF')
          .border({ width: 1, color: '#DBEAFE', radius: 14 })
          .margin({ left: 16, right: 16, bottom: 10 })
        }

        // 快捷剪贴板发送卡（既支持系统 PasteButton 一键读取，也支持粘贴/输入文字直发）
        Row({ space: 8 }) {
          TextInput({ text: this.quickClipText, placeholder: '粘贴或输入文字发给已配对设备…' })
            .layoutWeight(1)
            .height(36)
            .fontSize(13)
            .backgroundColor('#F8FAFC')
            .borderRadius(10)
            .onChange((v: string) => {
              this.quickClipText = v;
            })
          if (this.quickClipText.trim().length > 0) {
            Button('发送')
              .height(34)
              .fontSize(12.5)
              .backgroundColor('#2563EB')
              .padding({ left: 12, right: 12 })
              .onClick(() => {
                const txt = this.quickClipText.trim();
                const pairedOnline = this.devices.filter((dev: DiscoveredDevice) => dev.paired && dev.online);
                this.quickClipText = '';
                this.sendTextToTargets(txt, pairedOnline);
              })
          } else {
            PasteButton({ text: PasteDescription.PASTE, buttonType: ButtonType.Capsule })
              .height(34)
              .fontSize(12)
              .backgroundColor('#2563EB')
              .onClick((_event: ClickEvent, result: PasteButtonOnClickResult) => {
                if (result === PasteButtonOnClickResult.SUCCESS) {
                  // 同步在 onClick 回调里立即读取，确保临时授权不过期
                  const text = this.extractPasteboardTextSync();
                  const pairedOnline = this.devices.filter((dev: DiscoveredDevice) => dev.paired && dev.online);
                  this.sendTextToTargets(text, pairedOnline);
                } else {
                  this.getUIContext().getPromptAction().showToast({ message: '未获得剪贴板授权，也可在左侧输入框长按粘贴发送' });
                }
              })
          }
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 8, bottom: 8 })
        .backgroundColor('#FFFFFF')
        .border({ width: 1, color: '#E5EAF2', radius: 14 })
        .margin({ left: 16, right: 16, bottom: 8 })

        // 设备列表标题
        Row({ space: 8 }) {
          Text(`附近设备（${this.devices.length}）`)
            .fontSize(14.5)
            .fontWeight(FontWeight.Bold)
            .fontColor('#334155')
            .layoutWeight(1)
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 2, bottom: 6 })
        .alignItems(VerticalAlign.Center)

        if (this.devices.length === 0) {
          Column({ space: 10 }) {
            Text('正在寻找附近设备…')
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor('#475569')
            Text('同一 WiFi 下自动发现；跨网时请确认 Tailscale 已连接，\n或在设置里手动添加对方的 Tailscale IP。')
              .fontSize(12.5)
              .fontColor('#94A3B8')
              .textAlign(TextAlign.Center)
            Button('手动添加设备')
              .fontSize(13)
              .backgroundColor('#2563EB')
              .height(36)
              .padding({ left: 18, right: 18 })
              .onClick(() => router.pushUrl({ url: 'pages/SettingsPage' }))
          }
          .width('100%')
          .padding(28)
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else {
          List({ space: 10 }) {
            ForEach(this.devices, (d: DiscoveredDevice) => {
              ListItem() {
                Row() {
                  // 平台彩色徽章
                  Text(this.platformLetter(d.platform))
                    .width(42)
                    .height(42)
                    .textAlign(TextAlign.Center)
                    .fontSize(16)
                    .fontWeight(FontWeight.Bold)
                    .fontColor(this.platformFg(d.platform))
                    .backgroundColor(this.platformBg(d.platform))
                    .borderRadius(12)
                    .margin({ right: 12 })

                  Column({ space: 3 }) {
                    Text(d.deviceName)
                      .fontSize(15.5)
                      .fontWeight(FontWeight.Bold)
                      .fontColor('#0F172A')
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(`${d.model || (d.platform === 'harmonyos' ? '鸿蒙' : d.platform === 'android' ? '安卓' : 'Windows')} · ${d.online ? '在线' : '离线'}`)
                      .fontSize(12)
                      .fontColor('#64748B')
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                  .margin({ right: 8 })
                  .onClick(() => {
                    AppState.selectedTarget = d;
                    if (!d.paired) {
                      this.getUIContext().getPromptAction().showDialog({
                        title: d.deviceName,
                        message: '这台设备还没配对。配对后才能直接发文件和剪贴板。',
                        buttons: [
                          { text: '取消', color: '#64748B' },
                          { text: '去配对', color: '#2563EB' }
                        ]
                      }).then((res) => {
                        if (res.index === 1) {
                          AppState.pendingPairDevice = d;
                          router.pushUrl({ url: 'pages/PairPage', params: { deviceId: d.deviceId, deviceName: d.deviceName } });
                        }
                      }).catch(() => {
                        // ignore
                      });
                    } else {
                      router.pushUrl({ url: 'pages/SendPage' });
                    }
                  })

                  // 来源标签
                  Text(d.source === 'lan' ? '局域网' : d.source === 'tailscale' ? 'Tailscale' : '中转')
                    .fontSize(11)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(d.source === 'lan' ? '#047857' : d.source === 'tailscale' ? '#4338CA' : '#B45309')
                    .backgroundColor(d.source === 'lan' ? '#ECFDF5' : d.source === 'tailscale' ? '#EEF2FF' : '#FFFBEB')
                    .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                    .borderRadius(8)

                  if (!d.paired) {
                    Button('配对')
                      .fontSize(11.5)
                      .height(28)
                      .backgroundColor('#2563EB')
                      .padding({ left: 10, right: 10 })
                      .margin({ left: 6 })
                      .onClick(() => {
                        AppState.pendingPairDevice = d;
                        router.pushUrl({ url: 'pages/PairPage', params: { deviceId: d.deviceId, deviceName: d.deviceName } });
                      })
                  } else {
                    Text('已配对')
                      .fontSize(11)
                      .fontWeight(FontWeight.Medium)
                      .fontColor('#059669')
                      .backgroundColor('#ECFDF5')
                      .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                      .borderRadius(8)
                      .margin({ left: 6 })
                      .onClick(() => this.confirmUnpair(d))
                  }
                }
                .width('100%')
                .padding(14)
                .backgroundColor('#FFFFFF')
                .border({ width: 1, color: '#E5EAF2', radius: 16 })
              }
            }, (d: DiscoveredDevice) => `${d.deviceId}|${d.deviceName}|${d.online ? 1 : 0}|${d.paired ? 1 : 0}|${d.source}`)
          }
          .width('100%')
          .padding({ left: 16, right: 16 })
          .layoutWeight(1)
        }

        // 底部浮动双操作栏
        Row({ space: 12 }) {
          Button('发送文件', { type: ButtonType.Capsule })
            .layoutWeight(1)
            .height(46)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .backgroundColor('#2563EB')
            .onClick(() => router.pushUrl({ url: 'pages/SendPage' }))
          Button(this.historyCount > 0 ? `接收记录 (${this.historyCount})` : '接收记录', { type: ButtonType.Capsule })
            .layoutWeight(1)
            .height(46)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor('#1E293B')
            .backgroundColor('#FFFFFF')
            .border({ width: 1, color: '#D5DCE7', radius: 23 })
            .onClick(() => router.pushUrl({ url: 'pages/ReceivePage' }))
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 16 })
      }
      .width('100%')
      .height('100%')
      .backgroundColor('#F4F6FA')
    }
    .hideTitleBar(true)
    .hideBackButton(true)
  }
}
