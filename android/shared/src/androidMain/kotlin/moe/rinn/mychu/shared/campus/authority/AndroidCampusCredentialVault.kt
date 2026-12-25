package moe.rinn.mychu.shared.campus.authority

import java.io.File
import java.io.FileOutputStream
import moe.rinn.mychu.shared.storage.sha256Hex

/**
 * Authenticated-encryption port for the Android file vault. Production uses
 * [AndroidKeyStoreCampusVaultCipher]; the constructor is injectable only so
 * host tests can exercise container logic without Android Keystore. A host
 * test cipher proves file/format behavior, not platform security.
 */
interface CampusVaultCipher {
    fun encrypt(plaintext: ByteArray): ByteArray
    fun decrypt(ciphertext: ByteArray): ByteArray
}

/**
 * Android file-backed credential vault (S1 isolated adapter).
 *
 * Production construction goes through [withAndroidKeystore], which requires
 * AES-GCM keys held by AndroidKeyStore. There is no plaintext code path: a
 * cipher failure returns Failed and leaves no plaintext file; a decrypt or
 * readback failure fails closed. Each record is its own encrypted file whose
 * name is a hash of the full binding key, so a new owner generation/account/
 * identity epoch cannot address an old record.
 *
 * Enumeration, deletion, and directory durability are confirmed strictly:
 * a null `listFiles()` result, a non-directory path, a non-file residue, an
 * unreadable record, or a failed directory sync never counts as clean. The
 * default directory-sync implementation fails closed on hosts that cannot
 * confirm it; host tests inject a fixture and do not claim Android device
 * verification.
 *
 * The container logic is tested on the host JVM with an injected synthetic
 * cipher. Actual Android Keystore/KeyMint behavior (hardware backing,
 * lock-screen binding, key invalidation, backup/restore, device migration)
 * is not verified by those tests and remains an AC-15 platform boundary.
 */
class AndroidCampusCredentialVault(
    private val isolatedDirectory: File,
    private val cipher: CampusVaultCipher,
    private val maxPlaintextBytes: Int = 64 * 1024,
    private val directorySync: CampusDirectorySync = CampusAuthorityFileIo.defaultDirectorySync,
    private val namespaceTag: String = "campus",
) : CampusCredentialVault {
    init {
        require(isValidVaultNamespaceTag(namespaceTag)) { "invalid namespaceTag" }
    }

    private val recordDirectory = File(isolatedDirectory, "records")

    override suspend fun put(record: CampusVaultRecord): CampusVaultWriteResult {
        if (!validateVaultKey(record.key) || record.secret.isEmpty()) {
            return CampusVaultWriteResult.Failed("VAULT_INVALID_RECORD")
        }
        val plaintext = record.toPlaintextJson().toString().encodeToByteArray()
        if (plaintext.size > maxPlaintextBytes) {
            plaintext.fill(0)
            return CampusVaultWriteResult.Failed("VAULT_RECORD_TOO_LARGE")
        }
        return try {
            CampusAuthorityFileIo.withDirectoryLock(isolatedDirectory) {
                if (recordDirectory.exists() && !recordDirectory.isDirectory) {
                    return@withDirectoryLock CampusVaultWriteResult.Failed("VAULT_DIRECTORY_INVALID")
                }
                if (!recordDirectory.exists() && !recordDirectory.mkdirs() && !recordDirectory.isDirectory) {
                    return@withDirectoryLock CampusVaultWriteResult.Failed("VAULT_DIRECTORY_UNAVAILABLE")
                }
                val ciphertext = try {
                    cipher.encrypt(plaintext)
                } catch (_: Exception) {
                    return@withDirectoryLock CampusVaultWriteResult.Failed("VAULT_ENCRYPT_FAILED")
                } finally {
                    plaintext.fill(0)
                }
                if (ciphertext.isEmpty() || ciphertext.size > maxPlaintextBytes + 64) {
                    return@withDirectoryLock CampusVaultWriteResult.Failed("VAULT_CIPHERTEXT_INVALID")
                }
                val target = recordFile(record.key)
                if (!CampusAuthorityFileIo.writeAtomic(target, ciphertext, directorySync)) {
                    return@withDirectoryLock CampusVaultWriteResult.Failed("VAULT_WRITE_FAILED")
                }
                val readBack = try {
                    readRecordFile(target, record.key)
                } catch (_: Exception) {
                    CampusVaultReadResult.Failed("VAULT_READBACK_FAILED")
                }
                return@withDirectoryLock when (readBack) {
                    is CampusVaultReadResult.Found ->
                        if (readBack.record == record) {
                            if (confirmDirectoryChain()) {
                                CampusVaultWriteResult.Stored
                            } else {
                                CampusVaultWriteResult.Failed("VAULT_WRITE_UNCONFIRMED")
                            }
                        } else {
                            CampusVaultWriteResult.Failed("VAULT_READBACK_MISMATCH")
                        }
                    is CampusVaultReadResult.Failed ->
                        CampusVaultWriteResult.Failed(readBack.code)
                    CampusVaultReadResult.Missing ->
                        CampusVaultWriteResult.Failed("VAULT_READBACK_MISSING")
                }
            }
        } catch (_: Exception) {
            CampusVaultWriteResult.Failed("VAULT_PUT_FAILED")
        }
    }

    override suspend fun get(key: CampusVaultKey): CampusVaultReadResult {
        if (!validateVaultKey(key)) return CampusVaultReadResult.Failed("VAULT_INVALID_KEY")
        return try {
            CampusAuthorityFileIo.withDirectoryLock(isolatedDirectory) {
                if (!recordDirectory.exists()) return@withDirectoryLock CampusVaultReadResult.Missing
                if (!recordDirectory.isDirectory) {
                    return@withDirectoryLock CampusVaultReadResult.Failed("VAULT_DIRECTORY_INVALID")
                }
                val target = recordFile(key)
                if (!target.exists()) return@withDirectoryLock CampusVaultReadResult.Missing
                if (!target.isFile) {
                    return@withDirectoryLock CampusVaultReadResult.Failed("VAULT_RECORD_INVALID")
                }
                readRecordFile(target, key)
            }
        } catch (_: Exception) {
            CampusVaultReadResult.Failed("VAULT_GET_FAILED")
        }
    }

    override suspend fun confirmDurable(
        key: CampusVaultKey,
        expectedPayloadDigest: String,
    ): CampusVaultDurabilityResult {
        if (!validateVaultKey(key) || expectedPayloadDigest.isBlank()) {
            return CampusVaultDurabilityResult.Failed("VAULT_INVALID_KEY")
        }
        return try {
            CampusAuthorityFileIo.withDirectoryLock(isolatedDirectory) {
                if (!recordDirectory.exists()) {
                    return@withDirectoryLock CampusVaultDurabilityResult.Missing
                }
                if (!recordDirectory.isDirectory) {
                    return@withDirectoryLock CampusVaultDurabilityResult.Failed("VAULT_DIRECTORY_INVALID")
                }
                val target = recordFile(key)
                if (!target.exists()) {
                    return@withDirectoryLock CampusVaultDurabilityResult.Missing
                }
                if (!target.isFile) {
                    return@withDirectoryLock CampusVaultDurabilityResult.Failed("VAULT_RECORD_INVALID")
                }
                val read = readRecordFile(target, key)
                val record = when (read) {
                    is CampusVaultReadResult.Found -> read.record
                    CampusVaultReadResult.Missing ->
                        return@withDirectoryLock CampusVaultDurabilityResult.Missing
                    is CampusVaultReadResult.Failed ->
                        return@withDirectoryLock CampusVaultDurabilityResult.Failed(read.code)
                }
                if (record.payloadDigest() != expectedPayloadDigest) {
                    return@withDirectoryLock CampusVaultDurabilityResult.Failed("VAULT_DIGEST_MISMATCH")
                }
                try {
                    // Re-fsync the visible content: after a crash or an
                    // earlier failed confirmation, visibility alone is not
                    // evidence that the record bytes are durable.
                    FileOutputStream(target, true).use { it.fd.sync() }
                } catch (_: Exception) {
                    return@withDirectoryLock CampusVaultDurabilityResult.Failed("VAULT_FILE_SYNC_FAILED")
                }
                if (!confirmDirectoryChain()) {
                    return@withDirectoryLock CampusVaultDurabilityResult.Failed("VAULT_DIRECTORY_SYNC_FAILED")
                }
                CampusVaultDurabilityResult.Confirmed
            }
        } catch (_: Exception) {
            CampusVaultDurabilityResult.Failed("VAULT_CONFIRM_DURABLE_FAILED")
        }
    }

    override suspend fun delete(key: CampusVaultKey): CampusVaultDeleteResult {
        if (!validateVaultKey(key)) return CampusVaultDeleteResult.Failed("VAULT_INVALID_KEY")
        return try {
            CampusAuthorityFileIo.withDirectoryLock(isolatedDirectory) {
                if (recordDirectory.exists() && !recordDirectory.isDirectory) {
                    return@withDirectoryLock CampusVaultDeleteResult.Failed("VAULT_DIRECTORY_INVALID")
                }
                val target = recordFile(key)
                if (!target.exists()) {
                    return@withDirectoryLock CampusVaultDeleteResult.Missing
                }
                if (!target.isFile) {
                    return@withDirectoryLock CampusVaultDeleteResult.Failed("VAULT_RECORD_INVALID")
                }
                if (!target.delete() || target.exists()) {
                    return@withDirectoryLock CampusVaultDeleteResult.Failed("VAULT_DELETE_FAILED")
                }
                if (!directorySync.sync(recordDirectory)) {
                    return@withDirectoryLock CampusVaultDeleteResult.Failed("VAULT_DELETE_SYNC_FAILED")
                }
                if (target.exists()) {
                    CampusVaultDeleteResult.Failed("VAULT_DELETE_UNVERIFIED")
                } else {
                    CampusVaultDeleteResult.Deleted
                }
            }
        } catch (_: Exception) {
            CampusVaultDeleteResult.Failed("VAULT_DELETE_FAILED")
        }
    }

    override suspend fun deleteAll(): CampusVaultDeleteAllResult {
        return try {
            CampusAuthorityFileIo.withDirectoryLock(isolatedDirectory) {
                if (!recordDirectory.exists()) {
                    return@withDirectoryLock CampusVaultDeleteAllResult(
                        verified = true,
                        deletedCount = 0,
                    )
                }
                if (!recordDirectory.isDirectory) {
                    return@withDirectoryLock CampusVaultDeleteAllResult(
                        verified = false,
                        code = "VAULT_DIRECTORY_INVALID",
                    )
                }
                val children = recordDirectory.listFiles()
                    ?: return@withDirectoryLock CampusVaultDeleteAllResult(
                        verified = false,
                        code = "VAULT_LIST_FAILED",
                    )
                var deleted = 0
                for (child in children) {
                    if (!child.isFile) {
                        return@withDirectoryLock CampusVaultDeleteAllResult(
                            verified = false,
                            deletedCount = deleted,
                            code = "VAULT_UNEXPECTED_ENTRY",
                        )
                    }
                    if (!child.delete() || child.exists()) {
                        return@withDirectoryLock CampusVaultDeleteAllResult(
                            verified = false,
                            deletedCount = deleted,
                            code = "VAULT_DELETE_FAILED",
                        )
                    }
                    deleted += 1
                }
                if (!directorySync.sync(recordDirectory)) {
                    return@withDirectoryLock CampusVaultDeleteAllResult(
                        verified = false,
                        deletedCount = deleted,
                        code = "VAULT_DIRECTORY_SYNC_FAILED",
                    )
                }
                val remaining = recordDirectory.listFiles()
                    ?: return@withDirectoryLock CampusVaultDeleteAllResult(
                        verified = false,
                        deletedCount = deleted,
                        code = "VAULT_LIST_FAILED",
                    )
                if (remaining.isNotEmpty()) {
                    CampusVaultDeleteAllResult(
                        verified = false,
                        deletedCount = deleted,
                        code = "VAULT_DELETE_ALL_UNVERIFIED",
                    )
                } else {
                    CampusVaultDeleteAllResult(
                        verified = true,
                        deletedCount = deleted,
                    )
                }
            }
        } catch (_: Exception) {
            CampusVaultDeleteAllResult(
                verified = false,
                code = "VAULT_DELETE_ALL_FAILED",
            )
        }
    }

    override suspend fun deleteAllExcept(keep: Set<CampusVaultKey>): CampusVaultDeleteAllResult {
        return try {
            CampusAuthorityFileIo.withDirectoryLock(isolatedDirectory) {
                if (!recordDirectory.exists()) {
                    return@withDirectoryLock if (keep.isEmpty()) {
                        CampusVaultDeleteAllResult(verified = true, deletedCount = 0)
                    } else {
                        CampusVaultDeleteAllResult(
                            verified = false,
                            code = "VAULT_KEEP_MISSING",
                        )
                    }
                }
                if (!recordDirectory.isDirectory) {
                    return@withDirectoryLock CampusVaultDeleteAllResult(
                        verified = false,
                        code = "VAULT_DIRECTORY_INVALID",
                    )
                }
                val children = recordDirectory.listFiles()
                    ?: return@withDirectoryLock CampusVaultDeleteAllResult(
                        verified = false,
                        code = "VAULT_LIST_FAILED",
                    )
                var deleted = 0
                for (child in children) {
                    if (!child.isFile) {
                        return@withDirectoryLock CampusVaultDeleteAllResult(
                            verified = false,
                            code = "VAULT_UNEXPECTED_ENTRY",
                        )
                    }
                    val parsed = readRecordForCleanup(child)
                        ?: return@withDirectoryLock CampusVaultDeleteAllResult(
                            verified = false,
                            code = "VAULT_RECORD_UNREADABLE",
                        )
                    if (parsed.key in keep) continue
                    if (!child.delete() || child.exists()) {
                        return@withDirectoryLock CampusVaultDeleteAllResult(
                            verified = false,
                            deletedCount = deleted,
                            code = "VAULT_DELETE_FAILED",
                        )
                    }
                    deleted += 1
                }
                if (!directorySync.sync(recordDirectory)) {
                    return@withDirectoryLock CampusVaultDeleteAllResult(
                        verified = false,
                        deletedCount = deleted,
                        code = "VAULT_DIRECTORY_SYNC_FAILED",
                    )
                }
                val remaining = recordDirectory.listFiles()
                    ?: return@withDirectoryLock CampusVaultDeleteAllResult(
                        verified = false,
                        deletedCount = deleted,
                        code = "VAULT_LIST_FAILED",
                    )
                for (file in remaining) {
                    if (!file.isFile) {
                        return@withDirectoryLock CampusVaultDeleteAllResult(
                            verified = false,
                            deletedCount = deleted,
                            code = "VAULT_UNEXPECTED_ENTRY",
                        )
                    }
                    val parsed = readRecordForCleanup(file)
                        ?: return@withDirectoryLock CampusVaultDeleteAllResult(
                            verified = false,
                            deletedCount = deleted,
                            code = "VAULT_RECORD_UNREADABLE",
                        )
                    if (parsed.key !in keep) {
                        return@withDirectoryLock CampusVaultDeleteAllResult(
                            verified = false,
                            deletedCount = deleted,
                            code = "VAULT_DELETE_ALL_UNVERIFIED",
                        )
                    }
                }
                for (key in keep) {
                    if (!recordFile(key).isFile) {
                        return@withDirectoryLock CampusVaultDeleteAllResult(
                            verified = false,
                            deletedCount = deleted,
                            code = "VAULT_KEEP_MISSING",
                        )
                    }
                }
                CampusVaultDeleteAllResult(
                    verified = true,
                    deletedCount = deleted,
                )
            }
        } catch (_: Exception) {
            CampusVaultDeleteAllResult(
                verified = false,
                code = "VAULT_DELETE_ALL_FAILED",
            )
        }
    }

    private fun readRecordFile(target: File, expectedKey: CampusVaultKey): CampusVaultReadResult {
        val result = decryptRecordFile(target)
        if (result is CampusVaultReadResult.Found && result.record.key != expectedKey) {
            return CampusVaultReadResult.Failed("VAULT_BINDING_MISMATCH")
        }
        return result
    }

    private fun readRecordForCleanup(target: File): CampusVaultRecord? =
        (decryptRecordFile(target) as? CampusVaultReadResult.Found)?.record

    private fun decryptRecordFile(target: File): CampusVaultReadResult {
        if (target.length() > maxPlaintextBytes.toLong() + 64L) {
            return CampusVaultReadResult.Failed("VAULT_RECORD_TOO_LARGE")
        }
        val ciphertext = try {
            target.readBytes()
        } catch (_: Exception) {
            return CampusVaultReadResult.Failed("VAULT_READ_FAILED")
        }
        val plaintext = try {
            cipher.decrypt(ciphertext)
        } catch (_: Exception) {
            return CampusVaultReadResult.Failed("VAULT_DECRYPT_FAILED")
        }
        val raw = try {
            plaintext.decodeToString(throwOnInvalidSequence = true)
        } catch (_: Exception) {
            return CampusVaultReadResult.Failed("VAULT_PLAINTEXT_INVALID")
        } finally {
            plaintext.fill(0)
        }
        val parsed = parseCampusVaultRecordPlaintext(raw)
            ?: return CampusVaultReadResult.Failed("VAULT_CORRUPT")
        return CampusVaultReadResult.Found(parsed)
    }

    private fun recordFile(key: CampusVaultKey): File {
        val hash = sha256Hex(key.canonicalKey(namespaceTag))
        return File(recordDirectory, "v1-$hash.vault")
    }

    /**
     * A record file entry is durable only after its directory is synced;
     * when this vault created `records/` or its isolated directory, the
     * entry for each created directory in its parent must also be synced.
     * The strict default adapter makes any unsupported sync fail closed.
     */
    private fun confirmDirectoryChain(): Boolean {
        val directories = listOfNotNull(
            recordDirectory,
            isolatedDirectory,
            isolatedDirectory.parentFile,
        ).distinct()
        for (directory in directories) {
            if (!directory.exists() || !directory.isDirectory) return false
            if (!directorySync.sync(directory)) return false
        }
        return true
    }

    companion object {
        /**
         * Production adapter factory. S1 deliberately does not call this from
         * a container; S4 is the first point a candidate could compose it
         * after the Keystore device boundary is separately authorized/tested.
         */
        fun withAndroidKeystore(
            isolatedDirectory: File,
            directorySync: CampusDirectorySync = CampusAuthorityFileIo.defaultDirectorySync,
        ): AndroidCampusCredentialVault =
            AndroidCampusCredentialVault(
                isolatedDirectory = isolatedDirectory,
                cipher = AndroidKeyStoreCampusVaultCipher(),
                directorySync = directorySync,
            )
    }
}
