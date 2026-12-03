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
import fs from '@ohos.file.fs';
import { TRANSFER_PORT, ChunkResult, FileMeta } from './Types';
import { sha256OfFile } from './CryptoUtil';
import { addHistory } from './DeviceStore';

export interface ReceiveCallbacks {
  onOffer?: (meta: FileMeta, fromDeviceName: string) => void;
  onChunk?: (transferId: string, receivedBytes: number, totalBytes: number) => void;
  onComplete?: (meta: FileMeta, ok: boolean, savedPath: string) => void;
}

interface IncomingTransfer {
  meta: FileMeta;
  tmpPath: string;
  receivedChunks: Set<number>;
  receivedBytes: number;
  token: string;
}

export class ReceiveServer {
  private server: socket.TCPSocketServer | null = null;
  private transfers: Map<string, IncomingTransfer> = new Map();
  private callbacks: ReceiveCallbacks = {};
  private downloadDir = '';

  constructor(downloadDir: string) {
    this.downloadDir = downloadDir; // 如 context.filesDir + '/Download/CenShare'
  }

  setCallbacks(cb: ReceiveCallbacks): void {
    this.callbacks = cb;
  }

  /** 注册本次传输的 Token（Relay 发 transfer_accept 时由发送方/接收方共享） */
  registerTransfer(meta: FileMeta, token: string): void {
    const tmpPath = `${this.downloadDir}/.tmp-${meta.transferId}`;
    this.transfers.set(meta.transferId, {
      meta: meta,
      tmpPath: tmpPath,
      receivedChunks: new Set(),
      receivedBytes: 0,
      token: token
    });
  }

  async start(): Promise<void> {
    this.server = socket.constructTCPSocketServerInstance();
    await this.server.listen({ address: '0.0.0.0', port: TRANSFER_PORT });
    this.server.on('connect', (client: socket.TCPSocketConnection) => {
      let buffer = new ArrayBuffer(0);
      client.on('message', async (data: socket.SocketMessageInfo) => {
        buffer = this.concat(buffer, data.message);
        await this.tryHandleRequest(client, buffer);
      });
    });
  }

  async stop(): Promise<void> {
    // 注意：本 SDK 的 TCPSocketServer 没有 close() 方法；丢弃引用，
    // 监听随 Ability 销毁 / 进程退出而释放。MVP 已知限制，见 README。
    this.server = null;
  }

  private concat(a: ArrayBuffer, b: ArrayBuffer): ArrayBuffer {
    const out = new Uint8Array(a.byteLength + b.byteLength);
    out.set(new Uint8Array(a), 0);
    out.set(new Uint8Array(b), a.byteLength);
    return out.buffer;
  }

  /**
   * 极简 HTTP 解析：找 "\r\n\r\n" 分隔头与体，按 Content-Length 取体。
   * 骨架只处理“一个连接一个 POST”的情形；Keep-Alive 多请求复用、
   * 分包到达等情况在联调时补全。
   */
  private async tryHandleRequest(client: socket.TCPSocketConnection, buffer: ArrayBuffer): Promise<void> {
    const bytes = new Uint8Array(buffer);
    const headerEnd = this.findHeaderEnd(bytes);
    if (headerEnd < 0) {
      return; // 头还没收全，等下一段
    }
    const headerText = String.fromCharCode(...bytes.subarray(0, headerEnd));
    const headers = this.parseHeaders(headerText);
    const contentLength = parseInt(headers['content-length'] ?? '0', 10);
    const bodyStart = headerEnd + 4;
    if (bytes.byteLength < bodyStart + contentLength) {
      return; // 体还没收全
    }
    const body = bytes.slice(bodyStart, bodyStart + contentLength);
    const query = this.parseQuery(headerText);
    const transferId = query['transferId'] ?? '';
    const token = query['token'] ?? '';
    const chunkIndex = parseInt(query['chunkIndex'] ?? '0', 10);
    const resp = await this.handleChunk(transferId, token, chunkIndex, body);
    const respBody = JSON.stringify(resp);
    const respText = `HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${respBody.length}\r\nConnection: close\r\n\r\n${respBody}`;
    await client.send({ data: respText });
    await client.close();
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
        out[k] = decodeURIComponent(v);
      }
    });
    return out;
  }

  private async handleChunk(
    transferId: string,
    token: string,
    chunkIndex: number,
    body: Uint8Array
  ): Promise<ChunkResult> {
    const t = this.transfers.get(transferId);
    if (!t || t.token !== token) {
      return { ok: false, chunkIndex: chunkIndex, receivedBytes: 0 };
    }
    // 追加写临时文件（按 chunkIndex 定位写，避免乱序）
    const file = fs.openSync(t.tmpPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE);
    try {
      fs.writeSync(file.fd, body.buffer as ArrayBuffer, { offset: chunkIndex * 1048576, length: body.byteLength });
    } finally {
      fs.closeSync(file);
    }
    t.receivedChunks.add(chunkIndex);
    t.receivedBytes += body.byteLength;
    this.callbacks.onChunk?.(transferId, t.receivedBytes, t.meta.fileSize);

    if (t.receivedChunks.size === t.meta.chunkCount) {
      const ok = await this.finalize(t);
      this.transfers.delete(transferId);
      return { ok: ok, chunkIndex: chunkIndex, receivedBytes: t.receivedBytes };
    }
    return { ok: true, chunkIndex: chunkIndex, receivedBytes: t.receivedBytes };
  }

  private async finalize(t: IncomingTransfer): Promise<boolean> {
    const actual = await sha256OfFile(t.tmpPath);
    if (actual !== t.meta.sha256) {
      fs.unlinkSync(t.tmpPath);
      this.callbacks.onComplete?.(t.meta, false, '');
      return false;
    }
    const savedPath = this.uniquePath(`${this.downloadDir}/${t.meta.fileName}`);
    fs.moveFileSync(t.tmpPath, savedPath);
    addHistory({
      transferId: t.meta.transferId,
      fileName: t.meta.fileName,
      fileSize: t.meta.fileSize,
      direction: 'receive',
      peerName: '',
      tier: 'lan', // 直连收到；经 Relay 中转收到的在 Relay 路径里另记
      ok: true,
      timestampMs: Date.now()
    });
    this.callbacks.onComplete?.(t.meta, true, savedPath);
    return true;
  }

  private uniquePath(path: string): string {
    if (!fs.accessSync(path)) {
      return path;
    }
    const dot = path.lastIndexOf('.');
    const base = dot > 0 ? path.slice(0, dot) : path;
    const ext = dot > 0 ? path.slice(dot) : '';
    let i = 1;
    while (fs.accessSync(`${base}(${i})${ext}`)) {
      i++;
    }
    return `${base}(${i})${ext}`;
  }
}
