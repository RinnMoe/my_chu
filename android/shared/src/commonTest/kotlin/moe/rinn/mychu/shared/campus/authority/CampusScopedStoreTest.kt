package moe.rinn.mychu.shared.campus.authority

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.runBlocking

class CampusScopedStoreTest {
    @Test
    fun guardCoversProcessOwnerAccountIdentityRevisionServicePrivacyAndGenerations() = runBlocking {
        val fixture = AuthorityFixture()
        val authority = fixture.admittedKmp()
        val guard = assertNotNull(authority.captureFence("svc", "/scope").fence).guard
        val scoped = authority.scopedStore
        assertEquals(CampusAuthorityCode.OK, scoped.putAsTrustedHost(guard, "key", "value-1").code)
        assertEquals("value-1", scoped.get(guard, "key").value)

        val staleGuards = listOf(
            guard.copy(processBootId = guard.processBootId + "-other"),
            guard.copy(owner = CampusAuthorityOwner.DART),
            guard.copy(ownerGeneration = guard.ownerGeneration + 1),
            guard.copy(accountKey = "synthetic:rin33:other"),
            guard.copy(identityEpoch = "other-epoch"),
            guard.copy(accountRevision = guard.accountRevision + 1),
            guard.copy(serviceId = "never-captured-service"),
            guard.copy(scopeKey = "/never-captured-scope"),
            guard.copy(serviceGeneration = guard.serviceGeneration + 1),
            guard.copy(privacyEpoch = guard.privacyEpoch + 1),
            guard.copy(routeGeneration = guard.routeGeneration + 1),
            guard.copy(cacheGeneration = guard.cacheGeneration + 1),
        )
        for (stale in staleGuards) {
            assertEquals(
                CampusAuthorityCode.STALE_GUARD,
                scoped.putAsTrustedHost(stale, "key", "must-not-write").code,
                "stale guard must be rejected: $stale",
            )
            assertEquals(
                CampusAuthorityCode.STALE_GUARD,
                scoped.get(stale, "key").code,
            )
        }
        assertEquals("value-1", scoped.get(guard, "key").value)
        assertFalse(fixture.scopedPort.entries.values.contains("must-not-write"))
    }

    @Test
    fun rootRefreshAndServiceInvalidationRejectOldGuardAndDoNotExposeOldValue() = runBlocking {
        val fixture = AuthorityFixture()
        val authority = fixture.admittedKmp()
        val scoped = authority.scopedStore
        val oldGuard = assertNotNull(authority.captureFence("svc", "/").fence).guard
        assertEquals(CampusAuthorityCode.OK, scoped.putAsTrustedHost(oldGuard, "course", "old-scope-value").code)

        val refresh = authority.applyRootRefresh(
            1L,
            fixture.rootRecord(TEST_ACCOUNT, TEST_EPOCH, "root-for-scoped-store"),
        )
        assertEquals(CampusAuthorityCode.OK, refresh.code)
        assertEquals(CampusAuthorityCode.STALE_GUARD, scoped.putAsTrustedHost(oldGuard, "course", "stale-write").code)
        assertEquals(CampusAuthorityCode.STALE_GUARD, scoped.get(oldGuard, "course").code)

        val newGuard = assertNotNull(authority.captureFence("svc", "/").fence).guard
        assertEquals(2L, newGuard.accountRevision)
        assertNull(scoped.get(newGuard, "course").value)
        assertEquals(CampusAuthorityCode.OK, scoped.putAsTrustedHost(newGuard, "course", "new-scope-value").code)
        assertEquals("new-scope-value", scoped.get(newGuard, "course").value)

        assertTrue(authority.invalidateService("svc", "/").ok)
        assertEquals(CampusAuthorityCode.STALE_GUARD, scoped.putAsTrustedHost(newGuard, "course", "stale").code)
        assertEquals(CampusAuthorityCode.STALE_GUARD, scoped.get(newGuard, "course").code)
        assertTrue(fixture.scopedPort.entries.values.none { it == "stale" })
    }

    @Test
    fun fenceLivenessOverloadRequiresEngineAndLeaseAtPublication() = runBlocking {
        val authority = AuthorityFixture().admittedKmp()
        assertTrue(authority.registerEngine("engine-a").ok)
        val lease = assertNotNull(authority.createLease("svc", "/", "engine-a").lease)
        val fence = assertNotNull(
            authority.captureFence("svc", "/", "engine-a", lease.leaseId).fence,
        )
        assertEquals(
            CampusAuthorityCode.OK,
            authority.scopedStore.putAsTrustedHost(fence, "cache-key", "live-value").code,
        )
        val detached = authority.detachEngine("engine-a")
        assertEquals(CampusAuthorityCode.OK, detached.code)
        assertEquals(
            CampusAuthorityCode.STALE_FENCE,
            authority.scopedStore.putAsTrustedHost(fence, "cache-key", "late-value").code,
        )
        // The guard form contains no transient liveness handle, but the
        // underlying guard remains current only until a persistent generation
        // changes; callers publishing async results must use the fence form.
        assertTrue(authority.isGuardCurrent(fence.guard))
    }
}
