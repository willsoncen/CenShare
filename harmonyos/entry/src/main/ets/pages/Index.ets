/**
 * 首页：设备列表 + 剪贴板互传 + 发送入口 + 接收邀请入口。
 * 每台设备旁显示发现来源标识：局域网 / Tailscale / 中转，
 * 以及是否已配对（点“已配对”可取消配对）。点设备进入发送页；
 * 使用系统安全控件 PasteButton 一键把本机剪贴板发给已配对在线设备。
 */
import router from '@ohos.router';
import pasteboard from '@ohos.pasteboard';
import { AppState } from '../common/AppState';
import { DiscoveredDevice, PendingOffer } from '../protocol/Types';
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
  @State lanLabel: string = '局域网';
  @State pendingOfferName: string = '';
  @State pendingOfferFile: string = '';
  @State lastClipFrom: string = '';
  @State lastClipText: string = '';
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

  aboutToAppear(): void {
    AppState.uiContext = this.getUIContext();
    this.deviceName = getDeviceName();
    this.devices = AppState.discovery.getDevices();
    this.historyCount = getHistory().length;
    this.lastClipFrom = AppState.lastClipboardFrom;
    this.lastClipText = AppState.lastClipboardText;
    this.refreshStatus();
    AppState.tsnet.addListener(this.tsnetHandler);
    AppState.discovery.onDeviceList(this.deviceListHandler);
    AppState.onRelayStatus(this.relayStatusHandler);
    AppState.onPendingOffer(this.offerHandler);
    AppState.onClipboard(this.clipHandler);
  }

  aboutToDisappear(): void {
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
    this.refreshStatus();
  }

  refreshStatus(): void {
    this.deviceName = getDeviceName();
    const lanIp = AppState.discovery.getLanIp();
    this.lanLabel = lanIp ? `局域网 ${lanIp}` : '局域网 未就绪';
    this.relayOnline = AppState.relay?.isConnected() ?? false;
    this.refreshTsnet();
  }

  refreshTsnet(): void {
    const st = AppState.tsnet.latestStatus;
    this.tsnetConnected = st.state === 'connected';
    this.tsnetLabel = st.state === 'connected'
      ? `Tailscale ${st.ip ?? ''}`.trim()
      : `Tailscale ${AppState.tsnet.statusLabel()}`;
  }

  private confirmUnpair(d: DiscoveredDevice): void {
    this.getUIContext().getPromptAction().showDialog({
      title: d.deviceName,
      message: '取消与这台设备的配对？取消后下次发送需要重新配对。',
      buttons: [
        { text: '保留', color: '#888888' },
        { text: '取消配对', color: '#D93025' }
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

  private async sendClipboardToTargets(targets: DiscoveredDevice[]): Promise<void> {
    if (targets.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: '没有在线的已配对设备' });
      return;
    }
    let text = '';
    try {
      const data = await pasteboard.getSystemPasteboard().getData();
      text = data.getPrimaryText() ?? '';
    } catch {
      this.getUIContext().getPromptAction().showToast({ message: '读取剪贴板失败' });
      return;
    }
    if (!text) {
      this.getUIContext().getPromptAction().showToast({ message: '本机剪贴板为空（仅支持文本）' });
      return;
    }
    let okCount = 0;
    const names: string[] = [];
    for (let i = 0; i < targets.length; i++) {
      const dev = targets[i];
      const res = await AppState.transfer.sendClipboard(dev, text);
      if (res.ok) {
        okCount++;
        names.push(dev.deviceName);
      }
    }
    if (okCount > 0) {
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
      await pasteboard.getSystemPasteboard().setData(data);
      this.getUIContext().getPromptAction().showToast({ message: '已再次复制到剪贴板' });
    } catch {
      this.getUIContext().getPromptAction().showToast({ message: '复制失败' });
    }
  }

  build(): void {
    Navigation() {
      Column() {
        // 顶部：本机身份 + 三路状态指示（自适应手机窄屏换行）
        Column({ space: 8 }) {
          Row() {
            Text(this.deviceName)
              .fontSize(20)
              .fontWeight(FontWeight.Bold)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
            Button('设置')
              .fontSize(13)
              .height(32)
              .padding({ left: 12, right: 12 })
              .onClick(() => router.pushUrl({ url: 'pages/SettingsPage' }))
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          Flex({ wrap: FlexWrap.Wrap }) {
            Text(this.lanLabel)
              .fontSize(11)
              .fontColor(AppState.discovery.getLanIp() ? '#0A7D32' : '#888888')
              .backgroundColor(AppState.discovery.getLanIp() ? '#E6F4EA' : '#F2F2F2')
              .padding({ left: 8, right: 8, top: 3, bottom: 3 })
              .borderRadius(8)
              .margin({ right: 6, bottom: 6 })
            Text(this.tsnetLabel)
              .fontSize(11)
              .fontColor(this.tsnetConnected ? '#0B5FFF' : '#888888')
              .backgroundColor(this.tsnetConnected ? '#E8F0FE' : '#F2F2F2')
              .padding({ left: 8, right: 8, top: 3, bottom: 3 })
              .borderRadius(8)
              .margin({ right: 6, bottom: 6 })
            Text(this.relayOnline ? '中转 已连' : '中转 未连')
              .fontSize(11)
              .fontColor(this.relayOnline ? '#0A7D32' : '#888888')
              .backgroundColor(this.relayOnline ? '#E6F4EA' : '#F2F2F2')
              .padding({ left: 8, right: 8, top: 3, bottom: 3 })
              .borderRadius(8)
              .margin({ right: 6, bottom: 6 })
          }
          .width('100%')
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 10, bottom: 4 })

        // 收到传输邀请
        if (this.pendingOfferName) {
          Row() {
            Text(`📥 ${this.pendingOfferName} 想发来「${this.pendingOfferFile}」`)
              .fontSize(14)
              .layoutWeight(1)
            Button('查看')
              .onClick(() => router.pushUrl({ url: 'pages/ReceivePage' }))
          }
          .width('100%')
          .padding(12)
          .backgroundColor('#FFF7E6')
          .borderRadius(8)
          .margin({ left: 16, right: 16, bottom: 8 })
        }

        // 最近收到的剪贴板
        if (this.lastClipText) {
          Row({ space: 8 }) {
            Column({ space: 2 }) {
              Text(`剪贴板 · 来自 ${this.lastClipFrom}`)
                .fontSize(12)
                .fontColor('#0B5FFF')
              Text(this.lastClipText)
                .fontSize(13)
                .fontColor('#333333')
                .maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            Button('复制')
              .fontSize(12)
              .height(28)
              .padding({ left: 10, right: 10 })
              .onClick(() => {
                this.copyLastClipboard();
              })
          }
          .width('100%')
          .padding(12)
          .backgroundColor('#EEF4FF')
          .borderRadius(10)
          .margin({ left: 16, right: 16, bottom: 8 })
        }

        // 设备列表标题 + 一键发送剪贴板安全控件
        Row({ space: 8 }) {
          Text(`附近设备（${this.devices.length}）`)
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .layoutWeight(1)
          PasteButton({ text: PasteDescription.PASTE, buttonType: ButtonType.Capsule })
            .height(30)
            .fontSize(12)
            .onClick((_event: ClickEvent, result: PasteButtonOnClickResult) => {
              if (result === PasteButtonOnClickResult.SUCCESS) {
                const pairedOnline = this.devices.filter((dev: DiscoveredDevice) => dev.paired && dev.online);
                this.sendClipboardToTargets(pairedOnline);
              } else {
                this.getUIContext().getPromptAction().showToast({ message: '未获得剪贴板授权' });
              }
            })
        }
        .width('100%')
        .padding({ left: 16, right: 16, bottom: 6 })
        .alignItems(VerticalAlign.Center)

        if (this.devices.length === 0) {
          Column({ space: 8 }) {
            Text('没有发现设备')
              .fontSize(15)
              .fontColor('#888888')
            Text('同一 WiFi 下自动发现；跨网时请确认 Tailscale 已连接，\n或在设置里手动添加对方的 Tailscale IP。')
              .fontSize(13)
              .fontColor('#AAAAAA')
              .textAlign(TextAlign.Center)
            Button('手动添加设备')
              .onClick(() => router.pushUrl({ url: 'pages/SettingsPage' }))
          }
          .width('100%')
          .padding(24)
        } else {
          List({ space: 8 }) {
            ForEach(this.devices, (d: DiscoveredDevice) => {
              ListItem() {
                Row() {
                  Column({ space: 4 }) {
                    Text(d.deviceName)
                      .fontSize(16)
                      .fontWeight(FontWeight.Medium)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(`${d.model} · ${d.platform === 'harmonyos' ? '鸿蒙' : d.platform === 'android' ? '安卓' : 'Windows'}`)
                      .fontSize(12)
                      .fontColor('#888888')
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
                          { text: '取消', color: '#888888' },
                          { text: '去配对', color: '#0B5FFF' }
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
                  // 来源标识：局域网 / Tailscale / 中转
                  Text(d.source === 'lan' ? '局域网' : d.source === 'tailscale' ? 'Tailscale' : '中转')
                    .fontSize(11)
                    .fontColor(d.source === 'lan' ? '#0A7D32' : d.source === 'tailscale' ? '#0B5FFF' : '#B26A00')
                    .backgroundColor(d.source === 'lan' ? '#E6F4EA' : d.source === 'tailscale' ? '#E8F0FE' : '#FFF3E0')
                    .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                    .borderRadius(10)
                  if (!d.paired) {
                    Button('配对')
                      .fontSize(11)
                      .height(26)
                      .padding({ left: 8, right: 8 })
                      .margin({ left: 6 })
                      .onClick(() => {
                        AppState.pendingPairDevice = d;
                        router.pushUrl({ url: 'pages/PairPage', params: { deviceId: d.deviceId, deviceName: d.deviceName } });
                      })
                  } else {
                    Text('已配对')
                      .fontSize(11)
                      .fontColor('#0A7D32')
                      .backgroundColor('#E6F4EA')
                      .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                      .borderRadius(10)
                      .margin({ left: 6 })
                      .onClick(() => this.confirmUnpair(d))
                  }
                  Text(d.online ? '' : '离线')
                    .fontSize(12)
                    .fontColor('#999999')
                    .margin({ left: 6 })
                }
                .width('100%')
                .padding(14)
                .backgroundColor('#FFFFFF')
                .borderRadius(10)
              }
            }, (d: DiscoveredDevice) => d.deviceId)
          }
          .width('100%')
          .padding({ left: 16, right: 16 })
          .layoutWeight(1)
        }

        // 底部操作
        Row({ space: 12 }) {
          Button('选择文件发送', { type: ButtonType.Capsule })
            .layoutWeight(1)
            .height(48)
            .onClick(() => router.pushUrl({ url: 'pages/SendPage' }))
          Button('接收', { type: ButtonType.Capsule })
            .layoutWeight(1)
            .height(48)
            .onClick(() => router.pushUrl({ url: 'pages/ReceivePage' }))
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 16 })

        if (this.historyCount > 0) {
          Text(`本地传输记录 ${this.historyCount} 条（仅保存在本机）`)
            .fontSize(12)
            .fontColor('#AAAAAA')
            .padding({ bottom: 8 })
        }
      }
      .width('100%')
      .height('100%')
      .backgroundColor('#F5F5F5')
    }
    .title('CenShare')
    .titleMode(NavigationTitleMode.Mini)
    .hideBackButton(true)
  }
}
