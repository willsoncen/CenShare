/**
 * CenShare Relay / Discovery Server — entry point.
 *
 * Roles (DESIGN.md §3, PROTOCOL.md):
 *   - WebSocket signalling on /ws: register, device_list push, ping/pong,
 *     pairing (6-digit code), transfer_offer / transfer_accept with a
 *     one-time token, transfer_done / transfer_cancel.
 *   - HTTP relay fallback on /relay/:transferId (POST chunks up,
 *     GET /relay/:transferId/stream to pull them down) — memory only,
 *     no disk storage.
 *   - Health / debug HTTP endpoints.
 *
 * This server is the THIRD tier only (relay fallback). Clients must try
 * LAN direct first, then Tailscale direct (100.x), and use this relay
 * only when both direct paths fail. See ../DESIGN.md §3.0.
 *
 * Privacy: logs contain device names, timestamps and byte counts only —
 * never file names, file contents, tokens or pairing codes.
 */

import express, { type NextFunction, type Request, type Response } from 'express';
import { createServer } from 'node:http';
import type { IncomingMessage } from 'node:http';
import { WebSocketServer, type WebSocket } from 'ws';
import { DeviceRegistry } from './registry.js';
import { RelayError, TransferManager } from './relay.js';
import {
  DEVICE_TIMEOUT_MS,
  PAIR_CODE_TTL_MS,
  PROTOCOL_VERSION,
  TOKEN_TTL_MS,
  sortAddressesForDirect,
  type DeviceInfo,
} from './types.js';
import { log, setLogLevel } from './logger.js';

// ---------------------------------------------------------------------------
// Config
// ---------------------------------------------------------------------------

const PORT = Number(process.env.PORT ?? 3000);
const HOST = process.env.HOST ?? '0.0.0.0';
const RELAY_PUBLIC_URL =
  process.env.RELAY_PUBLIC_URL?.replace(/\/$/, '') || `http://localhost:${PORT}`;
const DEVICE_TIMEOUT = Number(process.env.DEVICE_TIMEOUT_MS ?? DEVICE_TIMEOUT_MS);
const TOKEN_TTL = Number(process.env.TOKEN_TTL_MS ?? TOKEN_TTL_MS);
const PAIR_CODE_TTL = Number(process.env.PAIR_CODE_TTL_MS ?? PAIR_CODE_TTL_MS);
// 中转口令（防蹭用）：只从环境变量 RELAY_AUTH_TOKEN 读，代码里绝不写死口令。
// 设了：WebSocket 必须带 ?token=<口令>，不对或缺失就拒绝连接。
// 没设：允许无口令连接（方便本地调试），但启动时打一条警告。
const RELAY_AUTH_TOKEN = process.env.RELAY_AUTH_TOKEN ?? '';

setLogLevel((process.env.LOG_LEVEL as 'debug' | 'info' | 'warn' | 'error') || 'info');

const registry = new DeviceRegistry(DEVICE_TIMEOUT);
const transfers = new TransferManager(TOKEN_TTL);

// ---------------------------------------------------------------------------
// Express app
// ---------------------------------------------------------------------------

const app = express();
app.disable('x-powered-by');
app.use(express.json({ limit: '256kb' }));

// CORS（浏览器网页版必需）：浏览器向 /relay/* POST 文件块或 GET 下载流时，
// 会先发 OPTIONS 预检。没有这些头，预检失败，浏览器直接拦截请求，网页版
// 无法传文件。WebSocket 不受 CORS 影响，所以只注册/发现能走，传文件不行。
// 注意：令牌仍按原有方式校验，CORS 只放行跨域，不放行未授权访问。
app.use('/relay', (req: Request, res: Response, next: NextFunction) => {
  res.setHeader('Access-Control-Allow-Origin', '*');
  res.setHeader('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
  res.setHeader(
    'Access-Control-Allow-Headers',
    'Content-Type, X-CenShare-Chunk-Index, X-CenShare-Chunk-Count, X-CenShare-File-Sha256',
  );
  if (req.method === 'OPTIONS') return res.sendStatus(204);
  next();
});

app.get('/', (_req: Request, res: Response) => {
  res.json({
    service: 'censhare-relay',
    version: PROTOCOL_VERSION,
    protocol: 'CenShare Protocol v1',
    ws: '/ws',
    health: '/health',
    note: 'Relay fallback only — clients try LAN direct, then Tailscale direct, first.',
  });
});

app.get('/health', (_req: Request, res: Response) => {
  res.json({
    ok: true,
    service: 'censhare-relay',
    version: PROTOCOL_VERSION,
    uptimeSeconds: Math.floor(process.uptime()),
    onlineDevices: registry.listOnline().length,
    ...transfers.stats,
  });
});

/** Online device list (same shape as the `device_list` WS push). Debug / LAN use. */
app.get('/api/devices', (_req: Request, res: Response) => {
  res.json({ devices: registry.listOnline(), timestampMs: Date.now() });
});

// --- Relay upload (tier 3): sender POSTs one chunk -------------------------
// Raw octet-stream body, max one chunk + framing slack (chunk is 1 MiB).
app.post(
  '/relay/:transferId',
  express.raw({ type: 'application/octet-stream', limit: '2mb' }),
  (req: Request, res: Response) => {
    const { transferId } = req.params;
    const token = typeof req.query.token === 'string' ? req.query.token : undefined;
    const chunkIndex = Number(req.query.chunkIndex);
    const body = req.body as Buffer;
    try {
      if (!Buffer.isBuffer(body)) {
        throw new RelayError('invalid_chunk', 'body must be application/octet-stream', 400);
      }
      const result = transfers.relayChunk(transferId, token, chunkIndex, body);
      res.json({ ok: true, ...result });
    } catch (err) {
      sendRelayError(res, err);
    }
  },
);

// --- Relay download (tier 3): receiver holds this stream open --------------
// Frames: [uint32BE chunkIndex][uint32BE length][bytes]; EOF frame has
// chunkIndex 0xFFFFFFFF and length 0.
app.get('/relay/:transferId/stream', (req: Request, res: Response) => {
  const { transferId } = req.params;
  const token = typeof req.query.token === 'string' ? req.query.token : undefined;
  try {
    transfers.attachReceiverStream(transferId, token, res);
    // Keep the stream open; TransferManager ends it on done/cancel/expire.
    log('info', 'relay stream attached', { transferId: transferId.slice(0, 8) });
  } catch (err) {
    sendRelayError(res, err);
  }
});

// --- Error handler ----------------------------------------------------------
app.use((err: Error, _req: Request, res: Response, _next: NextFunction) => {
  log('error', 'http error', { message: err.message });
  if (!res.headersSent) res.status(500).json({ ok: false, code: 'internal', message: err.message });
});

function sendRelayError(res: Response, err: unknown): void {
  if (err instanceof RelayError) {
    if (!res.headersSent) res.status(err.httpStatus).json({ ok: false, code: err.code, message: err.message });
  } else if (err instanceof Error) {
    log('error', 'relay error', { message: err.message });
    if (!res.headersSent) res.status(500).json({ ok: false, code: 'internal', message: err.message });
  }
}

// ---------------------------------------------------------------------------
// WebSocket signalling (/ws)
// ---------------------------------------------------------------------------

const server = createServer(app);
const wss = new WebSocketServer({ server, path: '/ws' });

function send(ws: WebSocket, payload: unknown): void {
  if (ws.readyState !== 1) return;
  try {
    ws.send(JSON.stringify(payload));
  } catch {
    // Socket closing; the close handler cleans up.
  }
}

function sendError(ws: WebSocket, code: string, message: string): void {
  send(ws, { type: 'error', code, message, timestampMs: Date.now() });
}

interface WsState {
  deviceId: string | null;
}

wss.on('connection', (ws: WebSocket, req: IncomingMessage) => {
  const state: WsState = { deviceId: null };

  // 中转口令校验（?token=）：口令只比对，不记日志。
  if (RELAY_AUTH_TOKEN) {
    let supplied: string | null = null;
    try {
      supplied = new URL(req.url ?? '/', 'http://localhost').searchParams.get('token');
    } catch {
      supplied = null;
    }
    if (supplied !== RELAY_AUTH_TOKEN) {
      log('warn', 'relay connection rejected: missing or wrong auth token');
      ws.close(4403, 'relay auth required');
      return;
    }
  }

  ws.on('message', (data: Buffer) => {
    let msg: Record<string, unknown>;
    try {
      msg = JSON.parse(data.toString('utf8')) as Record<string, unknown>;
    } catch {
      sendError(ws, 'invalid_message', 'message is not valid JSON');
      return;
    }
    if (typeof msg.type !== 'string') {
      sendError(ws, 'invalid_message', 'message.type is required');
      return;
    }
    // Any message counts as a heartbeat for the 30 s online timeout.
    if (state.deviceId) registry.touch(state.deviceId);
    handleMessage(ws, state, msg);
  });

  ws.on('close', () => {
    if (state.deviceId) registry.remove(state.deviceId, ws);
  });

  ws.on('error', () => {
    // 'close' follows; nothing to do here.
  });
});

function handleMessage(ws: WebSocket, state: WsState, msg: Record<string, unknown>): void {
  switch (msg.type) {
    case 'register': {
      const device = msg.device as DeviceInfo | undefined;
      if (!device || typeof device !== 'object') {
        sendError(ws, 'invalid_device', 'register requires a device object');
        return;
      }
      try {
        const record = registry.register(ws, device);
        state.deviceId = record.device.deviceId;
        send(ws, { type: 'registered', deviceId: record.device.deviceId, relayTimeMs: Date.now() });
      } catch (err) {
        const message = err instanceof Error ? err.message : 'registration failed';
        const code = message.startsWith('version_unsupported') ? 'version_unsupported' : 'invalid_device';
        sendError(ws, code, message);
      }
      return;
    }

    case 'ping': {
      send(ws, { type: 'pong', timestampMs: Date.now() });
      return;
    }

    case 'pair_request': {
      if (!requireRegistered(ws, state)) return;
      const fromDeviceId = state.deviceId as string;
      const from = registry.get(fromDeviceId);
      const toDeviceId =
        typeof msg.toDeviceId === 'string'
          ? msg.toDeviceId
          : typeof msg.toDeviceName === 'string'
            ? registry.getByName(msg.toDeviceName)?.device.deviceId
            : undefined;
      if (!toDeviceId || !registry.isOnline(toDeviceId)) {
        sendError(ws, 'device_offline', 'target device is not online');
        return;
      }
      if (toDeviceId === fromDeviceId) {
        sendError(ws, 'invalid_pair', 'cannot pair with yourself');
        return;
      }
      const { code, expiresMs } = registry.requestPair(fromDeviceId, toDeviceId);
      const to = registry.get(toDeviceId);
      // Target gets the code to confirm against (numeric-comparison style);
      // requester gets it to display. The code is never logged.
      registry.sendTo(toDeviceId, {
        type: 'pair_offer',
        fromDeviceId,
        fromDeviceName: from?.device.deviceName,
        code,
        expiresMs,
      });
      send(ws, {
        type: 'pair_code',
        code,
        toDeviceId,
        toDeviceName: to?.device.deviceName,
        expiresMs,
      });
      return;
    }

    case 'pair_confirm': {
      if (!requireRegistered(ws, state)) return;
      const fromDeviceId = typeof msg.fromDeviceId === 'string' ? msg.fromDeviceId : '';
      const toDeviceId = state.deviceId as string; // the confirming device is the target
      const code = typeof msg.code === 'string' ? msg.code : '';
      const result = registry.confirmPair(fromDeviceId, toDeviceId, code);
      const payload = {
        type: 'pair_result',
        ok: result.ok,
        pairedDeviceId: result.ok ? fromDeviceId : undefined,
        reason: result.ok ? undefined : result.reason,
      };
      send(ws, payload);
      if (result.ok) {
        registry.sendTo(fromDeviceId, {
          type: 'pair_result',
          ok: true,
          pairedDeviceId: toDeviceId,
        });
      } else {
        registry.sendTo(fromDeviceId, { type: 'pair_result', ok: false, reason: result.reason });
      }
      return;
    }

    case 'request_transfer': {
      if (!requireRegistered(ws, state)) return;
      const fromDeviceId = state.deviceId as string;
      const transferId = msg.transferId as string | undefined;
      const toDeviceId = msg.toDeviceId as string | undefined;
      const file = msg.file as Parameters<TransferManager['create']>[3] | undefined;
      if (!transferId || !toDeviceId || !file) {
        sendError(ws, 'invalid_transfer', 'request_transfer requires transferId, toDeviceId and file');
        return;
      }
      if (msg.fromDeviceId !== undefined && msg.fromDeviceId !== fromDeviceId) {
        sendError(ws, 'invalid_transfer', 'fromDeviceId does not match the registered device');
        return;
      }
      const target = registry.get(toDeviceId);
      if (!target) {
        sendError(ws, 'device_offline', 'target device is not online');
        return;
      }
      if (!registry.isPaired(fromDeviceId, toDeviceId)) {
        sendError(ws, 'not_paired', 'devices are not paired yet — pair first');
        return;
      }
      try {
        transfers.create(transferId, fromDeviceId, toDeviceId, file);
      } catch (err) {
        if (err instanceof RelayError) {
          sendError(ws, err.code, err.message);
        } else {
          sendError(ws, 'invalid_transfer', err instanceof Error ? err.message : 'invalid transfer');
        }
        return;
      }
      // Log size/count only — NEVER the file name.
      const from = registry.get(fromDeviceId);
      log('info', 'transfer requested', {
        fromDeviceName: from?.device.deviceName,
        toDeviceName: target.device.deviceName,
        fileSize: file.fileSize,
        chunkCount: file.chunkCount,
      });
      registry.sendTo(toDeviceId, {
        type: 'transfer_offer',
        transferId,
        fromDeviceId,
        fromDeviceName: from?.device.deviceName,
        file,
      });
      return;
    }

    case 'transfer_accept': {
      if (!requireRegistered(ws, state)) return;
      const transferId = msg.transferId as string | undefined;
      const accepted = msg.accepted === true;
      if (!transferId) {
        sendError(ws, 'invalid_transfer', 'transfer_accept requires transferId');
        return;
      }
      const session = transfers.get(transferId);
      if (!session) {
        sendError(ws, 'transfer_not_found', `no such transfer: ${transferId}`);
        return;
      }
      // The device answering must be the receiver.
      if (state.deviceId !== session.toDeviceId) {
        sendError(ws, 'not_receiver', 'only the receiving device can accept');
        return;
      }
      if (!accepted) {
        transfers.discard(transferId);
        registry.sendTo(session.fromDeviceId, { type: 'transfer_accept', transferId, accepted: false });
        log('info', 'transfer declined', { transferId: transferId.slice(0, 8) });
        return;
      }
      try {
        const { token, tokenExpiresMs } = transfers.accept(transferId, session.toDeviceId, true);
        const receiver = registry.get(session.toDeviceId);
        // 把一次性 Token 同时发给接收方（新增 transfer_token 消息）。
        // 否则接收方永远拿不到 Token，无法打开 GET /relay/:id/stream 下载流，
        // 中转只能把块在内存里排 4 块，之后发送方收到 503 receiver_not_ready，
        // 传输卡死。接收方凭此 Token 拉流；Token 仍 15 分钟有效、用完即废。
        // 旧客户端不认识这条消息会直接忽略，不影响现有 Android / Windows /
        // HarmonyOS 客户端。
        registry.sendTo(session.toDeviceId, {
          type: 'transfer_token',
          transferId,
          oneTimeToken: token,
          tokenExpiresMs,
          relayUrl: `${RELAY_PUBLIC_URL}/relay/${transferId}`,
        });
        registry.sendTo(session.fromDeviceId, {
          type: 'transfer_accept',
          transferId,
          accepted: true,
          oneTimeToken: token,
          tokenExpiresMs,
          // Direct addresses in try-order: lan, then tailscale (PROTOCOL.md §4.4).
          directAddresses: receiver ? sortAddressesForDirect(receiver.device.addresses) : [],
          relayUrl: `${RELAY_PUBLIC_URL}/relay/${transferId}`,
        });
      } catch (err) {
        if (err instanceof RelayError) sendError(ws, err.code, err.message);
        else sendError(ws, 'transfer_not_found', 'transfer is no longer offered');
      }
      return;
    }

    case 'transfer_done': {
      if (!requireRegistered(ws, state)) return;
      const transferId = msg.transferId as string | undefined;
      if (!transferId) return;
      try {
        const session = transfers.finish(transferId, state.deviceId as string);
        const otherId =
          state.deviceId === session.fromDeviceId ? session.toDeviceId : session.fromDeviceId;
        registry.sendTo(otherId, {
          type: 'transfer_done',
          transferId,
          sha256: msg.sha256,
          ok: msg.ok !== false,
        });
      } catch (err) {
        if (err instanceof RelayError) sendError(ws, err.code, err.message);
      }
      return;
    }

    case 'transfer_cancel': {
      if (!requireRegistered(ws, state)) return;
      const transferId = msg.transferId as string | undefined;
      if (!transferId) return;
      try {
        const session = transfers.cancel(transferId, state.deviceId as string);
        const otherId =
          state.deviceId === session.fromDeviceId ? session.toDeviceId : session.fromDeviceId;
        registry.sendTo(otherId, {
          type: 'transfer_cancel',
          transferId,
          reason: typeof msg.reason === 'string' ? msg.reason : 'cancelled',
        });
      } catch (err) {
        if (err instanceof RelayError) sendError(ws, err.code, err.message);
      }
      return;
    }

    default: {
      sendError(ws, 'unknown_message', `unknown message type: ${msg.type}`);
    }
  }
}

function requireRegistered(ws: WebSocket, state: WsState): boolean {
  if (state.deviceId && registry.isOnline(state.deviceId)) return true;
  sendError(ws, 'not_registered', 'send register first');
  return false;
}

// ---------------------------------------------------------------------------
// Startup / shutdown
// ---------------------------------------------------------------------------

server.listen(PORT, HOST, () => {
  if (!RELAY_AUTH_TOKEN) {
    log(
      'warn',
      'RELAY_AUTH_TOKEN is not set — relay accepts unauthenticated connections (local debug only)',
    );
  }
  log('info', 'censhare-relay listening', {
    host: HOST,
    port: PORT,
    publicUrl: RELAY_PUBLIC_URL,
    authEnabled: RELAY_AUTH_TOKEN !== '',
    protocolVersion: PROTOCOL_VERSION,
    deviceTimeoutMs: DEVICE_TIMEOUT,
    tokenTtlMs: TOKEN_TTL,
    pairCodeTtlMs: PAIR_CODE_TTL,
  });
});

function shutdown(signal: string): void {
  log('info', 'shutting down', { signal });
  registry.shutdown();
  transfers.shutdown();
  server.close(() => process.exit(0));
  setTimeout(() => process.exit(0), 5000).unref();
}

process.on('SIGINT', () => shutdown('SIGINT'));
process.on('SIGTERM', () => shutdown('SIGTERM'));
