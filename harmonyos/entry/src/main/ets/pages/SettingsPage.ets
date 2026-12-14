/**
 * 设置页：设备名、Relay 地址、Tailscale IP、手动添加设备、
 * 信任设备自动接收、传输历史。
 *
 * Tailscale 说明：HarmonyOS 上 Tailscale 由 ClashBox 出站提供，
 * 应用无法直接读取 ClashBox 的 Tailscale IP，请在这里填一次
 * 本机的 100.x 地址；对方的 Tailscale IP 用“手动添加设备”填。
 */
import common from '@ohos.app.ability.common';
import Want from '@ohos.app.ability.Want';
import { AppState } from '../common/AppState';
import {
  getDeviceName, setDeviceName, getRelayUrl, setRelayUrl,
  getRelayToken, setRelayToken,
  getTailscaleIp, setTailscaleIp,
  getTailscaleEnabled, setTailscaleEnabled,
  getTailscaleAuthKey, setTailscaleAuthKey,
  getTailscaleControlUrl, setTailscaleControlUrl,
  getTrustedAutoReceive,
  setTrustedAutoReceive, getManualDevices, saveManualDevices,
  getHistory, getDeviceId
} from '../protocol/DeviceStore';
import { DiscoveredDevice, isTailscaleIp } from '../protocol/Types';

@Entry
@Component
struct SettingsPage {
  @State deviceName: string = '';
  @State relayUrl: string = '';
  @State relayToken: string = '';
  @State tailscaleIp: string = '';
  @State tailscaleEnabled: boolean = true;
  @State tailscaleAuthKey: string = '';
  @State tailscaleControlUrl: string = '';
  @State tsnetLabel: string = '未启动';
  @State tsnetAuthUrl: string = '';
  @State autoReceive: boolean = false;
  @State deviceId: string = '';
  @State manualDevices: DiscoveredDevice[] = [];
  @State manualName: string = '';
  @State manualIp: string = '';
  @State manualMsg: string = '';
  private nameDirty: boolean = false;

  private tsnetHandler = (): void => {
    this.refreshTsnetStatus();
  };

  aboutToAppear(): void {
    this.deviceName = getDeviceName();
    this.relayUrl = getRelayUrl();
    this.relayToken = getRelayToken();
    this.tailscaleIp = getTailscaleIp();
    this.tailscaleEnabled = getTailscaleEnabled();
    this.tailscaleAuthKey = getTailscaleAuthKey();
    this.tailscaleControlUrl = getTailscaleControlUrl();
    this.autoReceive = getTrustedAutoReceive();
    this.deviceId = getDeviceId();
    this.manualDevices = getManualDevices();
    this.refreshTsnetStatus();
    AppState.tsnet?.addListener(this.tsnetHandler);
  }

  aboutToDisappear(): void {
    AppState.tsnet?.removeListener(this.tsnetHandler);
    if (this.nameDirty) {
      this.nameDirty = false;
      AppState.relay?.refreshRegistration();
    }
  }

  refreshTsnetStatus(): void {
    const bridge = AppState.tsnet;
    if (bridge) {
      this.tsnetLabel = bridge.statusLabel();
      this.tsnetAuthUrl = bridge.latestStatus.state === 'needs_auth' ? (bridge.latestStatus.authUrl ?? '') : '';
      const ip = bridge.currentIp();
      if (ip) {
        this.tailscaleIp = ip;
      }
    }
  }

  addManualDevice(): void {
    const ip = this.manualIp.trim();
    const name = this.manualName.trim() || ip;
    if (!isTailscaleIp(ip)) {
      this.manualMsg = '请输入有效的 Tailscale IP（100.64.0.0/10）';
      return;
    }
    const device: DiscoveredDevice = {
      deviceId: `manual-${ip}`,
      deviceName: name,
      platform: 'android', // 手动设备平台未知，默认显示为安卓，可在配对后由对方上报纠正
      model: '手动添加',
      osVersion: '',
      appVersion: '1.0.0',
      addresses: [{ kind: 'tailscale', ip: ip, port: 53317 }],
      source: 'tailscale',
      bestTier: 'tailscale',
      online: true,
      manual: true,
      paired: false
    };
    const list = getManualDevices();
    if (!list.some((d: DiscoveredDevice) => d.deviceId === device.deviceId)) {
      list.push(device);
      saveManualDevices(list);
    }
    this.manualDevices = list;
    AppState.discovery.loadManualDevices();
    this.manualName = '';
    this.manualIp = '';
    this.manualMsg = '已添加，可在首页设备列表里看到';
  }

  removeManualDevice(deviceId: string): void {
    const list = getManualDevices().filter((d: DiscoveredDevice) => d.deviceId !== deviceId);
    saveManualDevices(list);
    this.manualDevices = list;
    AppState.discovery.removeManualDevice(deviceId);
    AppState.discovery.loadManualDevices();
  }

  build(): void {
    Navigation() {
      Scroll() {
        Column({ space: 14 }) {
          // 本机
          Column({ space: 8 }) {
            Text('本机')
              .fontSize(15.5)
              .fontWeight(FontWeight.Bold)
              .fontColor('#0F172A')
              .width('100%')
            Text(`设备 ID：${this.deviceId}`)
              .fontSize(12)
              .fontColor('#64748B')
              .width('100%')
            TextInput({ text: this.deviceName, placeholder: '设备名，如 nova14pro' })
              .width('100%')
              .backgroundColor('#F8FAFC')
              .borderRadius(10)
              .onChange((v: string) => {
                if (v !== this.deviceName) {
                  this.deviceName = v;
                  this.nameDirty = true;
                  setDeviceName(v);
                }
              })
          }
          .width('100%')
          .padding(14)
          .backgroundColor('#FFFFFF')
          .border({ width: 1, color: '#E5EAF2', radius: 16 })

          // Relay
          Column({ space: 8 }) {
            Text('中转服务器（Relay）')
              .fontSize(15.5)
              .fontWeight(FontWeight.Bold)
              .fontColor('#0F172A')
              .width('100%')
            Text('仅作发现兜底与中转兜底。直连可用时绝不走中转。')
              .fontSize(12)
              .fontColor('#64748B')
              .width('100%')
            TextInput({ text: this.relayUrl, placeholder: 'wss://relay.example.com/ws' })
              .width('100%')
              .backgroundColor('#F8FAFC')
              .borderRadius(10)
              .onChange((v: string) => {
                if (v !== this.relayUrl) {
                  this.relayUrl = v;
                  setRelayUrl(v);
                }
              })
            TextInput({ text: this.relayToken, placeholder: '中转口令（留空表示无口令）' })
              .width('100%')
              .type(InputType.Password)
              .backgroundColor('#F8FAFC')
              .borderRadius(10)
              .onChange((v: string) => {
                if (v !== this.relayToken) {
                  this.relayToken = v;
                  setRelayToken(v);
                }
              })
            Button('连接中转服务器')
              .width('100%')
              .height(40)
              .backgroundColor('#2563EB')
              .onClick(() => {
                const url = this.relayUrl.trim();
                if (!url) {
                  this.getUIContext().getPromptAction().showToast({ message: '请先填写 Relay 地址' });
                  return;
                }
                AppState.initRelay(url, AppState.discovery.getLanIp(), this.relayToken.trim());
                AppState.relay?.connect().then(() => {
                  this.getUIContext().getPromptAction().showToast({ message: '正在连接中转服务器…' });
                }).catch((e: Error) => {
                  this.getUIContext().getPromptAction().showToast({ message: `连接失败：${e.message ?? ''}` });
                });
              })
          }
          .width('100%')
          .padding(14)
          .backgroundColor('#FFFFFF')
          .border({ width: 1, color: '#E5EAF2', radius: 16 })

          // 内嵌 Tailscale
          Column({ space: 8 }) {
            Row() {
              Text('内嵌 Tailscale（独立节点）')
                .fontSize(15.5)
                .fontWeight(FontWeight.Bold)
                .fontColor('#0F172A')
                .layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: this.tailscaleEnabled })
                .selectedColor('#2563EB')
                .onChange((isOn: boolean) => {
                  if (isOn === this.tailscaleEnabled) {
                    return;
                  }
                  this.tailscaleEnabled = isOn;
                  setTailscaleEnabled(isOn);
                  if (isOn) {
                    AppState.tsnet?.start();
                  } else {
                    AppState.tsnet?.stop();
                  }
                })
            }
            .width('100%')

            Text(`状态：${this.tsnetLabel}`)
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.tsnetLabel.startsWith('已连接') ? '#059669' : '#64748B')
              .width('100%')

            if (this.tsnetAuthUrl) {
              Button('点此打开浏览器授权 Tailscale')
                .width('100%')
                .height(40)
                .backgroundColor('#2563EB')
                .onClick(() => {
                  const trimmed = this.tsnetAuthUrl.trim();
                  if (!trimmed.startsWith('https://') && !trimmed.startsWith('http://')) {
                    return;
                  }
                  const ctx = getContext(this) as common.UIAbilityContext;
                  const want: Want = {
                    action: 'ohos.want.action.viewData',
                    uri: trimmed
                  };
                  ctx.startAbility(want).catch(() => {});
                })
            }

            TextInput({ text: this.tailscaleControlUrl, placeholder: '控制服务器地址（留空走官方，填 Headscale 地址）' })
              .width('100%')
              .backgroundColor('#F8FAFC')
              .borderRadius(10)
              .onChange((v: string) => {
                if (v !== this.tailscaleControlUrl) {
                  this.tailscaleControlUrl = v;
                  setTailscaleControlUrl(v);
                }
              })
            TextInput({ text: this.tailscaleAuthKey, placeholder: 'Auth Key（可选，留空走浏览器授权）' })
              .width('100%')
              .type(InputType.Password)
              .backgroundColor('#F8FAFC')
              .borderRadius(10)
              .onChange((v: string) => {
                if (v !== this.tailscaleAuthKey) {
                  this.tailscaleAuthKey = v;
                  setTailscaleAuthKey(v);
                }
              })
            TextInput({ text: this.tailscaleIp, placeholder: '本机 Tailscale IP（连接后自动获取）' })
              .width('100%')
              .backgroundColor('#F8FAFC')
              .borderRadius(10)
              .onChange((v: string) => {
                if (v !== this.tailscaleIp) {
                  this.tailscaleIp = v;
                  setTailscaleIp(v);
                }
              })
            Button('重启内嵌 Tailscale 节点')
              .width('100%')
              .height(40)
              .fontColor('#1E293B')
              .backgroundColor('#F1F5F9')
              .onClick(() => {
                AppState.tsnet?.start();
              })
          }
          .width('100%')
          .padding(14)
          .backgroundColor('#FFFFFF')
          .border({ width: 1, color: '#E5EAF2', radius: 16 })

          // 手动添加设备
          Column({ space: 8 }) {
            Text('手动添加设备（Tailscale IP）')
              .fontSize(15.5)
              .fontWeight(FontWeight.Bold)
              .fontColor('#0F172A')
              .width('100%')
            Text('跨网保底：填对方的 Tailscale IP + 端口 53317，保存后直接在首页列表里选。')
              .fontSize(12)
              .fontColor('#64748B')
              .width('100%')
            TextInput({ text: this.manualName, placeholder: '设备名，如 Pixel9Pro' })
              .width('100%')
              .backgroundColor('#F8FAFC')
              .borderRadius(10)
              .onChange((v: string) => { this.manualName = v; })
            TextInput({ text: this.manualIp, placeholder: '对方 Tailscale IP，如 100.64.0.20' })
              .width('100%')
              .backgroundColor('#F8FAFC')
              .borderRadius(10)
              .onChange((v: string) => { this.manualIp = v; })
            Button('添加设备')
              .width('100%')
              .height(40)
              .backgroundColor('#2563EB')
              .onClick(() => this.addManualDevice())
            if (this.manualMsg) {
              Text(this.manualMsg)
                .fontSize(12)
                .fontColor('#059669')
                .width('100%')
            }
            ForEach(this.manualDevices, (d: DiscoveredDevice) => {
              Row() {
                Text(`${d.deviceName} · ${d.addresses[0]?.ip ?? ''}`)
                  .fontSize(13.5)
                  .fontColor('#1E293B')
                  .layoutWeight(1)
                Button('删除')
                  .height(30)
                  .fontSize(12)
                  .fontColor('#DC2626')
                  .backgroundColor('#FEF2F2')
                  .onClick(() => this.removeManualDevice(d.deviceId))
              }
              .width('100%')
            }, (d: DiscoveredDevice) => d.deviceId)
          }
          .width('100%')
          .padding(14)
          .backgroundColor('#FFFFFF')
          .border({ width: 1, color: '#E5EAF2', radius: 16 })

          // 接收策略
          Column({ space: 8 }) {
            Text('接收策略')
              .fontSize(15.5)
              .fontWeight(FontWeight.Bold)
              .fontColor('#0F172A')
              .width('100%')
            Row() {
              Text('信任设备后自动接收')
                .fontSize(14.5)
                .fontColor('#1E293B')
                .layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: this.autoReceive })
                .selectedColor('#2563EB')
                .onChange((on: boolean) => {
                  if (on === this.autoReceive) {
                    return;
                  }
                  this.autoReceive = on;
                  setTrustedAutoReceive(on);
                })
            }
            .width('100%')
            Text('默认开启：配对过的设备发来的文件和剪贴板自动接收。关闭后每次接收都要手动确认。')
              .fontSize(12)
              .fontColor('#64748B')
              .width('100%')
          }
          .width('100%')
          .padding(14)
          .backgroundColor('#FFFFFF')
          .border({ width: 1, color: '#E5EAF2', radius: 16 })

          Text(`本地传输记录 ${getHistory().length} 条，仅保存在本机，不上传。`)
            .fontSize(12)
            .fontColor('#94A3B8')
            .width('100%')
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 20 })
      }
      .width('100%')
      .height('100%')
      .backgroundColor('#F4F6FA')
    }
    .title('设置')
    .titleMode(NavigationTitleMode.Mini)
  }
}
