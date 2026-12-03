/**
 * CenShare Protocol v1 shared types and constants.
 * See ../protocol/PROTOCOL.md for the full spec.
 *
 * Transfer priority (enforced by clients, supported by this server):
 *   1. LAN direct  >  2. Tailscale direct (100.x)  >  3. relay fallback (this server)
 * This server is ONLY discovery fallback + relay fallback, never the first choice.
 */

export type Platform = 'harmonyos' | 'android' | 'windows';
export type AddressKind = 'lan' | 'tailscale' | 'public';

export interface DeviceAddress {
  kind: AddressKind;
  ip: string;
  port: number;
}

export interface DeviceInfo {
  deviceId: string;
  deviceName: string;
  platform: Platform;
  model?: string;
  osVersion?: string;
  appVersion: string;
  addresses: DeviceAddress[];
}

/** File metadata carried in request_transfer / transfer_offer. */
export interface FileMeta {
  fileName: string;
  fileSize: number;
  mimeType: string;
  sha256: string;
  chunkSize: number;
  chunkCount: number;
}

/** Protocol version this relay accepts (PROTOCOL.md §8). */
export const PROTOCOL_VERSION = '1.0.0';

/** Fixed chunk size: 1 MiB (PROTOCOL.md §2). */
export const CHUNK_SIZE = 1048576;

/** MVP single-file limit: 2 GiB (PROTOCOL.md §2). */
export const MAX_FILE_SIZE = 2 * 1024 * 1024 * 1024;

/** Per-layer direct-connect attempt timeout, ms (PROTOCOL.md §2). Client-side. */
export const DIRECT_TIMEOUT_MS = 3000;

/** Device is offline after this long without any WebSocket message (§4.1). */
export const DEVICE_TIMEOUT_MS = 30_000;

/** Pairing code lifetime, ms: 10 minutes (§4.3). */
export const PAIR_CODE_TTL_MS = 600_000;

/** One-time transfer token lifetime, ms: 15 minutes (§4.4). */
export const TOKEN_TTL_MS = 900_000;

/** Single relay chunk timeout, ms (§2). */
export const RELAY_CHUNK_TIMEOUT_MS = 30_000;

/**
 * End-of-stream frame marker on the relay download stream.
 * A frame with chunkIndex === EOF_CHUNK_INDEX and length 0 means
 * "transfer finished / cancelled, no more chunks".
 */
export const EOF_CHUNK_INDEX = 0xffffffff;

/** Address priority for direct attempts: lan first, then tailscale, then public. */
export const ADDRESS_PRIORITY: Record<AddressKind, number> = {
  lan: 0,
  tailscale: 1,
  public: 2,
};

/** Sort a device's addresses in the order the sender must try them. */
export function sortAddressesForDirect(addresses: DeviceAddress[]): DeviceAddress[] {
  return [...addresses].sort((a, b) => ADDRESS_PRIORITY[a.kind] - ADDRESS_PRIORITY[b.kind]);
}
