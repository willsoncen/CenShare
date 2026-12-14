/**
 * 内嵌 Tailscale (tsnet) ArkTS 桥接：
 * - 加载 libtsnet_napi.so，通过 @ohos.net.connection 注入接口列表（绕过 netlink 权限限制）；
 * - 轮询状态（stopped / starting / needs_auth / connected / error），
 *   拿到 100.x IP 与本地 HTTP 代理端口后通知 DiscoveryManager 探测同 tailnet 设备。
 */
import tsnetNapi from 'libtsnet_napi.so';
import common from '@ohos.app.ability.common';
import connection from '@ohos.net.connection';
import {
  getDeviceName,
  getTailscaleAuthKey,
  getTailscaleControlUrl,
  getTailscaleEnabled,
  setTailscaleIp
} from './DeviceStore';
import { TRANSFER_PORT } from './Types';

export interface TsnetStatus {
  state: string; // 'stopped' | 'starting' | 'needs_auth' | 'connected' | 'error'
  ip?: string;
  proxyPort?: number;
  authUrl?: string;
  error?: string;
}

interface OhosIface {
  name: string;
  index: number;
  mtu: number;
  up: boolean;
  loopback: boolean;
  multicast: boolean;
  addrs: string[];
}

export type TsnetListener = (st: TsnetStatus) => void;

export class TsnetBridge {
  private static _instance: TsnetBridge | null = null;
  static get instance(): TsnetBridge | null {
    return TsnetBridge._instance;
  }

  private context: common.Context | null = null;
  private pollTimer: number = -1;
  private pollIntervalMs: number = 1500;
  private inForeground: boolean = true;
  private listeners: TsnetListener[] = [];
  latestStatus: TsnetStatus = { state: 'stopped' };

  constructor(context: common.Context | null = null) {
    this.context = context;
    TsnetBridge._instance = this;
  }

  setContext(context: common.Context): void {
    this.context = context;
  }

  setForeground(fg: boolean): void {
    if (this.inForeground === fg) {
      return;
    }
    this.inForeground = fg;
    if (fg) {
      if (this.latestStatus.state !== 'stopped') {
        this.pushInterfaces().catch(() => {
          // ignore
        });
        this.pollOnce();
        this.schedulePolling(this.latestStatus.state === 'connected' ? 10000 : 1500);
      }
    } else {
      this.stopPolling();
    }
  }

  addListener(l: TsnetListener): void {
    this.listeners.push(l);
  }

  removeListener(l: TsnetListener): void {
    this.listeners = this.listeners.filter((item: TsnetListener) => item !== l);
  }

  currentIp(): string | undefined {
    return this.latestStatus.state === 'connected' ? this.latestStatus.ip : undefined;
  }

  currentProxyPort(): number {
    return this.latestStatus.state === 'connected' ? (this.latestStatus.proxyPort ?? 0) : 0;
  }

  statusLabel(): string {
    switch (this.latestStatus.state) {
      case 'connected':
        return `已连接 ${this.latestStatus.ip ?? ''}`.trim();
      case 'needs_auth':
        return '需要浏览器授权';
      case 'starting':
        return '正在启动…';
      case 'error':
        return `异常：${this.latestStatus.error ?? '未知错误'}`;
      default:
        return '未启动';
    }
  }

  async start(): Promise<void> {
    if (!this.context) {
      this.latestStatus = { state: 'error', error: 'context 未初始化' };
      this.emit();
      return;
    }
    if (!getTailscaleEnabled()) {
      this.stop();
      return;
    }
    this.latestStatus = { state: 'starting' };
    this.emit();
    try {
      await this.pushInterfaces();
      const stateDir = `${this.context.filesDir}/tsnet`;
      tsnetNapi.start(
        stateDir,
        getDeviceName(),
        getTailscaleAuthKey(),
        getTailscaleControlUrl(),
        TRANSFER_PORT
      );
      this.startPolling();
    } catch (e) {
      this.latestStatus = { state: 'error', error: (e as Error).message ?? '启动失败' };
      this.emit();
    }
  }

  stop(): void {
    this.stopPolling();
    try {
      tsnetNapi.stop();
    } catch {
      // ignore if not loaded
    }
    this.latestStatus = { state: 'stopped' };
    this.emit();
  }

  async pushInterfaces(): Promise<void> {
    const ifaces: OhosIface[] = [
      {
        name: 'lo',
        index: 1,
        mtu: 65536,
        up: true,
        loopback: true,
        multicast: false,
        addrs: ['127.0.0.1/8']
      }
    ];
    try {
      const netHandle = await connection.getDefaultNet();
      const props = await connection.getConnectionProperties(netHandle);
      const addrs: string[] = [];
      for (const linkAddr of props.linkAddresses ?? []) {
        if (linkAddr.address?.address) {
          const prefix = linkAddr.prefixLength > 0 ? linkAddr.prefixLength : 24;
          addrs.push(`${linkAddr.address.address}/${prefix}`);
        }
      }
      if (addrs.length > 0) {
        ifaces.push({
          name: props.interfaceName || 'wlan0',
          index: 2,
          mtu: props.mtu > 0 ? props.mtu : 1500,
          up: true,
          loopback: false,
          multicast: true,
          addrs: addrs
        });
      }
    } catch {
      // ignore; loopback fallback is always present
    }
    try {
      tsnetNapi.setInterfaces(JSON.stringify(ifaces));
    } catch {
      // ignore
    }
  }

  private startPolling(): void {
    this.pollOnce();
    if (this.inForeground) {
      this.schedulePolling(this.latestStatus.state === 'connected' ? 10000 : 1500);
    }
  }

  private schedulePolling(intervalMs: number): void {
    if (this.pollTimer >= 0 && this.pollIntervalMs === intervalMs) {
      return;
    }
    this.stopPolling();
    this.pollIntervalMs = intervalMs;
    this.pollTimer = setInterval(() => {
      if (this.inForeground) {
        this.pollOnce();
      }
    }, intervalMs);
  }

  private stopPolling(): void {
    if (this.pollTimer >= 0) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
  }

  private pollOnce(): void {
    try {
      const raw = tsnetNapi.statusJson();
      const next = JSON.parse(raw) as TsnetStatus;
      const changed =
        next.state !== this.latestStatus.state ||
        next.ip !== this.latestStatus.ip ||
        next.proxyPort !== this.latestStatus.proxyPort ||
        next.authUrl !== this.latestStatus.authUrl ||
        next.error !== this.latestStatus.error;
      this.latestStatus = next;
      if (changed) {
        if (next.state === 'connected' && next.ip) {
          setTailscaleIp(next.ip);
        }
        if (this.inForeground) {
          this.schedulePolling(next.state === 'connected' ? 10000 : 1500);
        }
        this.emit();
      }
    } catch {
      // ignore parse error
    }
  }

  private emit(): void {
    this.listeners.forEach((l: TsnetListener) => l(this.latestStatus));
  }
}
