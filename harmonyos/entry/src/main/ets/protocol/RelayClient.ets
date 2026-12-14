/**
 * Relay 信令客户端：WebSocket 长连到 a1-01 Relay。
 * 职责：注册本机、收在线设备列表、心跳、配对信令、传输请求/接受。
 * 不传输文件字节——文件走 TransferManager（直连或 Relay 中转 HTTPS）。
 *
 * HarmonyOS API：@ohos.net.webSocket。
 * 注意：生产必须用 wss://，本地开发才用 ws://127.0.0.1:3000/ws。
 * 默认中转：空串（DeviceStore.DEFAULT_RELAY_WS_URL），用户在设置里自己填。
 * 中转口令：构造函数传入 relayToken，连接时以 ?token= 带上；为空时不带。
 * 口令只存在本机 Preferences（DeviceStore.getRelayToken），代码里不写死。
 */
import webSocket from '@ohos.net.webSocket';
import util from '@ohos.util';
import { BusinessError } from '@ohos.base';
import { DeviceInfo, FileMeta, SignalMessage, TransferAcceptMessage, AcceptResult, HEARTBEAT_INTERVAL_MS } from './Types';
import { buildSelfDevice } from './DeviceStore';

export type SignalHandler = (msg: SignalMessage) => void;

export class RelayClient {
  private ws: webSocket.WebSocket | null = null;
  private relayUrl = '';
  private relayToken = '';
  private heartbeatTimer: number = -1;
  private reconnectTimer: number = -1;
  private reconnectDelayMs: number = 5000;
  private connectionGen: number = 0;
  private closedManually: boolean = false;
  private connected = false;
  private handlers: SignalHandler[] = [];
  private statusHandlers: Array<(connected: boolean) => void> = [];
  private acceptWaiters: Map<string, (msg: TransferAcceptMessage) => void> = new Map();
  private lanIp = '';
  private readonly textDecoder: util.TextDecoder = util.TextDecoder.create('utf-8');

  constructor(relayWsUrl: string, lanIp: string, relayToken: string = '') {
    this.relayUrl = relayWsUrl; // 形如 wss://relay.example.com/ws
    this.relayToken = relayToken;
    this.lanIp = lanIp;
  }

  onMessage(handler: SignalHandler): void {
    this.handlers.push(handler);
  }

  offMessage(handler: SignalHandler): void {
    this.handlers = this.handlers.filter((h: SignalHandler) => h !== handler);
  }

  onStatusChange(handler: (connected: boolean) => void): void {
    this.statusHandlers.push(handler);
  }

  offStatusChange(handler: (connected: boolean) => void): void {
    this.statusHandlers = this.statusHandlers.filter((h: (connected: boolean) => void) => h !== handler);
  }

  private emitStatus(connected: boolean): void {
    this.statusHandlers.forEach((h) => h(connected));
  }

  isConnected(): boolean {
    return this.connected;
  }

  updateLanIp(lanIp: string): void {
    if (this.lanIp !== lanIp) {
      this.lanIp = lanIp;
      if (this.connected) {
        this.register();
      }
    }
  }

  refreshRegistration(): void {
    if (this.connected) {
      this.register();
    }
  }

  async connect(): Promise<void> {
    if (!this.relayUrl) {
      throw new Error('未配置 Relay 地址，请在设置里填写');
    }
    this.closedManually = false;
    this.clearReconnect();
    const gen = ++this.connectionGen;
    this.stopHeartbeat();
    if (this.ws) {
      const oldWs = this.ws;
      this.ws = null;
      oldWs.close().catch(() => {
        // ignore old socket close error
      });
    }
    const ws = webSocket.createWebSocket();
    this.ws = ws;
    // WebSocket 回调签名是 AsyncCallback：(err: BusinessError, value) => void；
    // open → Object，message → string | ArrayBuffer，close → CloseResult，error → 仅 err。
    ws.on('open', (_err: BusinessError, _value: Object) => {
      if (gen !== this.connectionGen) {
        return;
      }
      this.connected = true;
      this.reconnectDelayMs = 5000;
      this.register();
      this.startHeartbeat();
      this.emitStatus(true);
    });
    ws.on('message', (_err: BusinessError, value: string | ArrayBuffer) => {
      if (gen !== this.connectionGen) {
        return;
      }
      try {
        const text = typeof value === 'string'
          ? value
          : this.textDecoder.decodeToString(new Uint8Array(value));
        const msg = JSON.parse(text) as SignalMessage;
        if (msg.type === 'transfer_accept') {
          const waiter = this.acceptWaiters.get(msg.transferId);
          if (waiter) {
            waiter(msg);
          }
        }
        this.handlers.forEach((h: SignalHandler) => h(msg));
      } catch {
        // 非 JSON 帧忽略
      }
    });
    ws.on('close', (_err: BusinessError, _value: webSocket.CloseResult) => {
      if (gen !== this.connectionGen) {
        return;
      }
      this.connected = false;
      this.stopHeartbeat();
      this.emitStatus(false);
      this.scheduleReconnect();
    });
    ws.on('error', (_err: BusinessError) => {
      if (gen !== this.connectionGen) {
        return;
      }
      this.connected = false;
      this.stopHeartbeat();
      this.emitStatus(false);
      this.scheduleReconnect();
    });
    try {
      await ws.connect(this.authUrl());
    } catch (e) {
      if (gen === this.connectionGen) {
        this.connected = false;
        this.emitStatus(false);
        this.scheduleReconnect();
      }
      throw (e instanceof Error ? e : new Error(String(e)));
    }
  }

  private scheduleReconnect(): void {
    if (this.closedManually || !this.relayUrl || this.reconnectTimer >= 0) {
      return;
    }
    const delay = this.reconnectDelayMs;
    this.reconnectDelayMs = Math.min(this.reconnectDelayMs * 2, 30000);
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = -1;
      if (!this.closedManually && !this.connected) {
        this.connect().catch(() => {
          // reconnect timer will be scheduled by connect() catch
        });
      }
    }, delay);
  }

  private clearReconnect(): void {
    if (this.reconnectTimer >= 0) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = -1;
    }
  }

  async disconnect(): Promise<void> {
    this.closedManually = true;
    this.connectionGen++;
    this.clearReconnect();
    this.stopHeartbeat();
    this.acceptWaiters.clear();
    if (this.ws) {
      const oldWs = this.ws;
      this.ws = null;
      try {
        await oldWs.close();
      } catch {
        // ignore
      }
    }
    this.connected = false;
    this.emitStatus(false);
  }

  /** 连接用的 WS 地址：自动将 https/http 转为 wss/ws 并补 /ws；口令非空时以 ?token= 带上。 */
  private authUrl(): string {
    let base = this.relayUrl.trim().replace(/\/+$/, '');
    if (base.startsWith('https://')) {
      base = 'wss://' + base.slice('https://'.length);
    } else if (base.startsWith('http://')) {
      base = 'ws://' + base.slice('http://'.length);
    }
    if (!base.endsWith('/ws')) {
      base = `${base}/ws`;
    }
    if (!this.relayToken) {
      return base;
    }
    const sep = base.includes('?') ? '&' : '?';
    return `${base}${sep}token=${encodeURIComponent(this.relayToken)}`;
  }

  private send(msg: SignalMessage): void {
    if (this.ws && this.connected) {
      this.ws.send(JSON.stringify(msg)).catch(() => {
        // ignore send error
      });
    }
  }

  private register(): void {
    const device: DeviceInfo = buildSelfDevice(this.lanIp);
    this.send({ type: 'register', device: device, timestampMs: Date.now() });
  }

  private startHeartbeat(): void {
    this.stopHeartbeat();
    this.heartbeatTimer = setInterval(() => {
      this.send({ type: 'ping', timestampMs: Date.now() });
    }, HEARTBEAT_INTERVAL_MS);
  }

  private stopHeartbeat(): void {
    if (this.heartbeatTimer >= 0) {
      clearInterval(this.heartbeatTimer);
      this.heartbeatTimer = -1;
    }
  }

  /** 等待 Relay 回 transfer_accept（发送方用）。超时或对方拒绝时返回 null / accepted=false。 */
  waitForAccept(transferId: string, timeoutMs: number): Promise<AcceptResult | null> {
    return new Promise((resolve) => {
      const timer = setTimeout(() => {
        this.acceptWaiters.delete(transferId);
        resolve(null);
      }, timeoutMs);
      this.acceptWaiters.set(transferId, (msg: TransferAcceptMessage) => {
        clearTimeout(timer);
        this.acceptWaiters.delete(transferId);
        if (!msg.accepted) {
          const refused: AcceptResult = { accepted: false, token: '', relayUrl: '' };
          resolve(refused);
          return;
        }
        const accepted: AcceptResult = {
          accepted: true,
          token: msg.oneTimeToken ?? '',
          relayUrl: msg.relayUrl ?? ''
        };
        resolve(accepted);
      });
    });
  }

  /** 发起传输请求（协议 §4.4） */
  requestTransfer(transferId: string, toDeviceId: string, file: FileMeta): void {
    this.send({
      type: 'request_transfer',
      transferId: transferId,
      fromDeviceId: buildSelfDevice(this.lanIp).deviceId,
      toDeviceId: toDeviceId,
      file: file,
      timestampMs: Date.now()
    });
  }

  /** 接收方：接受 / 拒绝传输 */
  acceptTransfer(transferId: string, accepted: boolean): void {
    this.send({ type: 'transfer_accept', transferId: transferId, accepted: accepted });
  }

  /** 传输完成 / 取消通知 */
  transferDone(transferId: string, sha256: string, ok: boolean): void {
    this.send({ type: 'transfer_done', transferId: transferId, sha256: sha256, ok: ok });
  }

  transferCancel(transferId: string, reason: string): void {
    this.send({ type: 'transfer_cancel', transferId: transferId, reason: reason });
  }

  /** 发起配对：发送方出码前先发 pair_request */
  pairRequest(toDeviceName: string, toDeviceId?: string): void {
    this.send({
      type: 'pair_request',
      fromDeviceId: buildSelfDevice(this.lanIp).deviceId,
      toDeviceName: toDeviceName,
      toDeviceId: toDeviceId
    });
  }

  pairConfirm(fromDeviceId: string, code: string): void {
    this.send({
      type: 'pair_confirm',
      fromDeviceId: fromDeviceId,
      toDeviceId: buildSelfDevice(this.lanIp).deviceId,
      code: code
    });
  }
}
