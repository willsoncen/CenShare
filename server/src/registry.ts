/**
 * In-memory device registry (PROTOCOL.md §4.1–4.3).
 *
 * - No database, no persistence: a restart clears every registration
 *   and every pairing (pairings are per-deviceId and survive a single
 *   device's reconnect, but not a server restart — by design).
 * - A device is online while its WebSocket is open AND it has sent any
 *   message within DEVICE_TIMEOUT_MS (30 s). A sweep every 5 s drops
 *   stale devices and broadcasts the updated device_list.
 * - Pairing: 6-digit code, 10 min, one-time. Stored only until confirmed
 *   (or expired); the code itself is never logged.
 */

import { randomInt } from 'node:crypto';
import type { WebSocket } from 'ws';
import type { DeviceInfo } from './types.js';
import { DEVICE_TIMEOUT_MS, PAIR_CODE_TTL_MS, PROTOCOL_VERSION } from './types.js';
import { log } from './logger.js';

export interface DeviceRecord {
  device: DeviceInfo;
  ws: WebSocket;
  lastSeenMs: number;
  /** deviceIds this device has paired with (both directions). */
  pairedWith: Set<string>;
}

export interface DeviceSummary {
  deviceId: string;
  deviceName: string;
  platform: string;
  model?: string;
  online: boolean;
  lastSeenMs: number;
  addresses: DeviceInfo['addresses'];
}

interface PendingPairing {
  code: string;
  fromDeviceId: string;
  toDeviceId: string;
  expiresMs: number;
}

export class DeviceRegistry {
  private readonly devices = new Map<string, DeviceRecord>();
  private readonly pendingPairings = new Map<string, PendingPairing>();
  private readonly sweepTimer: NodeJS.Timeout;

  constructor(private readonly deviceTimeoutMs: number = DEVICE_TIMEOUT_MS) {
    this.sweepTimer = setInterval(() => this.sweep(), 5000);
    this.sweepTimer.unref();
  }

  shutdown(): void {
    clearInterval(this.sweepTimer);
  }

  /**
   * Register (or re-register) a device on a WebSocket connection.
   * Throws on unsupported appVersion or missing identity fields.
   * Re-registration from a new socket closes the stale socket and keeps
   * the device's existing pairings.
   */
  register(ws: WebSocket, device: DeviceInfo): DeviceRecord {
    if (device.appVersion !== PROTOCOL_VERSION) {
      throw new Error(
        `version_unsupported: relay only accepts appVersion ${PROTOCOL_VERSION}, got ${device.appVersion ?? 'missing'}`,
      );
    }
    if (!device.deviceId || !device.deviceName || !device.platform) {
      throw new Error('invalid_device: deviceId, deviceName and platform are required');
    }
    const existing = this.devices.get(device.deviceId);
    if (existing && existing.ws !== ws) {
      try {
        existing.ws.close(4000, 're-registered from another connection');
      } catch {
        // Socket already gone; the close handler will no-op.
      }
    }
    const record: DeviceRecord = {
      device,
      ws,
      lastSeenMs: Date.now(),
      pairedWith: existing?.pairedWith ?? new Set<string>(),
    };
    this.devices.set(device.deviceId, record);
    log('info', 'device registered', {
      deviceName: device.deviceName,
      platform: device.platform,
      onlineDevices: this.devices.size,
    });
    this.broadcastDeviceList();
    return record;
  }

  /** Mark a device as seen (any message counts as a heartbeat). */
  touch(deviceId: string): void {
    const record = this.devices.get(deviceId);
    if (record) record.lastSeenMs = Date.now();
  }

  /**
   * Remove a device. When `ws` is given, only removes if that socket is
   * still the registered one — so a stale socket closing after a
   * re-registration cannot evict the live connection.
   */
  remove(deviceId: string, ws?: WebSocket): boolean {
    const record = this.devices.get(deviceId);
    if (!record) return false;
    if (ws && record.ws !== ws) return false;
    this.devices.delete(deviceId);
    log('info', 'device offline', {
      deviceName: record.device.deviceName,
      onlineDevices: this.devices.size,
    });
    this.broadcastDeviceList();
    return true;
  }

  get(deviceId: string): DeviceRecord | undefined {
    return this.devices.get(deviceId);
  }

  getByName(deviceName: string): DeviceRecord | undefined {
    for (const record of this.devices.values()) {
      if (record.device.deviceName === deviceName) return record;
    }
    return undefined;
  }

  isOnline(deviceId: string): boolean {
    return this.devices.has(deviceId);
  }

  isPaired(aDeviceId: string, bDeviceId: string): boolean {
    return this.devices.get(aDeviceId)?.pairedWith.has(bDeviceId) ?? false;
  }

  /** Online devices only, as sent in `device_list` pushes. */
  listOnline(): DeviceSummary[] {
    return [...this.devices.values()].map((r) => ({
      deviceId: r.device.deviceId,
      deviceName: r.device.deviceName,
      platform: r.device.platform,
      model: r.device.model,
      online: true,
      lastSeenMs: r.lastSeenMs,
      addresses: r.device.addresses,
    }));
  }

  /** Send a JSON message to one device; returns false if offline / socket closed. */
  sendTo(deviceId: string, payload: unknown): boolean {
    const record = this.devices.get(deviceId);
    if (!record || record.ws.readyState !== 1) return false;
    try {
      record.ws.send(JSON.stringify(payload));
      return true;
    } catch {
      return false;
    }
  }

  broadcast(payload: unknown, exceptDeviceId?: string): void {
    const text = JSON.stringify(payload);
    for (const [deviceId, record] of this.devices) {
      if (deviceId === exceptDeviceId) continue;
      if (record.ws.readyState !== 1) continue;
      try {
        record.ws.send(text);
      } catch {
        // A broken socket is cleaned up by the sweep / close handler.
      }
    }
  }

  broadcastDeviceList(): void {
    this.broadcast({
      type: 'device_list',
      devices: this.listOnline(),
      timestampMs: Date.now(),
    });
  }

  /**
   * Start a pairing: generate a 6-digit code (10 min, one-time) for
   * fromDeviceId -> toDeviceId. Returns the code and its expiry so the
   * caller can deliver it (pair_offer to the target, pair_code to the
   * requester for display). The code is never logged.
   */
  requestPair(fromDeviceId: string, toDeviceId: string): { code: string; expiresMs: number } {
    const code = String(randomInt(100000, 1_000_000));
    const expiresMs = Date.now() + PAIR_CODE_TTL_MS;
    this.pendingPairings.set(`${fromDeviceId}->${toDeviceId}`, {
      code,
      fromDeviceId,
      toDeviceId,
      expiresMs,
    });
    return { code, expiresMs };
  }

  /**
   * Confirm a pairing. One-time: the pending entry is consumed on the
   * first confirm attempt, whether the code was right or wrong — a wrong
   * code means the requester must start a fresh pair_request.
   */
  confirmPair(
    fromDeviceId: string,
    toDeviceId: string,
    code: string,
  ): { ok: boolean; reason?: string } {
    const key = `${fromDeviceId}->${toDeviceId}`;
    const pending = this.pendingPairings.get(key);
    if (!pending) return { ok: false, reason: 'no_pending_pairing' };
    this.pendingPairings.delete(key);
    if (Date.now() > pending.expiresMs) return { ok: false, reason: 'code_expired' };
    if (pending.code !== code) return { ok: false, reason: 'code_mismatch' };
    const from = this.devices.get(fromDeviceId);
    const to = this.devices.get(toDeviceId);
    if (!from || !to) return { ok: false, reason: 'device_offline' };
    from.pairedWith.add(toDeviceId);
    to.pairedWith.add(fromDeviceId);
    log('info', 'devices paired', {
      fromDeviceName: from.device.deviceName,
      toDeviceName: to.device.deviceName,
    });
    return { ok: true };
  }

  /** Drop devices silent for longer than the timeout; broadcast if any dropped. */
  private sweep(): void {
    const now = Date.now();
    let dropped = 0;
    for (const [deviceId, record] of this.devices) {
      if (now - record.lastSeenMs > this.deviceTimeoutMs) {
        this.devices.delete(deviceId);
        dropped += 1;
        log('info', 'device timed out', { deviceName: record.device.deviceName });
        try {
          record.ws.close(4001, 'heartbeat timeout');
        } catch {
          // Already gone.
        }
      }
    }
    // Expired pairing codes are dropped silently (no log of the code).
    for (const [key, pending] of this.pendingPairings) {
      if (now > pending.expiresMs) this.pendingPairings.delete(key);
    }
    if (dropped > 0) this.broadcastDeviceList();
  }
}
