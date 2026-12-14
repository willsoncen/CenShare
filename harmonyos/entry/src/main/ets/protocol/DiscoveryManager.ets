/**
 * 三路发现：局域网组播（A）+ Tailscale IP（B）+ Relay 注册（C），合并去重。
 *
 * A. 局域网组播：向 224.0.0.167:53317（UDP）发 JSON 公告，TTL=1；
 *    收到公告回 register。AP 隔离/访客网/不同 VLAN 会挡住组播，自动降级。
 * B. Tailscale：组播不走 WireGuard，不依赖组播。
 *    - 自动：若 Tailscale IP 池把设备划到同一 /24（100.64.0.0/24），对该
 *      /24 做单播发现（逐个探 53317 端口）；不配 IP 池时不可靠。
 *    - 手动：用户在设置/添加设备里填对方 Tailscale IP + 53317，保存为
 *      收藏设备，跨网保底，必须实现（见 DeviceStore.getManualDevices）。
 * C. Relay：RelayClient 收到的 device_list。
 *
 * 合并规则：同一 deviceId 只留一条，来源优先级 lan > tailscale > relay；
 * bestTier 同理取最优可达层。
 *
 * HarmonyOS API 说明：
 * - UDP 组播：@ohos.net.socket 的 MulticastSocket（constructMulticastSocketInstance），
 *   bind 后 addMembership(NetAddress)。注意：addMembership 不在 UDPSocket 上，只在
 *   其子类 MulticastSocket 上；若目标 API 版本无该接口，需改用系统广播/手动 IP 方式，
 *   见 README 的 API 差异表。
 * - 本机局域网 IP：@ohos.net.connection 的 getNetCapabilities /
 *   @ohos.net.wifi 的 getLinkedInfo（需 GET_WIFI_INFO 权限）。
 */
import socket from '@ohos.net.socket';
import http from '@ohos.net.http';
import wifiManager from '@ohos.wifi';
import connection from '@ohos.net.connection';
import util from '@ohos.util';
import {
  DiscoveredDevice, DeviceInfo, LocalAddresses, PeerAddress, Platform,
  MULTICAST_ADDR, MULTICAST_PORT, TRANSFER_PORT, isTailscaleIp
} from './Types';
import { getManualDevices, getPairedDeviceIds, getTailscaleIp, buildSelfDevice } from './DeviceStore';
import { TsnetBridge } from './TsnetBridge';

interface PeerItem {
  ip?: string;
  hostname?: string;
  online?: boolean;
}

interface PeersResponse {
  peers?: PeerItem[];
}

interface IdentifyInfo {
  deviceId?: string;
  deviceName?: string;
  platform?: string;
  model?: string;
  osVersion?: string;
  appVersion?: string;
}

interface AnnouncePacket {
  type?: string;
  device?: DeviceInfo;
  deviceId?: string;
  deviceName?: string;
  platform?: Platform;
  model?: string;
  osVersion?: string;
  appVersion?: string;
  addresses?: PeerAddress[];
  timestampMs?: number;
}

export type DeviceListHandler = (devices: DiscoveredDevice[]) => void;

/** 判断是否为 RFC1918 私有局域网 IPv4 */
function isPrivateLanIp(ip: string): boolean {
  const parts = ip.split('.');
  if (parts.length !== 4) {
    return false;
  }
  const a = parseInt(parts[0], 10);
  const b = parseInt(parts[1], 10);
  if (isNaN(a) || isNaN(b)) {
    return false;
  }
  return a === 10 || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168);
}

/** 发现来源优先级：lan(0) < tailscale(1) < relay(2)，数字越小越优。 */
function sourceRank(source: 'lan' | 'tailscale' | 'relay'): number {
  if (source === 'lan') {
    return 0;
  }
  if (source === 'tailscale') {
    return 1;
  }
  return 2;
}

export class DiscoveryManager {
  private udpSocket: socket.MulticastSocket | null = null;
  private devices: Map<string, DiscoveredDevice> = new Map();
  private handlers: DeviceListHandler[] = [];
  private lanIp = '';
  private tailscaleIp = '';
  private announceTimer: number = -1;
  private tsProbeTimer: number = -1;
  private inForeground: boolean = true;
  private isProbing: boolean = false;
  private lastEmitSignature: string = '';
  private lastLanRefreshMs: number = 0;
  private lastReplyAnnounceMs: number = 0;
  private readonly textDecoder: util.TextDecoder = util.TextDecoder.create('utf-8');

  /** 前后台切换：退后台暂停主动轮询与组播广播以省电，回前台立即刷新地址并发现 */
  setForeground(fg: boolean): void {
    if (this.inForeground === fg) {
      return;
    }
    this.inForeground = fg;
    if (fg) {
      this.refreshLocalAddresses().then(() => {
        this.announce().catch(() => {
          // ignore
        });
      }).catch(() => {
        // ignore
      });
      this.triggerTailscaleProbe();
    }
  }

  onDeviceList(handler: DeviceListHandler): void {
    this.handlers.push(handler);
  }

  offDeviceList(handler: DeviceListHandler): void {
    this.handlers = this.handlers.filter((h: DeviceListHandler) => h !== handler);
  }

  getDevices(): DiscoveredDevice[] {
    return Array.from(this.devices.values()).sort((a, b) => {
      if (a.online !== b.online) {
        return a.online ? -1 : 1;
      }
      return sourceRank(a.source) - sourceRank(b.source);
    });
  }

  /**
   * 取本机局域网 IP（WiFi 已连接时）：
   * 1) 优先从 @ohos.net.connection 读字符串形式的 linkAddresses（无字节序歧义，排除回环/链路本地/Tailscale）；
   * 2) 兜底从 @ohos.wifi getLinkedInfo().ipAddress 解析（HarmonyOS 为大端序，若大端不是私网而小端是私网则自动兼容）。
   */
  async refreshLocalAddresses(): Promise<LocalAddresses> {
    this.lanIp = '';
    this.lastLanRefreshMs = Date.now();
    try {
      const netHandle = await connection.getDefaultNet();
      const props = await connection.getConnectionProperties(netHandle);
      let fallbackIp = '';
      for (const linkAddr of props.linkAddresses ?? []) {
        const addr = linkAddr.address?.address ?? '';
        if (!addr || addr.includes(':') || addr.startsWith('127.') || addr.startsWith('169.254.') || isTailscaleIp(addr)) {
          continue;
        }
        if (isPrivateLanIp(addr)) {
          this.lanIp = addr;
          break;
        }
        if (!fallbackIp) {
          fallbackIp = addr;
        }
      }
      if (!this.lanIp && fallbackIp) {
        this.lanIp = fallbackIp;
      }
    } catch {
      // fall through to wifiManager
    }
    if (!this.lanIp) {
      try {
        const info = await wifiManager.getLinkedInfo();
        const n: number = info.ipAddress ?? 0;
        if (n !== 0) {
          const be = `${(n >>> 24) & 0xff}.${(n >>> 16) & 0xff}.${(n >>> 8) & 0xff}.${n & 0xff}`;
          const le = `${n & 0xff}.${(n >>> 8) & 0xff}.${(n >>> 16) & 0xff}.${(n >>> 24) & 0xff}`;
          if (isPrivateLanIp(be)) {
            this.lanIp = be;
          } else if (isPrivateLanIp(le)) {
            this.lanIp = le;
          } else if (!be.startsWith('127.') && !isTailscaleIp(be)) {
            this.lanIp = be;
          }
        }
      } catch {
        this.lanIp = '';
      }
    }
    this.tailscaleIp = TsnetBridge.instance?.currentIp() || getTailscaleIp();
    return { lanIp: this.lanIp, tailscaleIp: this.tailscaleIp };
  }

  getLanIp(): string {
    return this.lanIp;
  }

  /** 启动局域网组播发现（A 路） */
  async startLanDiscovery(): Promise<void> {
    this.udpSocket = socket.constructMulticastSocketInstance();
    await this.udpSocket.bind({ address: '0.0.0.0', port: MULTICAST_PORT, family: 1 });
    try {
      await this.udpSocket.addMembership({ address: MULTICAST_ADDR, port: MULTICAST_PORT, family: 1 });
    } catch {
      // 部分版本/机型不支持组播成员加入，降级为仅发送公告 + Relay 发现。
    }
    this.udpSocket.on('message', (data: socket.SocketMessageInfo) => {
      try {
        const text = this.textDecoder.decodeToString(new Uint8Array(data.message));
        const pkt = JSON.parse(text) as AnnouncePacket;
        const peer: DeviceInfo | null = pkt.device
          ? pkt.device
          : (pkt.deviceId
            ? {
                deviceId: pkt.deviceId,
                deviceName: pkt.deviceName ?? pkt.deviceId,
                platform: pkt.platform ?? 'android',
                model: pkt.model ?? '',
                osVersion: pkt.osVersion ?? '',
                appVersion: pkt.appVersion ?? '1.0.0',
                addresses: pkt.addresses ?? []
              }
            : null);
        if (peer && peer.deviceId && peer.deviceId !== this.getSelfId()) {
          this.upsert(peer, 'lan');
          // 收到其他设备公告时限速回发一次（每 3 秒最多一次），加快双方互相发现
          const now = Date.now();
          if (this.inForeground && now - this.lastReplyAnnounceMs >= 3000) {
            this.lastReplyAnnounceMs = now;
            this.announce().catch(() => {
              // ignore
            });
          }
        }
      } catch {
        // 非法公告忽略
      }
    });
    // 前台每 8 秒发本机公告，后台暂停广播省电
    if (this.announceTimer >= 0) {
      clearInterval(this.announceTimer);
    }
    this.announceTimer = setInterval(() => {
      if (this.inForeground) {
        this.announce().catch(() => {
          // ignore
        });
      }
    }, 8000);
    this.announce().catch(() => {
      // ignore
    });
  }

  private getSelfId(): string {
    return DiscoveryManager.selfDeviceId;
  }

  static selfDeviceId = '';

  /** 向组播地址发本机公告（同时兼容 Windows 的嵌套 device 和 Android 的扁平格式） */
  async announce(): Promise<void> {
    if (!this.udpSocket) {
      return;
    }
    if (!this.lanIp || Date.now() - this.lastLanRefreshMs >= 30000) {
      await this.refreshLocalAddresses();
    }
    if (!this.lanIp) {
      return;
    }
    const self = buildSelfDevice(this.lanIp);
    const pkt: AnnouncePacket = {
      type: 'announce',
      device: self,
      deviceId: self.deviceId,
      deviceName: self.deviceName,
      platform: self.platform,
      model: self.model,
      osVersion: self.osVersion,
      appVersion: self.appVersion,
      addresses: self.addresses,
      timestampMs: Date.now()
    };
    const payload = JSON.stringify(pkt);
    try {
      await this.udpSocket.send({
        data: payload,
        address: { address: MULTICAST_ADDR, port: MULTICAST_PORT, family: 1 }
      });
    } catch {
      // ignore send errors
    }
  }

  /** Relay 推来的在线列表（C 路）：过滤本机，并把已从列表消失的纯 Relay 设备标为离线 */
  mergeRelayDevices(devices: DeviceInfo[]): void {
    const selfId = this.getSelfId();
    const activeIds = new Set<string>();
    devices.forEach((d: DeviceInfo) => {
      if (!d.deviceId || d.deviceId === selfId) {
        return;
      }
      activeIds.add(d.deviceId);
      this.upsert(d, 'relay', false, true, false);
    });
    this.devices.forEach((existing: DiscoveredDevice, id: string) => {
      if (existing.source === 'relay' && !existing.manual && !activeIds.has(id)) {
        existing.online = false;
      }
    });
    this.emit();
  }

  /** 手动收藏设备（B 路手动方式）：填 Tailscale IP + 53317 */
  loadManualDevices(): void {
    const paired = getPairedDeviceIds();
    const manualList = getManualDevices();
    const manualIds = new Set<string>(manualList.map((d: DiscoveredDevice) => d.deviceId));
    // 清理已被删除的旧手动设备
    this.devices.forEach((existing: DiscoveredDevice, id: string) => {
      if (existing.manual && !manualIds.has(id)) {
        this.devices.delete(id);
      }
    });
    manualList.forEach((d: DiscoveredDevice) => {
      d.source = 'tailscale';
      d.bestTier = 'tailscale';
      d.online = true; // 手动设备默认显示在线，实际可达性由发送时三层尝试决定
      d.manual = true;
      d.paired = paired.includes(d.deviceId);
      this.upsert(d, 'tailscale', true, true, true);
    });
    this.emit();
  }

  /** 移除指定手动设备 */
  removeManualDevice(deviceId: string): void {
    if (this.devices.delete(deviceId)) {
      this.emit();
    }
  }

  async scanTailscaleSubnet(prefix24: string): Promise<void> {
    for (let i = 1; i <= 254; i++) {
      const ip = `${prefix24}.${i}`;
      if (ip === this.tailscaleIp) {
        continue;
      }
      void ip;
    }
  }

  private upsert(
    device: DeviceInfo,
    source: 'lan' | 'tailscale' | 'relay',
    force = false,
    silent = false,
    isManual = false
  ): void {
    if (!device.deviceId || device.deviceId === this.getSelfId()) {
      return;
    }
    // 若收到了真实设备（非 manual- 占位），且其 Tailscale IP 命中了某条手动占位记录，移除重复占位
    if (!isManual && !device.deviceId.startsWith('manual-')) {
      for (const addr of device.addresses) {
        if (addr.kind === 'tailscale' && addr.ip) {
          const placeholderId = `manual-${addr.ip}`;
          if (this.devices.has(placeholderId)) {
            this.devices.delete(placeholderId);
          }
        }
      }
    }
    const existing = this.devices.get(device.deviceId);
    const paired = getPairedDeviceIds().includes(device.deviceId);
    const bestTier = source === 'lan' ? 'lan' : source === 'tailscale' ? 'tailscale' : 'relay';
    const manualFlag = isManual || (existing?.manual ?? false);
    if (!existing || force || sourceRank(source) < sourceRank(existing.source)) {
      const merged: DiscoveredDevice = {
        deviceId: device.deviceId,
        deviceName: device.deviceName,
        platform: device.platform,
        model: device.model,
        osVersion: device.osVersion,
        appVersion: device.appVersion,
        addresses: device.addresses,
        source: source,
        bestTier: bestTier,
        online: true,
        lastSeenMs: Date.now(),
        paired: paired,
        manual: manualFlag
      };
      // 保留已有的更优地址（合并 addresses，不丢已知的 lan/tailscale 地址）
      if (existing) {
        const known = new Map<string, PeerAddress>();
        existing.addresses.forEach((a: PeerAddress) => known.set(`${a.kind}:${a.ip}`, a));
        device.addresses.forEach((a: PeerAddress) => known.set(`${a.kind}:${a.ip}`, a));
        merged.addresses = Array.from(known.values());
      }
      this.devices.set(device.deviceId, merged);
    } else if (existing) {
      const known = new Map<string, PeerAddress>();
      existing.addresses.forEach((a: PeerAddress) => known.set(`${a.kind}:${a.ip}`, a));
      device.addresses.forEach((a: PeerAddress) => known.set(`${a.kind}:${a.ip}`, a));
      existing.addresses = Array.from(known.values());
      existing.deviceName = device.deviceName || existing.deviceName;
      existing.model = device.model || existing.model;
      existing.paired = paired;
      existing.manual = manualFlag;
      existing.lastSeenMs = Date.now();
      existing.online = true;
    }
    if (!silent) {
      this.emit();
    }
  }

  /** 30 秒无更新视为离线（仅在前台执行，避免后台暂停探测期间误把全部设备标离线） */
  sweepOffline(): void {
    if (!this.inForeground) {
      return;
    }
    const now = Date.now();
    let changed = false;
    this.devices.forEach((d: DiscoveredDevice) => {
      if (d.online && now - (d.lastSeenMs ?? now) > 30000 && !d.manual) {
        d.online = false;
        changed = true;
      }
    });
    if (changed) {
      this.emit();
    }
  }

  refreshPairedFlags(): void {
    const paired = getPairedDeviceIds();
    this.devices.forEach((d: DiscoveredDevice) => {
      d.paired = paired.includes(d.deviceId);
    });
    this.emit(true);
  }

  private computeSignature(list: DiscoveredDevice[]): string {
    return list.map((d: DiscoveredDevice) => {
      const addrs = d.addresses.map((a: PeerAddress) => `${a.kind}:${a.ip}:${a.port}`).sort().join(',');
      return `${d.deviceId}|${d.deviceName}|${d.platform}|${d.model}|${d.source}|${d.online ? 1 : 0}|${d.paired ? 1 : 0}|${addrs}`;
    }).join(';');
  }

  private emit(force = false): void {
    const list = this.getDevices();
    const sig = this.computeSignature(list);
    if (!force && sig === this.lastEmitSignature) {
      return;
    }
    this.lastEmitSignature = sig;
    this.handlers.forEach((h: DeviceListHandler) => h(list));
  }

  startTailscaleProbe(): void {
    if (this.tsProbeTimer >= 0) {
      return;
    }
    this.tsProbeTimer = setInterval(() => {
      if (this.inForeground) {
        this.triggerTailscaleProbe();
      }
    }, 15000);
    this.triggerTailscaleProbe();
  }

  triggerTailscaleProbe(): void {
    if (this.isProbing) {
      return;
    }
    this.probeTailscaleOnce().catch(() => {
      // ignore probe errors
    });
  }

  private async probeTailscaleOnce(): Promise<void> {
    if (this.isProbing) {
      return;
    }
    const proxyPort = TsnetBridge.instance?.currentProxyPort() ?? 0;
    if (proxyPort <= 0) {
      return;
    }
    this.isProbing = true;
    try {
      const myTsIp = TsnetBridge.instance?.currentIp() ?? '';
      const peersReq = http.createHttp();
      let peers: PeerItem[] = [];
      try {
        const resp = await peersReq.request(`http://127.0.0.1:${proxyPort}/peers`, {
          method: http.RequestMethod.GET,
          connectTimeout: 2000,
          readTimeout: 2000
        });
        if (resp.responseCode !== 200) {
          return;
        }
        const parsed = JSON.parse(resp.result as string) as PeersResponse;
        peers = parsed.peers ?? [];
      } finally {
        peersReq.destroy();
      }

      const tasks = peers.map(async (p: PeerItem) => {
        const ip = p.ip ?? '';
        if (!ip || ip === myTsIp) {
          return;
        }
        const idReq = http.createHttp();
        try {
          const idResp = await idReq.request(`http://127.0.0.1:${proxyPort}/identify`, {
            method: http.RequestMethod.GET,
            header: {
              'X-Tsnet-Target': `${ip}:${TRANSFER_PORT}`
            },
            connectTimeout: 3000,
            readTimeout: 3000
          });
          if (idResp.responseCode !== 200) {
            return;
          }
          const info = JSON.parse(idResp.result as string) as IdentifyInfo;
          const deviceId = info.deviceId ?? '';
          if (!deviceId || deviceId === this.getSelfId()) {
            return;
          }
          const plat: Platform =
            info.platform === 'windows' || info.platform === 'android' || info.platform === 'harmonyos'
              ? info.platform
              : 'android';
          const peerDevice: DeviceInfo = {
            deviceId: deviceId,
            deviceName: info.deviceName || ip,
            platform: plat,
            model: info.model ?? '',
            osVersion: info.osVersion ?? '',
            appVersion: info.appVersion ?? '1.0.0',
            addresses: [{ kind: 'tailscale', ip: ip, port: TRANSFER_PORT }]
          };
          this.upsert(peerDevice, 'tailscale', false, true);
        } catch {
          // peer not running CenShare
        } finally {
          idReq.destroy();
        }
      });
      await Promise.all(tasks);
      this.emit();
    } finally {
      this.isProbing = false;
    }
  }

  async stop(): Promise<void> {
    if (this.announceTimer >= 0) {
      clearInterval(this.announceTimer);
      this.announceTimer = -1;
    }
    if (this.tsProbeTimer >= 0) {
      clearInterval(this.tsProbeTimer);
      this.tsProbeTimer = -1;
    }
    if (this.udpSocket) {
      await this.udpSocket.close();
      this.udpSocket = null;
    }
  }
}
