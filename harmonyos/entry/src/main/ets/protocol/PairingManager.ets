/**
 * 配对管理器：6 位数字配对码，10 分钟有效，一次有效。
 * 流程（协议 §4.3）：
 *   发送方 → Relay 发 pair_request，Relay 给接收方推 pair_offer（含 code）；
 *   接收方在应用里输入 6 位码 → Relay 发 pair_confirm；
 *   Relay 回 pair_result.ok=true，双方本地保存对方 deviceId + 指纹，
 *   以后直接发，无需再输码。未配对设备不能直接发。
 */
import { generatePairCode } from './CryptoUtil';
import { PAIR_CODE_TTL_MS } from './Types';
import { addPairedDevice } from './DeviceStore';

export interface PairState {
  code: string;
  peerDeviceName: string;
  expiresAtMs: number;
  status: 'waiting' | 'confirmed' | 'failed' | 'expired';
}

export class PairingManager {
  private current: PairState | null = null;
  private timer: number = -1;

  /** 发送方：生成配对码，开始等待对方确认 */
  startPairing(peerDeviceName: string): PairState {
    const code = generatePairCode();
    this.current = {
      code: code,
      peerDeviceName: peerDeviceName,
      expiresAtMs: Date.now() + PAIR_CODE_TTL_MS,
      status: 'waiting'
    };
    this.timer = setTimeout(() => {
      if (this.current && this.current.status === 'waiting') {
        this.current.status = 'expired';
      }
    }, PAIR_CODE_TTL_MS);
    return this.current;
  }

  /** Relay 回 pair_result 后调用 */
  onPairResult(ok: boolean, pairedDeviceId: string): void {
    if (!this.current) {
      return;
    }
    this.current.status = ok ? 'confirmed' : 'failed';
    if (ok) {
      addPairedDevice(pairedDeviceId);
    }
    clearTimeout(this.timer);
  }

  /** 接收方：校验对方发来的 6 位码（本地比对 Relay 推来的 code） */
  verifyCode(input: string, expected: string): boolean {
    return /^\d{6}$/.test(input) && input === expected;
  }

  getCurrent(): PairState | null {
    return this.current;
  }

  clear(): void {
    this.current = null;
    clearTimeout(this.timer);
  }
}
