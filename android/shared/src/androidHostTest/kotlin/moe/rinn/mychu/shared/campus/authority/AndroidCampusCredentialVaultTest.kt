package moe.rinn.mychu.shared.campus.authority

import java.io.File
import java.nio.file.Files
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import kotlinx.coroutines.runBlocking

/**
 * Test-only AES-GCM cipher. This proves the file container writes ciphertext
 * and detects tampering; it does NOT represent Android Keystore/KeyMint and
 * is never used by production. The production adapter uses
 * AndroidKeyStoreCampusVaultCipher via withAndroidKeystore().
 */
private class TestOnlyAesGcmVaultCipher : CampusVaultCipher {
    var failEncrypt: Boolean = false
    var failDecrypt: Boolean = false
    private val random = SecureRandom()
    private val key = SecretKeySpec(ByteArray(32) { (it * 7 + 3).toByte() }, "AES")

    override fun encrypt(plaintext: ByteArray): ByteArray {
        if (failEncrypt) throw IllegalStateException("test-only encrypt failure")
        val iv = ByteArray(12)
        random.nextBytes(iv)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(128, iv))
        return iv + cipher.doFinal(plaintext)
    }

    override fun decrypt(ciphertext: ByteArray): ByteArray {
        if (failDecrypt) throw IllegalStateException("test-only decrypt failure")
        require(ciphertext.size > 12) { "short ciphertext" }
        val iv = ciphertext.copyOfRange(0, 12)
        val body = ciphertext.copyOfRange(12, ciphertext.size)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, iv))
        return cipher.doFinal(body)
    }
}

private val vaultTestDirectorySync = CampusDirectorySync { true }

class AndroidCampusCredentialVaultTest {
    private fun freshDirectory(): File =
        Files.createTempDirectory("rin33-campus-vault-").toFile()

    private fun cleanup(directory: File) {
        directory.deleteRecursively()
    }

    private fun binding(
        owner: CampusAuthorityOwner = CampusAuthorityOwner.KMP,
        generation: Long = 2L,
        account: String = "synthetic:rin33:account-a",
        epoch: String = "synthetic-epoch-1",
    ) = CampusVaultBinding(owner, generation, account, epoch)

    private fun key(
        binding: CampusVaultBinding = binding(),
        kind: CampusVaultRecordKind = CampusVaultRecordKind.SERVICE_COOKIE,
        serviceId: String = "svc",
        scopeKey: String = "/",
    ) = CampusVaultKey(binding, CampusVaultRecordId(kind, serviceId, scopeKey))

    @Test
    fun bindingIsPartOfRecordIdentityAndAtRestValueIsCiphertext() = runBlocking {
        val directory = freshDirectory()
        try {
            val cipher = TestOnlyAesGcmVaultCipher()
            val vault = AndroidCampusCredentialVault(
                directory,
                cipher,
                directorySync = vaultTestDirectorySync,
            )
            val record = CampusVaultRecord(key(), "synthetic-secret-value-abc")
            assertEquals(CampusVaultWriteResult.Stored, vault.put(record))
            val recordsDir = File(directory, "records")
            val files = recordsDir.listFiles().orEmpty().filter { it.isFile }
            assertEquals(1, files.size)
            val rawText = files.single().readBytes().decodeToString()
            assertFalse(rawText.contains("synthetic-secret-value-abc"))
            assertFalse(rawText.contains("synthetic:rin33:account-a"))
            assertTrue(files.none { it.name.contains(".tmp") })
            assertEquals(CampusVaultReadResult.Found(record), vault.get(key()))

            // Every binding field is part of lookup identity: a new owner,
            // generation, account or identity epoch cannot read this record.
            val changedBindings = listOf(
                binding(owner = CampusAuthorityOwner.DART),
                binding(generation = 3L),
                binding(account = "synthetic:rin33:account-b"),
                binding(epoch = "synthetic-epoch-2"),
            )
            for (changed in changedBindings) {
                assertEquals(CampusVaultReadResult.Missing, vault.get(key(binding = changed)))
            }
            assertEquals(CampusVaultDeleteResult.Deleted, vault.delete(key()))
            assertEquals(CampusVaultReadResult.Missing, vault.get(key()))
            assertEquals(CampusVaultDeleteResult.Missing, vault.delete(key()))
        } finally {
            cleanup(directory)
        }
    }

    @Test
    fun encryptionFailureNeverFallsBackToPlaintextAndDecryptFailureFailsClosed() = runBlocking {
        val directory = freshDirectory()
        try {
            val cipher = TestOnlyAesGcmVaultCipher()
            val vault = AndroidCampusCredentialVault(
                directory,
                cipher,
                directorySync = vaultTestDirectorySync,
            )
            val record = CampusVaultRecord(key(), "synthetic-secret-must-not-leak")
            cipher.failEncrypt = true
            assertTrue(vault.put(record) is CampusVaultWriteResult.Failed)
            val recordsDir = File(directory, "records")
            val filesAfterFailure = recordsDir.listFiles().orEmpty()
            assertTrue(filesAfterFailure.isEmpty())
            assertTrue(directory.walkTopDown().filter { it.isFile }.none {
                it.name != ".campus-authority.lock" &&
                    it.readBytes().decodeToString().contains("synthetic-secret-must-not-leak")
            })

            cipher.failEncrypt = false
            assertEquals(CampusVaultWriteResult.Stored, vault.put(record))
            val recordFile = recordsDir.listFiles().orEmpty().single { it.isFile }
            cipher.failDecrypt = true
            assertTrue(vault.get(key()) is CampusVaultReadResult.Failed)
            cipher.failDecrypt = false

            // Tampered ciphertext fails AEAD verification, never returns data.
            val original = recordFile.readBytes()
            original[original.size - 1] = (original[original.size - 1].toInt() xor 0x40).toByte()
            recordFile.writeBytes(original)
            assertTrue(vault.get(key()) is CampusVaultReadResult.Failed)
            val deleted = vault.deleteAll()
            assertTrue(deleted.verified)
            assertTrue(recordsDir.listFiles().orEmpty().isEmpty())
        } finally {
            cleanup(directory)
        }
    }

    @Test
    fun deleteAllVerifiesResidueAndDeleteRemovesOnlyTheAddressedRecord() = runBlocking {
        val directory = freshDirectory()
        try {
            val vault = AndroidCampusCredentialVault(
                directory,
                TestOnlyAesGcmVaultCipher(),
                directorySync = vaultTestDirectorySync,
            )
            val keys = listOf(
                key(),
                key(kind = CampusVaultRecordKind.TOKEN_ARTIFACT),
                key(serviceId = "other"),
            )
            for (i in keys.indices) {
                assertEquals(
                    CampusVaultWriteResult.Stored,
                    vault.put(CampusVaultRecord(keys[i], "synthetic-secret-$i")),
                )
            }
            assertEquals(CampusVaultDeleteResult.Deleted, vault.delete(keys[0]))
            assertEquals(CampusVaultReadResult.Missing, vault.get(keys[0]))
            assertTrue(vault.get(keys[1]) is CampusVaultReadResult.Found)
            assertTrue(vault.get(keys[2]) is CampusVaultReadResult.Found)

            val recordsDir = File(directory, "records")
            val stray = File(recordsDir, "stray-directory")
            assertTrue(stray.mkdirs())
            File(stray, "leftover").writeText("x")
            val unverified = vault.deleteAll()
            assertFalse(unverified.verified)
            assertNotNull(unverified.code)
            assertTrue(recordsDir.listFiles().orEmpty().isNotEmpty())

            check(stray.deleteRecursively())
            val verified = vault.deleteAll()
            assertTrue(verified.verified)
            assertTrue(recordsDir.listFiles().orEmpty().isEmpty())
        } finally {
            cleanup(directory)
        }
    }

    @Test
    fun deleteAllExceptKeepsOnlyTheStagedRootAndVerifiesEnumeration() = runBlocking {
        val directory = freshDirectory()
        try {
            val vault = AndroidCampusCredentialVault(
                directory,
                TestOnlyAesGcmVaultCipher(),
                directorySync = vaultTestDirectorySync,
            )
            val keep = key(serviceId = "new-root")
            val oldService = key(kind = CampusVaultRecordKind.TOKEN_ARTIFACT)
            val oldSavedLogin = key(
                kind = CampusVaultRecordKind.SAVED_LOGIN,
                serviceId = CAMPUS_ROOT_SERVICE_ID,
            )
            for (entry in listOf(keep, oldService, oldSavedLogin)) {
                assertEquals(
                    CampusVaultWriteResult.Stored,
                    vault.put(CampusVaultRecord(entry, "synthetic-secret-${entry.id.serviceId}")),
                )
            }
            val result = vault.deleteAllExcept(setOf(keep))
            assertTrue(result.verified)
            assertEquals(2, result.deletedCount)
            assertTrue(vault.get(keep) is CampusVaultReadResult.Found)
            assertEquals(CampusVaultReadResult.Missing, vault.get(oldService))
            assertEquals(CampusVaultReadResult.Missing, vault.get(oldSavedLogin))
            assertEquals(1, File(directory, "records").listFiles().orEmpty().size)
        } finally {
            cleanup(directory)
        }
    }

    @Test
    fun failedDirectorySyncAndNonDirectoryStorageFailClosed() = runBlocking {
        val putDir = freshDirectory()
        val deleteDir = freshDirectory()
        val deleteAllDir = freshDirectory()
        val invalidDir = freshDirectory()
        try {
            val noSync = CampusDirectorySync { false }
            val record = CampusVaultRecord(key(), "synthetic-sync-failure-secret")
            val putVault = AndroidCampusCredentialVault(
                putDir,
                TestOnlyAesGcmVaultCipher(),
                directorySync = noSync,
            )
            assertTrue(putVault.put(record) is CampusVaultWriteResult.Failed)

            val goodDeleteVault = AndroidCampusCredentialVault(
                deleteDir,
                TestOnlyAesGcmVaultCipher(),
                directorySync = vaultTestDirectorySync,
            )
            assertEquals(CampusVaultWriteResult.Stored, goodDeleteVault.put(record))
            val unconfirmedDeleteVault = AndroidCampusCredentialVault(
                deleteDir,
                TestOnlyAesGcmVaultCipher(),
                directorySync = noSync,
            )
            assertTrue(unconfirmedDeleteVault.delete(key()) is CampusVaultDeleteResult.Failed)

            val goodDeleteAllVault = AndroidCampusCredentialVault(
                deleteAllDir,
                TestOnlyAesGcmVaultCipher(),
                directorySync = vaultTestDirectorySync,
            )
            assertEquals(CampusVaultWriteResult.Stored, goodDeleteAllVault.put(record))
            val unconfirmedDeleteAllVault = AndroidCampusCredentialVault(
                deleteAllDir,
                TestOnlyAesGcmVaultCipher(),
                directorySync = noSync,
            )
            val unconfirmed = unconfirmedDeleteAllVault.deleteAll()
            assertFalse(unconfirmed.verified)
            assertNotNull(unconfirmed.code)

            val recordsPath = File(invalidDir, "records")
            recordsPath.writeText("not-a-directory")
            val invalidVault = AndroidCampusCredentialVault(
                invalidDir,
                TestOnlyAesGcmVaultCipher(),
                directorySync = vaultTestDirectorySync,
            )
            val invalidDeleteAll = invalidVault.deleteAll()
            assertFalse(invalidDeleteAll.verified)
            assertNotNull(invalidDeleteAll.code)
            assertTrue(invalidVault.get(key()) is CampusVaultReadResult.Failed)
            assertTrue(invalidVault.put(record) is CampusVaultWriteResult.Failed)
        } finally {
            cleanup(putDir)
            cleanup(deleteDir)
            cleanup(deleteAllDir)
            cleanup(invalidDir)
        }
    }

    @Test
    fun visibleWriteAfterSyncFailureRequiresFreshBarrierAndParentDirectoryEntriesAreSynced() = runBlocking {
        val rootDirectory = freshDirectory()
        val directory = File(rootDirectory, "vault")
        try {
            var allowSync = true
            val syncedDirectories = mutableListOf<String>()
            val sync = CampusDirectorySync { target ->
                if (!allowSync) {
                    false
                } else {
                    syncedDirectories.add(target.absolutePath)
                    true
                }
            }
            val vault = AndroidCampusCredentialVault(
                directory,
                TestOnlyAesGcmVaultCipher(),
                directorySync = sync,
            )
            val record = CampusVaultRecord(key(), "synthetic-first-durable-secret")
            assertEquals(CampusVaultWriteResult.Stored, vault.put(record))
            val recordsDirectory = File(directory, "records")
            val parentDirectory = directory.parentFile
            assertNotNull(parentDirectory)
            assertTrue(syncedDirectories.contains(recordsDirectory.absolutePath))
            assertTrue(syncedDirectories.contains(directory.absolutePath))
            assertTrue(syncedDirectories.contains(parentDirectory.absolutePath))

            // The replacement move succeeds and the new bytes are visible,
            // but directory sync fails: put must not claim Stored, and
            // visibility alone must not satisfy confirmDurable.
            allowSync = false
            val replacement = record.copy(secret = "synthetic-visible-but-unconfirmed")
            assertTrue(vault.put(replacement) is CampusVaultWriteResult.Failed)
            val visible = vault.get(record.key)
            assertTrue(visible is CampusVaultReadResult.Found)
            assertEquals("synthetic-visible-but-unconfirmed", visible.record.secret)
            assertTrue(
                vault.confirmDurable(record.key, replacement.payloadDigest())
                    is CampusVaultDurabilityResult.Failed,
            )

            // Retrying the durable barrier after the filesystem recovers is
            // the only way to confirm it.
            allowSync = true
            assertEquals(
                CampusVaultDurabilityResult.Confirmed,
                vault.confirmDurable(record.key, replacement.payloadDigest()),
            )
            assertTrue(
                vault.confirmDurable(record.key, record.payloadDigest())
                    is CampusVaultDurabilityResult.Failed,
            )
        } finally {
            cleanup(rootDirectory)
        }
    }
}
