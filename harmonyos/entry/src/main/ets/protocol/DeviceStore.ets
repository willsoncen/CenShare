/**
 * 本机设备身份与本地持久化。
 * deviceId 为 UUID v4，首次生成后保存在 Preferences 里，不变。
 * 配对过的设备、手动添加的 Tailscale 收藏设备、传输历史都存在本地，
 * 不上传 Relay（Relay 只做内存注册表，重启即清空）。
 */
import preferences from '@ohos.data.preferences';
import common from '@ohos.app.ability.common';
import { DeviceInfo, DiscoveredDevice, PeerAddress, TransferHistoryItem } from './Types';
import { PROTOCOL_VERSION } from './Types';
import deviceInfo from '@ohos.deviceInfo';

const STORE_NAME = 'censhare';
const KEY_DEVICE_ID = 'deviceId';
const KEY_DEVICE_NAME = 'deviceName';
const KEY_RELAY_URL = 'relayUrl';
const KEY_RELAY_TOKEN = 'relayToken';
const KEY_TAILSCALE_IP = 'tailscaleIp';
const KEY_TAILSCALE_ENABLED = 'tailscaleEnabled';
const KEY_TAILSCALE_AUTH_KEY = 'tailscaleAuthKey';
const KEY_TAILSCALE_CONTROL_URL = 'tailscaleControlUrl';
const KEY_TRUSTED_AUTO_RECEIVE = 'trustedAutoReceive';
const KEY_MANUAL_DEVICES = 'manualDevices';
const KEY_PAIRED_DEVICES = 'pairedDevices';
const KEY_HISTORY = 'history';

let store: preferences.Preferences | null = null;

export async function initStore(context: common.Context): Promise<void> {
  if (store) {
    return;
  }
  store = await preferences.getPreferences(context, STORE_NAME);
}

function uuidV4(): string {
  // HarmonyOS 没有 crypto.randomUUID() 的稳定等价物时，用时间戳 + 随机数拼 UUID v4 格式。
  const hex = (n: number): string => {
    let s = '';
    for (let i = 0; i < n; i++) {
      s += Math.floor(Math.random() * 16).toString(16);
    }
    return s;
  };
  return `${hex(8)}-${hex(4)}-4${hex(3)}-${['8', '9', 'a', 'b'][Math.floor(Math.random() * 4)]}${hex(3)}-${hex(12)}`;
}

export function getDeviceId(): string {
  let id = store?.getSync(KEY_DEVICE_ID, '') as string;
  if (!id) {
    id = uuidV4();
    store?.putSync(KEY_DEVICE_ID, id);
    store?.flush();
  }
  return id;
}

export function getDeviceName(): string {
  const saved = store?.getSync(KEY_DEVICE_NAME, '') as string;
  if (saved) {
    return saved;
  }
  if (deviceInfo.deviceType === 'tablet') {
    return deviceInfo.marketName || 'MatePad';
  }
  return deviceInfo.marketName || 'nova 14 Pro';
}

export function setDeviceName(name: string): void {
  store?.putSync(KEY_DEVICE_NAME, name);
  store?.flush();
}

/** 默认中转：缺省为空串，用户在设置里自己填（存在本机 Preferences 里），不写死真实地址，也不用占位地址当缺省值 */
export const DEFAULT_RELAY_WS_URL = '';
export const DEFAULT_RELAY_HTTP_URL = '';

export function getRelayUrl(): string {
  // 缺省为空串；用户在设置里填后才有值，未填时 Relay 不连接。
  return (store?.getSync(KEY_RELAY_URL, '') as string) || DEFAULT_RELAY_WS_URL;
}

export function getRelayHttpUrl(): string {
  // 由 WS 地址推导：wss://host/ws → https://host（与用户填的地址保持一致）。
  return getRelayUrl().replace('wss://', 'https://').replace('ws://', 'http://').replace(/\/ws$/, '');
}

export function setRelayUrl(url: string): void {
  store?.putSync(KEY_RELAY_URL, url);
  store?.flush();
}

/**
 * 中转口令（防蹭用）：只存在本机 Preferences 里，用户在设置页填，
 * 代码里不写死。缺省为空，表示不带口令连接。
 */
export function getRelayToken(): string {
  return (store?.getSync(KEY_RELAY_TOKEN, '') as string) || '';
}

export function setRelayToken(token: string): void {
  store?.putSync(KEY_RELAY_TOKEN, token);
  store?.flush();
}

/**
 * 本机 Tailscale IP（100.x）。
 * HarmonyOS 上 Tailscale 由 ClashBox 出站提供，应用无法直接读取 ClashBox 的
 * Tailscale 接口地址，因此默认由用户在设置里填一次；以后若 ClashBox 暴露
 * 本地查询接口，可在此改为自动读取。
 */
export function getTailscaleIp(): string {
  return (store?.getSync(KEY_TAILSCALE_IP, '') as string) || '';
}

export function setTailscaleIp(ip: string): void {
  store?.putSync(KEY_TAILSCALE_IP, ip);
  store?.flush();
}

export function getTailscaleEnabled(): boolean {
  return (store?.getSync(KEY_TAILSCALE_ENABLED, true) as boolean) ?? true;
}

export function setTailscaleEnabled(v: boolean): void {
  store?.putSync(KEY_TAILSCALE_ENABLED, v);
  store?.flush();
}

export function getTailscaleAuthKey(): string {
  return (store?.getSync(KEY_TAILSCALE_AUTH_KEY, '') as string) || '';
}

export function setTailscaleAuthKey(key: string): void {
  store?.putSync(KEY_TAILSCALE_AUTH_KEY, key.trim());
  store?.flush();
}

export function getTailscaleControlUrl(): string {
  return (store?.getSync(KEY_TAILSCALE_CONTROL_URL, '') as string) || '';
}

export function setTailscaleControlUrl(url: string): void {
  store?.putSync(KEY_TAILSCALE_CONTROL_URL, url.trim());
  store?.flush();
}

/** 信任设备后自动接收（配对设备默认开） */
export function getTrustedAutoReceive(): boolean {
  return (store?.getSync(KEY_TRUSTED_AUTO_RECEIVE, true) as boolean) ?? true;
}

export function setTrustedAutoReceive(v: boolean): void {
  store?.putSync(KEY_TRUSTED_AUTO_RECEIVE, v);
  store?.flush();
}

export function getManualDevices(): DiscoveredDevice[] {
  const raw = (store?.getSync(KEY_MANUAL_DEVICES, '[]') as string) || '[]';
  try {
    return JSON.parse(raw) as DiscoveredDevice[];
  } catch {
    return [];
  }
}

export function saveManualDevices(list: DiscoveredDevice[]): void {
  store?.putSync(KEY_MANUAL_DEVICES, JSON.stringify(list));
  store?.flush();
}

export function getPairedDeviceIds(): string[] {
  const raw = (store?.getSync(KEY_PAIRED_DEVICES, '[]') as string) || '[]';
  try {
    return JSON.parse(raw) as string[];
  } catch {
    return [];
  }
}

export function addPairedDevice(deviceId: string): void {
  const list = getPairedDeviceIds();
  if (!list.includes(deviceId)) {
    list.push(deviceId);
    store?.putSync(KEY_PAIRED_DEVICES, JSON.stringify(list));
    store?.flush();
  }
}

export function removePairedDevice(deviceId: string): void {
  const list = getPairedDeviceIds().filter((id: string) => id !== deviceId);
  store?.putSync(KEY_PAIRED_DEVICES, JSON.stringify(list));
  store?.flush();
}

export function getHistory(): TransferHistoryItem[] {
  const raw = (store?.getSync(KEY_HISTORY, '[]') as string) || '[]';
  try {
    return JSON.parse(raw) as TransferHistoryItem[];
  } catch {
    return [];
  }
}

export function addHistory(item: TransferHistoryItem): void {
  const list = getHistory();
  list.unshift(item);
  store?.putSync(KEY_HISTORY, JSON.stringify(list.slice(0, 100)));
  store?.flush();
}

export function buildSelfDevice(lanIp: string): DeviceInfo {
  const addresses: PeerAddress[] = [];
  if (lanIp) {
    addresses.push({ kind: 'lan', ip: lanIp, port: 53317 });
  }
  const tsIp = getTailscaleIp();
  if (tsIp) {
    addresses.push({ kind: 'tailscale', ip: tsIp, port: 53317 });
  }
  return {
    deviceId: getDeviceId(),
    deviceName: getDeviceName(),
    platform: 'harmonyos',
    model: deviceInfo.marketName || deviceInfo.productModel || (deviceInfo.deviceType === 'tablet' ? 'MatePad' : 'nova 14 Pro'),
    osVersion: `HarmonyOS ${deviceInfo.osFullName ?? ''}`.trim(),
    appVersion: PROTOCOL_VERSION,
    addresses: addresses
  };
}
