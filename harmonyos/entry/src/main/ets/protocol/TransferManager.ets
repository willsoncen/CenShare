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
import {
  CHUNK_SIZE, DIRECT_TIMEOUT_MS, RELAY_CHUNK_TIMEOUT_MS,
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

  setProgressHandler(h: ProgressHandler): void {
    this.onProgress = h;
  }

  setTierChangeHandler(h: TierChangeHandler): void {
    this.onTierChange = h;
  }

  cancel(): void {
    this.cancelled = true;
  }

  /** 准备文件元数据：算 SHA-256、分块数 */
  async buildFileMeta(filePath: string, fileName: string, mimeType: string): Promise<FileMeta> {
    const file = fs.openSync(filePath, fs.OpenMode.READ_ONLY);
    let fileSize = 0;
    try {
      fileSize = fs.statSync(file.fd).size;
    } finally {
      fs.closeSync(file);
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
   * 1) 对方 lan 地址；2) 对方 tailscale 地址；3) Relay 中转 URL。
   */
  async sendFile(
    filePath: string,
    target: DiscoveredDevice,
    meta: FileMeta,
    token: string,
    relayUrl: string
  ): Promise<SendResult> {
    this.cancelled = false;
    const lanAddr = target.addresses.find((a: PeerAddress) => a.kind === 'lan');
    const tsAddr = target.addresses.find((a: PeerAddress) => a.kind === 'tailscale');

    // 第 1 层：局域网直连（建连 3 秒，读写 15 秒）
    if (lanAddr) {
      this.onTierChange?.('lan');
      const offerOk = token ? true : await this.sendDirectOffer(`http://${lanAddr.ip}:${lanAddr.port}/offer`, meta, '');
      if (offerOk === false) {
        return { ok: false, tier: 'lan', error: 'transfer_cancelled', message: '对方拒绝接收' };
      }
      if (offerOk === true) {
        const r = await this.uploadInChunks(filePath, meta, token, `http://${lanAddr.ip}:${lanAddr.port}/transfer`, 'lan', 15000, false, '');
        if (r.ok) {
          return this.finishOk(meta, target, 'lan');
        }
        if (this.cancelled) {
          return { ok: false, tier: 'lan', error: 'transfer_cancelled', message: '已取消' };
        }
      }
    }

    // 第 2 层：Tailscale 直连（优先走内嵌 tsnet 本地代理）
    if (tsAddr) {
      this.onTierChange?.('tailscale');
      const proxyPort = TsnetBridge.instance?.currentProxyPort() ?? 0;
      const tsTarget = proxyPort > 0 ? `${tsAddr.ip}:${tsAddr.port}` : '';
      const offerUrl = proxyPort > 0
        ? `http://127.0.0.1:${proxyPort}/offer`
        : `http://${tsAddr.ip}:${tsAddr.port}/offer`;
      const transferUrl = proxyPort > 0
        ? `http://127.0.0.1:${proxyPort}/transfer`
        : `http://${tsAddr.ip}:${tsAddr.port}/transfer`;
      const offerOk = token ? true : await this.sendDirectOffer(offerUrl, meta, tsTarget);
      if (offerOk === false) {
        return { ok: false, tier: 'tailscale', error: 'transfer_cancelled', message: '对方拒绝接收' };
      }
      if (offerOk === true) {
        const r = await this.uploadInChunks(filePath, meta, token, transferUrl, 'tailscale', 15000, false, tsTarget);
        if (r.ok) {
          return this.finishOk(meta, target, 'tailscale');
        }
        if (this.cancelled) {
          return { ok: false, tier: 'tailscale', error: 'transfer_cancelled', message: '已取消' };
        }
      }
    }

    // 第 3 层：Relay 中转（仅当两层直连都失败）
    if (relayUrl) {
      this.onTierChange?.('relay');
      const r = await this.uploadInChunks(filePath, meta, token, relayUrl, 'relay', RELAY_CHUNK_TIMEOUT_MS, true, '');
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

  async sendDirectPair(target: DiscoveredDevice, code: string): Promise<string | null> {
    const lanAddr = target.addresses.find((a: PeerAddress) => a.kind === 'lan');
    const tsAddr = target.addresses.find((a: PeerAddress) => a.kind === 'tailscale');
    const urls: DirectPairEndpoint[] = [];
    if (lanAddr) {
      urls.push({ url: `http://${lanAddr.ip}:${lanAddr.port}/pair`, tsTarget: '', tier: 'lan' });
    }
    if (tsAddr) {
      const proxyPort = TsnetBridge.instance?.currentProxyPort() ?? 0;
      if (proxyPort > 0) {
        urls.push({ url: `http://127.0.0.1:${proxyPort}/pair`, tsTarget: `${tsAddr.ip}:${tsAddr.port}`, tier: 'tailscale' });
      } else {
        urls.push({ url: `http://${tsAddr.ip}:${tsAddr.port}/pair`, tsTarget: '', tier: 'tailscale' });
      }
    }
    const body: DirectPairRequest = {
      fromDeviceId: getDeviceId(),
      fromDeviceName: getDeviceName(),
      code: code
    };
    for (const item of urls) {
      const req = http.createHttp();
      try {
        const headers: Record<string, string> = item.tsTarget
          ? { 'Content-Type': 'application/json', 'X-Tsnet-Target': item.tsTarget }
          : { 'Content-Type': 'application/json' };
        const resp = await req.request(item.url, {
          method: http.RequestMethod.POST,
          header: headers,
          extraData: JSON.stringify(body),
          connectTimeout: DIRECT_TIMEOUT_MS,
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

  async sendClipboard(target: DiscoveredDevice, text: string): Promise<ClipboardSendResult> {
    const lanAddr = target.addresses.find((a: PeerAddress) => a.kind === 'lan');
    const tsAddr = target.addresses.find((a: PeerAddress) => a.kind === 'tailscale');
    const urls: DirectPairEndpoint[] = [];
    if (lanAddr) {
      urls.push({ url: `http://${lanAddr.ip}:${lanAddr.port}/clipboard`, tsTarget: '', tier: 'lan' });
    }
    if (tsAddr) {
      const proxyPort = TsnetBridge.instance?.currentProxyPort() ?? 0;
      if (proxyPort > 0) {
        urls.push({ url: `http://127.0.0.1:${proxyPort}/clipboard`, tsTarget: `${tsAddr.ip}:${tsAddr.port}`, tier: 'tailscale' });
      } else {
        urls.push({ url: `http://${tsAddr.ip}:${tsAddr.port}/clipboard`, tsTarget: '', tier: 'tailscale' });
      }
    }
    const body: DirectClipboardRequest = {
      id: `cb-${Date.now()}-${Math.floor(Math.random() * 1e6)}`,
      fromDeviceId: getDeviceId(),
      fromDeviceName: getDeviceName(),
      text: text,
      timestampMs: Date.now()
    };
    for (const item of urls) {
      const req = http.createHttp();
      try {
        const headers: Record<string, string> = item.tsTarget
          ? { 'Content-Type': 'application/json', 'X-Tsnet-Target': item.tsTarget }
          : { 'Content-Type': 'application/json' };
        const resp = await req.request(item.url, {
          method: http.RequestMethod.POST,
          header: headers,
          extraData: JSON.stringify(body),
          connectTimeout: DIRECT_TIMEOUT_MS,
          readTimeout: 65000
        });
        if (resp.responseCode !== 200) {
          continue;
        }
        const data = JSON.parse(resp.result as string) as DirectOfferResponse;
        if (data.ok && data.accepted === true) {
          return { ok: true, tier: item.tier };
        }
        if (data.ok && data.accepted === false) {
          return { ok: false, message: '对方拒绝接收剪贴板' };
        }
      } catch {
        // try next tier
      } finally {
        req.destroy();
      }
    }
    return { ok: false, message: '直连不可达' };
  }

  async sendUnpair(target: DiscoveredDevice): Promise<boolean> {
    const lanAddr = target.addresses.find((a: PeerAddress) => a.kind === 'lan');
    const tsAddr = target.addresses.find((a: PeerAddress) => a.kind === 'tailscale');
    const urls: DirectPairEndpoint[] = [];
    if (lanAddr) {
      urls.push({ url: `http://${lanAddr.ip}:${lanAddr.port}/unpair`, tsTarget: '', tier: 'lan' });
    }
    if (tsAddr) {
      const proxyPort = TsnetBridge.instance?.currentProxyPort() ?? 0;
      if (proxyPort > 0) {
        urls.push({ url: `http://127.0.0.1:${proxyPort}/unpair`, tsTarget: `${tsAddr.ip}:${tsAddr.port}`, tier: 'tailscale' });
      } else {
        urls.push({ url: `http://${tsAddr.ip}:${tsAddr.port}/unpair`, tsTarget: '', tier: 'tailscale' });
      }
    }
    const body: DirectUnpairRequest = {
      fromDeviceId: getDeviceId(),
      fromDeviceName: getDeviceName()
    };
    for (const item of urls) {
      const req = http.createHttp();
      try {
        const headers: Record<string, string> = item.tsTarget
          ? { 'Content-Type': 'application/json', 'X-Tsnet-Target': item.tsTarget }
          : { 'Content-Type': 'application/json' };
        const resp = await req.request(item.url, {
          method: http.RequestMethod.POST,
          header: headers,
          extraData: JSON.stringify(body),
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
    try {
      const headers: Record<string, string> = tsTarget
        ? { 'Content-Type': 'application/json', 'X-Tsnet-Target': tsTarget }
        : { 'Content-Type': 'application/json' };
      const resp = await req.request(offerUrl, {
        method: http.RequestMethod.POST,
        header: headers,
        extraData: JSON.stringify(body),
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

  /** 逐块上传到指定 URL；任一块失败即返回失败（由调用方决定是否降级到下一层）。 */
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
    const file = fs.openSync(filePath, fs.OpenMode.READ_ONLY);
    try {
      for (let chunkIndex = 0; chunkIndex < meta.chunkCount; chunkIndex++) {
        if (this.cancelled) {
          return { ok: false, error: 'transfer_cancelled' };
        }
        const offset = chunkIndex * CHUNK_SIZE;
        const len = Math.min(CHUNK_SIZE, meta.fileSize - offset);
        const buf = new ArrayBuffer(len);
        fs.readSync(file.fd, buf, { offset: offset, length: len });

        const url = `${baseUrl}?transferId=${meta.transferId}&token=${encodeURIComponent(token)}&chunkIndex=${chunkIndex}`;
        const ok = await this.postChunk(url, buf, meta, chunkIndex, readTimeoutMs, retryOn503, tsTarget);
        if (!ok) {
          return { ok: false, error: 'timeout' };
        }
        const progress: TransferProgress = {
          transferId: meta.transferId,
          fileName: meta.fileName,
          fileSize: meta.fileSize,
          sentBytes: offset + len,
          chunkIndex: chunkIndex,
          chunkCount: meta.chunkCount,
          tier: tier,
          tierLabel: tierLabel(tier)
        };
        this.onProgress?.(progress);
      }
      return { ok: true };
    } finally {
      fs.closeSync(file);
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
        const headers: Record<string, string> = tsTarget
          ? {
              'Content-Type': 'application/octet-stream',
              'X-CenShare-Chunk-Index': String(chunkIndex),
              'X-CenShare-Chunk-Count': String(meta.chunkCount),
              'X-CenShare-File-Sha256': meta.sha256,
              'X-Tsnet-Target': tsTarget
            }
          : {
              'Content-Type': 'application/octet-stream',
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
