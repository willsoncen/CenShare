/**
 * SHA-256 工具：整文件校验 + 分块校验。
 * HarmonyOS 用 @ohos.security.cryptoFramework 的 Md 算子。
 * 注意：ArkTS 没有 Node 的 crypto / Web Crypto，文件读取走 @ohos.file.fs。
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
  const file = fs.openSync(filePath, fs.OpenMode.READ_ONLY);
  try {
    const stat = fs.statSync(filePath);
    const md = cryptoFramework.createMd('SHA256');
    const bufSize = 1024 * 1024;
    let offset = 0;
    while (offset < stat.size) {
      const len = Math.min(bufSize, stat.size - offset);
      const buf = new ArrayBuffer(len);
      fs.readSync(file.fd, buf, { offset: offset, length: len });
      await md.update({ data: new Uint8Array(buf) });
      offset += len;
    }
    const digest = await md.digest();
    return Array.from(digest.data).map((b: number) => b.toString(16).padStart(2, '0')).join('');
  } finally {
    fs.closeSync(file);
  }
}

/** 生成 6 位数字配对码 */
export function generatePairCode(): string {
  return String(Math.floor(100000 + Math.random() * 900000));
}
