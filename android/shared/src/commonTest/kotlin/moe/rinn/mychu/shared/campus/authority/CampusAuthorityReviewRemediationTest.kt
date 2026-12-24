package moe.rinn.mychu.shared.campus.authority

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking

/**
 * Focused remediation evidence for the five P1 review findings. These tests
 * use only the isolated synthetic ports; no production container, device
 * keystore, network, WebView, Dart, or Pigeon path is involved.
 */
class CampusAuthorityReviewRemediationTest {
    private suspend fun seedExtraVaultRecords(
        fixture: AuthorityFixture,
        authority: CampusSessionAuthority,
        accountKey: String,
        identityEpoch: String,
    ) {
        val snap = authority.snapshot()
        val binding = CampusVaultBinding(
            CampusAuthorityOwner.KMP,
            snap.ownerGeneration,
            accountKey,
            identityEpoch,
        )
        val ids = listOf(
            CampusVaultRecordId(CampusVaultRecordKind.SERVICE_COOKIE, "svc", "/") to "service-cookie",
            CampusVaultRecordId(CampusVaultRecordKind.TOKEN_ARTIFACT, "svc", "/") to "token-artifact",
            CampusVaultRecordId(CampusVaultRecordKind.SAVED_LOGIN, CAMPUS_ROOT_SERVICE_ID, "/") to "saved-login",
        )
        for ((id, secret) in ids) {
            val key = CampusVaultKey(binding, id)
            fixture.vault.records[key] = CampusVaultRecord(key, "synthetic-$secret")
        }
    }

    @Test
    fun withdrawalPersistsDuringActiveRootRefreshAndBlocksLatePublicationWithoutDeletingData() = runBlocking {
        val fixture = AuthorityFixture()
        val authority = fixture.admittedKmp()
        fixture.userData.seed(TEST_ACCOUNT)
        val oldFence = assertNotNull(authority.captureFence("svc").fence)
        val lateRoot = fixture.rootRecord(TEST_ACCOUNT, TEST_EPOCH, "late-root-write")
        val entered = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        fixture.vault.beforePut = {
            entered.complete(Unit)
            release.await()
        }
        val writer = async(Dispatchers.Default) {
            authority.applyRootRefresh(1L, lateRoot)
        }
        entered.await()
        // Withdrawal persists immediately even while a root refresh writer holds
        // recoveryGate, revoking fences and blocking admission without any cleanup.
        val withdrawal = authority.beginPrivacyWithdrawal()
        assertEquals(CampusAuthorityCode.OK, withdrawal.code)
        val whileWriterActive = authority.snapshot()
        assertEquals(CampusPrivacyState.RE_CONSENT_REQUIRED, whileWriterActive.privacyState)
        // P0-2: withdrawal never drops pendingTransaction; the in-flight transaction stays pending.
        assertEquals(CampusPendingTransactionKind.ROOT_REFRESH, whileWriterActive.pendingTransactionKind)
        assertEquals(TEST_ACCOUNT, whileWriterActive.accountKey)
        assertTrue(whileWriterActive.admissionBlocked)
        assertFalse(authority.isFenceCurrent(oldFence))
        assertEquals(CampusAuthorityCode.PENDING_TRANSACTION, authority.captureFence("svc").code)

        fixture.vault.beforePut = null
        release.complete(Unit)
        val writerResult = writer.await()
        // Underlying transaction commits atomically with the vault (journal and vault stay consistent),
        // while the privacy gate stays RE_CONSENT_REQUIRED and blocks all protected access.
        assertEquals(CampusAuthorityCode.OK, writerResult.code)
        val snap = authority.snapshot()
        assertEquals(CampusPrivacyState.RE_CONSENT_REQUIRED, snap.privacyState)
        assertEquals(TEST_ACCOUNT, snap.accountKey)
        assertNull(snap.pendingTransactionKind)
        assertTrue(snap.admissionBlocked)
        assertFalse(snap.requiresRelogin)
        assertEquals(2L, snap.accountRevision)
        assertEquals(
            "late-root-write",
            assertIs<CampusVaultReadResult.Found>(fixture.vault.get(lateRoot.key)).record.secret,
        )
        assertEquals(CampusAuthorityCode.PRIVACY_NOT_GRANTED, authority.captureFence("svc").code)
        assertFalse(snap.requiresRelogin)
        assertEquals("synthetic-user-note", fixture.userData.nonRebuildableRecords[TEST_ACCOUNT])

        // Re-consent restores GRANTED on the existing account without relogin.
        assertTrue(authority.grantConsent("synthetic-privacy-v2", "hash-v2").ok)
        assertEquals(CampusPrivacyState.GRANTED, authority.snapshot().privacyState)
        assertFalse(authority.snapshot().admissionBlocked)
        assertEquals(2L, authority.snapshot().accountRevision)
        assertEquals(CampusAuthorityCode.OK, authority.captureFence("svc").code)
    }

    @Test
    fun withdrawalPersistsWhileOwnerSwitchIsBlockedAndKeepsPrivacyBlock() = runBlocking {
        val fixture = AuthorityFixture()
        fixture.openFresh()
        assertTrue(fixture.grantSyntheticConsent().ok)
        fixture.switchPort.failWebState = true
        assertFalse(fixture.authority.switchOwner(CampusAuthorityOwner.KMP).ok)
        assertEquals(CampusAuthorityLifecycle.BLOCKED, fixture.authority.snapshot().lifecycle)

        // phase BLOCKED must not cause withdrawal to be rejected without a
        // durable intent. The owner-switch cleanup can still be failing; the
        // privacy block is persisted and privacy cleanup is prioritized.
        assertTrue(fixture.authority.beginPrivacyWithdrawal().ok)
        val blocked = fixture.authority.snapshot()
        assertEquals(CampusPrivacyState.RE_CONSENT_REQUIRED, blocked.privacyState)
        assertEquals(0, blocked.privacyCleanupStepsDone)
        assertNull(blocked.cleanupErrorCode?.takeIf { it.startsWith("TEST_PRIVACY") })
        assertTrue(blocked.admissionBlocked)
        assertEquals(CampusAuthorityCode.BLOCKED, fixture.authority.captureFence("svc").code)

        fixture.switchPort.failWebState = false
        assertTrue(fixture.authority.recover().ok)
        val kmp = fixture.authority.snapshot()
        assertEquals(CampusAuthorityLifecycle.KMP_ACTIVE, kmp.lifecycle)
        assertEquals(CampusPrivacyState.RE_CONSENT_REQUIRED, kmp.privacyState)
        assertTrue(kmp.admissionBlocked)
        assertEquals(CampusAuthorityCode.PRIVACY_NOT_GRANTED, kmp.blockedReason)
        assertTrue(fixture.authority.grantConsent(TEST_CONSENT_VERSION, TEST_CONSENT_HASH).ok)
        assertEquals(CampusAuthorityCode.NO_ACTIVE_ACCOUNT, fixture.authority.captureFence("svc").code)
    }

    @Test
    fun exclusiveLeaseBlocksSecondAuthorityAndFencesTheReleasedInstance() = runBlocking {
        val fixture = AuthorityFixture()
        val first = fixture.admittedKmp()
        fixture.userData.seed(TEST_ACCOUNT)
        val oldGuard = assertNotNull(first.captureFence("svc").fence).guard
        val second = fixture.newAuthority()
        val rejectedOpen = second.open()
        assertEquals(CampusAuthorityCode.AUTHORITY_LEASE_HELD, rejectedOpen.code)
        assertEquals(CampusAuthorityCode.AUTHORITY_LEASE_HELD, rejectedOpen.snapshot.blockedReason)
        assertTrue(rejectedOpen.snapshot.admissionBlocked)
        assertEquals(CampusAuthorityCode.AUTHORITY_LEASE_HELD, second.captureFence("svc").code)
        assertTrue(first.isGuardCurrent(oldGuard))

        first.close()
        assertEquals(CampusAuthorityCode.AUTHORITY_LEASE_LOST, first.captureFence("svc").code)
        assertEquals(CampusAuthorityCode.AUTHORITY_LEASE_LOST, first.snapshot().blockedReason)
        assertTrue(first.snapshot().admissionBlocked)

        val opened = second.open()
        assertEquals(CampusAuthorityCode.OK, opened.code)
        val successorGuard = assertNotNull(second.captureFence("svc").fence).guard
        assertNotEquals(oldGuard.processBootId, successorGuard.processBootId)
        assertEquals(
            CampusAuthorityCode.STALE_GUARD,
            second.scopedStore.putAsTrustedHost(oldGuard, "k", "v").code,
        )
        assertEquals(
            CampusAuthorityCode.AUTHORITY_LEASE_LOST,
            first.scopedStore.putAsTrustedHost(oldGuard, "k", "v").code,
        )
        // The successor can withdraw/switch; the old instance still cannot
        // publish its cached generation or old guard.
        assertTrue(second.beginPrivacyWithdrawal().ok)
        assertEquals(CampusAuthorityCode.AUTHORITY_LEASE_LOST, first.captureFence("svc").code)
        assertFalse(second.isGuardCurrent(successorGuard))
    }

    @Test
    fun processDeathAllowsSuccessorWithoutRevivingStaleCachedAuthority() = runBlocking {
        val fixture = AuthorityFixture()
        val stale = fixture.admittedKmp()
        fixture.userData.seed(TEST_ACCOUNT)
        val staleGuard = assertNotNull(stale.captureFence("svc").fence).guard
        fixture.leaseStore.simulateProcessDeath()
        val successor = fixture.newAuthority()
        assertEquals(CampusAuthorityCode.OK, successor.open().code)
        assertTrue(successor.beginPrivacyWithdrawal().ok)
        assertEquals(CampusAuthorityCode.AUTHORITY_LEASE_LOST, stale.captureFence("svc").code)
        assertEquals(
            CampusAuthorityCode.AUTHORITY_LEASE_LOST,
            stale.scopedStore.putAsTrustedHost(staleGuard, "stale-key", "late").code,
        )
        assertEquals(
            CampusAuthorityCode.STALE_GUARD,
            successor.scopedStore.putAsTrustedHost(staleGuard, "stale-key", "late").code,
        )
        assertTrue(successor.snapshot().admissionBlocked)
    }

    @Test
    fun accountSwitchCleansAllOldSecretsAndNeverReusesIdentityEpochs() = runBlocking {
        val fixture = AuthorityFixture()
        val authority = fixture.admittedKmp()
        seedExtraVaultRecords(fixture, authority, TEST_ACCOUNT, TEST_EPOCH)
        assertEquals(4, fixture.vault.records.size)
        val accountB = "synthetic:rin33:account-b"
        val epochB = "synthetic-epoch-b"
        val rootB = fixture.rootRecord(accountB, epochB, "root-b")
        assertTrue(authority.installAccount(accountB, epochB, rootB).ok)
        val b = authority.snapshot()
        assertEquals(accountB, b.accountKey)
        assertEquals(epochB, b.identityEpoch)
        assertFalse(b.requiresRelogin)
        assertFalse(b.admissionBlocked)
        assertEquals(setOf(rootB.key), fixture.vault.records.keys)
        assertTrue(TEST_EPOCH in b.usedIdentityEpochs)
        assertTrue(epochB in b.usedIdentityEpochs)

        seedExtraVaultRecords(fixture, authority, accountB, epochB)
        assertEquals(4, fixture.vault.records.size)
        val epochA2 = "synthetic-epoch-a2"
        val rootA2 = fixture.rootRecord(TEST_ACCOUNT, epochA2, "root-a2")
        assertTrue(authority.installAccount(TEST_ACCOUNT, epochA2, rootA2).ok)
        val a2 = authority.snapshot()
        assertEquals(TEST_ACCOUNT, a2.accountKey)
        assertEquals(epochA2, a2.identityEpoch)
        assertEquals(setOf(rootA2.key), fixture.vault.records.keys)
        assertEquals(
            listOf(TEST_EPOCH, epochB, epochA2).toSet(),
            a2.usedIdentityEpochs.toSet(),
        )

        // Old A epoch, old B epoch, and the currently active epoch are all
        // retired; A→B→A cannot reuse the historical A epoch.
        for (reused in listOf(TEST_EPOCH, epochB, epochA2)) {
            val record = fixture.rootRecord(TEST_ACCOUNT, reused, "reuse-$reused")
            assertEquals(
                CampusAuthorityCode.IDENTITY_EPOCH_REUSED,
                authority.installAccount(TEST_ACCOUNT, reused, record).code,
            )
        }
        assertEquals(setOf(rootA2.key), fixture.vault.records.keys)
        assertEquals(epochA2, authority.snapshot().identityEpoch)
    }

    @Test
    fun accountSwitchCleanupFailureBlocksAndRecoveryFinishesBeforePublishing() = runBlocking {
        val fixture = AuthorityFixture()
        val authority = fixture.admittedKmp()
        seedExtraVaultRecords(fixture, authority, TEST_ACCOUNT, TEST_EPOCH)
        val accountB = "synthetic:rin33:account-b"
        val epochB = "synthetic-epoch-b"
        val rootB = fixture.rootRecord(accountB, epochB, "root-b")
        fixture.vault.failDeleteAllExcept = 1
        val result = authority.installAccount(accountB, epochB, rootB)
        assertFalse(result.ok)
        assertEquals(CampusAuthorityCode.VAULT_FAILED, result.code)
        val blocked = authority.snapshot()
        assertEquals(CampusAuthorityPhase.BLOCKED, blocked.phase)
        assertEquals(CampusPendingTransactionKind.ACCOUNT_INSTALL, blocked.pendingTransactionKind)
        // The old account is not silently published as if the switch worked.
        assertEquals(TEST_ACCOUNT, blocked.accountKey)
        assertTrue(blocked.admissionBlocked)
        assertEquals(CampusAuthorityCode.BLOCKED, authority.captureFence("svc").code)
        assertTrue(TEST_EPOCH in blocked.usedIdentityEpochs)
        assertTrue(epochB in blocked.usedIdentityEpochs)
        assertTrue(fixture.vault.records.containsKey(rootB.key))

        fixture.vault.failDeleteAllExcept = 0
        assertEquals(CampusAuthorityCode.OK, authority.recover().code)
        val finished = authority.snapshot()
        assertEquals(CampusAuthorityPhase.ACTIVE, finished.phase)
        assertEquals(accountB, finished.accountKey)
        assertEquals(epochB, finished.identityEpoch)
        assertNull(finished.pendingTransactionKind)
        assertFalse(finished.admissionBlocked)
        assertEquals(setOf(rootB.key), fixture.vault.records.keys)
    }
}
