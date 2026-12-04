/**
 * SHA-256 工具：全异步文件读取 + 复用缓冲区，绝不阻塞鸿蒙主 UI 线程。
 */
import cryptoFramework from '@ohos.security.cryptoFramework';
import fs from '@ohos.file.fs';

export async function sha256OfBytes(data: Uint8Array): Promise<string> {
  const md = cryptoFramework.createMd('SHA256');
  await md.update({ data: data });
  const digest = await md.digest();
  return Array.from(digest.data).map((b: number) => b.toString(16).padStart(2, '0')).join('');
}

export async function sha256OfFile(filePath: string): Promise<string> {
  const file = await fs.open(filePath, fs.OpenMode.READ_ONLY);
  try {
    const stat = await fs.stat(file.fd);
    const md = cryptoFramework.createMd('SHA256');
    const bufSize = 512 * 1024;
    const sharedBuf = new ArrayBuffer(bufSize);
    const sharedView = new Uint8Array(sharedBuf);
    let offset = 0;
    while (offset < stat.size) {
      const len = Math.min(bufSize, stat.size - offset);
      const readLen = await fs.read(file.fd, sharedBuf, { offset: offset, length: len });
      if (readLen <= 0) {
        break;
      }
      const slice = readLen === bufSize ? sharedView : sharedView.subarray(0, readLen);
      await md.update({ data: slice });
      offset += readLen;
    }
    const digest = await md.digest();
    return Array.from(digest.data).map((b: number) => b.toString(16).padStart(2, '0')).join('');
  } finally {
    await fs.close(file);
  }
}

/** 生成 6 位数字配对码 */
export function generatePairCode(): string {
  return String(Math.floor(100000 + Math.random() * 900000));
}
