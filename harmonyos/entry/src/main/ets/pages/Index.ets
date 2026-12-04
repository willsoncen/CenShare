/**
 * 首页：设备列表 + 发送入口 + 接收邀请入口。
 * 每台设备旁显示发现来源标识：局域网 / Tailscale / 中转，
 * 以及是否已配对。点设备进入发送页；收到传输邀请时顶部弹横幅。
 */
import router from '@ohos.router';
import { AppState } from '../common/AppState';
import { DiscoveredDevice } from '../protocol/Types';
import { getDeviceName, getHistory, addPairedDevice } from '../protocol/DeviceStore';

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
  @State historyCount: number = 0;

  aboutToAppear(): void {
    AppState.uiContext = this.getUIContext();
    this.deviceName = getDeviceName();
    this.devices = AppState.discovery.getDevices();
    this.historyCount = getHistory().length;
    this.refreshStatus();
    AppState.tsnet.addListener(() => {
      this.refreshStatus();
    });
    AppState.discovery.onDeviceList((list: DiscoveredDevice[]) => {
      this.devices = list;
      this.refreshStatus();
    });
    AppState.relay?.onStatusChange(() => {
      this.refreshStatus();
    });
    AppState.onPendingOffer((offer) => {
      this.pendingOfferName = offer?.fromDeviceName ?? '';
      this.pendingOfferFile = offer?.file.fileName ?? '';
    });
  }

  onPageShow(): void {
    AppState.uiContext = this.getUIContext();
    this.pendingOfferName = AppState.pendingOffer?.fromDeviceName ?? '';
    this.pendingOfferFile = AppState.pendingOffer?.file.fileName ?? '';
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

        // 设备列表
        Text(`附近设备（${this.devices.length}）`)
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .width('100%')
          .padding({ left: 16, bottom: 6 })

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
                    if (!d.paired && this.relayOnline) {
                      this.getUIContext().getPromptAction().showDialog({
                        title: d.deviceName,
                        message: '这台设备还没配对。配对后才能直接发文件。',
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
                    Button(this.relayOnline ? '配对' : '信任')
                      .fontSize(11)
                      .height(26)
                      .padding({ left: 8, right: 8 })
                      .margin({ left: 6 })
                      .onClick(() => {
                        if (this.relayOnline) {
                          AppState.pendingPairDevice = d;
                          router.pushUrl({ url: 'pages/PairPage', params: { deviceId: d.deviceId, deviceName: d.deviceName } });
                        } else {
                          addPairedDevice(d.deviceId);
                          AppState.discovery.refreshPairedFlags();
                          this.getUIContext().getPromptAction().showToast({
                            message: `已信任 ${d.deviceName}，以后发来的文件将自动接收`
                          });
                        }
                      })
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
