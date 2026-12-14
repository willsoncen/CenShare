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
import router from '@ohos.router';
import pasteboard from '@ohos.pasteboard';
import { BusinessError } from '@ohos.base';
import { AppState } from '../common/AppState';
import {
  initStore, flushStoreNow, getRelayUrl, getRelayHttpUrl, getRelayToken,
  getDeviceId, addPairedDevice, removePairedDevice, getTrustedAutoReceive, getPairedDeviceIds
} from '../protocol/DeviceStore';
import { DiscoveryManager } from '../protocol/DiscoveryManager';
import { PendingShareFile } from '../protocol/Types';

export default class EntryAbility extends UIAbility {
  private sweepTimer: number = -1;
  private servicesStarted: boolean = false;
  private storeReadyPromise: Promise<void> | null = null;

  onCreate(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    AppState.context = this.context;
    AppState.initTsnet(this.context);
    AppState.initReceiveServer(`${this.context.filesDir}/Download/CenShare`);
    this.extractShareFiles(want);
    this.storeReadyPromise = this.initCoreAsync();
  }

  private async initCoreAsync(): Promise<void> {
    await initStore(this.context);
    DiscoveryManager.selfDeviceId = getDeviceId();

    AppState.tsnet.addListener((st) => {
      if (st.state === 'connected') {
        AppState.discovery.refreshLocalAddresses().then((addrs) => {
          AppState.relay?.updateLanIp(addrs.lanIp);
          AppState.relay?.refreshRegistration();
        }).catch(() => {
          // ignore
        });
        AppState.discovery.triggerTailscaleProbe();
      }
    });

    AppState.receiveServer?.setDirectOfferHandler(async (meta, _fromDeviceId, fromDeviceName) => {
      const decisionPromise = AppState.waitForDirectOfferDecision(meta.transferId, fromDeviceName, meta);
      this.promptIncomingOffer(meta.transferId, fromDeviceName, meta.fileName, meta.fileSize);
      return await decisionPromise;
    });
    AppState.receiveServer?.setDirectPairHandler(async (fromDeviceId, fromDeviceName, code) => {
      return await new Promise<boolean>((resolve) => {
        const ui = AppState.uiContext;
        if (!ui) {
          resolve(false);
          return;
        }
        const timer = setTimeout(() => resolve(false), 60000);
        ui.getPromptAction().showDialog({
          title: `${fromDeviceName} 请求配对`,
          message: `请核对对方屏幕上的 6 位配对码是否一致：\n\n${code}\n\n一致就点确认配对，配对后双方互传无需再确认。`,
          buttons: [
            { text: '取消', color: '#888888' },
            { text: '确认配对', color: '#2563EB' }
          ]
        }).then((res) => {
          clearTimeout(timer);
          const ok = res.index === 1;
          if (ok) {
            addPairedDevice(fromDeviceId);
            AppState.discovery.refreshPairedFlags();
            ui.getPromptAction().showToast({ message: '配对成功，以后可以直接发送' });
          }
          resolve(ok);
        }).catch(() => {
          clearTimeout(timer);
          resolve(false);
        });
      });
    });
    AppState.receiveServer?.setDirectClipboardHandler(async (fromDeviceId, fromDeviceName, text) => {
      const autoAccept = getTrustedAutoReceive() && getPairedDeviceIds().includes(fromDeviceId);
      let accepted = autoAccept;
      if (!accepted) {
        accepted = await new Promise<boolean>((resolve) => {
          const ui = AppState.uiContext;
          if (!ui) {
            resolve(false);
            return;
          }
          const timer = setTimeout(() => resolve(false), 60000);
          const preview = text.length > 200 ? `${text.slice(0, 200)}…` : text;
          ui.getPromptAction().showDialog({
            title: `${fromDeviceName} 发来剪贴板`,
            message: preview,
            buttons: [
              { text: '忽略', color: '#888888' },
              { text: '复制', color: '#2563EB' }
            ]
          }).then((res) => {
            clearTimeout(timer);
            resolve(res.index === 1);
          }).catch(() => {
            clearTimeout(timer);
            resolve(false);
          });
        });
      }
      if (!accepted) {
        return false;
      }
      let wrote = false;
      try {
        const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
        pasteboard.getSystemPasteboard().setDataSync(data);
        wrote = true;
      } catch {
        try {
          const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
          await pasteboard.getSystemPasteboard().setData(data);
          wrote = true;
        } catch {
          wrote = false;
        }
      }
      AppState.pendingClipboardApply = !wrote;
      AppState.setLastClipboard(fromDeviceName, text);
      const compact = text.replace(/\s+/g, ' ').trim();
      const short = compact.length > 24 ? `${compact.slice(0, 24)}…` : compact;
      AppState.uiContext?.getPromptAction().showToast({
        message: `已复制来自 ${fromDeviceName} 的剪贴板：${short}`
      });
      return true;
    });
    AppState.receiveServer?.setDirectUnpairHandler((fromDeviceId, fromDeviceName) => {
      removePairedDevice(fromDeviceId);
      AppState.discovery.refreshPairedFlags();
      AppState.uiContext?.getPromptAction().showToast({
        message: `${fromDeviceName} 已取消与本机的配对`
      });
    });

    AppState.discovery.loadManualDevices();

    AppState.setRelayMessageHandler((msg) => {
      if (msg.type === 'device_list') {
        AppState.discovery.mergeRelayDevices(msg.devices);
      } else if (msg.type === 'transfer_offer') {
        if (getTrustedAutoReceive() && getPairedDeviceIds().includes(msg.fromDeviceId)) {
          AppState.receiveServer?.registerTransfer(msg.file, '', msg.fromDeviceName, 'relay');
          AppState.relay?.acceptTransfer(msg.transferId, true);
          AppState.uiContext?.getPromptAction().showToast({
            message: `自动接收来自 ${msg.fromDeviceName} 的「${msg.file.fileName}」`
          });
        } else {
          AppState.setPendingOffer({
            transferId: msg.transferId,
            fromDeviceName: msg.fromDeviceName,
            file: msg.file
          });
          this.promptIncomingOffer(msg.transferId, msg.fromDeviceName, msg.file.fileName, msg.file.fileSize);
        }
      } else if (msg.type === 'transfer_token') {
        AppState.receiveServer?.updateTransferToken(msg.transferId, msg.oneTimeToken);
        const relayBase = msg.relayUrl || getRelayHttpUrl();
        if (relayBase && msg.oneTimeToken) {
          AppState.receiveServer?.startRelayStream(relayBase, msg.transferId, msg.oneTimeToken).catch(() => {
            // ignore relay stream error
          });
        }
      } else if (msg.type === 'pair_code') {
        AppState.setPendingPairCode(msg.code);
        if (!AppState.pairPageActive) {
          this.promptPairCode(msg.code);
        }
      } else if (msg.type === 'pair_offer') {
        AppState.setPendingPairOffer(msg);
        if (!AppState.pairPageActive) {
          this.promptPairOffer(msg.fromDeviceId, msg.fromDeviceName, msg.code);
        }
      } else if (msg.type === 'pair_result') {
        const pendingDev = AppState.pendingPairDevice;
        if (msg.ok && msg.pairedDeviceId) {
          addPairedDevice(msg.pairedDeviceId);
          if (pendingDev && pendingDev.deviceId && pendingDev.deviceId !== msg.pairedDeviceId) {
            addPairedDevice(pendingDev.deviceId);
          }
          AppState.discovery.refreshPairedFlags();
        }
        AppState.setPendingPairOffer(null);
        AppState.setPendingPairCode('');
        AppState.uiContext?.getPromptAction().showToast({
          message: msg.ok ? '配对成功，以后可以直接发送' : '配对失败，请重试'
        });
        if (!AppState.pairPageActive) {
          AppState.pendingPairDevice = null;
          if (msg.ok && pendingDev && (!msg.pairedDeviceId || msg.pairedDeviceId === pendingDev.deviceId)) {
            AppState.selectedTarget = pendingDev;
            router.pushUrl({ url: 'pages/SendPage' }).catch(() => {
              // ignore
            });
          }
        }
      }
    });

    AppState.markStoreReady();
  }

  /** 首帧渲染完成后再异步拉起接收服务、局域网组播、Relay 与内嵌 tsnet，避免冷启动卡顿 */
  private async startBackgroundServices(): Promise<void> {
    if (this.servicesStarted) {
      return;
    }
    this.servicesStarted = true;
    if (this.storeReadyPromise) {
      await this.storeReadyPromise;
    }
    try {
      await AppState.receiveServer?.start();
    } catch {
      // ignore listen error
    }
    const addrs = await AppState.discovery.refreshLocalAddresses();
    const lanIp = addrs.lanIp;
    AppState.discovery.startLanDiscovery().catch(() => {
      // ignore multicast failure
    });
    AppState.discovery.startTailscaleProbe();
    if (this.sweepTimer >= 0) {
      clearInterval(this.sweepTimer);
    }
    this.sweepTimer = setInterval(() => AppState.discovery.sweepOffline(), 15000);

    const relayUrl = getRelayUrl();
    if (relayUrl) {
      AppState.initRelay(relayUrl, lanIp, getRelayToken());
      AppState.relay?.connect().catch(() => {
        // Relay 未配置/不可达时不阻塞启动，发现仍靠局域网组播 + 手动 Tailscale。
      });
    }

    // 延迟启动 libtsnet.so Go 运行时，保证首页交互丝滑后再建立 Tailscale 节点
    setTimeout(() => {
      AppState.tsnet.start().catch(() => {
        // ignore tsnet startup error
      });
    }, 250);
  }

  onNewWant(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    const hasFiles = this.extractShareFiles(want);
    if (hasFiles && AppState.uiContext) {
      router.pushUrl({ url: 'pages/SendPage' }).catch(() => {
        // ignore
      });
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (err: BusinessError) => {
      if (err.code) {
        console.error(`加载首页失败: ${JSON.stringify(err)}`);
        return;
      }
      try {
        AppState.uiContext = windowStage.getMainWindowSync().getUIContext();
        if (AppState.pendingShareFiles.length > 0) {
          router.pushUrl({ url: 'pages/SendPage' }).catch(() => {
            // ignore
          });
        }
      } catch {
        // ignore
      }
      setTimeout(() => {
        this.startBackgroundServices().catch(() => {
          // ignore
        });
      }, 120);
    });
  }

  private extractShareFiles(want: Want): boolean {
    const files: PendingShareFile[] = [];
    const params = want.parameters ?? {};
    if (Array.isArray(params['censhare_share_files'])) {
      const passed = params['censhare_share_files'] as PendingShareFile[];
      if (passed.length > 0) {
        AppState.pendingShareFiles = passed;
        return true;
      }
    }
    const rawUris: string[] = [];
    if (typeof want.uri === 'string' && want.uri.length > 0) {
      rawUris.push(want.uri);
    }
    if (typeof params['uri'] === 'string' && (params['uri'] as string).length > 0) {
      rawUris.push(params['uri'] as string);
    }
    if (Array.isArray(params['uris'])) {
      (params['uris'] as string[]).forEach((u: string) => {
        if (typeof u === 'string' && u.length > 0) {
          rawUris.push(u);
        }
      });
    }
    if (Array.isArray(params['ability.params.stream'])) {
      (params['ability.params.stream'] as string[]).forEach((u: string) => {
        if (typeof u === 'string' && u.length > 0) {
          rawUris.push(u);
        }
      });
    }
    const seen = new Set<string>();
    const mime = (typeof want.type === 'string' && want.type) ? want.type : ((params['type'] as string) ?? 'application/octet-stream');
    rawUris.forEach((uri: string) => {
      if (seen.has(uri)) {
        return;
      }
      seen.add(uri);
      const rawName = (uri.split('?')[0] ?? uri).split('/').pop() ?? '未命名文件';
      let decoded = rawName;
      try {
        decoded = decodeURIComponent(rawName);
      } catch {
        decoded = rawName;
      }
      files.push({ uri: uri, fileName: decoded, mimeType: mime });
    });
    if (files.length > 0) {
      AppState.pendingShareFiles = files;
      return true;
    }
    return false;
  }

  private promptIncomingOffer(transferId: string, fromDeviceName: string, fileName: string, fileSize: number): void {
    const ui = AppState.uiContext;
    if (!ui) {
      return;
    }
    const sizeText = fileSize < 1024
      ? `${fileSize} B`
      : fileSize < 1024 * 1024
        ? `${(fileSize / 1024).toFixed(1)} KB`
        : `${(fileSize / 1024 / 1024).toFixed(1)} MB`;
    ui.getPromptAction().showDialog({
      title: '收到文件邀请',
      message: `${fromDeviceName} 想发送「${fileName}」（${sizeText}），是否接收？`,
      buttons: [
        { text: '拒绝', color: '#888888' },
        { text: '接收', color: '#0B5FFF' }
      ]
    }).then((res) => {
      const accepted = res.index === 1;
      AppState.resolveOffer(transferId, accepted);
      if (accepted) {
        router.pushUrl({ url: 'pages/ReceivePage' }).catch(() => {
          // ignore
        });
      }
    }).catch(() => {
      // ignore if user dismisses or navigates manually
    });
  }

  private promptPairCode(code: string): void {
    const ui = AppState.uiContext;
    if (!ui) {
      return;
    }
    ui.getPromptAction().showDialog({
      title: '配对码',
      message: `请让对方在他的设备上确认下面的 6 位配对码：\n\n${code}\n\n10 分钟内有效，对方确认后会自动完成配对。`,
      buttons: [
        { text: '知道了', color: '#0B5FFF' }
      ]
    }).catch(() => {
      // ignore
    });
  }

  private promptPairOffer(fromDeviceId: string, fromDeviceName: string, code: string): void {
    const ui = AppState.uiContext;
    if (!ui) {
      return;
    }
    ui.getPromptAction().showDialog({
      title: `${fromDeviceName} 请求配对`,
      message: `请核对对方屏幕上的 6 位配对码是否一致：\n\n${code}`,
      buttons: [
        { text: '取消', color: '#888888' },
        { text: '确认配对', color: '#0B5FFF' }
      ]
    }).then((res) => {
      if (res.index === 1) {
        AppState.relay?.pairConfirm(fromDeviceId, code);
      }
    }).catch(() => {
      // ignore
    });
  }

  onForeground(): void {
    AppState.discovery.setForeground(true);
    AppState.tsnet.setForeground(true);
    AppState.discovery.refreshLocalAddresses().then((addrs) => {
      AppState.relay?.updateLanIp(addrs.lanIp);
    }).catch(() => {
      // ignore
    });
    if (AppState.pendingClipboardApply && AppState.lastClipboardText) {
      try {
        const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, AppState.lastClipboardText);
        pasteboard.getSystemPasteboard().setDataSync(data);
        AppState.pendingClipboardApply = false;
      } catch {
        // retry on manual copy click
      }
    }
  }

  onBackground(): void {
    AppState.discovery.setForeground(false);
    AppState.tsnet.setForeground(false);
    flushStoreNow().catch(() => {
      // ignore
    });
  }

  async onDestroy(): Promise<void> {
    if (this.sweepTimer >= 0) {
      clearInterval(this.sweepTimer);
      this.sweepTimer = -1;
    }
    AppState.tsnet.stop();
    await AppState.discovery.stop();
    await AppState.relay?.disconnect();
    await AppState.receiveServer?.stop();
    await flushStoreNow();
  }
}
