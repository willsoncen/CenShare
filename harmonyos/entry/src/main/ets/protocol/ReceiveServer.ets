/**
 * 接收端直连服务：监听 53317，接收对方 POST 来的文件块。
 *
 * HarmonyOS 没有 Node http.createServer 的等价物，也没有内置 HTTP
 * Server。MVP 骨架用 @ohos.net.socket 的 TCPSocketServer 监听
 * 53317，自行解析 HTTP 请求行 + Header + Body（Content-Length
 * 分块传输，协议里每块是独立 POST，Body 即 1 MiB 原始字节）。
 *
 * 收到块后：
 *   1) 校验 X-CenShare-Chunk-Index / 一次性 Token（Token 由 Relay
 *      在 transfer_accept 里发给发送方，接收端需向 Relay 核验，
 *      或本地缓存本次 transferId 对应的 Token）；
 *   2) 逐块追加写临时文件；
 *   3) 最后一块到齐后校验整文件 SHA-256，通过后移到
 *      下载/CenShare/<fileName>（文件名冲突加 (1)(2) 后缀），
 *      失败删临时文件并回 transfer_done.ok=false；
 *   4) 每块回 {"ok":true,"chunkIndex":N,"receivedBytes":M}。
 *
 * 注意：这是骨架——HTTP 解析（特别是分包/粘包、Header 大小写、
 * Content-Length 与实际 Body 的对应）在真机联调时必须按
 * TCPSocket 的实际回调行为补全；也可以改为接收端不监听端口，
 * 只走 Relay 中转（但那样就丢了局域网/Tailscale 直连，见 README）。
 */
import socket from '@ohos.net.socket';
import http from '@ohos.net.http';
import fs from '@ohos.file.fs';
import util from '@ohos.util';
import deviceInfo from '@ohos.deviceInfo';
import { TRANSFER_PORT, CHUNK_SIZE, PROTOCOL_VERSION, ChunkResult, FileMeta, TransferTier } from './Types';
import { sha256OfFile } from './CryptoUtil';
import { addHistory, getDeviceId, getDeviceName, getTrustedAutoReceive, getPairedDeviceIds } from './DeviceStore';

const MAX_TRANSFER_BODY = 2 * 1024 * 1024;
const MAX_CLIPBOARD_BODY = 1024 * 1024;
const MAX_JSON_BODY = 64 * 1024;
const MAX_TCP_BUFFER = 2 * 1024 * 1024 + 64 * 1024;

export interface ReceiveCallbacks {
  onOffer?: (meta: FileMeta, fromDeviceName: string) => void;
  onDirectOffer?: (meta: FileMeta, fromDeviceId: string, fromDeviceName: string) => Promise<boolean>;
  onChunk?: (transferId: string, receivedBytes: number, totalBytes: number) => void;
  onComplete?: (meta: FileMeta, ok: boolean, savedPath: string) => void;
}

interface IdentifyPayload {
  deviceId: string;
  deviceName: string;
  platform: string;
  model: string;
  osVersion: string;
  appVersion: string;
}

interface DirectOfferJson {
  transferId?: string;
  fromDeviceId?: string;
  fromDeviceName?: string;
  fileName?: string;
  fileSize?: number;
  mimeType?: string;
  sha256?: string;
  chunkCount?: number;
}

interface OfferResult {
  ok: boolean;
  accepted?: boolean;
  error?: string;
}

interface DirectPairJson {
  fromDeviceId?: string;
  fromDeviceName?: string;
  code?: string;
}

interface DirectPairResult {
  ok: boolean;
  accepted?: boolean;
  deviceId?: string;
  error?: string;
}

interface DirectClipboardJson {
  id?: string;
  fromDeviceId?: string;
  fromDeviceName?: string;
  text?: string;
  timestampMs?: number;
}

interface DirectUnpairJson {
  fromDeviceId?: string;
  fromDeviceName?: string;
}

interface IncomingTransfer {
  meta: FileMeta;
  tmpPath: string;
  receivedChunks: Set<number>;
  inFlightChunks: Set<number>;
  receivedBytes: number;
  token: string;
  fromDeviceName: string;
  tier: TransferTier;
  finalizing: boolean;
  lastProgressEmitMs: number;
}

export type DirectOfferHandler = (meta: FileMeta, fromDeviceId: string, fromDeviceName: string) => Promise<boolean>;
export type DirectPairHandler = (fromDeviceId: string, fromDeviceName: string, code: string) => Promise<boolean>;
export type DirectClipboardHandler = (fromDeviceId: string, fromDeviceName: string, text: string) => Promise<boolean>;
export type DirectUnpairHandler = (fromDeviceId: string, fromDeviceName: string) => void;

export class ReceiveServer {
  private server: socket.TCPSocketServer | null = null;
  private transfers: Map<string, IncomingTransfer> = new Map();
  private recentClipIds: Map<string, number> = new Map();
  private callbacks: ReceiveCallbacks = {};
  private directOfferHandler: DirectOfferHandler | null = null;
  private directPairHandler: DirectPairHandler | null = null;
  private directClipboardHandler: DirectClipboardHandler | null = null;
  private directUnpairHandler: DirectUnpairHandler | null = null;
  private downloadDir = '';
  private dirEnsured = false;
  private readonly textDecoder: util.TextDecoder = util.TextDecoder.create('utf-8');
  private readonly textEncoder: util.TextEncoder = new util.TextEncoder();

  constructor(downloadDir: string) {
    this.downloadDir = downloadDir; // 如 context.filesDir + '/Download/CenShare'
  }

  setCallbacks(cb: ReceiveCallbacks): void {
    this.callbacks = {
      onOffer: cb.onOffer ?? this.callbacks.onOffer,
      onDirectOffer: cb.onDirectOffer ?? this.callbacks.onDirectOffer,
      onChunk: cb.onChunk ?? this.callbacks.onChunk,
      onComplete: cb.onComplete ?? this.callbacks.onComplete
    };
  }

  clearPageCallbacks(): void {
    this.callbacks = {
      onOffer: this.callbacks.onOffer,
      onDirectOffer: this.callbacks.onDirectOffer,
      onChunk: undefined,
      onComplete: undefined
    };
  }

  setDirectOfferHandler(handler: DirectOfferHandler): void {
    this.directOfferHandler = handler;
  }

  setDirectPairHandler(handler: DirectPairHandler): void {
    this.directPairHandler = handler;
  }

  setDirectClipboardHandler(handler: DirectClipboardHandler): void {
    this.directClipboardHandler = handler;
  }

  setDirectUnpairHandler(handler: DirectUnpairHandler): void {
    this.directUnpairHandler = handler;
  }

  private async ensureDownloadDir(): Promise<void> {
    if (this.dirEnsured) {
      return;
    }
    try {
      const exists = await fs.access(this.downloadDir);
      if (!exists) {
        await fs.mkdir(this.downloadDir, true);
      }
      this.dirEnsured = true;
    } catch {
      try {
        await fs.mkdir(this.downloadDir, true);
        this.dirEnsured = true;
      } catch {
        // 保留 dirEnsured = false，下次传输再重试创建目录
      }
    }
  }

  /** 注册本次传输的 Token（Relay 或直连 /offer 登记） */
  registerTransfer(
    meta: FileMeta,
    token: string,
    fromDeviceName: string = '',
    tier: TransferTier = 'lan'
  ): void {
    this.ensureDownloadDir().catch(() => {
      // ignore
    });
    const safeName = this.sanitizeFileName(meta.fileName);
    const cleanMeta: FileMeta = {
      transferId: meta.transferId,
      fileName: safeName,
      fileSize: meta.fileSize,
      mimeType: meta.mimeType,
      sha256: meta.sha256,
      chunkSize: meta.chunkSize > 0 ? meta.chunkSize : CHUNK_SIZE,
      chunkCount: Math.max(1, meta.chunkCount)
    };
    const tmpPath = `${this.downloadDir}/.tmp-${cleanMeta.transferId}`;
    this.transfers.set(cleanMeta.transferId, {
      meta: cleanMeta,
      tmpPath: tmpPath,
      receivedChunks: new Set(),
      inFlightChunks: new Set(),
      receivedBytes: 0,
      token: token,
      fromDeviceName: fromDeviceName,
      tier: tier,
      finalizing: false,
      lastProgressEmitMs: 0
    });
  }

  /** 更新本次传输的一次性 Token（收到 Relay transfer_token 时调用） */
  updateTransferToken(transferId: string, token: string): void {
    const t = this.transfers.get(transferId);
    if (t && token) {
      t.token = token;
    }
  }

  /**
   * 经 Relay 流式拉取文件块（Tier-3 中转接收）。
   * 帧格式：[u32BE chunkIndex][u32BE chunkLen][chunkLen bytes]
   */
  async startRelayStream(relayHttpUrl: string, transferId: string, token: string): Promise<void> {
    const t = this.transfers.get(transferId);
    if (!t || !relayHttpUrl || !token) {
      return;
    }
    t.token = token;
    t.tier = 'relay';

    const trimmed = relayHttpUrl.replace(/\/+$/, '');
    const streamUrl = trimmed.includes('/relay/')
      ? `${trimmed}?token=${encodeURIComponent(token)}`
      : `${trimmed}/relay/${encodeURIComponent(transferId)}?token=${encodeURIComponent(token)}`;

    const req = http.createHttp();
    let pending = new Uint8Array(0);
    let writeQueue: Promise<void> = Promise.resolve();
    let streamError = false;

    const appendBytes = (incoming: Uint8Array): void => {
      if (incoming.byteLength === 0) {
        return;
      }
      const next = new Uint8Array(pending.byteLength + incoming.byteLength);
      if (pending.byteLength > 0) {
        next.set(pending, 0);
      }
      next.set(incoming, pending.byteLength);
      pending = next;
    };

    const drainFrames = (): void => {
      while (pending.byteLength >= 8) {
        const chunkIndex = (((pending[0] << 24) >>> 0) | (pending[1] << 16) | (pending[2] << 8) | pending[3]) >>> 0;
        const chunkLen = (((pending[4] << 24) >>> 0) | (pending[5] << 16) | (pending[6] << 8) | pending[7]) >>> 0;
        if (chunkLen > MAX_TRANSFER_BODY) {
          streamError = true;
          pending = new Uint8Array(0);
          return;
        }
        if (pending.byteLength < 8 + chunkLen) {
          return;
        }
        const payload = pending.slice(8, 8 + chunkLen);
        pending = pending.slice(8 + chunkLen);
        writeQueue = writeQueue.then(async () => {
          if (!streamError) {
            await this.handleChunk(transferId, token, chunkIndex, payload, 'relay');
          }
        }).catch(() => {
          streamError = true;
        });
      }
    };

    req.on('dataReceive', (data: ArrayBuffer) => {
      if (streamError || data.byteLength === 0) {
        return;
      }
      appendBytes(new Uint8Array(data));
      drainFrames();
    });

    try {
      await req.requestInStream(streamUrl, {
        method: http.RequestMethod.GET,
        connectTimeout: 10000,
        readTimeout: 0
      });
      await writeQueue;
    } catch {
      // Relay 流中断或超时；若已走直连完成则 transfers 中已无此任务
    } finally {
      req.off('dataReceive');
      req.destroy();
    }
  }

  async start(): Promise<void> {
    await this.ensureDownloadDir();
    this.server = socket.constructTCPSocketServerInstance();
    await this.server.listen({ address: '0.0.0.0', port: TRANSFER_PORT, family: 1 });
    this.server.on('connect', (client: socket.TCPSocketConnection) => {
      const chunks: Uint8Array[] = [];
      let totalBytes = 0;
      let headerEnd = -1;
      let expectedTotal = -1;
      let isChunked = false;
      let handled = false;
      let processing = false;
      let sentContinue = false;
      let reqPath = '/';

      client.on('message', (data: socket.SocketMessageInfo) => {
        if (handled || processing) {
          return;
        }
        const part = new Uint8Array(data.message);
        if (part.byteLength === 0) {
          return;
        }
        if (totalBytes + part.byteLength > MAX_TCP_BUFFER) {
          handled = true;
          chunks.length = 0;
          const tooLarge: OfferResult = { ok: false, error: 'payload_too_large' };
          this.sendJson(client, 413, JSON.stringify(tooLarge)).catch(() => {
            // ignore
          });
          return;
        }
        chunks.push(part);
        totalBytes += part.byteLength;

        if (headerEnd < 0) {
          const merged = this.mergeChunks(chunks, totalBytes);
          chunks.length = 0;
          chunks.push(merged);
          headerEnd = this.findHeaderEnd(merged);
          if (headerEnd >= 0) {
            const headerText = this.decodeAscii(merged.subarray(0, headerEnd));
            const firstLine = headerText.split('\r\n')[0] ?? '';
            const rawTarget = (firstLine.split(' ')[1] ?? '/');
            reqPath = rawTarget.split('?')[0] ?? '/';
            const headers = this.parseHeaders(headerText);
            const te = (headers['transfer-encoding'] ?? '').toLowerCase();
            isChunked = te.includes('chunked');
            const contentLength = parseInt(headers['content-length'] ?? '0', 10);
            const maxAllowed = reqPath === '/transfer'
              ? MAX_TRANSFER_BODY
              : reqPath === '/clipboard'
                ? MAX_CLIPBOARD_BODY
                : MAX_JSON_BODY;
            if (!isChunked && (isNaN(contentLength) || contentLength < 0 || contentLength > maxAllowed)) {
              handled = true;
              chunks.length = 0;
              const badLen: OfferResult = { ok: false, error: 'payload_too_large' };
              this.sendJson(client, 413, JSON.stringify(badLen)).catch(() => {
                // ignore
              });
              return;
            }
            expectedTotal = isChunked ? -1 : headerEnd + 4 + contentLength;
            if (!sentContinue && (headers['expect'] ?? '').toLowerCase() === '100-continue') {
              sentContinue = true;
              client.send({ data: 'HTTP/1.1 100 Continue\r\n\r\n' }).catch(() => {
                // ignore
              });
            }
          }
        }

        if (headerEnd >= 0) {
          let ready = false;
          let full: Uint8Array | null = null;
          let decodedChunked: Uint8Array | null = null;
          if (isChunked) {
            // O(1) 检查尾部是否为 \r\n\r\n，避免每收到一个 TCP 包就全量拷贝与重复解析 chunked
            if (totalBytes >= headerEnd + 9 && this.endsWithDoubleCrlf(chunks)) {
              full = this.mergeChunks(chunks, totalBytes);
              chunks.length = 0;
              chunks.push(full);
              decodedChunked = this.decodeChunkedBody(full.subarray(headerEnd + 4));
              ready = decodedChunked !== null;
            }
          } else if (expectedTotal >= 0 && totalBytes >= expectedTotal) {
            full = this.mergeChunks(chunks, totalBytes);
            ready = true;
          }
          if (ready && full) {
            processing = true;
            chunks.length = 0;
            this.tryHandleRequest(client, full, headerEnd, isChunked, decodedChunked)
              .then((done) => {
                handled = done;
                processing = false;
              })
              .catch(async () => {
                handled = true;
                processing = false;
                try {
                  const errBody: OfferResult = { ok: false, error: 'internal_error' };
                  await this.sendJson(client, 500, JSON.stringify(errBody));
                } catch {
                  // ignore
                }
              });
          }
        }
      });
    });
  }

  async stop(): Promise<void> {
    this.server = null;
  }

  /** O(1) 读取分片尾部最后 4 字节，判断是否以 \r\n\r\n 结尾 */
  private endsWithDoubleCrlf(chunks: Uint8Array[]): boolean {
    const tail: number[] = [0, 0, 0, 0];
    let needed = 4;
    for (let i = chunks.length - 1; i >= 0 && needed > 0; i--) {
      const c = chunks[i];
      for (let j = c.byteLength - 1; j >= 0 && needed > 0; j--) {
        needed--;
        tail[needed] = c[j];
      }
    }
    return needed === 0 && tail[0] === 13 && tail[1] === 10 && tail[2] === 13 && tail[3] === 10;
  }

  private decodeChunkedBody(rawBody: Uint8Array): Uint8Array | null {
    const outParts: Uint8Array[] = [];
    let total = 0;
    let pos = 0;
    while (pos < rawBody.byteLength) {
      let lineEnd = -1;
      for (let i = pos; i + 1 < rawBody.byteLength; i++) {
        if (rawBody[i] === 13 && rawBody[i + 1] === 10) {
          lineEnd = i;
          break;
        }
      }
      if (lineEnd < 0) {
        return null;
      }
      const sizeText = this.decodeAscii(rawBody.subarray(pos, lineEnd)).split(';')[0].trim();
      const chunkLen = parseInt(sizeText, 16);
      if (isNaN(chunkLen) || chunkLen < 0 || total + chunkLen > MAX_TRANSFER_BODY) {
        return null;
      }
      pos = lineEnd + 2;
      if (chunkLen === 0) {
        if (pos + 2 <= rawBody.byteLength) {
          return this.mergeChunks(outParts, total);
        }
        return null;
      }
      if (pos + chunkLen + 2 > rawBody.byteLength) {
        return null;
      }
      outParts.push(rawBody.subarray(pos, pos + chunkLen));
      total += chunkLen;
      pos += chunkLen + 2;
    }
    return null;
  }

  private mergeChunks(chunks: Uint8Array[], totalBytes: number): Uint8Array {
    if (chunks.length === 0) {
      return new Uint8Array(0);
    }
    if (chunks.length === 1) {
      return chunks[0];
    }
    const out = new Uint8Array(totalBytes);
    let offset = 0;
    for (let i = 0; i < chunks.length; i++) {
      out.set(chunks[i], offset);
      offset += chunks[i].byteLength;
    }
    return out;
  }

  private decodeAscii(bytes: Uint8Array): string {
    return this.textDecoder.decodeToString(bytes);
  }

  private async tryHandleRequest(
    client: socket.TCPSocketConnection,
    bytes: Uint8Array,
    headerEnd: number,
    isChunked: boolean,
    preDecodedBody: Uint8Array | null
  ): Promise<boolean> {
    const headerText = this.decodeAscii(bytes.subarray(0, headerEnd));
    const firstLine = headerText.split('\r\n')[0] ?? '';
    const parts = firstLine.split(' ');
    const method = (parts[0] ?? 'GET').toUpperCase();
    const rawTarget = parts[1] ?? '/';
    const path = rawTarget.split('?')[0] ?? '/';

    const headers = this.parseHeaders(headerText);
    const bodyStart = headerEnd + 4;
    let body: Uint8Array;
    if (isChunked) {
      const decoded = preDecodedBody ?? this.decodeChunkedBody(bytes.subarray(bodyStart));
      if (decoded === null) {
        return false;
      }
      body = decoded;
    } else {
      const contentLength = parseInt(headers['content-length'] ?? '0', 10);
      if (isNaN(contentLength) || contentLength < 0 || bytes.byteLength < bodyStart + contentLength) {
        return false; // 体还没收全
      }
      body = bytes.subarray(bodyStart, bodyStart + contentLength);
    }

    if (method === 'GET' && path === '/identify') {
      const payload: IdentifyPayload = {
        deviceId: getDeviceId(),
        deviceName: getDeviceName(),
        platform: 'harmonyos',
        model: deviceInfo.marketName || deviceInfo.productModel || 'HarmonyOS',
        osVersion: deviceInfo.osFullName || 'HarmonyOS',
        appVersion: PROTOCOL_VERSION
      };
      await this.sendJson(client, 200, JSON.stringify(payload));
      return true;
    }

    if (method === 'POST' && path === '/pair') {
      const text = this.decodeAscii(body);
      const pairRes = await this.handlePair(text);
      await this.sendJson(client, pairRes.ok ? 200 : 400, JSON.stringify(pairRes));
      return true;
    }

    if (method === 'POST' && path === '/unpair') {
      const text = this.decodeAscii(body);
      const unpairRes = this.handleUnpair(text);
      await this.sendJson(client, unpairRes.ok ? 200 : 400, JSON.stringify(unpairRes));
      return true;
    }

    if (method === 'POST' && path === '/clipboard') {
      const text = this.decodeAscii(body);
      const cbRes = await this.handleClipboard(text);
      await this.sendJson(client, cbRes.ok ? 200 : 400, JSON.stringify(cbRes));
      return true;
    }

    if (method === 'POST' && path === '/offer') {
      const text = this.decodeAscii(body);
      const offerRes = await this.handleOffer(text);
      await this.sendJson(client, offerRes.ok ? 200 : 400, JSON.stringify(offerRes));
      return true;
    }

    if (method === 'POST' && path === '/transfer') {
      const query = this.parseQuery(headerText);
      const transferId = query['transferId'] ?? '';
      const token = query['token'] ?? '';
      const chunkIndex = parseInt(query['chunkIndex'] ?? '-1', 10);
      const resp = await this.handleChunk(transferId, token, chunkIndex, body, 'lan');
      await this.sendJson(client, resp.ok ? 200 : 400, JSON.stringify(resp));
      return true;
    }

    const notFound: OfferResult = { ok: false, error: 'not_found' };
    await this.sendJson(client, 404, JSON.stringify(notFound));
    return true;
  }

  private async sendJson(client: socket.TCPSocketConnection, status: number, jsonBody: string): Promise<void> {
    const bodyBytes = this.textEncoder.encodeInto(jsonBody);
    const statusText = status === 200
      ? 'OK'
      : status === 404
        ? 'Not Found'
        : status === 413
          ? 'Payload Too Large'
          : status === 500
            ? 'Internal Server Error'
            : 'Bad Request';
    const respHeader = `HTTP/1.1 ${status} ${statusText}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: ${bodyBytes.byteLength}\r\nConnection: close\r\n\r\n`;
    const headerBytes = this.textEncoder.encodeInto(respHeader);
    const rawBuf = new ArrayBuffer(headerBytes.byteLength + bodyBytes.byteLength);
    const packet = new Uint8Array(rawBuf);
    packet.set(headerBytes, 0);
    packet.set(bodyBytes, headerBytes.byteLength);
    await client.send({ data: rawBuf });
    // 略等内核把响应包刷入回环/网卡再关闭连接，避免 tsnet 入站转发收到提前 RST
    setTimeout(() => {
      client.close().catch(() => {
        // ignore close error
      });
    }, 80);
  }

  private handleUnpair(jsonText: string): OfferResult {
    let parsed: DirectUnpairJson;
    try {
      parsed = JSON.parse(jsonText) as DirectUnpairJson;
    } catch {
      return { ok: false, error: 'bad_json' };
    }
    const fromDeviceId = parsed.fromDeviceId ?? '';
    const fromDeviceName = parsed.fromDeviceName || '对方设备';
    if (!fromDeviceId) {
      return { ok: false, error: 'invalid_unpair' };
    }
    if (this.directUnpairHandler) {
      this.directUnpairHandler(fromDeviceId, fromDeviceName);
    }
    return { ok: true };
  }

  private async handleClipboard(jsonText: string): Promise<OfferResult> {
    if (jsonText.length > MAX_CLIPBOARD_BODY) {
      return { ok: false, error: 'payload_too_large' };
    }
    let parsed: DirectClipboardJson;
    try {
      parsed = JSON.parse(jsonText) as DirectClipboardJson;
    } catch {
      return { ok: false, error: 'bad_json' };
    }
    const clipId = parsed.id ?? '';
    const fromDeviceId = parsed.fromDeviceId ?? '';
    const fromDeviceName = parsed.fromDeviceName || '未知设备';
    const text = parsed.text ?? '';
    if (!text) {
      return { ok: false, error: 'empty_clipboard' };
    }
    if (clipId) {
      const now = Date.now();
      this.recentClipIds.forEach((ts: number, id: string) => {
        if (now - ts > 120000) {
          this.recentClipIds.delete(id);
        }
      });
      if (this.recentClipIds.has(clipId)) {
        return { ok: true, accepted: true };
      }
      this.recentClipIds.set(clipId, now);
    }
    let accepted = false;
    if (this.directClipboardHandler) {
      accepted = await this.directClipboardHandler(fromDeviceId, fromDeviceName, text);
    }
    return { ok: true, accepted: accepted };
  }

  private async handlePair(jsonText: string): Promise<DirectPairResult> {
    let parsed: DirectPairJson;
    try {
      parsed = JSON.parse(jsonText) as DirectPairJson;
    } catch {
      return { ok: false, error: 'bad_json' };
    }
    const fromDeviceId = parsed.fromDeviceId ?? '';
    const fromDeviceName = parsed.fromDeviceName || '未知设备';
    const code = parsed.code ?? '';
    if (!fromDeviceId || !code) {
      return { ok: false, error: 'invalid_pair' };
    }
    let accepted = false;
    if (this.directPairHandler) {
      accepted = await this.directPairHandler(fromDeviceId, fromDeviceName, code);
    }
    return {
      ok: true,
      accepted: accepted,
      deviceId: accepted ? getDeviceId() : undefined
    };
  }

  private sanitizeFileName(rawName: string): string {
    const base = (rawName.split('/').pop()?.split('\\').pop() ?? '').replace(/[\x00-\x1f]/g, '').trim();
    if (!base || base === '.' || base === '..') {
      return 'censhare-file';
    }
    return base;
  }

  private async handleOffer(jsonText: string): Promise<OfferResult> {
    let parsed: DirectOfferJson;
    try {
      parsed = JSON.parse(jsonText) as DirectOfferJson;
    } catch {
      return { ok: false, error: 'bad_json' };
    }
    const transferId = parsed.transferId ?? '';
    const fromDeviceId = parsed.fromDeviceId ?? '';
    const fromDeviceName = parsed.fromDeviceName || '未知设备';
    const fileName = this.sanitizeFileName(parsed.fileName ?? 'censhare-file');
    const fileSize = parsed.fileSize ?? 0;
    const mimeType = parsed.mimeType ?? 'application/octet-stream';
    const sha256 = parsed.sha256 ?? '';
    const chunkCount = parsed.chunkCount ?? 0;
    if (!transferId || chunkCount <= 0 || fileSize < 0) {
      return { ok: false, error: 'invalid_offer' };
    }

    const meta: FileMeta = {
      transferId: transferId,
      fileName: fileName,
      fileSize: fileSize,
      mimeType: mimeType,
      sha256: sha256,
      chunkSize: CHUNK_SIZE,
      chunkCount: chunkCount
    };

    const handler = this.directOfferHandler ?? this.callbacks.onDirectOffer;
    let accepted: boolean = getTrustedAutoReceive() && getPairedDeviceIds().includes(fromDeviceId);
    if (!accepted && handler) {
      accepted = await handler(meta, fromDeviceId, fromDeviceName);
    } else if (!accepted && this.callbacks.onOffer) {
      this.callbacks.onOffer(meta, fromDeviceName);
    }

    if (accepted) {
      this.registerTransfer(meta, '', fromDeviceName, 'lan');
    }
    return { ok: true, accepted: accepted };
  }

  private findHeaderEnd(bytes: Uint8Array): number {
    for (let i = 0; i + 3 < bytes.length; i++) {
      if (bytes[i] === 13 && bytes[i + 1] === 10 && bytes[i + 2] === 13 && bytes[i + 3] === 10) {
        return i;
      }
    }
    return -1;
  }

  private parseHeaders(headerText: string): Record<string, string> {
    const out: Record<string, string> = {};
    headerText.split('\r\n').slice(1).forEach((line: string) => {
      const idx = line.indexOf(':');
      if (idx > 0) {
        out[line.slice(0, idx).trim().toLowerCase()] = line.slice(idx + 1).trim();
      }
    });
    return out;
  }

  private parseQuery(requestLine: string): Record<string, string> {
    const out: Record<string, string> = {};
    const firstLine = requestLine.split('\r\n')[0] ?? '';
    const qIndex = firstLine.indexOf('?');
    if (qIndex < 0) {
      return out;
    }
    const query = firstLine.slice(qIndex + 1).split(' ')[0] ?? '';
    query.split('&').forEach((pair: string) => {
      const kv = pair.split('=');
      const k = kv[0] ?? '';
      const v = kv[1] ?? '';
      if (k) {
        try {
          out[k] = decodeURIComponent(v);
        } catch {
          out[k] = v;
        }
      }
    });
    return out;
  }

  private async handleChunk(
    transferId: string,
    token: string,
    chunkIndex: number,
    body: Uint8Array,
    tier: TransferTier
  ): Promise<ChunkResult> {
    const t = this.transfers.get(transferId);
    if (!t || (t.token !== '' && t.token !== token)) {
      return { ok: false, chunkIndex: chunkIndex, receivedBytes: 0 };
    }
    if (isNaN(chunkIndex) || chunkIndex < 0 || chunkIndex >= t.meta.chunkCount) {
      return { ok: false, chunkIndex: chunkIndex, receivedBytes: t.receivedBytes };
    }
    if (t.receivedChunks.has(chunkIndex) || t.inFlightChunks.has(chunkIndex)) {
      return { ok: true, chunkIndex: chunkIndex, receivedBytes: t.receivedBytes };
    }
    t.inFlightChunks.add(chunkIndex);
    try {
      await this.ensureDownloadDir();
      // 全异步按 chunkIndex 偏移写临时文件，不阻塞 UI 主线程
      const file = await fs.open(t.tmpPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE);
      try {
        if (body.byteLength > 0) {
          const writeBuf = new ArrayBuffer(body.byteLength);
          new Uint8Array(writeBuf).set(body);
          await fs.write(file.fd, writeBuf, { offset: chunkIndex * t.meta.chunkSize, length: body.byteLength });
        }
      } finally {
        await fs.close(file);
      }
      t.tier = tier;
      t.receivedChunks.add(chunkIndex);
      t.receivedBytes += body.byteLength;
    } finally {
      t.inFlightChunks.delete(chunkIndex);
    }

    const now = Date.now();
    const isLast = t.receivedChunks.size >= t.meta.chunkCount;
    if (isLast || now - t.lastProgressEmitMs >= 100) {
      t.lastProgressEmitMs = now;
      this.callbacks.onChunk?.(transferId, t.receivedBytes, t.meta.fileSize);
    }

    if (isLast && !t.finalizing) {
      t.finalizing = true;
      const ok = await this.finalize(t);
      this.transfers.delete(transferId);
      return { ok: ok, chunkIndex: chunkIndex, receivedBytes: t.receivedBytes };
    }
    return { ok: true, chunkIndex: chunkIndex, receivedBytes: t.receivedBytes };
  }

  private async finalize(t: IncomingTransfer): Promise<boolean> {
    if (t.meta.sha256) {
      const actual = await sha256OfFile(t.tmpPath);
      if (actual.toLowerCase() !== t.meta.sha256.toLowerCase()) {
        try {
          await fs.unlink(t.tmpPath);
        } catch {
          // ignore
        }
        this.callbacks.onComplete?.(t.meta, false, '');
        return false;
      }
    }
    const savedPath = await this.uniquePath(`${this.downloadDir}/${t.meta.fileName}`);
    try {
      await fs.moveFile(t.tmpPath, savedPath);
    } catch {
      await fs.copyFile(t.tmpPath, savedPath);
      try {
        await fs.unlink(t.tmpPath);
      } catch {
        // ignore
      }
    }
    addHistory({
      transferId: t.meta.transferId,
      fileName: t.meta.fileName,
      fileSize: t.meta.fileSize,
      direction: 'receive',
      peerName: t.fromDeviceName || '未知设备',
      tier: t.tier,
      ok: true,
      timestampMs: Date.now()
    });
    this.callbacks.onComplete?.(t.meta, true, savedPath);
    return true;
  }

  private async fileExists(path: string): Promise<boolean> {
    try {
      return await fs.access(path);
    } catch {
      return false;
    }
  }

  private async uniquePath(path: string): Promise<string> {
    if (!(await this.fileExists(path))) {
      return path;
    }
    const lastSlash = path.lastIndexOf('/');
    const dot = path.lastIndexOf('.');
    const hasExt = dot > lastSlash + 1;
    const base = hasExt ? path.slice(0, dot) : path;
    const ext = hasExt ? path.slice(dot) : '';
    let i = 1;
    while (await this.fileExists(`${base}(${i})${ext}`)) {
      i++;
    }
    return `${base}(${i})${ext}`;
  }
}
