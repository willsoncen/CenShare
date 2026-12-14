/**
 * CenShare Protocol v1 —— 类型定义
 * 与 protocol/PROTOCOL.md 保持一致，字段 camelCase。
 * 传输优先级：局域网直连 > Tailscale 直连 > a1-01 中转。
 *
 * ArkTS 要求：对象字面量必须对应已声明的类/接口，联合类型成员、
 * Record 映射、as const、解构声明等写法在此文件里一律用具名接口
 * 代替，否则 hvigor 编译会报 arkts-no-obj-literals-as-types 等错。
 */

export const PROTOCOL_VERSION = '1.0.0';
export const TRANSFER_PORT = 53317;
export const MULTICAST_ADDR = '224.0.0.167';
export const MULTICAST_PORT = 53317;
export const CHUNK_SIZE = 1048576; // 1 MiB
export const MAX_FILE_SIZE = 2 * 1024 * 1024 * 1024; // 2 GiB
export const DIRECT_TIMEOUT_MS = 3000; // 每层直连尝试 3 秒
export const RELAY_CHUNK_TIMEOUT_MS = 30000;
export const HEARTBEAT_INTERVAL_MS = 15000;
export const TOKEN_TTL_MS = 15 * 60 * 1000; // 一次性 Token 15 分钟
export const PAIR_CODE_TTL_MS = 10 * 60 * 1000; // 配对码 10 分钟

export type Platform = 'harmonyos' | 'android' | 'windows';
export type AddressKind = 'lan' | 'tailscale' | 'public';
/** 传输层：lan=局域网直连，tailscale=Tailscale 直连，relay=a1-01 中转 */
export type TransferTier = 'lan' | 'tailscale' | 'relay';
/** 发现来源：设备列表里每台设备旁显示的标识 */
export type DiscoverySource = 'lan' | 'tailscale' | 'relay';

export interface PeerAddress {
  kind: AddressKind;
  ip: string;
  port: number;
}

export interface DeviceInfo {
  deviceId: string;
  deviceName: string;
  platform: Platform;
  model: string;
  osVersion: string;
  appVersion: string;
  addresses: PeerAddress[];
  /** 本地扩展字段（不发给 Relay）：最后一次看到的时间 */
  lastSeenMs?: number;
  /** 本地扩展字段：是否已配对 */
  paired?: boolean;
}

export interface DiscoveredDevice extends DeviceInfo {
  /** 发现来源（合并去重后取最优：lan > tailscale > relay） */
  source: DiscoverySource;
  /** 当前最优可达传输层 */
  bestTier: TransferTier;
  online: boolean;
  /** 手动添加的收藏设备（Tailscale IP 手填） */
  manual?: boolean;
}

export interface FileMeta {
  transferId: string;
  fileName: string;
  fileSize: number;
  mimeType: string;
  sha256: string;
  chunkSize: number;
  chunkCount: number;
}

/** 信令帧（WebSocket JSON，见 PROTOCOL.md §4）。每个 type 一个具名接口。 */
export interface RegisterMessage {
  type: 'register';
  device: DeviceInfo;
  timestampMs: number;
}

export interface RegisteredMessage {
  type: 'registered';
  deviceId: string;
  relayTimeMs: number;
}

export interface DeviceListMessage {
  type: 'device_list';
  devices: DeviceInfo[];
}

export interface PingMessage {
  type: 'ping';
  timestampMs: number;
}

export interface PongMessage {
  type: 'pong';
  timestampMs: number;
}

export interface PairRequestMessage {
  type: 'pair_request';
  fromDeviceId: string;
  toDeviceName: string;
  toDeviceId?: string;
}

export interface PairCodeMessage {
  type: 'pair_code';
  code: string;
  toDeviceName?: string;
  expiresMs?: number;
}

export interface PairOfferMessage {
  type: 'pair_offer';
  fromDeviceId: string;
  fromDeviceName: string;
  code: string;
  expiresMs: number;
}

export interface PairConfirmMessage {
  type: 'pair_confirm';
  fromDeviceId: string;
  toDeviceId: string;
  code: string;
}

export interface PairResultMessage {
  type: 'pair_result';
  ok: boolean;
  pairedDeviceId: string;
}

export interface RequestTransferMessage {
  type: 'request_transfer';
  transferId: string;
  fromDeviceId: string;
  toDeviceId: string;
  file: FileMeta;
  timestampMs: number;
}

export interface TransferOfferMessage {
  type: 'transfer_offer';
  transferId: string;
  fromDeviceId: string;
  fromDeviceName: string;
  file: FileMeta;
}

export interface TransferAcceptMessage {
  type: 'transfer_accept';
  transferId: string;
  accepted: boolean;
  oneTimeToken?: string;
  directAddresses?: PeerAddress[];
  relayUrl?: string;
}

export interface TransferTokenMessage {
  type: 'transfer_token';
  transferId: string;
  oneTimeToken: string;
  relayUrl?: string;
}

export interface TransferDoneMessage {
  type: 'transfer_done';
  transferId: string;
  sha256: string;
  ok: boolean;
}

export interface TransferCancelMessage {
  type: 'transfer_cancel';
  transferId: string;
  reason: string;
}

export type SignalMessage =
  | RegisterMessage
  | RegisteredMessage
  | DeviceListMessage
  | PingMessage
  | PongMessage
  | PairRequestMessage
  | PairCodeMessage
  | PairOfferMessage
  | PairConfirmMessage
  | PairResultMessage
  | RequestTransferMessage
  | TransferOfferMessage
  | TransferAcceptMessage
  | TransferTokenMessage
  | TransferDoneMessage
  | TransferCancelMessage;

/** 严格校验 Tailscale CGNAT IPv4（100.64.0.0/10） */
export function isTailscaleIp(ip: string): boolean {
  const parts = ip.split('.');
  if (parts.length !== 4) {
    return false;
  }
  const a = parseInt(parts[0], 10);
  const b = parseInt(parts[1], 10);
  const c = parseInt(parts[2], 10);
  const d = parseInt(parts[3], 10);
  if (isNaN(a) || isNaN(b) || isNaN(c) || isNaN(d)) {
    return false;
  }
  if (a !== 100 || b < 64 || b > 127 || c < 0 || c > 255 || d < 0 || d > 255) {
    return false;
  }
  return `${a}.${b}.${c}.${d}` === ip;
}

export type TransferErrorCode =
  | 'ok'
  | 'device_offline'
  | 'not_paired'
  | 'token_expired'
  | 'checksum_mismatch'
  | 'transfer_cancelled'
  | 'timeout';

export interface TransferProgress {
  transferId: string;
  fileName: string;
  fileSize: number;
  sentBytes: number;
  chunkIndex: number;
  chunkCount: number;
  tier: TransferTier;
  tierLabel: string;
}

export interface TransferHistoryItem {
  transferId: string;
  fileName: string;
  fileSize: number;
  direction: 'send' | 'receive';
  peerName: string;
  tier: TransferTier;
  ok: boolean;
  timestampMs: number;
}

/** 本机局域网 / Tailscale 地址（DiscoveryManager.refreshLocalAddresses 返回） */
export interface LocalAddresses {
  lanIp: string;
  tailscaleIp: string;
}

/** 分享入口带进来的待发送文件（ShareExtensionAbility → AppState） */
export interface PendingShareFile {
  uri: string;
  fileName: string;
  mimeType: string;
}

/** 待确认的传输邀请（EntryAbility → ReceivePage） */
export interface PendingOffer {
  transferId: string;
  fromDeviceName: string;
  file: FileMeta;
}

/** 接收页历史行（ReceivePage 列表用） */
export interface ReceiveHistoryRow {
  fileName: string;
  peerName: string;
  tier: string;
  ok: boolean;
  time: string;
}

/** 等待 transfer_accept 的结果（发送方用，RelayClient.waitForAccept 返回） */
export interface AcceptResult {
  accepted: boolean;
  token: string;
  relayUrl: string;
}

/** 单块上传结果（TransferManager.uploadInChunks 返回） */
export interface UploadResult {
  ok: boolean;
  error?: TransferErrorCode;
}

/** 直连接收端单块回包（ReceiveServer.handleChunk 返回） */
export interface ChunkResult {
  ok: boolean;
  chunkIndex: number;
  receivedBytes: number;
}

/** 中转/直连 POST 单块的 JSON 回包解析 */
export interface HttpChunkAck {
  ok: boolean;
}

/** 传输层中文标识（UI 显示用；不用 Record 常量，ArkTS 不接受字面量映射） */
export function tierLabel(tier: TransferTier): string {
  if (tier === 'lan') {
    return '局域网';
  }
  if (tier === 'tailscale') {
    return 'Tailscale';
  }
  return '中转';
}

export function tierStatusLabel(tier: TransferTier): string {
  if (tier === 'lan') {
    return '局域网直连中';
  }
  if (tier === 'tailscale') {
    return 'Tailscale 直连中';
  }
  return '经中转传输中';
}
