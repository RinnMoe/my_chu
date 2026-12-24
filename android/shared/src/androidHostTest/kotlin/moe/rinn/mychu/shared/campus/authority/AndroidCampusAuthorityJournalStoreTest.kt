package moe.rinn.mychu.shared.campus.authority

import java.io.File
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import kotlinx.coroutines.runBlocking

private val testOnlyDirectorySync = CampusDirectorySync { true }

class AndroidCampusAuthorityJournalStoreTest {
    private fun freshDirectory(): File =
        Files.createTempDirectory("rin33-campus-authority-journal-").toFile()

    private fun cleanup(directory: File) {
        directory.deleteRecursively()
    }

    private fun journal(seq: Long = 1L): CampusAuthorityJournal = CampusAuthorityJournal(
        journalSeq = seq,
        owner = CampusAuthorityOwner.DART,
        phase = CampusAuthorityPhase.ACTIVE,
        ownerGeneration = 1L,
        privacy = CampusPrivacyJournal(
            state = CampusPrivacyState.GRANTED,
            privacyEpoch = 1L,
            consentVersion = "synthetic-v1",
            consentHash = "synthetic-hash",
        ),
        requiresRelogin = false,
    )

    @Test
    fun missingJournalCreatesViaCasAndStaleCasConflicts() {
        val directory = freshDirectory()
        try {
            val store = AndroidCampusAuthorityJournalStore(directory, directorySync = testOnlyDirectorySync)
            assertEquals(CampusAuthorityJournalRead.Missing, store.read())
            val first = journal(1L)
            assertEquals(CampusAuthorityJournalWrite.APPLIED, store.compareAndSwap(0L, first))
            val readFirst = store.read() as CampusAuthorityJournalRead.Present
            assertEquals(first, readFirst.journal)
            // Re-creating when a journal exists loses the CAS.
            assertEquals(CampusAuthorityJournalWrite.CONFLICT, store.compareAndSwap(0L, journal(1L)))
            val second = journal(2L).copy(cacheGeneration = 7L)
            assertEquals(CampusAuthorityJournalWrite.APPLIED, store.compareAndSwap(1L, second))
            val stale = journal(2L).copy(cacheGeneration = 99L)
            assertEquals(CampusAuthorityJournalWrite.CONFLICT, store.compareAndSwap(1L, stale))
            val winner = (store.read() as CampusAuthorityJournalRead.Present).journal
            assertEquals(7L, winner.cacheGeneration)
            assertEquals(2L, winner.journalSeq)
            assertTrue(directory.listFiles().orEmpty().none { it.name.contains(".tmp") })
        } finally {
            cleanup(directory)
        }
    }

    @Test
    fun corruptJournalIsInvalidAndPreservedThroughAuthorityOpen() = runBlocking {
        val directory = freshDirectory()
        try {
            val store = AndroidCampusAuthorityJournalStore(directory, directorySync = testOnlyDirectorySync)
            val journalFile = File(directory, AndroidCampusAuthorityJournalStore.JOURNAL_FILE_NAME)
            val corrupt = "{\"not\":\"a journal\"".encodeToByteArray()
            journalFile.writeBytes(corrupt)
            val result = store.read()
            assertTrue(result is CampusAuthorityJournalRead.Invalid)
            assertTrue(journalFile.readBytes().contentEquals(corrupt))

            val authority = CampusSessionAuthority(
                journalStore = store,
                vault = FakeCredentialVault(),
                legacyProbe = CampusLegacyNamespaceProbe { CampusLegacyNamespaceState.FRESH },
                leasePort = InMemoryAuthorityLeaseStore(),
            )
            val opened = authority.open()
            assertEquals(CampusAuthorityCode.JOURNAL_CORRUPT, opened.code)
            assertEquals(CampusAuthorityLifecycle.BLOCKED, opened.snapshot.lifecycle)
            assertTrue(journalFile.readBytes().contentEquals(corrupt))
        } finally {
            cleanup(directory)
        }
    }

    @Test
    fun checksumTamperAndUnsupportedSchemaAreRejectedWithoutOverwrite() = runBlocking {
        val directory = freshDirectory()
        try {
            val store = AndroidCampusAuthorityJournalStore(directory, directorySync = testOnlyDirectorySync)
            val journalFile = File(directory, AndroidCampusAuthorityJournalStore.JOURNAL_FILE_NAME)
            val initial = journal(1L)
            // Write a valid envelope, then alter one body character (checksum).
            journalFile.writeText(encodeCampusAuthorityJournalEnvelope(initial))
            val tampered = journalFile.readText().replace("synthetic-v1", "synthetic-v2")
            journalFile.writeText(tampered)
            val tamperedBytes = journalFile.readBytes()
            assertTrue(store.read() is CampusAuthorityJournalRead.Invalid)
            assertTrue(journalFile.readBytes().contentEquals(tamperedBytes))

            // A structurally valid envelope with a future schema is reported
            // as Unsupported and is also never overwritten by open().
            val future = initial.copy(schemaVersion = 2)
            journalFile.writeText(encodeCampusAuthorityJournalEnvelope(future))
            val futureBytes = journalFile.readBytes()
            assertTrue(store.read() is CampusAuthorityJournalRead.Unsupported)
            val authority = CampusSessionAuthority(
                journalStore = store,
                vault = FakeCredentialVault(),
                legacyProbe = CampusLegacyNamespaceProbe { CampusLegacyNamespaceState.FRESH },
                leasePort = InMemoryAuthorityLeaseStore(),
            )
            val opened = authority.open()
            assertEquals(CampusAuthorityCode.JOURNAL_UNSUPPORTED_SCHEMA, opened.code)
            assertEquals(CampusAuthorityLifecycle.BLOCKED, opened.snapshot.lifecycle)
            assertTrue(journalFile.readBytes().contentEquals(futureBytes))
        } finally {
            cleanup(directory)
        }
    }

    @Test
    fun twoStoresRacingTheSameCasProduceExactlyOneWinner() {
        val directory = freshDirectory()
        try {
            val firstStore = AndroidCampusAuthorityJournalStore(directory, directorySync = testOnlyDirectorySync)
            val secondStore = AndroidCampusAuthorityJournalStore(directory, directorySync = testOnlyDirectorySync)
            assertEquals(
                CampusAuthorityJournalWrite.APPLIED,
                firstStore.compareAndSwap(0L, journal(1L)),
            )
            val start = CountDownLatch(1)
            val done = CountDownLatch(2)
            val results = arrayOfNulls<CampusAuthorityJournalWrite>(2)
            val threads = listOf(
                thread(start = true) {
                    start.await(5, TimeUnit.SECONDS)
                    results[0] = firstStore.compareAndSwap(
                        1L,
                        journal(2L).copy(cacheGeneration = 11L),
                    )
                    done.countDown()
                },
                thread(start = true) {
                    start.await(5, TimeUnit.SECONDS)
                    results[1] = secondStore.compareAndSwap(
                        1L,
                        journal(2L).copy(cacheGeneration = 22L),
                    )
                    done.countDown()
                },
            )
            start.countDown()
            assertTrue(done.await(15, TimeUnit.SECONDS))
            threads.forEach { it.join(5_000) }
            val applied = results.count { it == CampusAuthorityJournalWrite.APPLIED }
            val conflicts = results.count { it == CampusAuthorityJournalWrite.CONFLICT }
            assertEquals(1, applied)
            assertEquals(1, conflicts)
            val winner = assertNotNull(
                (secondStore.read() as? CampusAuthorityJournalRead.Present)?.journal,
            )
            assertEquals(2L, winner.journalSeq)
            assertTrue(winner.cacheGeneration == 11L || winner.cacheGeneration == 22L)
            assertEquals(1, directory.listFiles().orEmpty().count { it.name == AndroidCampusAuthorityJournalStore.JOURNAL_FILE_NAME })
        } finally {
            cleanup(directory)
        }
    }

    @Test
    fun fullJournalWithAccountCleanupAndPendingTransactionRoundTrips() {
        val directory = freshDirectory()
        try {
            val accountKey = "synthetic:rin33:roundtrip"
            val identityEpoch = "synthetic-roundtrip-epoch"
            val rootKey = campusRootVaultKey(
                owner = CampusAuthorityOwner.KMP,
                ownerGeneration = 3L,
                accountKey = accountKey,
                identityEpoch = identityEpoch,
            )
            val full = CampusAuthorityJournal(
                journalSeq = 5L,
                owner = CampusAuthorityOwner.KMP,
                phase = CampusAuthorityPhase.ACTIVE,
                ownerGeneration = 3L,
                academicRoute = CampusAcademicRoute.OFFLINE,
                routeGeneration = 4L,
                cacheGeneration = 5L,
                requiresRelogin = false,
                account = CampusAccountState(accountKey, identityEpoch, 7L),
                serviceGenerations = listOf(
                    CampusServiceScopeGeneration("svc", "/", 3L),
                    CampusServiceScopeGeneration("svc", "/qljfwapp/", 2L),
                ),
                privacy = CampusPrivacyJournal(
                    state = CampusPrivacyState.GRANTED,
                    privacyEpoch = 9L,
                    consentVersion = "synthetic-consent-v9",
                    consentHash = "synthetic-consent-hash-9",
                    cleanup = CampusCleanupJournal(
                        kind = CampusCleanupKind.PRIVACY_WITHDRAWAL,
                        id = "cleanup-roundtrip",
                        stepsDone = CAMPUS_PRIVACY_CLEANUP_ALL_STEPS,
                        startedAtEpochMs = 123L,
                        lastErrorCode = null,
                        accountKey = accountKey,
                        nonRebuildablePolicyPending = true,
                    ),
                ),
                pendingTransaction = CampusPendingTransaction(
                    kind = CampusPendingTransactionKind.ROOT_REFRESH,
                    id = "pending-roundtrip",
                    startedAtEpochMs = 456L,
                    owner = CampusAuthorityOwner.KMP,
                    ownerGeneration = 3L,
                    expectedAccountKey = accountKey,
                    expectedIdentityEpoch = identityEpoch,
                    expectedAccountRevision = 7L,
                    targetAccountKey = accountKey,
                    targetIdentityEpoch = identityEpoch,
                    targetAccountRevision = 8L,
                    rootRecordKey = rootKey,
                    rootRecordDigest = "synthetic-digest",
                ),
                usedIdentityEpochs = listOf(identityEpoch),
            )
            val decoded = decodeCampusAuthorityJournalEnvelope(
                encodeCampusAuthorityJournalEnvelope(full),
            )
            assertEquals(CampusAuthorityJournalDecodeResult.Valid(full), decoded)

            val store = AndroidCampusAuthorityJournalStore(directory, directorySync = testOnlyDirectorySync)
            val first = full.copy(journalSeq = 1L)
            assertEquals(CampusAuthorityJournalWrite.APPLIED, store.compareAndSwap(0L, first))
            val read = store.read() as CampusAuthorityJournalRead.Present
            assertEquals(first, read.journal)
        } finally {
            cleanup(directory)
        }
    }

    @Test
    fun failedDirectorySyncAndFailedAtomicReplaceNeverReportSuccessOrDeleteExistingTarget() {
        val firstDirectory = freshDirectory()
        val secondDirectory = freshDirectory()
        try {
            val failingSync = AndroidCampusAuthorityJournalStore(
                firstDirectory,
                directorySync = CampusDirectorySync { false },
            )
            assertEquals(
                CampusAuthorityJournalWrite.IO_FAILED,
                failingSync.compareAndSwap(0L, journal(1L)),
            )

            val store = AndroidCampusAuthorityJournalStore(
                secondDirectory,
                directorySync = testOnlyDirectorySync,
            )
            assertEquals(CampusAuthorityJournalWrite.APPLIED, store.compareAndSwap(0L, journal(1L)))
            val journalFile = File(secondDirectory, AndroidCampusAuthorityJournalStore.JOURNAL_FILE_NAME)
            val before = journalFile.readBytes()
            val nextEnvelope = encodeCampusAuthorityJournalEnvelope(
                journal(2L).copy(cacheGeneration = 99L),
            )
            val replaced = CampusAuthorityFileIo.writeAtomic(
                journalFile,
                nextEnvelope.encodeToByteArray(),
                testOnlyDirectorySync,
                replace = { _, _ -> false },
            )
            assertFalse(replaced)
            assertTrue(journalFile.readBytes().contentEquals(before))
            assertTrue(secondDirectory.listFiles().orEmpty().none { it.name.contains(".tmp") })
        } finally {
            cleanup(firstDirectory)
            cleanup(secondDirectory)
        }
    }
}
