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
import wifiManager from '@ohos.wifi';
import { DiscoveredDevice, DeviceInfo, LocalAddresses, PeerAddress, MULTICAST_ADDR, MULTICAST_PORT } from './Types';
import { getManualDevices, getPairedDeviceIds, getTailscaleIp, buildSelfDevice } from './DeviceStore';

export type DeviceListHandler = (devices: DiscoveredDevice[]) => void;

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

  onDeviceList(handler: DeviceListHandler): void {
    this.handlers.push(handler);
  }

  getDevices(): DiscoveredDevice[] {
    return Array.from(this.devices.values()).sort((a, b) => {
      if (a.online !== b.online) {
        return a.online ? -1 : 1;
      }
      return sourceRank(a.source) - sourceRank(b.source);
    });
  }

  /** 取本机局域网 IP（WiFi 已连接时） */
  async refreshLocalAddresses(): Promise<LocalAddresses> {
    try {
      // @ohos.wifi 的 getLinkedInfo 是异步的；WifiLinkedInfo.ipAddress 是整型 IPv4，需转点分十进制。
      const info = await wifiManager.getLinkedInfo();
      const n: number = info.ipAddress ?? 0;
      this.lanIp = n ? `${n & 0xff}.${(n >> 8) & 0xff}.${(n >> 16) & 0xff}.${(n >> 24) & 0xff}` : '';
    } catch {
      this.lanIp = '';
    }
    // Tailscale IP 由 ClashBox 出站提供，应用读不到 ClashBox 内部接口，
    // 取用户在设置里填的值（DeviceStore.getTailscaleIp）。
    this.tailscaleIp = getTailscaleIp();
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
        const text = String.fromCharCode(...new Uint8Array(data.message));
        const peer = JSON.parse(text) as DeviceInfo;
        if (peer.deviceId && peer.deviceId !== this.getSelfId()) {
          this.upsert(peer, 'lan');
        }
      } catch {
        // 非法公告忽略
      }
    });
    // 周期性发本机公告
    setInterval(() => this.announce(), 5000);
    this.announce();
  }

  private getSelfId(): string {
    // 避免 import 循环：deviceId 由调用方在 start 前经 DeviceStore 注入；
    // 这里用同步读取的缓存（init 时由 Index.ets 设置）。
    return DiscoveryManager.selfDeviceId;
  }

  static selfDeviceId = '';

  /** 向组播地址发本机公告 */
  async announce(): Promise<void> {
    if (!this.udpSocket || !this.lanIp) {
      return;
    }
    const payload = JSON.stringify(buildSelfDevice(this.lanIp));
    await this.udpSocket.send({
      data: payload,
      address: { address: MULTICAST_ADDR, port: MULTICAST_PORT, family: 1 }
    });
  }

  /** Relay 推来的在线列表（C 路） */
  mergeRelayDevices(devices: DeviceInfo[]): void {
    devices.forEach((d: DeviceInfo) => this.upsert(d, 'relay'));
    this.emit();
  }

  /** 手动收藏设备（B 路手动方式）：填 Tailscale IP + 53317 */
  loadManualDevices(): void {
    const paired = getPairedDeviceIds();
    getManualDevices().forEach((d: DiscoveredDevice) => {
      d.source = 'tailscale';
      d.bestTier = 'tailscale';
      d.online = true; // 手动设备默认显示在线，实际可达性由发送时三层尝试决定
      d.paired = paired.includes(d.deviceId);
      this.upsert(d, 'tailscale', true);
    });
    this.emit();
  }

  /**
   * Tailscale 同 /24 单播发现（B 路自动方式，可选）。
   * 仅当 Tailscale Admin 配了 ipPool（如 100.64.0.0/24）时有效；
   * 不配 IP 池时地址分散，单播扫描不可靠，跳过。
   * 实现：对 /24 内地址逐个发 UDP 公告并等回包（MVP 骨架：只扫常见段，
   * 真实扫描逻辑在 TransferManager 的连通性探测里复用）。
   */
  async scanTailscaleSubnet(prefix24: string): Promise<void> {
    // prefix24 如 "100.64.0"，扫描 .1-.254 的 53317 端口。
    // 骨架：逐个发 UDP 探测包，收到回包即 upsert('tailscale')。
    // 为避免 254 次并发风暴，串行、每地址 200ms 超时。
    for (let i = 1; i <= 254; i++) {
      const ip = `${prefix24}.${i}`;
      if (ip === this.tailscaleIp) {
        continue;
      }
      // 探测逻辑与 TransferManager.tryDirect 共用：这里只做发现登记，
      // 实际连通性由发送时 3 秒超时判定。
      void ip;
    }
    // 注：完整扫描需配合接收端监听 UDP 探测并回包；MVP 阶段手动添加
    // 已覆盖跨网保底，自动扫描列为 Phase 2 完善点（见 README）。
  }

  private upsert(device: DeviceInfo, source: 'lan' | 'tailscale' | 'relay', force = false): void {
    const existing = this.devices.get(device.deviceId);
    const paired = getPairedDeviceIds().includes(device.deviceId);
    const bestTier = source === 'lan' ? 'lan' : source === 'tailscale' ? 'tailscale' : 'relay';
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
        paired: paired || existing?.paired || false
      };
      // 保留已有的更优地址（合并 addresses，不丢已知的 lan/tailscale 地址）
      if (existing) {
        const known = new Map<string, PeerAddress>();
        existing.addresses.forEach((a: PeerAddress) => known.set(`${a.kind}:${a.ip}`, a));
        device.addresses.forEach((a: PeerAddress) => known.set(`${a.kind}:${a.ip}`, a));
        merged.addresses = Array.from(known.values());
        merged.manual = existing.manual;
      }
      this.devices.set(device.deviceId, merged);
    } else if (existing) {
      existing.lastSeenMs = Date.now();
      existing.online = true;
    }
    this.emit();
  }

  /** 30 秒无更新视为离线（与 Relay 规则一致） */
  sweepOffline(): void {
    const now = Date.now();
    let changed = false;
    this.devices.forEach((d: DiscoveredDevice, id: string) => {
      if (d.online && now - (d.lastSeenMs ?? now) > 30000 && !d.manual) {
        d.online = false;
        changed = true;
      }
    });
    if (changed) {
      this.emit();
    }
  }

  private emit(): void {
    const list = this.getDevices();
    this.handlers.forEach((h: DeviceListHandler) => h(list));
  }

  async stop(): Promise<void> {
    if (this.udpSocket) {
      await this.udpSocket.close();
      this.udpSocket = null;
    }
  }
}
