package moe.rinn.mychu.shared.campus.authority

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking

private class GatedScopedStorePort : CampusScopedStorePort {
    val entries = mutableMapOf<String, String>()
    val entered = CompletableDeferred<Unit>()
    val release = CompletableDeferred<Unit>()

    override fun read(storageKey: String): String? = entries[storageKey]

    override fun write(storageKey: String, value: String): Boolean {
        entered.complete(Unit)
        runBlocking { release.await() }
        entries[storageKey] = value
        return true
    }

    override fun delete(storageKey: String): Boolean = entries.remove(storageKey) != null
}

/**
 * Focused second-review remediation evidence:
 * - P1-02-R: close drains in-flight persistent operations before releasing lease.
 * - P1-03-R: visible-but-unconfirmed vault writes never finalize or clear old credentials.
 */
class CampusAuthoritySecondReviewRemediationTest {
    @Test
    fun closeWaitsForInFlightVaultWriteBeforeLeaseSuccessorCanOpenOrWithdraw() = runBlocking {
        val fixture = AuthorityFixture()
        val authority = fixture.admittedKmp()
        fixture.userData.seed(TEST_ACCOUNT)
        val oldGuard = assertNotNull(authority.captureFence("svc").fence).guard
        val newRoot = fixture.rootRecord(TEST_ACCOUNT, TEST_EPOCH, "close-race-root")
        val entered = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        fixture.vault.beforePut = {
            entered.complete(Unit)
            release.await()
        }
        val writer = async(Dispatchers.Default) {
            authority.applyRootRefresh(1L, newRoot)
        }
        entered.await()
        val closing = async(Dispatchers.Default) { authority.close() }
        delay(50)
        assertFalse(closing.isCompleted)

        // close() has immediately stopped new admission on the old instance.
        assertEquals(CampusAuthorityCode.AUTHORITY_CLOSING, authority.captureFence("svc").code)
        assertEquals(
            CampusAuthorityCode.AUTHORITY_CLOSING,
            authority.scopedStore.putAsTrustedHost(oldGuard, "late-close-key", "late").code,
        )
        // The successor must not become writable while the old writer is
        // still suspended inside vault.put.
        val successor = fixture.newAuthority()
        assertEquals(CampusAuthorityCode.AUTHORITY_LEASE_HELD, successor.open().code)
        assertEquals(CampusAuthorityCode.AUTHORITY_LEASE_HELD, successor.captureFence("svc").code)

        fixture.vault.beforePut = null
        release.complete(Unit)
        assertEquals(CampusAuthorityCode.OK, writer.await().code)
        closing.await()
        assertEquals(CampusAuthorityCode.AUTHORITY_LEASE_LOST, authority.captureFence("svc").code)
        assertEquals(CampusAuthorityCode.AUTHORITY_LEASE_LOST, authority.snapshot().blockedReason)

        val opened = successor.open()
        assertEquals(CampusAuthorityCode.OK, opened.code)
        assertEquals(2L, opened.snapshot.accountRevision)
        assertTrue(fixture.vault.records.containsKey(newRoot.key))

        assertTrue(successor.beginPrivacyWithdrawal().ok)
        // Local privacy gate retains vault credentials while revoking all runtime access.
        assertEquals(1, fixture.vault.records.size)
        assertTrue(successor.grantConsent(TEST_CONSENT_VERSION, TEST_CONSENT_HASH).ok)
        assertEquals(CampusAuthorityCode.OK, successor.captureFence("svc").code)
        assertEquals(
            CampusAuthorityCode.AUTHORITY_LEASE_LOST,
            authority.scopedStore.putAsTrustedHost(oldGuard, "after-withdraw", "late").code,
        )
    }

    @Test
    fun closeWaitsForInFlightScopedWriteBeforeReleasingLease() = runBlocking {
        val port = GatedScopedStorePort()
        val fixture = AuthorityFixture(scopedStoreOverride = port)
        val authority = fixture.admittedKmp()
        val guard = assertNotNull(authority.captureFence("svc").fence).guard
        val put = async(Dispatchers.Default) {
            authority.scopedStore.putAsTrustedHost(guard, "host-key", "host-value")
        }
        port.entered.await()
        val closing = async(Dispatchers.Default) { authority.close() }
        delay(50)
        // close's mailbox barrier must wait for the in-flight scoped write.
        assertFalse(closing.isCompleted)
        val successor = fixture.newAuthority()
        assertEquals(CampusAuthorityCode.AUTHORITY_LEASE_HELD, successor.open().code)
        port.release.complete(Unit)
        assertEquals(CampusAuthorityCode.OK, put.await().code)
        closing.await()
        assertEquals(CampusAuthorityCode.AUTHORITY_LEASE_LOST, authority.captureFence("svc").code)
        assertEquals(CampusAuthorityCode.OK, successor.open().code)
        assertEquals("host-value", port.entries.values.single())
        assertEquals(
            CampusAuthorityCode.AUTHORITY_LEASE_LOST,
            authority.scopedStore.putAsTrustedHost(guard, "after-close", "late").code,
        )
        assertEquals("host-value", port.entries.values.single())
    }

    @Test
    fun cancelledInFlightVaultWriteStillDrainsBeforeCloseAndCannotLeaveLateCredential() = runBlocking {
        val fixture = AuthorityFixture()
        val authority = fixture.admittedKmp()
        val newRoot = fixture.rootRecord(TEST_ACCOUNT, TEST_EPOCH, "cancelled-close-root")
        val entered = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        fixture.vault.beforePut = {
            entered.complete(Unit)
            release.await()
        }
        val writer = async(Dispatchers.Default) {
            authority.applyRootRefresh(1L, newRoot)
        }
        entered.await()
        val closing = async(Dispatchers.Default) { authority.close() }
        delay(50)
        assertFalse(closing.isCompleted)
        writer.cancel()
        try {
            writer.await()
        } catch (_: Exception) {
            // Cancellation is expected; close must still be able to drain.
        }
        closing.await()
        assertEquals(CampusAuthorityCode.AUTHORITY_LEASE_LOST, authority.captureFence("svc").code)
        assertEquals(TEST_ROOT_SECRET, fixture.vault.records[newRoot.key]?.secret)

        val successor = fixture.newAuthority()
        val opened = successor.open()
        // The pending root refresh has no matching new root; it stays fail-closed
        // instead of becoming writable or rolling back over an ambiguous key.
        assertEquals(CampusAuthorityCode.VAULT_VERIFY_FAILED, opened.code)
        val blocked = successor.snapshot()
        assertEquals(CampusPendingTransactionKind.ROOT_REFRESH, blocked.pendingTransactionKind)
        assertEquals(1L, blocked.accountRevision)
        assertTrue(blocked.admissionBlocked)
        assertTrue(fixture.vault.records.containsKey(newRoot.key))
        assertEquals(TEST_ROOT_SECRET, fixture.vault.records[newRoot.key]?.secret)
    }

    @Test
    fun cancelledCloseKeepsLeaseHeldUntilRetryDrainsInFlightWriter() = runBlocking {
        val fixture = AuthorityFixture()
        val authority = fixture.admittedKmp()
        val newRoot = fixture.rootRecord(TEST_ACCOUNT, TEST_EPOCH, "cancelled-close-retry-root")
        val entered = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        fixture.vault.beforePut = {
            entered.complete(Unit)
            release.await()
        }
        val writer = async(Dispatchers.Default) {
            authority.applyRootRefresh(1L, newRoot)
        }
        entered.await()
        val firstClose = async(Dispatchers.Default) { authority.close() }
        delay(50)
        firstClose.cancelAndJoin()

        // Cancelling close must not release the lease while the writer is
        // still in flight.
        val successor = fixture.newAuthority()
        assertEquals(CampusAuthorityCode.AUTHORITY_LEASE_HELD, successor.open().code)
        fixture.vault.beforePut = null
        release.complete(Unit)
        assertEquals(CampusAuthorityCode.OK, writer.await().code)
        assertEquals(CampusAuthorityCode.AUTHORITY_CLOSING, authority.captureFence("svc").code)
        assertEquals(CampusAuthorityCode.AUTHORITY_LEASE_HELD, successor.open().code)

        authority.close()
        assertEquals(CampusAuthorityCode.AUTHORITY_LEASE_LOST, authority.captureFence("svc").code)
        val opened = successor.open()
        assertEquals(CampusAuthorityCode.OK, opened.code)
        assertEquals(2L, opened.snapshot.accountRevision)
    }

    @Test
    fun visibleUnconfirmedRootRefreshBlocksUntilDurabilityConfirmed() = runBlocking {
        val fixture = AuthorityFixture()
        val authority = fixture.admittedKmp()
        val newRoot = fixture.rootRecord(TEST_ACCOUNT, TEST_EPOCH, "visible-root")
        fixture.vault.visiblePutFailureCount = 1
        val result = authority.applyRootRefresh(1L, newRoot)
        assertEquals(CampusAuthorityCode.VAULT_FAILED, result.code)
        val blocked = authority.snapshot()
        assertEquals(CampusAuthorityPhase.BLOCKED, blocked.phase)
        assertEquals(CampusPendingTransactionKind.ROOT_REFRESH, blocked.pendingTransactionKind)
        assertEquals(1L, blocked.accountRevision)
        assertEquals(TEST_ACCOUNT, blocked.accountKey)
        assertTrue(blocked.admissionBlocked)
        assertEquals("VAULT_WRITE_UNCONFIRMED", blocked.cleanupErrorCode)
        // The replacement is visible, but the journal did not publish rev 2.
        val visible = fixture.vault.get(newRoot.key)
        assertTrue(visible is CampusVaultReadResult.Found)
        assertEquals(newRoot.secret, visible.record.secret)

        fixture.vault.durabilityConfirmFailures = 1
        assertEquals(CampusAuthorityCode.VAULT_FAILED, authority.recover().code)
        val stillBlocked = authority.snapshot()
        assertEquals(CampusPendingTransactionKind.ROOT_REFRESH, stillBlocked.pendingTransactionKind)
        assertEquals(1L, stillBlocked.accountRevision)
        assertTrue(stillBlocked.admissionBlocked)

        assertEquals(CampusAuthorityCode.OK, authority.recover().code)
        val finalized = authority.snapshot()
        assertEquals(2L, finalized.accountRevision)
        assertNull(finalized.pendingTransactionKind)
        assertFalse(finalized.admissionBlocked)
        assertEquals(newRoot, fixture.vault.records[newRoot.key])
    }

    @Test
    fun visibleUnconfirmedAccountInstallKeepsOldCredentialsUntilDurabilityConfirmed() = runBlocking {
        val fixture = AuthorityFixture()
        val authority = fixture.admittedKmp()
        val before = authority.snapshot()
        val oldBinding = CampusVaultBinding(
            CampusAuthorityOwner.KMP,
            before.ownerGeneration,
            TEST_ACCOUNT,
            TEST_EPOCH,
        )
        val oldServiceKey = CampusVaultKey(
            oldBinding,
            CampusVaultRecordId(CampusVaultRecordKind.SERVICE_COOKIE, "svc", "/"),
        )
        fixture.vault.records[oldServiceKey] = CampusVaultRecord(oldServiceKey, "old-service-cookie")
        val oldKeys = fixture.vault.records.keys.toSet()
        val accountB = "synthetic:rin33:account-b"
        val epochB = "synthetic-epoch-b"
        val newRoot = fixture.rootRecord(accountB, epochB, "root-b")
        fixture.vault.visiblePutFailureCount = 1
        val result = authority.installAccount(accountB, epochB, newRoot)
        assertEquals(CampusAuthorityCode.VAULT_FAILED, result.code)
        val blocked = authority.snapshot()
        assertEquals(CampusAuthorityPhase.BLOCKED, blocked.phase)
        assertEquals(CampusPendingTransactionKind.ACCOUNT_INSTALL, blocked.pendingTransactionKind)
        assertEquals(TEST_ACCOUNT, blocked.accountKey)
        assertEquals(TEST_EPOCH, blocked.identityEpoch)
        assertEquals(1L, blocked.accountRevision)
        assertTrue(blocked.admissionBlocked)
        assertTrue(fixture.vault.records.keys.containsAll(oldKeys))
        assertTrue(fixture.vault.records.containsKey(newRoot.key))

        // A failed durability confirmation during recovery must not run the
        // destructive old-credential cleanup either.
        fixture.vault.durabilityConfirmFailures = 1
        assertEquals(CampusAuthorityCode.VAULT_FAILED, authority.recover().code)
        assertTrue(fixture.vault.records.keys.containsAll(oldKeys))
        assertEquals(TEST_ACCOUNT, authority.snapshot().accountKey)
        assertTrue(authority.snapshot().admissionBlocked)

        assertEquals(CampusAuthorityCode.OK, authority.recover().code)
        val installed = authority.snapshot()
        assertEquals(accountB, installed.accountKey)
        assertEquals(epochB, installed.identityEpoch)
        assertNull(installed.pendingTransactionKind)
        assertFalse(installed.admissionBlocked)
        assertEquals(setOf(newRoot.key), fixture.vault.records.keys)
        assertFalse(fixture.vault.records.containsKey(oldServiceKey))
    }
}
