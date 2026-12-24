package moe.rinn.mychu.shared.campus.authority

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Production Android Keystore-backed vault cipher.
 *
 * The secret is AES-256-GCM encrypted under a non-exportable AndroidKeyStore
 * key. The stored blob is `version(1) || IV(12) || ciphertext+tag`. Key
 * generation/encryption failure propagates to the vault, which returns a
 * failure and never writes plaintext.
 *
 * AC-15 boundary: this class is compiled for Android but is NOT executed by
 * the JVM host tests and has not been verified on a device. Hardware backing,
 * KeyMint/StrongBox behavior, lock-screen/user-authentication policy, key
 * invalidation after biometric changes, backup/restore/device-transfer
 * exclusion, and cryptographic attestation are unverified. S1 does not wire
 * this cipher into production and does not claim any of those properties.
 */
internal class AndroidKeyStoreCampusVaultCipher(
    private val alias: String = DEFAULT_ALIAS,
) : CampusVaultCipher {
    override fun encrypt(plaintext: ByteArray): ByteArray {
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, getOrCreateKey())
        val iv = cipher.iv
        require(iv.size == GCM_IV_BYTES) { "unexpected AES-GCM IV length" }
        val body = cipher.doFinal(plaintext)
        val out = ByteArray(1 + iv.size + body.size)
        out[0] = FORMAT_VERSION
        iv.copyInto(out, destinationOffset = 1)
        body.copyInto(out, destinationOffset = 1 + iv.size)
        return out
    }

    override fun decrypt(ciphertext: ByteArray): ByteArray {
        require(ciphertext.size >= 1 + GCM_IV_BYTES + GCM_TAG_BYTES) { "ciphertext too short" }
        require(ciphertext[0] == FORMAT_VERSION) { "unsupported ciphertext format" }
        val iv = ciphertext.copyOfRange(1, 1 + GCM_IV_BYTES)
        val body = ciphertext.copyOfRange(1 + GCM_IV_BYTES, ciphertext.size)
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.DECRYPT_MODE, getOrCreateKey(), GCMParameterSpec(GCM_TAG_BITS, iv))
        return cipher.doFinal(body)
    }

    private fun getOrCreateKey(): SecretKey {
        val keyStore = KeyStore.getInstance(KEY_STORE).apply { load(null) }
        (keyStore.getKey(alias, null) as? SecretKey)?.let { return it }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEY_STORE)
        generator.init(
            KeyGenParameterSpec.Builder(
                alias,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .setRandomizedEncryptionRequired(true)
                .build(),
        )
        return generator.generateKey()
    }

    companion object {
        const val DEFAULT_ALIAS: String = "mychu.campus.credential.vault.s1"
        private const val KEY_STORE = "AndroidKeyStore"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
        private const val GCM_IV_BYTES = 12
        private const val GCM_TAG_BITS = 128
        private const val GCM_TAG_BYTES = 16
        private const val FORMAT_VERSION: Byte = 1
    }
}
