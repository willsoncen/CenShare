package cn.cen.censhare.util

import java.io.InputStream
import java.security.MessageDigest

/** SHA-256 工具：整文件校验与逐块校验共用 */
object HashUtil {
    private const val HEX = "0123456789abcdef"

    fun sha256Hex(bytes: ByteArray): String = sha256Hex(bytes, 0, bytes.size)

    fun sha256Hex(bytes: ByteArray, offset: Int, length: Int): String {
        val digest = MessageDigest.getInstance("SHA-256")
        digest.update(bytes, offset, length)
        return toHex(digest.digest())
    }

    /** 流式算整文件 SHA-256（不把大文件读进内存） */
    fun sha256Hex(input: InputStream): String {
        val digest = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(1024 * 1024)
        while (true) {
            val n = input.read(buf)
            if (n < 0) break
            digest.update(buf, 0, n)
        }
        return toHex(digest.digest())
    }

    private fun toHex(bytes: ByteArray): String {
        val sb = StringBuilder(bytes.size * 2)
        for (b in bytes) {
            sb.append(HEX[(b.toInt() shr 4) and 0x0F])
            sb.append(HEX[b.toInt() and 0x0F])
        }
        return sb.toString()
    }
}
