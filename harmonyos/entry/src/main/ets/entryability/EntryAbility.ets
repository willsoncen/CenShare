/**
 * 主 Ability：应用启动入口。
 * 启动时：初始化本地存储 → 取本机局域网 IP → 启动三路发现
 * （局域网组播 + 手动 Tailscale 收藏 + Relay 注册）→ 启动接收服务。
 *
 * 后台说明：HarmonyOS 后台限制严格（见 README），MVP 只保证前台
 * 传输稳定；传输进行中用 backgroundTaskManager 申请连续任务 +
 * 通知保活，锁屏后长传的完整保活是 Phase 2。
 */
import UIAbility from '@ohos.app.ability.UIAbility';
import AbilityConstant from '@ohos.app.ability.AbilityConstant';
import Want from '@ohos.app.ability.Want';
import window from '@ohos.window';
import { BusinessError } from '@ohos.base';
import { AppState } from '../common/AppState';
import { initStore, getRelayUrl, getRelayToken, getDeviceId } from '../protocol/DeviceStore';
import { DiscoveryManager } from '../protocol/DiscoveryManager';
import { PendingShareFile } from '../protocol/Types';

export default class EntryAbility extends UIAbility {
  async onCreate(want: Want, _launchParam: AbilityConstant.LaunchParam): Promise<void> {
    AppState.context = this.context;
    AppState.initTsnet(this.context);
    await initStore(this.context);
    DiscoveryManager.selfDeviceId = getDeviceId();

    AppState.tsnet.addListener((st) => {
      if (st.state === 'connected') {
        AppState.discovery.refreshLocalAddresses();
        AppState.discovery.triggerTailscaleProbe();
      }
    });
    AppState.tsnet.start();

    const addrs = await AppState.discovery.refreshLocalAddresses();
    const lanIp = addrs.lanIp;
    AppState.initReceiveServer(`${this.context.filesDir}/Download/CenShare`);
    AppState.receiveServer?.setDirectOfferHandler(async (meta, _fromDeviceId, fromDeviceName) => {
      return await AppState.waitForDirectOfferDecision(meta.transferId, fromDeviceName, meta);
    });
    await AppState.receiveServer?.start();
    await AppState.discovery.startLanDiscovery();
    AppState.discovery.startTailscaleProbe();
    AppState.discovery.loadManualDevices();
    setInterval(() => AppState.discovery.sweepOffline(), 10000);

    const relayUrl = getRelayUrl();
    if (relayUrl) {
      AppState.initRelay(relayUrl, lanIp, getRelayToken());
      AppState.relay?.onMessage((msg) => {
        if (msg.type === 'device_list') {
          AppState.discovery.mergeRelayDevices(msg.devices);
        } else if (msg.type === 'transfer_offer') {
          AppState.setPendingOffer({
            transferId: msg.transferId,
            fromDeviceName: msg.fromDeviceName,
            file: msg.file
          });
        }
      });
      AppState.relay?.connect().catch(() => {
        // Relay 未配置/不可达时不阻塞启动，发现仍靠局域网组播 + 手动 Tailscale。
      });
    }

    // 从分享入口冷启动：want 里可能带有分享文件参数
    if (want.parameters && want.parameters['censhare_share_files']) {
      AppState.pendingShareFiles = want.parameters['censhare_share_files'] as PendingShareFile[];
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (err: BusinessError) => {
      if (err.code) {
        console.error(`加载首页失败: ${JSON.stringify(err)}`);
      }
    });
  }

  async onDestroy(): Promise<void> {
    await AppState.discovery.stop();
    await AppState.relay?.disconnect();
    await AppState.receiveServer?.stop();
  }
}
