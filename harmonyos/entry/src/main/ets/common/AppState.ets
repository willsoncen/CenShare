/**
 * 应用级共享状态：单例，供各页面与 Ability 共用。
 * 持有 DiscoveryManager / RelayClient / TransferManager / ReceiveServer
 * 的实例，避免每个页面各建一套连接。
 */
import common from '@ohos.app.ability.common';
import { DiscoveryManager } from '../protocol/DiscoveryManager';
import { RelayClient } from '../protocol/RelayClient';
import { TransferManager } from '../protocol/TransferManager';
import { ReceiveServer } from '../protocol/ReceiveServer';
import { PairingManager } from '../protocol/PairingManager';
import { TsnetBridge } from '../protocol/TsnetBridge';
import { DiscoveredDevice, PendingOffer, PendingShareFile } from '../protocol/Types';

export class AppState {
  static discovery = new DiscoveryManager();
  static relay: RelayClient | null = null;
  static transfer = new TransferManager();
  static receiveServer: ReceiveServer | null = null;
  static pairing = new PairingManager();
  static tsnet: TsnetBridge | null = null;

  /** 分享入口带进来的待发送文件（ShareExtensionAbility 写入） */
  static pendingShareFiles: PendingShareFile[] = [];
  /** 当前选中的目标设备 */
  static selectedTarget: DiscoveredDevice | null = null;
  /** 当前待确认的传输邀请 */
  static pendingOffer: PendingOffer | null = null;

  static context: common.Context | null = null;

  static initRelay(relayWsUrl: string, lanIp: string, relayToken: string = ''): void {
    if (!AppState.relay) {
      AppState.relay = new RelayClient(relayWsUrl, lanIp, relayToken);
    }
  }

  static initReceiveServer(downloadDir: string): void {
    if (!AppState.receiveServer) {
      AppState.receiveServer = new ReceiveServer(downloadDir);
    }
  }

  static initTsnet(context: common.Context): void {
    if (!AppState.tsnet) {
      AppState.tsnet = new TsnetBridge(context);
    }
  }
}
