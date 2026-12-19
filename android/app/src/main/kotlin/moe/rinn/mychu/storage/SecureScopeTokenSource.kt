package moe.rinn.mychu.storage

import java.security.SecureRandom
import moe.rinn.mychu.shared.storage.ScopeTokenSource

class SecureScopeTokenSource(
    private val random: SecureRandom = SecureRandom(),
) : ScopeTokenSource {
    override fun nextHex(byteCount: Int): String {
        val bytes = ByteArray(byteCount)
        random.nextBytes(bytes)
        val out = StringBuilder(bytes.size * 2)
        for (byte in bytes) {
            val value = byte.toInt() and 0xff
            out.append("0123456789abcdef"[value ushr 4])
            out.append("0123456789abcdef"[value and 0x0f])
        }
        return out.toString()
    }
}
