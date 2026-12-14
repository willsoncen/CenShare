/**
 * 应用级共享状态：单例，供各页面与 Ability 共用。
 * 持有 DiscoveryManager / RelayClient / TransferManager / ReceiveServer
 * 的实例，避免每个页面各建一套连接。
 */
import common from '@ohos.app.ability.common';
import { UIContext } from '@ohos.arkui.UIContext';
import { DiscoveryManager } from '../protocol/DiscoveryManager';
import { RelayClient } from '../protocol/RelayClient';
import { TransferManager } from '../protocol/TransferManager';
import { ReceiveServer } from '../protocol/ReceiveServer';
import { PairingManager } from '../protocol/PairingManager';
import { TsnetBridge } from '../protocol/TsnetBridge';
import { DiscoveredDevice, FileMeta, PairOfferMessage, PendingOffer, PendingShareFile, SignalMessage } from '../protocol/Types';

export class AppState {
  static discovery = new DiscoveryManager();
  static relay: RelayClient | null = null;
  static transfer = new TransferManager();
  static receiveServer: ReceiveServer | null = null;
  static pairing = new PairingManager();
  static tsnet: TsnetBridge = new TsnetBridge();

  /** 分享入口带进来的待发送文件（ShareExtensionAbility 写入） */
  static pendingShareFiles: PendingShareFile[] = [];
  /** 当前选中的目标设备 */
  static selectedTarget: DiscoveredDevice | null = null;
  /** 当前待确认的传输邀请 */
  static pendingOffer: PendingOffer | null = null;
  /** 当前待确认的配对邀请 */
  static pendingPairOffer: PairOfferMessage | null = null;
  /** 配对成功后自动跳转发送的目标设备 */
  static pendingPairDevice: DiscoveredDevice | null = null;
  static pendingPairCode: string = '';
  /** 最近收到的剪贴板文本 */
  static lastClipboardFrom: string = '';
  static lastClipboardText: string = '';
  static pendingClipboardApply: boolean = false;
  /** PairPage 是否处于栈顶（避免 EntryAbility 与 PairPage 同时跳转冲突） */
  static pairPageActive: boolean = false;
  static storeReady: boolean = false;
  private static storeReadyListeners: Array<() => void> = [];
  private static offerListeners: Array<(offer: PendingOffer | null) => void> = [];
  private static pairOfferListeners: Array<(offer: PairOfferMessage | null) => void> = [];
  private static pairCodeListeners: Array<(code: string) => void> = [];
  private static clipboardListeners: Array<(fromName: string, text: string) => void> = [];
  private static relayStatusListeners: Array<(connected: boolean) => void> = [];
  private static directResolvers: Map<string, (accepted: boolean) => void> = new Map();

  static context: common.Context | null = null;
  static uiContext: UIContext | null = null;

  static onStoreReady(listener: () => void): void {
    if (AppState.storeReady) {
      listener();
      return;
    }
    AppState.storeReadyListeners.push(listener);
  }

  static offStoreReady(listener: () => void): void {
    AppState.storeReadyListeners = AppState.storeReadyListeners.filter((l) => l !== listener);
  }

  static markStoreReady(): void {
    AppState.storeReady = true;
    const list = AppState.storeReadyListeners.slice();
    AppState.storeReadyListeners = [];
    list.forEach((l) => l());
  }

  static onPendingOffer(listener: (offer: PendingOffer | null) => void): void {
    AppState.offerListeners.push(listener);
  }

  static offPendingOffer(listener: (offer: PendingOffer | null) => void): void {
    AppState.offerListeners = AppState.offerListeners.filter((l) => l !== listener);
  }

  static setPendingOffer(offer: PendingOffer | null): void {
    AppState.pendingOffer = offer;
    AppState.offerListeners.forEach((l) => l(offer));
  }

  static onPairOffer(listener: (offer: PairOfferMessage | null) => void): void {
    AppState.pairOfferListeners.push(listener);
  }

  static offPairOffer(listener: (offer: PairOfferMessage | null) => void): void {
    AppState.pairOfferListeners = AppState.pairOfferListeners.filter((l) => l !== listener);
  }

  static setPendingPairOffer(offer: PairOfferMessage | null): void {
    AppState.pendingPairOffer = offer;
    AppState.pairOfferListeners.forEach((l) => l(offer));
  }

  static onPairCode(listener: (code: string) => void): void {
    AppState.pairCodeListeners.push(listener);
  }

  static offPairCode(listener: (code: string) => void): void {
    AppState.pairCodeListeners = AppState.pairCodeListeners.filter((l) => l !== listener);
  }

  static setPendingPairCode(code: string): void {
    AppState.pendingPairCode = code;
    AppState.pairCodeListeners.forEach((l) => l(code));
  }

  static onClipboard(listener: (fromName: string, text: string) => void): void {
    AppState.clipboardListeners.push(listener);
  }

  static offClipboard(listener: (fromName: string, text: string) => void): void {
    AppState.clipboardListeners = AppState.clipboardListeners.filter((l) => l !== listener);
  }

  static setLastClipboard(fromName: string, text: string): void {
    AppState.lastClipboardFrom = fromName;
    AppState.lastClipboardText = text;
    AppState.clipboardListeners.forEach((l) => l(fromName, text));
  }

  static onRelayStatus(listener: (connected: boolean) => void): void {
    AppState.relayStatusListeners.push(listener);
  }

  static offRelayStatus(listener: (connected: boolean) => void): void {
    AppState.relayStatusListeners = AppState.relayStatusListeners.filter((l) => l !== listener);
  }

  static startPairWith(device: DiscoveredDevice): void {
    AppState.pendingPairDevice = device;
    AppState.setPendingPairCode('');
    AppState.relay?.pairRequest(device.deviceName, device.deviceId);
    AppState.uiContext?.getPromptAction().showToast({
      message: '已发送配对请求，稍等一下会弹出 6 位配对码'
    });
  }

  static waitForDirectOfferDecision(transferId: string, fromDeviceName: string, file: FileMeta): Promise<boolean> {
    AppState.setPendingOffer({
      transferId: transferId,
      fromDeviceName: fromDeviceName,
      file: file
    });
    return new Promise<boolean>((resolve) => {
      const timer = setTimeout(() => {
        if (AppState.directResolvers.has(transferId)) {
          AppState.directResolvers.delete(transferId);
          if (AppState.pendingOffer?.transferId === transferId) {
            AppState.setPendingOffer(null);
          }
          resolve(false);
        }
      }, 60000);
      AppState.directResolvers.set(transferId, (accepted: boolean) => {
        clearTimeout(timer);
        AppState.directResolvers.delete(transferId);
        resolve(accepted);
      });
    });
  }

  static resolveOffer(transferId: string, accepted: boolean): void {
    const resolver = AppState.directResolvers.get(transferId);
    if (resolver) {
      resolver(accepted);
    } else {
      if (accepted && AppState.pendingOffer?.transferId === transferId) {
        AppState.receiveServer?.registerTransfer(
          AppState.pendingOffer.file,
          '',
          AppState.pendingOffer.fromDeviceName,
          'relay'
        );
      }
      AppState.relay?.acceptTransfer(transferId, accepted);
    }
    if (AppState.pendingOffer?.transferId === transferId) {
      AppState.setPendingOffer(null);
    }
  }

  private static relayMsgHandler: ((msg: SignalMessage) => void) | null = null;

  static setRelayMessageHandler(handler: (msg: SignalMessage) => void): void {
    AppState.relayMsgHandler = handler;
    AppState.relay?.onMessage(handler);
  }

  static initRelay(relayWsUrl: string, lanIp: string, relayToken: string = ''): void {
    if (AppState.relay) {
      AppState.relay.disconnect().catch(() => {
        // ignore old relay close error
      });
    }
    AppState.relay = new RelayClient(relayWsUrl, lanIp, relayToken);
    if (AppState.relayMsgHandler) {
      AppState.relay.onMessage(AppState.relayMsgHandler);
    }
    AppState.relay.onStatusChange((connected: boolean) => {
      AppState.relayStatusListeners.forEach((l) => l(connected));
    });
  }

  static initReceiveServer(downloadDir: string): void {
    if (!AppState.receiveServer) {
      AppState.receiveServer = new ReceiveServer(downloadDir);
    }
  }

  static initTsnet(context: common.Context): void {
    AppState.tsnet.setContext(context);
  }
}
