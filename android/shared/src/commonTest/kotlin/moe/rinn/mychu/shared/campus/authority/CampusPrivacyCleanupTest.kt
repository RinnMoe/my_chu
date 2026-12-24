package moe.rinn.mychu.shared.campus.authority

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.runBlocking

class CampusPrivacyCleanupTest {
    private suspend fun seedVaultRecords(
        fixture: AuthorityFixture,
        authority: CampusSessionAuthority,
    ): CampusVaultBinding {
        val snap = authority.snapshot()
        val binding = CampusVaultBinding(
            owner = CampusAuthorityOwner.KMP,
            ownerGeneration = snap.ownerGeneration,
            accountKey = TEST_ACCOUNT,
            identityEpoch = TEST_EPOCH,
        )
        val extraIds = listOf(
            CampusVaultRecordId(CampusVaultRecordKind.SERVICE_COOKIE, "svc", "/"),
            CampusVaultRecordId(CampusVaultRecordKind.TOKEN_ARTIFACT, "svc", "/"),
            CampusVaultRecordId(CampusVaultRecordKind.SAVED_LOGIN, CAMPUS_ROOT_SERVICE_ID, "/"),
        )
        for (id in extraIds) {
            val key = CampusVaultKey(binding, id)
            fixture.vault.records[key] = CampusVaultRecord(key, "synthetic-${id.serviceId}")
        }
        return binding
    }

    @Test
    fun withdrawalIsLocalGateOnlyAndReconsentRestoresWithoutReloginOrDataLoss() = runBlocking {
        val fixture = AuthorityFixture()
        val authority = fixture.admittedKmp()
        seedVaultRecords(fixture, authority)
        fixture.userData.seed(TEST_ACCOUNT)
        assertTrue(authority.registerEngine("engine-a").ok)
        val lease = assertNotNull(authority.createLease("svc", "/", "engine-a").lease)
        val oldFence = assertNotNull(
            authority.captureFence("svc", "/", "engine-a", lease.leaseId).fence,
        )
        val oldGuard = oldFence.guard
        assertEquals(
            CampusAuthorityCode.OK,
            authority.scopedStore.putAsTrustedHost(oldGuard, "cache-key", "old-value").code,
        )
        val flightCompletionToken = assertNotNull(
            authority.beginOrJoinFlight(oldFence, "op.read", "params").completionToken,
        )
        val before = authority.snapshot()
        assertFalse(before.requiresRelogin)
        assertEquals(4, fixture.vault.records.size)

        // Even if a cleanup port reports failure, withdrawal never calls it and succeeds.
        fixture.privacyPort.failWebState = true
        fixture.vault.failDeleteAll = 99
        val result = authority.beginPrivacyWithdrawal()
        assertTrue(result.ok)
        val blocked = authority.snapshot()
        assertEquals(CampusPrivacyState.RE_CONSENT_REQUIRED, blocked.privacyState)
        assertEquals(before.privacyEpoch + 1L, blocked.privacyEpoch)
        assertEquals(CampusAuthorityLifecycle.KMP_ACTIVE, blocked.lifecycle)
        assertTrue(blocked.admissionBlocked)
        assertEquals(CampusAuthorityCode.PRIVACY_NOT_GRANTED, blocked.blockedReason)
        // Account record, requiresRelogin, and all persistent user/vault data are retained.
        assertEquals(TEST_ACCOUNT, blocked.accountKey)
        assertEquals(TEST_EPOCH, blocked.identityEpoch)
        assertFalse(blocked.requiresRelogin)
        assertNull(blocked.cleanupKind)
        assertNull(blocked.cleanupErrorCode)
        assertEquals(4, fixture.vault.records.size)
        assertTrue(fixture.userData.profiles.containsKey(TEST_ACCOUNT))
        assertTrue(fixture.userData.rebuildableCaches.containsKey(TEST_ACCOUNT))
        assertFalse(TEST_ACCOUNT in fixture.userData.isolatedAccounts)

        // Every protected operation, lease, flight and scoped write is blocked; no relogin needed to resume later.
        assertFalse(authority.isFenceCurrent(oldFence))
        assertFalse(authority.isLeaseActive(lease.leaseId))
        assertEquals(CampusAuthorityCode.FLIGHT_STALE, authority.completeFlight(flightCompletionToken).code)
        assertEquals(
            CampusAuthorityCode.STALE_GUARD,
            authority.scopedStore.putAsTrustedHost(oldGuard, "cache-key", "after-withdrawal").code,
        )
        assertEquals(CampusAuthorityCode.PRIVACY_NOT_GRANTED, authority.captureFence("svc").code)
        assertEquals(
            CampusAuthorityCode.PRIVACY_NOT_GRANTED,
            authority.createLease("svc", "/", "engine-a").code,
        )
        val deniedRecord = fixture.rootRecord(TEST_ACCOUNT, "epoch-denied")
        assertEquals(
            CampusAuthorityCode.PRIVACY_NOT_GRANTED,
            authority.installAccount(TEST_ACCOUNT, "epoch-denied", deniedRecord).code,
        )
        assertEquals(
            CampusAuthorityCode.PRIVACY_NOT_GRANTED,
            authority.switchOwner(CampusAuthorityOwner.DART).code,
        )
        assertEquals(4, fixture.vault.records.size)

        // Restart stays in local RE_CONSENT_REQUIRED gate without deleting data.
        fixture.restart()
        val restarted = fixture.authority
        assertEquals(CampusAuthorityCode.OK, restarted.open().code)
        assertEquals(CampusAuthorityCode.PRIVACY_NOT_GRANTED, restarted.captureFence("svc").code)
        assertEquals(4, fixture.vault.records.size)

        // Re-consent restores GRANTED immediately without forcing requiresRelogin.
        val epochBeforeReconsent = restarted.snapshot().privacyEpoch
        assertTrue(restarted.grantConsent("synthetic-privacy-v2", "hash-v2").ok)
        val reconsented = restarted.snapshot()
        assertEquals(CampusPrivacyState.GRANTED, reconsented.privacyState)
        assertEquals(epochBeforeReconsent + 1L, reconsented.privacyEpoch)
        assertFalse(reconsented.requiresRelogin)
        assertEquals(TEST_ACCOUNT, reconsented.accountKey)
        assertEquals(TEST_EPOCH, reconsented.identityEpoch)
        assertEquals(1L, reconsented.accountRevision)
        assertFalse(reconsented.admissionBlocked)
        assertEquals(4, fixture.vault.records.size)
        // Old pre-withdrawal fence/lease are still stale (privacyEpoch bumped), but a new lease on the
        // same account works immediately without re-installing credentials.
        assertFalse(restarted.isFenceCurrent(oldFence))
        assertEquals(4, fixture.vault.records.size)
        assertTrue(restarted.registerEngine("engine-a").ok)
        val newLease = assertNotNull(restarted.createLease("svc", "/", "engine-a").lease)
        assertTrue(newLease.leaseId != lease.leaseId)
        val newFence = assertNotNull(restarted.captureFence("svc", "/", "engine-a", newLease.leaseId).fence)
        assertEquals(TEST_ACCOUNT, newFence.guard.accountKey)
        assertEquals(TEST_EPOCH, newFence.guard.identityEpoch)
        assertEquals(4, fixture.vault.records.size)
    }

    @Test
    fun legacyPendingAndFailedWithdrawalJournalsConvergeOnRecoverWithoutDeletingCredentials() = runBlocking {
        for (legacyState in listOf(CampusPrivacyState.WITHDRAWN_CLEANUP_PENDING, CampusPrivacyState.CLEANUP_FAILED)) {
            val fixture = AuthorityFixture()
            val authority = fixture.admittedKmp()
            seedVaultRecords(fixture, authority)
            fixture.userData.seed(TEST_ACCOUNT)
            // Simulate an old-build journal persisted mid-withdrawal: account cleared, cleanup pending, credentials NOT deleted.
            val j = fixture.store.current!!
            val legacy = j.copy(
                privacy = j.privacy.copy(
                    state = legacyState,
                    consentVersion = null,
                    consentHash = null,
                    cleanup = CampusCleanupJournal(
                        kind = CampusCleanupKind.PRIVACY_WITHDRAWAL,
                        id = "legacy-cleanup-id",
                        stepsDone = CampusPrivacyCleanupStep.CLEAR_PLATFORM_WEB_STATE.bit,
                        lastErrorCode = "LEGACY_PARTIAL_CLEANUP",
                    ),
                ),
                account = null,
            )
            assertTrue(fixture.store.compareAndSwap(j.journalSeq, legacy).let { it == CampusAuthorityJournalWrite.APPLIED })

            fixture.restart()
            val reopened = fixture.authority.open()
            assertEquals(CampusAuthorityCode.OK, reopened.code)
            val snap = fixture.authority.snapshot()
            assertEquals(CampusPrivacyState.RE_CONSENT_REQUIRED, snap.privacyState)
            assertNull(snap.cleanupKind)
            assertTrue(snap.admissionBlocked)
            assertEquals(CampusAuthorityCode.PRIVACY_NOT_GRANTED, snap.blockedReason)
            // Credentials, profile, and caches are never deleted during legacy convergence.
            assertEquals(4, fixture.vault.records.size)
            assertTrue(fixture.userData.profiles.containsKey(TEST_ACCOUNT))
            assertTrue(fixture.userData.rebuildableCaches.containsKey(TEST_ACCOUNT))
            assertFalse(fixture.store.current!!.privacy.cleanup != null)

            // Re-consent restores GRANTED cleanly without deadlock or cleanup-failure block.
            assertTrue(fixture.authority.grantConsent(TEST_CONSENT_VERSION, TEST_CONSENT_HASH).ok)
            assertEquals(CampusPrivacyState.GRANTED, fixture.authority.snapshot().privacyState)
        }
    }
}
