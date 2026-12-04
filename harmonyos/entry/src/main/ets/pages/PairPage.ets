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

  private pairCodeHandler = (code: string): void => {
    if (code) {
      this.myCode = code;
      this.status = '请让对方在他的设备上核对并确认';
    }
  };
  private pairOfferHandler = (offer: PairOfferMessage | null): void => {
    if (offer) {
      this.isReceiver = true;
      this.myCode = offer.code;
      this.inputCode = offer.code;
      this.deviceId = offer.fromDeviceId || this.deviceId;
      this.status = '核对对方屏幕上的 6 位码一致后点确认';
    }
  };
  private relayMsgHandler = (msg: SignalMessage): void => {
    if (msg.type === 'pair_result') {
      this.status = msg.ok ? '配对成功，以后可以直接发送' : '配对失败，请重试';
      if (msg.ok) {
        setTimeout(() => router.back(), 1000);
      }
    }
  };

  aboutToAppear(): void {
    const params = router.getParams() as Record<string, string> | undefined;
    this.deviceName = params?.['deviceName'] ?? '';
    this.deviceId = params?.['deviceId'] ?? '';
    if (params?.['mode'] === 'input') {
      this.mode = 'input';
      this.isReceiver = true;
    } else if (AppState.relay?.isConnected() && (!AppState.pendingPairDevice || AppState.pendingPairDevice.source === 'relay' || AppState.pendingPairDevice.addresses.length === 0)) {
      this.status = '已发送配对请求，等待配对码…';
      AppState.relay?.pairRequest(this.deviceName);
    } else if (AppState.pendingPairDevice && AppState.pendingPairDevice.addresses.length > 0) {
      const code = generatePairCode();
      this.myCode = code;
      this.status = '已向对方发送配对码，等待对方确认…';
      AppState.transfer.sendDirectPair(AppState.pendingPairDevice, code).then((peerId) => {
        if (peerId) {
          addPairedDevice(peerId);
          AppState.discovery.refreshPairedFlags();
          this.status = '配对成功，以后可以直接发送';
          const target = AppState.pendingPairDevice;
          AppState.pendingPairDevice = null;
          if (target) {
            AppState.selectedTarget = target;
            setTimeout(() => {
              router.replaceUrl({ url: 'pages/SendPage' }).catch(() => {
                router.back();
              });
            }, 900);
          }
        } else {
          this.status = '对方拒绝或超时，请重试';
        }
      }).catch(() => {
        this.status = '配对请求发送失败，请检查网络';
      });
    } else if (AppState.relay?.isConnected()) {
      this.status = '已发送配对请求，等待配对码…';
      AppState.relay?.pairRequest(this.deviceName);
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
      Column({ space: 20 }) {
        Text(`与 ${this.deviceName} 配对`)
          .fontSize(20)
          .fontWeight(FontWeight.Bold)
          .width('100%')
          .textAlign(TextAlign.Center)

        if (this.mode === 'show') {
          Text(this.isReceiver ? '请核对对方屏幕上的 6 位配对码' : '请让对方在他的设备上核对并确认以下 6 位配对码')
            .fontSize(14)
            .fontColor('#888888')
            .width('100%')
            .textAlign(TextAlign.Center)
          Text(this.myCode || '------')
            .fontSize(48)
            .fontWeight(FontWeight.Bold)
            .letterSpacing(12)
            .width('100%')
            .textAlign(TextAlign.Center)
          Text('配对码 10 分钟内有效，只能用一次')
            .fontSize(12)
            .fontColor('#AAAAAA')
            .width('100%')
            .textAlign(TextAlign.Center)
          if (this.isReceiver && this.myCode) {
            Button('确认配对', { type: ButtonType.Capsule })
              .width('60%')
              .height(48)
              .onClick(() => this.confirmInput())
          }
          if (this.isReceiver) {
            Button('手动输入对方的码')
              .onClick(() => { this.mode = 'input'; })
          }
        } else {
          Text('请输入对方设备上显示的 6 位配对码')
            .fontSize(14)
            .fontColor('#888888')
            .width('100%')
            .textAlign(TextAlign.Center)
          TextInput({ text: this.inputCode, placeholder: '6 位数字' })
            .width('60%')
            .maxLength(6)
            .inputFilter('^[0-9]*$', (err: string) => { void err; })
            .fontSize(28)
            .textAlign(TextAlign.Center)
            .onChange((v: string) => { this.inputCode = v; })
          Button('确认配对', { type: ButtonType.Capsule })
            .width('60%')
            .height(48)
            .onClick(() => this.confirmInput())
        }

        if (this.status) {
          Text(this.status)
            .fontSize(14)
            .fontColor('#0A7D32')
            .width('100%')
            .textAlign(TextAlign.Center)
        }

        Blank()
        Button('取消')
          .width('100%')
          .onClick(() => router.back())
      }
      .width('100%')
      .height('100%')
      .padding({ left: 24, right: 24, top: 32, bottom: 16 })
      .backgroundColor('#F5F5F5')
    }
    .title('设备配对')
    .titleMode(NavigationTitleMode.Mini)
  }
}
