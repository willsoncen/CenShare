/**
 * 传输管理器：三层优先级切换 + 分块上传 + SHA-256 校验。
 *
 * 顺序（协议 §5，绝不跳级，任何一步成功即停）：
 *   1) 局域网直连：POST https://<对方 lan IP>:53317/transfer?...  3 秒超时
 *   2) Tailscale 直连：POST https://<对方 100.x IP>:53317/transfer?...  3 秒超时
 *   3) a1-01 中转：POST https://<relay>/relay/<transferId>?...
 * 三步都失败 → timeout / device_offline，提示用户检查网络/Tailscale。
 *
 * 分块：1 MiB 一块，逐块 POST，Header 带 X-CenShare-Chunk-Index /
 * X-CenShare-Chunk-Count / X-CenShare-File-Sha256，Body 为原始字节。
 * 接收方逐块校验，全部到齐后校验整文件 SHA-256，通过后移到
 * 下载/CenShare/，失败删临时文件并回 transfer_done.ok=false。
 *
 * HarmonyOS API 说明：
 * - 发文件用 @ohos.net.http 的 HttpRequest（支持 ArrayBuffer body、
 *   自定义 Header、connectTimeout/readTimeout）。
 * - 直连 HTTPS 用的是接收方设备的自签证书：HarmonyOS 默认校验会失败，
 *   需在 HttpRequest 里配证书校验策略，或改用 Relay 签发的一次性 Token
 *   + 设备指纹校验（协议 §6）。MVP 骨架先按标准 HTTPS 写，证书放行
 *   逻辑见本文件末尾注释（需在真机联调时按 HarmonyOS 证书 API 落实）。
 * - 读文件用 @ohos.file.fs 分块读；算 SHA-256 用 CryptoUtil。
 * - 接收端在本机起 HTTPS 服务：HarmonyOS 没有 Node http server 的
 *   等价物，需用 @ohos.net.socket 的 TCPSocketServer 监听 53317 并
 *   自行解析 HTTP 请求行/头/体（见 ReceiveServer.ets 的骨架说明）。
 */
import http from '@ohos.net.http';
import fs from '@ohos.file.fs';
import util from '@ohos.util';
import {
  CHUNK_SIZE, MAX_FILE_SIZE, DIRECT_TIMEOUT_MS, RELAY_CHUNK_TIMEOUT_MS,
  DiscoveredDevice, FileMeta, HttpChunkAck, PeerAddress, TransferErrorCode,
  TransferProgress, TransferTier, UploadResult, tierLabel
} from './Types';
import { sha256OfFile } from './CryptoUtil';
import { addHistory, getDeviceId, getDeviceName } from './DeviceStore';
import { TsnetBridge } from './TsnetBridge';

export type ProgressHandler = (p: TransferProgress) => void;
export type TierChangeHandler = (tier: TransferTier) => void;

export interface SendResult {
  ok: boolean;
  tier: TransferTier;
  error?: TransferErrorCode;
  message?: string;
}

interface DirectOfferRequest {
  transferId: string;
  fromDeviceId: string;
  fromDeviceName: string;
  fileName: string;
  fileSize: number;
  mimeType: string;
  sha256: string;
  chunkCount: number;
}

interface DirectOfferResponse {
  ok: boolean;
  accepted?: boolean;
}

interface DirectPairRequest {
  fromDeviceId: string;
  fromDeviceName: string;
  code: string;
}

interface DirectPairResponse {
  ok: boolean;
  accepted?: boolean;
  deviceId?: string;
}

interface DirectPairEndpoint {
  url: string;
  tsTarget: string;
  tier: TransferTier;
}

interface DirectClipboardRequest {
  id: string;
  fromDeviceId: string;
  fromDeviceName: string;
  text: string;
  timestampMs: number;
}

export interface ClipboardSendResult {
  ok: boolean;
  tier?: TransferTier;
  message?: string;
}

interface DirectUnpairRequest {
  fromDeviceId: string;
  fromDeviceName: string;
}

export class TransferManager {
  private onProgress: ProgressHandler | null = null;
  private onTierChange: TierChangeHandler | null = null;
  private cancelled = false;
  private readonly textEncoder: util.TextEncoder = new util.TextEncoder();

  setProgressHandler(h: ProgressHandler | null): void {
    this.onProgress = h;
  }

  setTierChangeHandler(h: TierChangeHandler | null): void {
    this.onTierChange = h;
  }

  cancel(): void {
    this.cancelled = true;
  }

  /** 准备文件元数据：全异步读文件大小 + 算 SHA-256，不阻塞 UI 线程 */
  async buildFileMeta(filePath: string, fileName: string, mimeType: string): Promise<FileMeta> {
    const file = await fs.open(filePath, fs.OpenMode.READ_ONLY);
    let fileSize = 0;
    try {
      const stat = await fs.stat(file.fd);
      fileSize = stat.size;
    } finally {
      await fs.close(file);
    }
    if (fileSize > MAX_FILE_SIZE) {
      throw new Error('文件超过 2 GiB 上限');
    }
    const sha256 = await sha256OfFile(filePath);
    const chunkCount = Math.max(1, Math.ceil(fileSize / CHUNK_SIZE));
    return {
      transferId: this.newTransferId(),
      fileName: fileName,
      fileSize: fileSize,
      mimeType: mimeType,
      sha256: sha256,
      chunkSize: CHUNK_SIZE,
      chunkCount: chunkCount
    };
  }

  private newTransferId(): string {
    return `tr-${Date.now()}-${Math.floor(Math.random() * 1e9).toString(36)}`;
  }

  /**
   * 发送文件。三层按顺序试：
   * 1) 对方全部 lan 地址；2) 对方全部 tailscale 地址；3) Relay 中转 URL。
   */
  async sendFile(
    filePath: string,
    target: DiscoveredDevice,
    meta: FileMeta,
    token: string,
    relayUrl: string,
    skipDirect: boolean = false
  ): Promise<SendResult> {
    this.cancelled = false;
    if (!skipDirect) {
      const directEndpoints = this.orderedEndpoints(target, '/offer');
      for (let i = 0; i < directEndpoints.length; i++) {
        const ep = directEndpoints[i];
        this.onTierChange?.(ep.tier);
        const offerOk = token ? true : await this.sendDirectOffer(ep.url, meta, ep.tsTarget);
        if (offerOk === false) {
          return { ok: false, tier: ep.tier, error: 'transfer_cancelled', message: '对方拒绝接收' };
        }
        if (offerOk === true) {
          const transferUrl = ep.url.replace('/offer', '/transfer');
          const r = await this.uploadInChunks(filePath, meta, token, transferUrl, ep.tier, 60000, false, ep.tsTarget);
          if (r.ok) {
            return this.finishOk(meta, target, ep.tier);
          }
          if (this.cancelled) {
            return { ok: false, tier: ep.tier, error: 'transfer_cancelled', message: '已取消' };
          }
        }
      }
    }

    // 第 3 层：Relay 中转（仅当直连失败或已显式跳到中转）
    if (relayUrl) {
      this.onTierChange?.('relay');
      const trimmed = relayUrl.replace(/\/+$/, '');
      const relayBase = trimmed.includes('/relay/')
        ? trimmed
        : `${trimmed}/relay/${encodeURIComponent(meta.transferId)}`;
      const r = await this.uploadInChunks(filePath, meta, token, relayBase, 'relay', RELAY_CHUNK_TIMEOUT_MS, true, '');
      if (r.ok) {
        return this.finishOk(meta, target, 'relay');
      }
      if (this.cancelled) {
        return { ok: false, tier: 'relay', error: 'transfer_cancelled', message: '已取消' };
      }
    }

    return {
      ok: false,
      tier: 'relay',
      error: 'timeout',
      message: '直连与中转都失败，请检查网络或 Tailscale 是否正常'
    };
  }

  private orderedEndpoints(target: DiscoveredDevice, path: string): DirectPairEndpoint[] {
    const lanAddrs = target.addresses.filter((a: PeerAddress) => a.kind === 'lan' && a.ip);
    const tsAddrs = target.addresses.filter((a: PeerAddress) => a.kind === 'tailscale' && a.ip);
    const urls: DirectPairEndpoint[] = [];
    const seen = new Set<string>();
    const addLan = (): void => {
      lanAddrs.forEach((lanAddr: PeerAddress) => {
        const key = `lan:${lanAddr.ip}:${lanAddr.port}`;
        if (!seen.has(key)) {
          seen.add(key);
          urls.push({ url: `http://${lanAddr.ip}:${lanAddr.port}${path}`, tsTarget: '', tier: 'lan' });
        }
      });
    };
    const addTs = (): void => {
      const proxyPort = TsnetBridge.instance?.currentProxyPort() ?? 0;
      tsAddrs.forEach((tsAddr: PeerAddress) => {
        const key = `ts:${tsAddr.ip}:${tsAddr.port}`;
        if (!seen.has(key)) {
          seen.add(key);
          if (proxyPort > 0) {
            urls.push({ url: `http://127.0.0.1:${proxyPort}${path}`, tsTarget: `${tsAddr.ip}:${tsAddr.port}`, tier: 'tailscale' });
          } else {
            urls.push({ url: `http://${tsAddr.ip}:${tsAddr.port}${path}`, tsTarget: '', tier: 'tailscale' });
          }
        }
      });
    };
    if (target.source === 'tailscale') {
      addTs();
      addLan();
    } else {
      addLan();
      addTs();
    }
    return urls;
  }

  private jsonHeaders(byteLen: string, tsTarget: string): Record<string, string> {
    if (tsTarget) {
      return {
        'Content-Type': 'application/json; charset=utf-8',
        'Content-Length': byteLen,
        'X-Tsnet-Target': tsTarget
      };
    }
    return {
      'Content-Type': 'application/json; charset=utf-8',
      'Content-Length': byteLen
    };
  }

  async sendDirectPair(target: DiscoveredDevice, code: string): Promise<string | null> {
    const urls = this.orderedEndpoints(target, '/pair');
    const body: DirectPairRequest = {
      fromDeviceId: getDeviceId(),
      fromDeviceName: getDeviceName(),
      code: code
    };
    const jsonStr = JSON.stringify(body);
    const byteLen = String(this.utf8ByteLength(jsonStr));
    for (const item of urls) {
      const req = http.createHttp();
      try {
        const resp = await req.request(item.url, {
          method: http.RequestMethod.POST,
          header: this.jsonHeaders(byteLen, item.tsTarget),
          extraData: jsonStr,
          connectTimeout: 2000,
          readTimeout: 65000
        });
        if (resp.responseCode !== 200) {
          continue;
        }
        const data = JSON.parse(resp.result as string) as DirectPairResponse;
        if (data.ok && data.accepted === true) {
          return data.deviceId || target.deviceId;
        }
        if (data.ok && data.accepted === false) {
          return null;
        }
      } catch {
        // try next tier
      } finally {
        req.destroy();
      }
    }
    return null;
  }

  private utf8ByteLength(text: string): number {
    return this.textEncoder.encodeInto(text).byteLength;
  }

  async sendClipboard(target: DiscoveredDevice, text: string): Promise<ClipboardSendResult> {
    const urls = this.orderedEndpoints(target, '/clipboard');
    const body: DirectClipboardRequest = {
      id: `cb-${Date.now()}-${Math.floor(Math.random() * 1e6)}`,
      fromDeviceId: getDeviceId(),
      fromDeviceName: getDeviceName(),
      text: text,
      timestampMs: Date.now()
    };
    const jsonStr = JSON.stringify(body);
    const byteLen = String(this.utf8ByteLength(jsonStr));
    for (const item of urls) {
      for (let attempt = 0; attempt < 2; attempt++) {
        const req = http.createHttp();
        const startedAt = Date.now();
        try {
          const resp = await req.request(item.url, {
            method: http.RequestMethod.POST,
            header: this.jsonHeaders(byteLen, item.tsTarget),
            extraData: jsonStr,
            connectTimeout: 2500,
            readTimeout: 65000
          });
          if (resp.responseCode !== 200) {
            break;
          }
          const data = JSON.parse(resp.result as string) as DirectOfferResponse;
          if (data.ok && data.accepted === true) {
            return { ok: true, tier: item.tier };
          }
          if (data.ok && data.accepted === false) {
            return { ok: false, message: '对方拒绝接收剪贴板' };
          }
          break;
        } catch {
          // 只有快速网络失败（< 5s）才重试，避免等待对方弹窗超时后重复弹框
          if (attempt === 0 && Date.now() - startedAt < 5000) {
            await new Promise<void>((resolve) => setTimeout(resolve, 150));
          } else {
            break;
          }
        } finally {
          req.destroy();
        }
      }
    }
    return { ok: false, message: '直连不可达' };
  }

  async sendUnpair(target: DiscoveredDevice): Promise<boolean> {
    const urls = this.orderedEndpoints(target, '/unpair');
    const body: DirectUnpairRequest = {
      fromDeviceId: getDeviceId(),
      fromDeviceName: getDeviceName()
    };
    const jsonStr = JSON.stringify(body);
    const byteLen = String(this.utf8ByteLength(jsonStr));
    for (const item of urls) {
      const req = http.createHttp();
      try {
        const resp = await req.request(item.url, {
          method: http.RequestMethod.POST,
          header: this.jsonHeaders(byteLen, item.tsTarget),
          extraData: jsonStr,
          connectTimeout: DIRECT_TIMEOUT_MS,
          readTimeout: DIRECT_TIMEOUT_MS
        });
        if (resp.responseCode === 200) {
          return true;
        }
      } catch {
        // try next tier
      } finally {
        req.destroy();
      }
    }
    return false;
  }

  private async sendDirectOffer(offerUrl: string, meta: FileMeta, tsTarget: string): Promise<boolean | null> {
    const req = http.createHttp();
    const body: DirectOfferRequest = {
      transferId: meta.transferId,
      fromDeviceId: getDeviceId(),
      fromDeviceName: getDeviceName(),
      fileName: meta.fileName,
      fileSize: meta.fileSize,
      mimeType: meta.mimeType,
      sha256: meta.sha256,
      chunkCount: meta.chunkCount
    };
    const jsonStr = JSON.stringify(body);
    const byteLen = String(this.utf8ByteLength(jsonStr));
    try {
      const resp = await req.request(offerUrl, {
        method: http.RequestMethod.POST,
        header: this.jsonHeaders(byteLen, tsTarget),
        extraData: jsonStr,
        connectTimeout: DIRECT_TIMEOUT_MS,
        readTimeout: 65000
      });
      if (resp.responseCode !== 200) {
        return null;
      }
      const data = JSON.parse(resp.result as string) as DirectOfferResponse;
      if (!data.ok) {
        return null;
      }
      return data.accepted === true;
    } catch {
      return null;
    } finally {
      req.destroy();
    }
  }

  private finishOk(meta: FileMeta, target: DiscoveredDevice, tier: TransferTier): SendResult {
    addHistory({
      transferId: meta.transferId,
      fileName: meta.fileName,
      fileSize: meta.fileSize,
      direction: 'send',
      peerName: target.deviceName,
      tier: tier,
      ok: true,
      timestampMs: Date.now()
    });
    return { ok: true, tier: tier };
  }

  /** 逐块上传到指定 URL（全异步文件读取 + 复用缓冲 + 进度节流，绝不阻塞 UI 线程） */
  private async uploadInChunks(
    filePath: string,
    meta: FileMeta,
    token: string,
    baseUrl: string,
    tier: TransferTier,
    readTimeoutMs: number,
    retryOn503: boolean,
    tsTarget: string
  ): Promise<UploadResult> {
    const file = await fs.open(filePath, fs.OpenMode.READ_ONLY);
    const sharedBuf = new ArrayBuffer(CHUNK_SIZE);
    const sharedView = new Uint8Array(sharedBuf);
    let lastProgressMs = 0;
    try {
      for (let chunkIndex = 0; chunkIndex < meta.chunkCount; chunkIndex++) {
        if (this.cancelled) {
          return { ok: false, error: 'transfer_cancelled' };
        }
        const offset = chunkIndex * CHUNK_SIZE;
        const len = Math.max(0, Math.min(CHUNK_SIZE, meta.fileSize - offset));
        let filled = 0;
        if (len > 0) {
          filled = await fs.read(file.fd, sharedBuf, { offset: offset, length: len });
          if (filled < 0) {
            filled = 0;
          }
          while (filled < len) {
            const piece = new ArrayBuffer(len - filled);
            const n = await fs.read(file.fd, piece, { offset: offset + filled, length: len - filled });
            if (n <= 0) {
              break;
            }
            sharedView.set(new Uint8Array(piece, 0, n), filled);
            filled += n;
          }
        }
        const buf: ArrayBuffer = filled === CHUNK_SIZE ? sharedBuf : sharedBuf.slice(0, filled);

        const url = `${baseUrl}?transferId=${encodeURIComponent(meta.transferId)}&token=${encodeURIComponent(token)}&chunkIndex=${chunkIndex}`;
        const ok = await this.postChunk(url, buf, meta, chunkIndex, Math.max(readTimeoutMs, 30000), retryOn503, tsTarget);
        if (!ok) {
          return { ok: false, error: 'timeout' };
        }
        const now = Date.now();
        const isLast = chunkIndex === meta.chunkCount - 1;
        if (isLast || now - lastProgressMs >= 100) {
          lastProgressMs = now;
          const progress: TransferProgress = {
            transferId: meta.transferId,
            fileName: meta.fileName,
            fileSize: meta.fileSize,
            sentBytes: offset + filled,
            chunkIndex: chunkIndex,
            chunkCount: meta.chunkCount,
            tier: tier,
            tierLabel: tierLabel(tier)
          };
          this.onProgress?.(progress);
        }
      }
      return { ok: true };
    } finally {
      await fs.close(file);
    }
  }

  private async postChunk(
    url: string,
    body: ArrayBuffer,
    meta: FileMeta,
    chunkIndex: number,
    readTimeoutMs: number,
    retryOn503: boolean,
    tsTarget: string
  ): Promise<boolean> {
    const maxAttempts = retryOn503 ? 20 : 1;
    for (let attempt = 0; attempt < maxAttempts; attempt++) {
      const req = http.createHttp();
      try {
        const contentLen = String(body.byteLength);
        const headers: Record<string, string> = tsTarget
          ? {
              'Content-Type': 'application/octet-stream',
              'Content-Length': contentLen,
              'X-CenShare-Chunk-Index': String(chunkIndex),
              'X-CenShare-Chunk-Count': String(meta.chunkCount),
              'X-CenShare-File-Sha256': meta.sha256,
              'X-Tsnet-Target': tsTarget
            }
          : {
              'Content-Type': 'application/octet-stream',
              'Content-Length': contentLen,
              'X-CenShare-Chunk-Index': String(chunkIndex),
              'X-CenShare-Chunk-Count': String(meta.chunkCount),
              'X-CenShare-File-Sha256': meta.sha256
            };
        const resp = await req.request(url, {
          method: http.RequestMethod.POST,
          header: headers,
          extraData: body,
          connectTimeout: retryOn503 ? readTimeoutMs : DIRECT_TIMEOUT_MS,
          readTimeout: readTimeoutMs
        });
        if (resp.responseCode === 503 && retryOn503) {
          await new Promise<void>((resolve) => setTimeout(resolve, 300));
          continue;
        }
        if (resp.responseCode !== 200) {
          return false;
        }
        const data = JSON.parse(resp.result as string) as HttpChunkAck;
        return data.ok === true;
      } catch {
        return false;
      } finally {
        req.destroy();
      }
    }
    return false;
  }
}

/**
 * 直连 HTTPS 证书说明（真机联调必读）：
 * 接收方设备（Pixel / Windows / 另一台鸿蒙）用自签证书提供
 * https://<ip>:53317/transfer，HarmonyOS 的 http 模块默认会校验
 * 证书链，自签证书会被拒绝。MVP 落实方案二选一：
 *  (a) 在 HttpRequest 里配置 caPath 信任对方设备证书（配对时交换指纹）；
 *  (b) 直连改走明文 HTTP + 一次性 Token + 块级 SHA-256 校验
 *      （局域网/Tailscale 内网本身已加密传输，Token 一次有效），
 *      仅 Relay 中转强制 HTTPS。
 * 选 (b) 时把本文件里的 `https://` 直连 URL 改为 `http://`，
 * 并在 PROTOCOL.md 记一笔。不要在生产里无条件关闭证书校验。
 */
