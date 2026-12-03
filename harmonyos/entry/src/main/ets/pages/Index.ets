/**
 * 首页：设备列表 + 发送入口 + 接收邀请入口。
 * 每台设备旁显示发现来源标识：局域网 / Tailscale / 中转，
 * 以及是否已配对。点设备进入发送页；收到传输邀请时顶部弹横幅。
 */
import router from '@ohos.router';
import { AppState } from '../common/AppState';
import { DiscoveredDevice } from '../protocol/Types';
import { getDeviceName, getHistory } from '../protocol/DeviceStore';

@Entry
@Component
struct Index {
  @State devices: DiscoveredDevice[] = [];
  @State deviceName: string = '';
  @State relayOnline: boolean = false;
  @State pendingOfferName: string = '';
  @State pendingOfferFile: string = '';
  @State historyCount: number = 0;

  aboutToAppear(): void {
    this.deviceName = getDeviceName();
    this.devices = AppState.discovery.getDevices();
    this.historyCount = getHistory().length;
    AppState.discovery.onDeviceList((list: DiscoveredDevice[]) => {
      this.devices = list;
    });
    AppState.relay?.onMessage((msg) => {
      if (msg.type === 'transfer_offer') {
        this.pendingOfferName = msg.fromDeviceName;
        this.pendingOfferFile = msg.file.fileName;
      }
    });
  }

  build(): void {
    Navigation() {
      Column() {
        // 顶部：本机身份
        Row() {
          Column({ space: 2 }) {
            Text(this.deviceName)
              .fontSize(22)
              .fontWeight(FontWeight.Bold)
            Text(AppState.relay?.isConnected() ? '已连接中转 · 可跨网发现' : '未连接中转 · 仅局域网 / Tailscale 发现')
              .fontSize(12)
              .fontColor('#888888')
          }
          .alignItems(HorizontalAlign.Start)
          Blank()
          Button('设置')
            .onClick(() => router.pushUrl({ url: 'pages/SettingsPage' }))
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 8 })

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
                      .fontSize(17)
                      .fontWeight(FontWeight.Medium)
                    Text(`${d.model} · ${d.platform === 'harmonyos' ? '鸿蒙' : d.platform === 'android' ? '安卓' : 'Windows'}`)
                      .fontSize(12)
                      .fontColor('#888888')
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                  // 来源标识：局域网 / Tailscale / 中转
                  Text(d.source === 'lan' ? '局域网' : d.source === 'tailscale' ? 'Tailscale' : '中转')
                    .fontSize(12)
                    .fontColor(d.source === 'lan' ? '#0A7D32' : d.source === 'tailscale' ? '#0B5FFF' : '#B26A00')
                    .backgroundColor(d.source === 'lan' ? '#E6F4EA' : d.source === 'tailscale' ? '#E8F0FE' : '#FFF3E0')
                    .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                    .borderRadius(10)
                  if (!d.paired) {
                    Text('未配对')
                      .fontSize(12)
                      .fontColor('#B26A00')
                      .margin({ left: 6 })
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
              .onClick(() => {
                AppState.selectedTarget = d;
                if (!d.paired && AppState.relay?.isConnected()) {
                  router.pushUrl({ url: 'pages/PairPage', params: { deviceId: d.deviceId, deviceName: d.deviceName } });
                } else {
                  router.pushUrl({ url: 'pages/SendPage' });
                }
              })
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
