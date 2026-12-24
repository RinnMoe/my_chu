package moe.rinn.mychu.shared.campus.authority

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.runBlocking

class CampusAuthorityStateMachineTest {
    @Test
    fun isolatedHostDelegatesLifecycleSnapshotsAndScopedStoreOnly() = runBlocking {
        val fixture = AuthorityFixture()
        val host = CampusSessionHost(fixture.authority)
        val opened = host.open()
        assertEquals(CampusAuthorityCode.OK, opened.code)
        assertEquals(CampusAuthorityLifecycle.DART_ACTIVE, opened.snapshot.lifecycle)
        assertEquals(opened.snapshot, host.snapshot())
        // open() is idempotent on the same process instance and does not
        // create a second journal or authority.
        val reopened = host.open()
        assertEquals(opened.snapshot.journalSeq, reopened.snapshot.journalSeq)
        assertEquals(1, fixture.store.casCalls)
        // Host exposes only the authority-owned scoped store facade; the
        // private vault and transport cannot be reached through it.
        assertNotNull(host.scopedStore)
        Unit
    }

    @Test
    fun missingJournalWithDefaultLegacyProbeIsNotTreatedAsFresh() = runBlocking {
        val store = InMemoryJournalStore()
        val vault = FakeCredentialVault()
        val authority = CampusSessionAuthority(
            journalStore = store,
            vault = vault,
            legacyProbe = UnverifiedCampusLegacyNamespaceProbe,
            leasePort = InMemoryAuthorityLeaseStore(),
        )
        val result = authority.open()
        assertEquals(CampusAuthorityCode.LEGACY_NAMESPACE_UNPROVEN, result.code)
        assertEquals(CampusAuthorityLifecycle.BLOCKED, result.snapshot.lifecycle)
        assertTrue(result.snapshot.admissionBlocked)
        assertEquals(CampusAuthorityPhase.BLOCKED, store.current?.phase)
        assertTrue(vault.records.isEmpty())
    }

    @Test
    fun freshAndLegacyOnlyBootstrapToDartActiveUntilConsentAndOwnerSwitch() = runBlocking {
        for (probe in listOf(
            CampusLegacyNamespaceState.FRESH,
            CampusLegacyNamespaceState.LEGACY_DART_ONLY,
        )) {
            val fixture = AuthorityFixture(initialProbe = probe)
            val opened = fixture.openFresh()
            assertEquals(CampusAuthorityCode.OK, opened.code)
            assertEquals(CampusAuthorityLifecycle.DART_ACTIVE, opened.snapshot.lifecycle)
            assertEquals(CampusAuthorityOwner.DART, opened.snapshot.owner)
            assertEquals(CampusPrivacyState.RE_CONSENT_REQUIRED, opened.snapshot.privacyState)
            assertTrue(opened.snapshot.admissionBlocked)
            assertEquals(CampusAuthorityCode.PRIVACY_NOT_GRANTED, opened.snapshot.blockedReason)
            assertTrue(opened.snapshot.requiresRelogin)

            // The KMP core is not the Dart owner and must not open fences,
            // even after consent while DART is still the journal owner.
            assertTrue(fixture.grantSyntheticConsent().ok)
            assertEquals(CampusAuthorityCode.NOT_OWNER, fixture.authority.captureFence("svc").code)
            assertTrue(fixture.vault.records.isEmpty())
        }
    }

    @Test
    fun mixedKmpTombstoneAndUnknownNamespacesFailClosed() = runBlocking {
        for (probe in listOf(
            CampusLegacyNamespaceState.MIXED,
            CampusLegacyNamespaceState.KMP_PRESENT,
            CampusLegacyNamespaceState.TOMBSTONE_PRESENT,
            CampusLegacyNamespaceState.UNKNOWN,
        )) {
            val fixture = AuthorityFixture(initialProbe = probe)
            val result = fixture.openFresh()
            assertEquals(CampusAuthorityCode.LEGACY_NAMESPACE_UNPROVEN, result.code)
            assertEquals(CampusAuthorityLifecycle.BLOCKED, result.snapshot.lifecycle)
            assertTrue(result.snapshot.admissionBlocked)
            assertEquals(CampusAuthorityPhase.BLOCKED, fixture.store.current?.phase)
            assertEquals(1, fixture.store.casCalls)
            assertTrue(fixture.vault.records.isEmpty())
        }
    }

    @Test
    fun corruptUnsupportedAndUnavailableJournalBlockWithoutOverwrite() = runBlocking {
        val cases = listOf(
            Triple(
                CampusAuthorityJournalRead.Invalid("TEST_CORRUPT"),
                CampusAuthorityCode.JOURNAL_CORRUPT,
                CampusAuthorityLifecycle.BLOCKED,
            ),
            Triple(
                CampusAuthorityJournalRead.Unsupported("TEST_UNSUPPORTED"),
                CampusAuthorityCode.JOURNAL_UNSUPPORTED_SCHEMA,
                CampusAuthorityLifecycle.BLOCKED,
            ),
            Triple(
                CampusAuthorityJournalRead.Unavailable("TEST_IO"),
                CampusAuthorityCode.JOURNAL_UNAVAILABLE,
                CampusAuthorityLifecycle.BLOCKED,
            ),
        )
        for ((readOverride, expectedCode, expectedLifecycle) in cases) {
            val store = InMemoryJournalStore()
            store.readOverride = readOverride
            val authority = CampusSessionAuthority(
                journalStore = store,
                vault = FakeCredentialVault(),
                legacyProbe = CampusLegacyNamespaceProbe { CampusLegacyNamespaceState.FRESH },
                leasePort = InMemoryAuthorityLeaseStore(),
            )
            val result = authority.open()
            assertEquals(expectedCode, result.code)
            assertEquals(expectedLifecycle, result.snapshot.lifecycle)
            assertTrue(result.snapshot.admissionBlocked)
            assertEquals(0, store.casCalls)
            assertEquals(readOverride, store.readOverride)
        }
    }

    @Test
    fun journalCasConflictPermanentlyFailsThisInstanceClosed() = runBlocking {
        val fixture = AuthorityFixture()
        fixture.openFresh()
        assertTrue(fixture.grantSyntheticConsent().ok)
        // Simulate a competing journal writer advancing the sequence.
        fixture.store.current = fixture.store.current!!.copy(journalSeq = 99)
        val result = fixture.authority.switchOwner(CampusAuthorityOwner.KMP)
        assertFalse(result.ok)
        assertEquals(CampusAuthorityCode.STALE_AUTHORITY, result.code)
        assertTrue(fixture.authority.snapshot().admissionBlocked)
        assertEquals(
            CampusAuthorityCode.STALE_AUTHORITY,
            fixture.authority.captureFence("svc").code,
        )
    }

    @Test
    fun ownerSwitchNeedsVerifiedCleanupAndColdFallbackRequiresRelogin() = runBlocking {
        val fixture = AuthorityFixture()
        fixture.openFresh()
        assertTrue(fixture.grantSyntheticConsent().ok)

        // A failed platform-cleanup step keeps SWITCHING->BLOCKED and both
        // owners refused; the old owner is not restored as a fallback.
        fixture.switchPort.failWebState = true
        val failed = fixture.authority.switchOwner(CampusAuthorityOwner.KMP)
        assertFalse(failed.ok)
        val blocked = fixture.authority.snapshot()
        assertEquals(CampusAuthorityLifecycle.BLOCKED, blocked.lifecycle)
        assertEquals(CampusAuthorityPhase.BLOCKED, blocked.phase)
        assertTrue(blocked.admissionBlocked)
        assertEquals(CampusCleanupKind.OWNER_SWITCH, blocked.cleanupKind)
        assertTrue(blocked.cleanupStepsDone == 0)
        assertEquals(CampusAuthorityCode.BLOCKED, fixture.authority.captureFence("svc").code)
        assertEquals(2, blocked.ownerGeneration)

        // Only after every cleanup step verifies may the target become ACTIVE.
        fixture.switchPort.failWebState = false
        val recovered = fixture.authority.recover()
        assertTrue(recovered.ok)
        val kmp = fixture.authority.snapshot()
        assertEquals(CampusAuthorityLifecycle.KMP_ACTIVE, kmp.lifecycle)
        assertTrue(kmp.requiresRelogin)
        assertNull(kmp.accountKey)
        assertEquals(2, kmp.ownerGeneration)
        assertEquals(CampusAuthorityCode.NO_ACTIVE_ACCOUNT, fixture.authority.captureFence("svc").code)

        assertTrue(fixture.installAccount().ok)
        val admitted = fixture.authority.snapshot()
        assertFalse(admitted.admissionBlocked)
        val oldRootKey = fixture.rootRecord(TEST_ACCOUNT, TEST_EPOCH).key
        assertTrue(fixture.vault.records.containsKey(oldRootKey))

        // Cold fallback: new owner generation, requires relogin, both
        // namespaces cleaned, no old KMP credential resurrected.
        assertTrue(fixture.switchTo(CampusAuthorityOwner.DART).ok)
        val dart = fixture.authority.snapshot()
        assertEquals(CampusAuthorityLifecycle.DART_ACTIVE, dart.lifecycle)
        assertEquals(CampusAuthorityOwner.DART, dart.owner)
        assertEquals(3, dart.ownerGeneration)
        assertTrue(dart.requiresRelogin)
        assertNull(dart.accountKey)
        assertEquals(CampusAuthorityCode.NOT_OWNER, fixture.authority.captureFence("svc").code)
        assertTrue(fixture.vault.records.isEmpty())
        assertFalse(fixture.vault.records.containsKey(oldRootKey))

        // Switching back increments generation again and does not restore the
        // previous account or root: a fresh account install is required.
        assertTrue(fixture.switchTo(CampusAuthorityOwner.KMP).ok)
        val again = fixture.authority.snapshot()
        assertEquals(CampusAuthorityLifecycle.KMP_ACTIVE, again.lifecycle)
        assertEquals(4, again.ownerGeneration)
        assertNull(again.accountKey)
        assertTrue(again.requiresRelogin)
        assertEquals(CampusAuthorityCode.NO_ACTIVE_ACCOUNT, fixture.authority.captureFence("svc").code)
        assertFalse(fixture.vault.records.containsKey(oldRootKey))
    }

    @Test
    fun crashAtEverySwitchStepResumesFromJournalAndReachesActiveOnlyWhenVerified() = runBlocking {
        for (crashCall in 1..4) {
            val fixture = AuthorityFixture()
            fixture.openFresh()
            assertTrue(fixture.grantSyntheticConsent().ok)
            fixture.switchPort.crashAtCall = crashCall
            assertFailsWith<SimulatedCrash> {
                fixture.authority.switchOwner(CampusAuthorityOwner.KMP)
            }
            val crashed = fixture.authority.snapshot()
            assertEquals(CampusAuthorityLifecycle.SWITCHING_TO_KMP, crashed.lifecycle)
            assertEquals(CampusAuthorityPhase.SWITCHING, crashed.phase)
            assertTrue(crashed.admissionBlocked)
            assertEquals(CampusAuthorityCode.BLOCKED, fixture.authority.captureFence("svc").code)

            fixture.switchPort.crashAtCall = null
            val restarted = fixture.restart()
            val reopened = restarted.open()
            assertEquals(CampusAuthorityCode.OK, reopened.code)
            val resumed = restarted.snapshot()
            assertEquals(CampusAuthorityLifecycle.KMP_ACTIVE, resumed.lifecycle)
            assertEquals(2, resumed.ownerGeneration)
            assertTrue(resumed.requiresRelogin)
            assertNull(resumed.accountKey)
            assertTrue(fixture.vault.records.isEmpty())
        }
    }

    @Test
    fun crashDuringColdFallbackResumesAndDeletesKmpCredentials() = runBlocking {
        val fixture = AuthorityFixture()
        fixture.admittedKmp()
        val oldKey = fixture.rootRecord(TEST_ACCOUNT, TEST_EPOCH).key
        assertTrue(fixture.vault.records.containsKey(oldKey))

        fixture.switchPort.calls = 0
        fixture.switchPort.crashAtCall = 3
        assertFailsWith<SimulatedCrash> {
            fixture.authority.switchOwner(CampusAuthorityOwner.DART)
        }
        val crashed = fixture.authority.snapshot()
        assertEquals(CampusAuthorityLifecycle.SWITCHING_TO_DART, crashed.lifecycle)
        assertEquals(CampusAuthorityPhase.SWITCHING, crashed.phase)
        assertTrue(crashed.admissionBlocked)

        fixture.switchPort.crashAtCall = null
        fixture.restart().open()
        val fallback = fixture.authority.snapshot()
        assertEquals(CampusAuthorityLifecycle.DART_ACTIVE, fallback.lifecycle)
        assertEquals(CampusAuthorityOwner.DART, fallback.owner)
        assertEquals(3, fallback.ownerGeneration)
        assertTrue(fallback.requiresRelogin)
        assertNull(fallback.accountKey)
        assertTrue(fixture.vault.records.isEmpty())
        assertFalse(fixture.vault.records.containsKey(oldKey))
        assertEquals(CampusAuthorityCode.NOT_OWNER, fixture.authority.captureFence("svc").code)
    }

    @Test
    fun verifiedCleanupFailureAfterJournalIntentCannotActiveTheTarget() = runBlocking {
        val fixture = AuthorityFixture()
        // Fail at the last verification hook; all earlier steps already ran
        // and are persisted, but ACTIVE must still be refused.
        val port = object : CampusAuthoritySwitchPort {
            override suspend fun clearPlatformWebState(): CampusCleanupOutcome =
                CampusCleanupOutcome.Verified

            override suspend fun deleteOwnerNamespace(owner: CampusAuthorityOwner): CampusCleanupOutcome =
                CampusCleanupOutcome.Verified

            override suspend fun initializeOwnerNamespace(
                owner: CampusAuthorityOwner,
                ownerGeneration: Long,
            ): CampusCleanupOutcome = CampusCleanupOutcome.Verified

            override suspend fun verifyFinalState(
                owner: CampusAuthorityOwner,
                ownerGeneration: Long,
            ): CampusCleanupOutcome = CampusCleanupOutcome.Unverified("TEST_FINAL_VERIFY_UNVERIFIED")
        }
        val store = fixture.store
        val authority = CampusSessionAuthority(
            journalStore = store,
            vault = fixture.vault,
            legacyProbe = fixture.legacyProbe,
            switchPort = port,
            privacyPort = fixture.privacyPort,
            scopedPort = fixture.scopedPort,
            leasePort = fixture.leaseStore,
            ids = fixture.ids,
        )
        assertEquals(CampusAuthorityCode.OK, authority.open().code)
        assertTrue(authority.grantConsent(TEST_CONSENT_VERSION, TEST_CONSENT_HASH).ok)
        val result = authority.switchOwner(CampusAuthorityOwner.KMP)
        assertFalse(result.ok)
        val blocked = authority.snapshot()
        assertEquals(CampusAuthorityLifecycle.BLOCKED, blocked.lifecycle)
        assertEquals(
            CAMPUS_OWNER_SWITCH_ALL_STEPS and
                CampusOwnerSwitchStep.VERIFY_FINAL_STATE.bit.inv(),
            blocked.cleanupStepsDone,
        )
        assertTrue(blocked.admissionBlocked)
        // The previous process saw DART_ACTIVE; after restart the unverified
        // final step is retried on open and never becomes ACTIVE on its own.
        // (The test's local port still returns Unverified for this instance.)
        assertEquals(CampusAuthorityPhase.BLOCKED, blocked.phase)
    }
}
