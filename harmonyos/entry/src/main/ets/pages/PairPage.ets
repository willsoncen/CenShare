/**
 * 配对页：首次向未配对设备发送时，先配对。
 * 发送方出 6 位码（直连 POST /pair 或 Relay 转给对方），接收方在自己的设备上确认该码；
 * 配对码 10 分钟有效，一次有效。配对后双方互存 deviceId，以后直接发，无需再输码。
 */
import router from '@ohos.router';
import { AppState } from '../common/AppState';
import { generatePairCode } from '../protocol/CryptoUtil';
import { addPairedDevice } from '../protocol/DeviceStore';
import { PairOfferMessage, SignalMessage } from '../protocol/Types';

@Entry
@Component
struct PairPage {
  @State deviceName: string = '';
  @State deviceId: string = '';
  @State myCode: string = '';
  @State inputCode: string = '';
  @State status: string = '';
  @State mode: 'show' | 'input' = 'show';
  /** 是否为接收方（收到 pair_offer 进来才展示“确认配对”按钮） */
  @State isReceiver: boolean = false;
  private isAlive: boolean = false;

  private pairCodeHandler = (code: string): void => {
    if (!this.isAlive || !code) {
      return;
    }
    this.myCode = code;
    this.status = '请让对方在他的设备上核对并确认';
  };
  private pairOfferHandler = (offer: PairOfferMessage | null): void => {
    if (!this.isAlive || !offer) {
      return;
    }
    this.isReceiver = true;
    this.myCode = offer.code;
    this.inputCode = offer.code;
    this.deviceId = offer.fromDeviceId || this.deviceId;
    this.status = '核对对方屏幕上的 6 位码一致后点确认';
  };
  private relayMsgHandler = (msg: SignalMessage): void => {
    if (!this.isAlive || msg.type !== 'pair_result') {
      return;
    }
    this.status = msg.ok ? '配对成功，以后可以直接发送' : '配对失败，请重试';
    if (msg.ok) {
      const target = AppState.pendingPairDevice;
      AppState.pendingPairDevice = null;
      setTimeout(() => {
        if (!this.isAlive) {
          return;
        }
        if (target && (!msg.pairedDeviceId || msg.pairedDeviceId === target.deviceId || target.deviceId.startsWith('manual-'))) {
          AppState.selectedTarget = target;
          router.replaceUrl({ url: 'pages/SendPage' }).catch(() => {
            router.back();
          });
        } else {
          router.back();
        }
      }, 800);
    }
  };

  aboutToAppear(): void {
    this.isAlive = true;
    AppState.pairPageActive = true;
    const params = router.getParams() as Record<string, string> | undefined;
    this.deviceName = params?.['deviceName'] ?? '';
    this.deviceId = params?.['deviceId'] ?? '';
    if (params?.['mode'] === 'input') {
      this.mode = 'input';
      this.isReceiver = true;
    } else if (AppState.relay?.isConnected() && (!AppState.pendingPairDevice || AppState.pendingPairDevice.source === 'relay' || AppState.pendingPairDevice.addresses.length === 0)) {
      this.status = '已发送配对请求，等待配对码…';
      AppState.relay?.pairRequest(this.deviceName, this.deviceId || undefined);
    } else if (AppState.pendingPairDevice && AppState.pendingPairDevice.addresses.length > 0) {
      const code = generatePairCode();
      this.myCode = code;
      this.status = '已向对方发送配对码，等待对方确认…';
      const pairTarget = AppState.pendingPairDevice;
      AppState.transfer.sendDirectPair(pairTarget, code).then((peerId) => {
        if (!this.isAlive) {
          if (peerId) {
            addPairedDevice(peerId);
            if (pairTarget.deviceId && pairTarget.deviceId !== peerId) {
              addPairedDevice(pairTarget.deviceId);
            }
            AppState.discovery.refreshPairedFlags();
          }
          return;
        }
        if (peerId) {
          addPairedDevice(peerId);
          if (pairTarget.deviceId && pairTarget.deviceId !== peerId) {
            addPairedDevice(pairTarget.deviceId);
          }
          AppState.discovery.refreshPairedFlags();
          this.status = '配对成功，以后可以直接发送';
          AppState.pendingPairDevice = null;
          AppState.selectedTarget = pairTarget;
          setTimeout(() => {
            if (!this.isAlive) {
              return;
            }
            router.replaceUrl({ url: 'pages/SendPage' }).catch(() => {
              router.back();
            });
          }, 800);
        } else {
          this.status = '对方拒绝或超时，请重试';
        }
      }).catch(() => {
        if (this.isAlive) {
          this.status = '配对请求发送失败，请检查网络';
        }
      });
    } else if (AppState.relay?.isConnected()) {
      this.status = '已发送配对请求，等待配对码…';
      AppState.relay?.pairRequest(this.deviceName, this.deviceId || undefined);
    } else {
      this.status = '当前未连接中转且无直连地址';
    }
    if (AppState.pendingPairCode) {
      this.myCode = AppState.pendingPairCode;
      this.status = '请让对方在他的设备上核对并确认';
    }
    AppState.onPairCode(this.pairCodeHandler);
    if (AppState.pendingPairOffer) {
      this.isReceiver = true;
      this.myCode = AppState.pendingPairOffer.code;
      this.inputCode = AppState.pendingPairOffer.code;
      this.deviceId = AppState.pendingPairOffer.fromDeviceId || this.deviceId;
      this.status = '核对对方屏幕上的 6 位码一致后点确认';
    }
    AppState.onPairOffer(this.pairOfferHandler);
    AppState.relay?.onMessage(this.relayMsgHandler);
  }

  aboutToDisappear(): void {
    this.isAlive = false;
    AppState.pairPageActive = false;
    AppState.offPairCode(this.pairCodeHandler);
    AppState.offPairOffer(this.pairOfferHandler);
    AppState.relay?.offMessage(this.relayMsgHandler);
  }

  confirmInput(): void {
    const code = this.inputCode || this.myCode;
    if (!/^\d{6}$/.test(code)) {
      this.status = '请等待配对码或输入 6 位数字';
      return;
    }
    AppState.relay?.pairConfirm(this.deviceId, code);
    this.status = '已提交确认，等待完成…';
  }

  build(): void {
    Navigation() {
      Column({ space: 18 }) {
        Column({ space: 14 }) {
          Text(`与 ${this.deviceName} 配对`)
            .fontSize(19)
            .fontWeight(FontWeight.Bold)
            .fontColor('#0F172A')
            .width('100%')
            .textAlign(TextAlign.Center)

          if (this.mode === 'show') {
            Text(this.isReceiver ? '请核对对方屏幕上的 6 位配对码' : '请让对方在他的设备上核对并确认以下 6 位配对码')
              .fontSize(13.5)
              .fontColor('#64748B')
              .width('100%')
              .textAlign(TextAlign.Center)
            Text(this.myCode || '------')
              .fontSize(44)
              .fontWeight(FontWeight.Bold)
              .fontColor('#2563EB')
              .letterSpacing(10)
              .width('100%')
              .textAlign(TextAlign.Center)
              .padding({ top: 10, bottom: 10 })
              .backgroundColor('#EFF6FF')
              .borderRadius(14)
            Text('配对码 10 分钟内有效，一次有效')
              .fontSize(12)
              .fontColor('#94A3B8')
              .width('100%')
              .textAlign(TextAlign.Center)
            if (this.isReceiver && this.myCode) {
              Button('确认配对', { type: ButtonType.Capsule })
                .width('70%')
                .height(46)
                .backgroundColor('#2563EB')
                .onClick(() => this.confirmInput())
            }
            if (this.isReceiver) {
              Button('手动输入对方的码')
                .fontColor('#334155')
                .backgroundColor('#F1F5F9')
                .onClick(() => { this.mode = 'input'; })
            }
          } else {
            Text('请输入对方设备上显示的 6 位配对码')
              .fontSize(13.5)
              .fontColor('#64748B')
              .width('100%')
              .textAlign(TextAlign.Center)
            TextInput({ text: this.inputCode, placeholder: '6 位数字' })
              .width('65%')
              .maxLength(6)
              .inputFilter('^[0-9]*$', (err: string) => { void err; })
              .fontSize(28)
              .textAlign(TextAlign.Center)
              .backgroundColor('#F8FAFC')
              .borderRadius(12)
              .onChange((v: string) => { this.inputCode = v; })
            Button('确认配对', { type: ButtonType.Capsule })
              .width('70%')
              .height(46)
              .backgroundColor('#2563EB')
              .onClick(() => this.confirmInput())
          }

          if (this.status) {
            Text(this.status)
              .fontSize(13.5)
              .fontWeight(FontWeight.Medium)
              .fontColor('#059669')
              .width('100%')
              .textAlign(TextAlign.Center)
          }
        }
        .width('100%')
        .padding(20)
        .backgroundColor('#FFFFFF')
        .border({ width: 1, color: '#E5EAF2', radius: 18 })

        Blank()
        Button('返回', { type: ButtonType.Capsule })
          .width('100%')
          .height(46)
          .fontColor('#334155')
          .backgroundColor('#FFFFFF')
          .border({ width: 1, color: '#D5DCE7', radius: 23 })
          .onClick(() => router.back())
      }
      .width('100%')
      .height('100%')
      .padding({ left: 16, right: 16, top: 20, bottom: 16 })
      .backgroundColor('#F4F6FA')
    }
    .title('设备配对')
    .titleMode(NavigationTitleMode.Mini)
  }
}
