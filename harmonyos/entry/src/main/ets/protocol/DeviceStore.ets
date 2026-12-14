/**
 * 本机设备身份与本地持久化（带内存写穿缓存，避免高频热路径重复 Sync 读盘与 JSON.parse 导致 UI 卡顿）。
 * deviceId 为 UUID v4，首次生成后保存在 Preferences 里，不变。
 */
import preferences from '@ohos.data.preferences';
import common from '@ohos.app.ability.common';
import { DeviceInfo, DiscoveredDevice, PeerAddress, TransferHistoryItem, PROTOCOL_VERSION } from './Types';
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
let flushTimer: number = -1;

// 内存缓存：initStore 时加载一次，读取 O(1) 零 I/O，写入先更新内存再防抖异步刷盘
let cDeviceId: string = '';
let cDeviceName: string = '';
let cRelayUrl: string = '';
let cRelayToken: string = '';
let cTailscaleIp: string = '';
let cTailscaleEnabled: boolean = true;
let cTailscaleAuthKey: string = '';
let cTailscaleControlUrl: string = '';
let cTrustedAutoReceive: boolean = true;
let cManualDevices: DiscoveredDevice[] = [];
let cPairedDeviceIds: string[] = [];
let cHistory: TransferHistoryItem[] = [];

function scheduleFlush(): void {
  if (!store) {
    return;
  }
  if (flushTimer >= 0) {
    clearTimeout(flushTimer);
  }
  flushTimer = setTimeout(() => {
    flushTimer = -1;
    store?.flush().catch(() => {
      // ignore flush error
    });
  }, 200);
}

/** 立即刷盘（在 Ability 销毁或进入后台前调用，避免防抖窗口内丢失最新设置/配对状态） */
export async function flushStoreNow(): Promise<void> {
  if (flushTimer >= 0) {
    clearTimeout(flushTimer);
    flushTimer = -1;
  }
  if (!store) {
    return;
  }
  try {
    await store.flush();
  } catch {
    // ignore flush error
  }
}

function defaultDeviceName(): string {
  if (deviceInfo.deviceType === 'tablet') {
    return deviceInfo.marketName || 'MatePad';
  }
  return deviceInfo.marketName || 'nova 14 Pro';
}

function uuidV4(): string {
  const hex = (n: number): string => {
    let s = '';
    for (let i = 0; i < n; i++) {
      s += Math.floor(Math.random() * 16).toString(16);
    }
    return s;
  };
  return `${hex(8)}-${hex(4)}-4${hex(3)}-${['8', '9', 'a', 'b'][Math.floor(Math.random() * 4)]}${hex(3)}-${hex(12)}`;
}

export async function initStore(context: common.Context): Promise<void> {
  if (store) {
    return;
  }
  store = await preferences.getPreferences(context, STORE_NAME);

  cDeviceId = (await store.get(KEY_DEVICE_ID, '')) as string;
  if (!cDeviceId) {
    cDeviceId = uuidV4();
    await store.put(KEY_DEVICE_ID, cDeviceId);
    scheduleFlush();
  }
  cDeviceName = ((await store.get(KEY_DEVICE_NAME, '')) as string) || defaultDeviceName();
  cRelayUrl = ((await store.get(KEY_RELAY_URL, '')) as string) || DEFAULT_RELAY_WS_URL;
  cRelayToken = ((await store.get(KEY_RELAY_TOKEN, '')) as string) || '';
  cTailscaleIp = ((await store.get(KEY_TAILSCALE_IP, '')) as string) || '';
  cTailscaleEnabled = ((await store.get(KEY_TAILSCALE_ENABLED, true)) as boolean) ?? true;
  cTailscaleAuthKey = ((await store.get(KEY_TAILSCALE_AUTH_KEY, '')) as string) || '';
  cTailscaleControlUrl = ((await store.get(KEY_TAILSCALE_CONTROL_URL, '')) as string) || '';
  cTrustedAutoReceive = ((await store.get(KEY_TRUSTED_AUTO_RECEIVE, true)) as boolean) ?? true;

  try {
    cManualDevices = JSON.parse(((await store.get(KEY_MANUAL_DEVICES, '[]')) as string) || '[]') as DiscoveredDevice[];
  } catch {
    cManualDevices = [];
  }
  try {
    cPairedDeviceIds = JSON.parse(((await store.get(KEY_PAIRED_DEVICES, '[]')) as string) || '[]') as string[];
  } catch {
    cPairedDeviceIds = [];
  }
  try {
    cHistory = JSON.parse(((await store.get(KEY_HISTORY, '[]')) as string) || '[]') as TransferHistoryItem[];
  } catch {
    cHistory = [];
  }
}

export function getDeviceId(): string {
  if (!cDeviceId) {
    cDeviceId = uuidV4();
    store?.putSync(KEY_DEVICE_ID, cDeviceId);
    scheduleFlush();
  }
  return cDeviceId;
}

export function getDeviceName(): string {
  return cDeviceName || defaultDeviceName();
}

export function setDeviceName(name: string): void {
  if (cDeviceName === name) {
    return;
  }
  cDeviceName = name;
  store?.putSync(KEY_DEVICE_NAME, name);
  scheduleFlush();
}

export const DEFAULT_RELAY_WS_URL = '';
export const DEFAULT_RELAY_HTTP_URL = '';

export function getRelayUrl(): string {
  return cRelayUrl;
}

export function getRelayHttpUrl(): string {
  return getRelayUrl().replace('wss://', 'https://').replace('ws://', 'http://').replace(/\/ws$/, '');
}

export function setRelayUrl(url: string): void {
  if (cRelayUrl === url) {
    return;
  }
  cRelayUrl = url;
  store?.putSync(KEY_RELAY_URL, url);
  scheduleFlush();
}

export function getRelayToken(): string {
  return cRelayToken;
}

export function setRelayToken(token: string): void {
  if (cRelayToken === token) {
    return;
  }
  cRelayToken = token;
  store?.putSync(KEY_RELAY_TOKEN, token);
  scheduleFlush();
}

export function getTailscaleIp(): string {
  return cTailscaleIp;
}

export function setTailscaleIp(ip: string): void {
  if (cTailscaleIp === ip) {
    return;
  }
  cTailscaleIp = ip;
  store?.putSync(KEY_TAILSCALE_IP, ip);
  scheduleFlush();
}

export function getTailscaleEnabled(): boolean {
  return cTailscaleEnabled;
}

export function setTailscaleEnabled(v: boolean): void {
  if (cTailscaleEnabled === v) {
    return;
  }
  cTailscaleEnabled = v;
  store?.putSync(KEY_TAILSCALE_ENABLED, v);
  scheduleFlush();
}

export function getTailscaleAuthKey(): string {
  return cTailscaleAuthKey;
}

export function setTailscaleAuthKey(key: string): void {
  const trimmed = key.trim();
  if (cTailscaleAuthKey === trimmed) {
    return;
  }
  cTailscaleAuthKey = trimmed;
  store?.putSync(KEY_TAILSCALE_AUTH_KEY, trimmed);
  scheduleFlush();
}

export function getTailscaleControlUrl(): string {
  return cTailscaleControlUrl;
}

export function setTailscaleControlUrl(url: string): void {
  const trimmed = url.trim();
  if (cTailscaleControlUrl === trimmed) {
    return;
  }
  cTailscaleControlUrl = trimmed;
  store?.putSync(KEY_TAILSCALE_CONTROL_URL, trimmed);
  scheduleFlush();
}

export function getTrustedAutoReceive(): boolean {
  return cTrustedAutoReceive;
}

export function setTrustedAutoReceive(v: boolean): void {
  if (cTrustedAutoReceive === v) {
    return;
  }
  cTrustedAutoReceive = v;
  store?.putSync(KEY_TRUSTED_AUTO_RECEIVE, v);
  scheduleFlush();
}

export function getManualDevices(): DiscoveredDevice[] {
  return cManualDevices.slice();
}

export function saveManualDevices(list: DiscoveredDevice[]): void {
  cManualDevices = list.slice();
  store?.putSync(KEY_MANUAL_DEVICES, JSON.stringify(cManualDevices));
  scheduleFlush();
}

export function getPairedDeviceIds(): string[] {
  return cPairedDeviceIds;
}

export function addPairedDevice(deviceId: string): void {
  if (!cPairedDeviceIds.includes(deviceId)) {
    cPairedDeviceIds = [...cPairedDeviceIds, deviceId];
    store?.putSync(KEY_PAIRED_DEVICES, JSON.stringify(cPairedDeviceIds));
    scheduleFlush();
  }
}

export function removePairedDevice(deviceId: string): void {
  if (cPairedDeviceIds.includes(deviceId)) {
    cPairedDeviceIds = cPairedDeviceIds.filter((id: string) => id !== deviceId);
    store?.putSync(KEY_PAIRED_DEVICES, JSON.stringify(cPairedDeviceIds));
    scheduleFlush();
  }
}

export function getHistory(): TransferHistoryItem[] {
  return cHistory.slice();
}

export function addHistory(item: TransferHistoryItem): void {
  cHistory = [item, ...cHistory].slice(0, 100);
  store?.putSync(KEY_HISTORY, JSON.stringify(cHistory));
  scheduleFlush();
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
