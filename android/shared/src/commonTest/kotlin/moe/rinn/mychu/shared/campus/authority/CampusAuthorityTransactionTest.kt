package moe.rinn.mychu.shared.campus.authority

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking

class CampusAuthorityTransactionTest {
    @Test
    fun rootRefreshIsStagedCasAndConcurrentProposalIsRejected() = runBlocking {
        val fixture = AuthorityFixture()
        val authority = fixture.admittedKmp()
        val oldFence = assertNotNull(authority.captureFence("svc").fence)
        val newRoot = fixture.rootRecord(TEST_ACCOUNT, TEST_EPOCH, "synthetic-root-v2")
        val entered = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        fixture.vault.beforePut = {
            entered.complete(Unit)
            release.await()
        }
        val first = async(Dispatchers.Default) {
            authority.applyRootRefresh(oldFence.guard.accountRevision, newRoot)
        }
        entered.await()
        val mid = authority.snapshot()
        assertEquals(CampusPendingTransactionKind.ROOT_REFRESH, mid.pendingTransactionKind)
        assertEquals(1L, mid.accountRevision)
        assertTrue(mid.admissionBlocked)
        // While the journal intent is pending, the old fence can neither
        // publish to cache nor be reused, and a competing proposal is refused.
        assertFalse(authority.isFenceCurrent(oldFence))
        assertEquals(
            CampusAuthorityCode.STALE_GUARD,
            authority.scopedStore.putAsTrustedHost(oldFence.guard, "cache-key", "old").code,
        )
        val competing = async(Dispatchers.Default) {
            authority.applyRootRefresh(
                expectedAccountRevision = 1L,
                newRootRecord = fixture.rootRecord(TEST_ACCOUNT, TEST_EPOCH, "synthetic-root-v3"),
            )
        }
        delay(50)
        // A second lifecycle transaction waits for the exclusive gate rather
        // than observing and rolling back the still-active writer.
        assertFalse(competing.isCompleted)

        fixture.vault.beforePut = null
        release.complete(Unit)
        assertEquals(CampusAuthorityCode.OK, first.await().code)
        assertEquals(CampusAuthorityCode.ACCOUNT_REVISION_CONFLICT, competing.await().code)
        val done = authority.snapshot()
        assertEquals(2L, done.accountRevision)
        assertNull(done.pendingTransactionKind)
        assertFalse(done.admissionBlocked)
        assertFalse(authority.isFenceCurrent(oldFence))
        assertEquals("synthetic-root-v2", fixture.vault.records[newRoot.key]?.secret)
        assertEquals(
            CampusAuthorityCode.ACCOUNT_REVISION_CONFLICT,
            authority.applyRootRefresh(1L, fixture.rootRecord(TEST_ACCOUNT, TEST_EPOCH, "v4")).code,
        )
        val newFence = assertNotNull(authority.captureFence("svc").fence)
        assertEquals(2L, newFence.guard.accountRevision)
        assertTrue(authority.isFenceCurrent(newFence))
    }

    @Test
    fun rootRefreshRejectsWrongBindingAndStaleRevisionWithoutMutation() = runBlocking {
        val fixture = AuthorityFixture()
        val authority = fixture.admittedKmp()
        val before = authority.snapshot()
        val wrongBinding = CampusVaultRecord(
            key = campusRootVaultKey(
                CampusAuthorityOwner.KMP,
                before.ownerGeneration,
                "synthetic:rin33:someone-else",
                TEST_EPOCH,
            ),
            secret = "wrong-subject-secret",
        )
        assertEquals(
            CampusAuthorityCode.INVALID_ARGUMENT,
            authority.applyRootRefresh(before.accountRevision!!, wrongBinding).code,
        )
        assertEquals(
            CampusAuthorityCode.ACCOUNT_REVISION_CONFLICT,
            authority.applyRootRefresh(99L, fixture.rootRecord(TEST_ACCOUNT, TEST_EPOCH, "v2")).code,
        )
        val after = authority.snapshot()
        assertEquals(before.accountRevision, after.accountRevision)
        assertNull(after.pendingTransactionKind)
        assertEquals(1, fixture.vault.records.size)
    }

    @Test
    fun rootRefreshCrashAfterVaultWriteFinalizesOnRecovery() = runBlocking {
        val fixture = AuthorityFixture()
        val authority = fixture.admittedKmp()
        val newRoot = fixture.rootRecord(TEST_ACCOUNT, TEST_EPOCH, "synthetic-root-crash")
        fixture.vault.afterPutWrite = { throw SimulatedCrash("crash after vault put") }
        assertFailsWith<SimulatedCrash> {
            authority.applyRootRefresh(1L, newRoot)
        }
        val interrupted = authority.snapshot()
        assertEquals(CampusPendingTransactionKind.ROOT_REFRESH, interrupted.pendingTransactionKind)
        assertEquals(1L, interrupted.accountRevision)
        assertTrue(interrupted.admissionBlocked)

        fixture.vault.afterPutWrite = null
        val restarted = fixture.restart()
        assertEquals(CampusAuthorityCode.OK, restarted.open().code)
        val recovered = restarted.snapshot()
        assertEquals(2L, recovered.accountRevision)
        assertNull(recovered.pendingTransactionKind)
        assertFalse(recovered.admissionBlocked)
        assertEquals("synthetic-root-crash", fixture.vault.records[newRoot.key]?.secret)
        val fence = assertNotNull(restarted.captureFence("svc").fence)
        assertEquals(2L, fence.guard.accountRevision)
    }

    @Test
    fun rootRefreshAmbiguousVaultReadStaysBlockedUntilVerified() = runBlocking {
        val fixture = AuthorityFixture()
        val authority = fixture.admittedKmp()
        val newRoot = fixture.rootRecord(TEST_ACCOUNT, TEST_EPOCH, "synthetic-root-ambiguous")
        fixture.vault.afterPutWrite = { throw SimulatedCrash("crash after vault put") }
        assertFailsWith<SimulatedCrash> {
            authority.applyRootRefresh(1L, newRoot)
        }
        fixture.vault.afterPutWrite = null
        fixture.vault.failGets = 1
        val restarted = fixture.restart()
        val openResult = restarted.open()
        assertEquals(CampusAuthorityCode.VAULT_VERIFY_FAILED, openResult.code)
        val blocked = restarted.snapshot()
        assertEquals(CampusAuthorityLifecycle.BLOCKED, blocked.lifecycle)
        assertTrue(blocked.admissionBlocked)
        assertEquals(CampusPendingTransactionKind.ROOT_REFRESH, blocked.pendingTransactionKind)
        assertEquals(1L, blocked.accountRevision)
        assertEquals(CampusAuthorityCode.BLOCKED, restarted.captureFence("svc").code)

        // Once the vault read is healthy again, recovery verifies the exact
        // digest and finalizes the pending refresh.
        assertTrue(restarted.recover().ok)
        val finalized = restarted.snapshot()
        assertEquals(CampusAuthorityLifecycle.KMP_ACTIVE, finalized.lifecycle)
        assertEquals(2L, finalized.accountRevision)
        assertNull(finalized.pendingTransactionKind)
    }

    @Test
    fun accountInstallIsStagedAndRecoveryWaitsForTheActiveWriter() = runBlocking {
        val fixture = AuthorityFixture()
        fixture.openFresh()
        assertTrue(fixture.grantSyntheticConsent().ok)
        assertTrue(fixture.switchTo(CampusAuthorityOwner.KMP).ok)
        val authority = fixture.authority
        val record = fixture.rootRecord("synthetic:rin33:account-b", "synthetic-epoch-b", "root-b")
        val entered = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        fixture.vault.beforePut = {
            entered.complete(Unit)
            release.await()
        }
        val first = async(Dispatchers.Default) {
            authority.installAccount("synthetic:rin33:account-b", "synthetic-epoch-b", record)
        }
        entered.await()
        val mid = authority.snapshot()
        assertEquals(CampusPendingTransactionKind.ACCOUNT_INSTALL, mid.pendingTransactionKind)
        assertNull(mid.accountKey)
        assertTrue(mid.admissionBlocked)
        val recovery = async(Dispatchers.Default) { authority.recover() }
        delay(50)
        assertFalse(recovery.isCompleted)
        fixture.vault.beforePut = null
        release.complete(Unit)
        assertEquals(CampusAuthorityCode.OK, first.await().code)
        assertEquals(CampusAuthorityCode.OK, recovery.await().code)
        val installed = authority.snapshot()
        assertEquals("synthetic:rin33:account-b", installed.accountKey)
        assertEquals("synthetic-epoch-b", installed.identityEpoch)
        assertEquals(1L, installed.accountRevision)
        assertFalse(installed.requiresRelogin)
        assertFalse(installed.admissionBlocked)
        assertNotNull(authority.captureFence("svc").fence)
        assertEquals(record, fixture.vault.records[record.key])
        assertEquals(setOf(record.key), fixture.vault.records.keys)
    }

    @Test
    fun accountInstallCrashAfterVaultWriteRecoversAndBeforeWriteRollsBack() = runBlocking {
        // Crash after the vault write: restart sees the digest-matching
        // record and completes the install.
        val afterFixture = AuthorityFixture()
        afterFixture.openFresh()
        assertTrue(afterFixture.grantSyntheticConsent().ok)
        assertTrue(afterFixture.switchTo(CampusAuthorityOwner.KMP).ok)
        val afterRecord = afterFixture.rootRecord("synthetic:rin33:after", "epoch-after", "root-after")
        afterFixture.vault.afterPutWrite = { throw SimulatedCrash("crash after account root put") }
        assertFailsWith<SimulatedCrash> {
            afterFixture.authority.installAccount("synthetic:rin33:after", "epoch-after", afterRecord)
        }
        afterFixture.vault.afterPutWrite = null
        afterFixture.restart().open()
        val after = afterFixture.authority.snapshot()
        assertEquals("synthetic:rin33:after", after.accountKey)
        assertEquals(1L, after.accountRevision)
        assertFalse(after.admissionBlocked)

        // Crash before the vault write: restart sees no new record and rolls
        // back the pending intent; old state remains but cache gen advanced.
        val beforeFixture = AuthorityFixture()
        beforeFixture.openFresh()
        assertTrue(beforeFixture.grantSyntheticConsent().ok)
        assertTrue(beforeFixture.switchTo(CampusAuthorityOwner.KMP).ok)
        val before = beforeFixture.authority.snapshot()
        val beforeRecord = beforeFixture.rootRecord("synthetic:rin33:before", "epoch-before", "root-before")
        beforeFixture.vault.beforePut = { throw SimulatedCrash("crash before account root put") }
        assertFailsWith<SimulatedCrash> {
            beforeFixture.authority.installAccount("synthetic:rin33:before", "epoch-before", beforeRecord)
        }
        beforeFixture.vault.beforePut = null
        beforeFixture.restart().open()
        val rolledBack = beforeFixture.authority.snapshot()
        assertNull(rolledBack.accountKey)
        assertNull(rolledBack.pendingTransactionKind)
        assertEquals(CampusAuthorityLifecycle.KMP_ACTIVE, rolledBack.lifecycle)
        assertEquals(before.cacheGeneration + 1L, rolledBack.cacheGeneration)
        assertTrue(rolledBack.admissionBlocked)
        assertEquals(CampusAuthorityCode.NO_ACTIVE_ACCOUNT, beforeFixture.authority.captureFence("svc").code)
        assertFalse(beforeFixture.vault.records.containsKey(beforeRecord.key))
    }
}
