/**
 * Transfer sessions + relay streaming (PROTOCOL.md §4.4, §5.2).
 *
 * - One-time token: bound to ONE transferId, 15 min, invalidated when the
 *   transfer finishes, is cancelled, or expires. (A token must stay valid
 *   for every chunk of its transfer — "one use" means one transfer, not
 *   one chunk; a per-chunk token could never carry a multi-chunk file.)
 * - NO disk storage: relayed bytes live only in memory, in a bounded
 *   queue (max 4 frames / 4 MiB per transfer) until the receiver's
 *   download stream takes them. Nothing is written to disk, ever.
 * - Relay download stream: the receiver opens
 *     GET /relay/:transferId/stream?token=<oneTimeToken>
 *   and the relay pushes each chunk as a frame:
 *     [uint32BE chunkIndex][uint32BE length][raw bytes]
 *   A frame with chunkIndex 0xFFFFFFFF and length 0 is end-of-stream
 *   (transfer done / cancelled / expired). The receiver reads frames
 *   until EOF, verifies per-chunk order and the whole-file SHA-256.
 * - If the receiver has not attached its stream yet, chunks are queued
 *   in memory (bounded); once the queue is full the sender gets HTTP
 *   503 `receiver_not_ready` and retries that chunk (PROTOCOL.md §7:
 *   `timeout` / retry the chunk).
 */

import { randomBytes } from 'node:crypto';
import type { Response } from 'express';
import type { FileMeta } from './types.js';
import { CHUNK_SIZE, EOF_CHUNK_INDEX, MAX_FILE_SIZE, TOKEN_TTL_MS } from './types.js';
import { log } from './logger.js';

/** Error carrying a protocol error code (PROTOCOL.md §7). */
export class RelayError extends Error {
  constructor(
    public readonly code: string,
    message: string,
    public readonly httpStatus: number = 400,
  ) {
    super(message);
  }
}

export type TransferStatus =
  | 'offered'
  | 'accepted'
  | 'relaying'
  | 'done'
  | 'cancelled'
  | 'expired';

export interface TransferSession {
  transferId: string;
  fromDeviceId: string;
  toDeviceId: string;
  file: FileMeta;
  status: TransferStatus;
  token: string | null;
  tokenExpiresMs: number;
  receiverStream: Response | null;
  pendingFrames: Buffer[];
  bytesRelayed: number;
  chunksReceived: Set<number>;
  createdMs: number;
}

/** Max chunks buffered in memory per transfer while the receiver is not yet streaming. */
const MAX_PENDING_FRAMES = 4;

function frameChunk(chunkIndex: number, body: Buffer): Buffer {
  const header = Buffer.alloc(8);
  header.writeUInt32BE(chunkIndex, 0);
  header.writeUInt32BE(body.length, 4);
  return Buffer.concat([header, body]);
}

function eofFrame(): Buffer {
  return frameChunk(EOF_CHUNK_INDEX, Buffer.alloc(0));
}

export class TransferManager {
  private readonly sessions = new Map<string, TransferSession>();
  private readonly sweepTimer: NodeJS.Timeout;
  private totalBytesRelayed = 0;

  constructor(private readonly tokenTtlMs: number = TOKEN_TTL_MS) {
    this.sweepTimer = setInterval(() => this.sweepExpired(), 10_000);
    this.sweepTimer.unref();
  }

  shutdown(): void {
    clearInterval(this.sweepTimer);
  }

  get stats(): { activeTransfers: number; totalBytesRelayed: number } {
    return { activeTransfers: this.sessions.size, totalBytesRelayed: this.totalBytesRelayed };
  }

  get(transferId: string): TransferSession | undefined {
    return this.sessions.get(transferId);
  }

  /**
   * Create a transfer session after the sender's request_transfer was
   * validated (both devices online + paired — checked by the caller).
   * Validates file metadata: size limit, fixed 1 MiB chunks, chunkCount.
   */
  create(
    transferId: string,
    fromDeviceId: string,
    toDeviceId: string,
    file: FileMeta,
  ): TransferSession {
    if (this.sessions.has(transferId)) {
      throw new RelayError('duplicate_transfer', `transferId ${transferId} already exists`, 409);
    }
    if (!file || typeof file.fileSize !== 'number' || file.fileSize <= 0) {
      throw new RelayError('invalid_file', 'file.fileSize must be a positive number', 400);
    }
    if (file.fileSize > MAX_FILE_SIZE) {
      throw new RelayError(
        'invalid_file',
        `file exceeds the ${MAX_FILE_SIZE} byte MVP limit`,
        413,
      );
    }
    if (file.chunkSize !== CHUNK_SIZE) {
      throw new RelayError('invalid_file', `chunkSize must be ${CHUNK_SIZE}`, 400);
    }
    const expectedChunks = Math.ceil(file.fileSize / file.chunkSize);
    if (file.chunkCount !== expectedChunks) {
      throw new RelayError(
        'invalid_file',
        `chunkCount ${file.chunkCount} does not match fileSize/chunkSize (${expectedChunks})`,
        400,
      );
    }
    const session: TransferSession = {
      transferId,
      fromDeviceId,
      toDeviceId,
      file,
      status: 'offered',
      token: null,
      tokenExpiresMs: 0,
      receiverStream: null,
      pendingFrames: [],
      bytesRelayed: 0,
      chunksReceived: new Set<number>(),
      createdMs: Date.now(),
    };
    this.sessions.set(transferId, session);
    return session;
  }

  /**
   * Receiver's answer to transfer_offer. On accept, mints the one-time
   * token. On reject, the session is cancelled and removed.
   */
  accept(
    transferId: string,
    byDeviceId: string,
    accepted: boolean,
  ): { accepted: boolean; token?: string; tokenExpiresMs?: number } {
    const session = this.requireSession(transferId);
    if (byDeviceId !== session.toDeviceId) {
      throw new RelayError('not_receiver', 'only the receiving device can accept', 403);
    }
    if (session.status !== 'offered') {
      throw new RelayError('transfer_not_found', `transfer ${transferId} is no longer offered`, 409);
    }
    if (!accepted) {
      session.status = 'cancelled';
      this.sessions.delete(transferId);
      return { accepted: false };
    }
    const token = `tok_${randomBytes(24).toString('hex')}`;
    session.token = token;
    session.tokenExpiresMs = Date.now() + this.tokenTtlMs;
    session.status = 'accepted';
    return { accepted: true, token, tokenExpiresMs: session.tokenExpiresMs };
  }

  /** Validate a token for relay use (sender upload or receiver stream). */
  validateToken(transferId: string, token: string | undefined): TransferSession {
    const session = this.requireSession(transferId);
    if (!token || session.token === null || token !== session.token) {
      throw new RelayError('token_expired', 'one-time token is missing, wrong or already used', 401);
    }
    if (Date.now() > session.tokenExpiresMs) {
      throw new RelayError('token_expired', 'one-time token expired', 401);
    }
    if (
      session.status !== 'accepted' &&
      session.status !== 'relaying' &&
      !(session.status === 'done' && session.pendingFrames.length > 0)
    ) {
      throw new RelayError('transfer_not_found', `transfer ${transferId} is ${session.status}`, 409);
    }
    return session;
  }

  /**
   * Attach the receiver's download stream. Flushes any chunks the sender
   * already uploaded while the receiver was not yet listening. Throws if
   * a stream is already attached.
   */
  attachReceiverStream(transferId: string, token: string | undefined, res: Response): TransferSession {
    const session = this.validateToken(transferId, token);
    if (session.receiverStream) {
      throw new RelayError('receiver_already_streaming', 'receiver stream already attached', 409);
    }
    res.setHeader('Content-Type', 'application/octet-stream');
    res.setHeader('Cache-Control', 'no-store');
    res.setHeader('X-CenShare-Transfer-Id', transferId);
    session.receiverStream = res;
    for (const frame of session.pendingFrames) {
      res.write(frame);
    }
    const flushedBytes = session.pendingFrames.reduce((n, f) => n + f.length - 8, 0);
    session.pendingFrames = [];
    if (flushedBytes > 0) {
      log('info', 'relay stream attached, flushed queued bytes', {
        transferId: shortId(transferId),
        bytes: flushedBytes,
      });
    }
    res.on('close', () => {
      if (session.receiverStream === res) session.receiverStream = null;
    });
    if (session.status === 'done') {
      try {
        res.write(eofFrame());
        res.end();
      } catch {
        // Receiver already gone.
      }
      session.receiverStream = null;
      session.token = null;
      this.sessions.delete(transferId);
    }
    return session;
  }

  /**
   * Forward one chunk from sender to receiver (memory only, no disk).
   * Validates chunk index and exact expected length. Returns whether the
   * chunk was written straight to the receiver (`forwarded: true`) or
   * queued in memory awaiting the receiver stream (`forwarded: false`).
   * Re-sending an already-received chunk is allowed (client retry after
   * a timeout); the receiver deduplicates by chunkIndex.
   */
  relayChunk(
    transferId: string,
    token: string | undefined,
    chunkIndex: number,
    body: Buffer,
  ): { chunkIndex: number; receivedBytes: number; forwarded: boolean } {
    const session = this.validateToken(transferId, token);
    if (!Number.isInteger(chunkIndex) || chunkIndex < 0 || chunkIndex >= session.file.chunkCount) {
      throw new RelayError('invalid_chunk', `chunkIndex ${chunkIndex} out of range`, 400);
    }
    const isLast = chunkIndex === session.file.chunkCount - 1;
    const expected = isLast
      ? session.file.fileSize - chunkIndex * session.file.chunkSize
      : session.file.chunkSize;
    if (body.length !== expected) {
      throw new RelayError(
        'invalid_chunk',
        `chunk ${chunkIndex} has ${body.length} bytes, expected ${expected}`,
        400,
      );
    }
    const frame = frameChunk(chunkIndex, body);
    let forwarded = false;
    if (session.receiverStream && !session.receiverStream.writableEnded) {
      session.receiverStream.write(frame);
      forwarded = true;
    } else if (session.pendingFrames.length < MAX_PENDING_FRAMES) {
      session.pendingFrames.push(frame);
    } else {
      throw new RelayError(
        'receiver_not_ready',
        'receiver has not attached its relay stream yet; retry this chunk',
        503,
      );
    }
    session.status = 'relaying';
    session.bytesRelayed += body.length;
    session.chunksReceived.add(chunkIndex);
    this.totalBytesRelayed += body.length;
    log('info', 'relay chunk forwarded', {
      transferId: shortId(transferId),
      chunkIndex,
      bytes: body.length,
      forwarded,
    });
    return { chunkIndex, receivedBytes: body.length, forwarded };
  }

  /**
   * Finish a transfer (sender or receiver reports transfer_done).
   * Sends EOF to the receiver stream, invalidates the token and removes
   * the session. Returns the session so the caller can notify the peer.
   */
  finish(transferId: string, byDeviceId: string): TransferSession {
    const session = this.requireSession(transferId);
    this.requireParticipant(session, byDeviceId);
    this.closeSession(session, 'done');
    return session;
  }

  /** Cancel a transfer (transfer_cancel). Same cleanup as finish. */
  cancel(transferId: string, byDeviceId: string): TransferSession {
    const session = this.requireSession(transferId);
    this.requireParticipant(session, byDeviceId);
    this.closeSession(session, 'cancelled');
    return session;
  }

  /** Remove a session whose offer was rejected before any token existed. */
  discard(transferId: string): void {
    this.sessions.delete(transferId);
  }

  private requireSession(transferId: string): TransferSession {
    const session = this.sessions.get(transferId);
    if (!session) {
      throw new RelayError('transfer_not_found', `no such transfer: ${transferId}`, 404);
    }
    return session;
  }

  private requireParticipant(session: TransferSession, deviceId: string): void {
    if (deviceId !== session.fromDeviceId && deviceId !== session.toDeviceId) {
      throw new RelayError('not_participant', 'device is not part of this transfer', 403);
    }
  }

  private closeSession(session: TransferSession, status: 'done' | 'cancelled'): void {
    session.status = status;
    if (status === 'done' && !session.receiverStream && session.pendingFrames.length > 0) {
      log('info', 'transfer done before receiver stream attached, keeping queued frames', {
        transferId: shortId(session.transferId),
        queuedFrames: session.pendingFrames.length,
      });
      return;
    }
    session.token = null; // one-time token is consumed
    session.pendingFrames = [];
    if (session.receiverStream) {
      try {
        session.receiverStream.write(eofFrame());
        session.receiverStream.end();
      } catch {
        // Receiver already gone.
      }
      session.receiverStream = null;
    }
    this.sessions.delete(session.transferId);
    log('info', `transfer ${status}`, {
      transferId: shortId(session.transferId),
      bytesRelayed: session.bytesRelayed,
      chunks: session.chunksReceived.size,
    });
  }

  /** Expire stale tokens / abandoned offers; close their receiver streams. */
  private sweepExpired(): void {
    const now = Date.now();
    for (const session of [...this.sessions.values()]) {
      const tokenExpired =
        session.token !== null && now > session.tokenExpiresMs && session.status !== 'done';
      const offerStale = session.status === 'offered' && now - session.createdMs > this.tokenTtlMs;
      if (tokenExpired || offerStale) {
        session.status = 'expired';
        if (session.receiverStream) {
          try {
            session.receiverStream.write(eofFrame());
            session.receiverStream.end();
          } catch {
            // Already gone.
          }
          session.receiverStream = null;
        }
        this.sessions.delete(session.transferId);
        log('info', 'transfer expired', { transferId: shortId(session.transferId) });
      }
    }
  }
}

/** Shorten a transferId for logs (first 8 chars; never a file name). */
function shortId(transferId: string): string {
  return transferId.slice(0, 8);
}
