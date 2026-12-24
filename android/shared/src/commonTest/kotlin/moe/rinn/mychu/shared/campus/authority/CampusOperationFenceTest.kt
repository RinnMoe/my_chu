package moe.rinn.mychu.shared.campus.authority

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import kotlinx.coroutines.runBlocking

class CampusOperationFenceTest {
    @Test
    fun fenceCapturesCompleteStateAndOldFenceCannotRideRootRefresh() = runBlocking {
        val fixture = AuthorityFixture()
        val authority = fixture.admittedKmp()
        assertTrue(authority.registerEngine("engine-a").ok)
        val captured = authority.captureFence(
            serviceId = "svc",
            scopeKey = "/scope",
            engineBindingId = "engine-a",
        )
        assertEquals(CampusAuthorityCode.OK, captured.code)
        val fence = assertNotNull(captured.fence)
        val guard = fence.guard
        assertEquals(authority.processBootId, guard.processBootId)
        assertEquals(CampusAuthorityOwner.KMP, guard.owner)
        assertEquals(fixture.authority.snapshot().ownerGeneration, guard.ownerGeneration)
        assertEquals(TEST_ACCOUNT, guard.accountKey)
        assertEquals(TEST_EPOCH, guard.identityEpoch)
        assertEquals(1L, guard.accountRevision)
        assertEquals("svc", guard.serviceId)
        assertEquals("/scope", guard.scopeKey)
        assertEquals(1L, guard.serviceGeneration)
        assertEquals(authority.snapshot().privacyEpoch, guard.privacyEpoch)
        assertEquals(authority.snapshot().routeGeneration, guard.routeGeneration)
        assertEquals(authority.snapshot().cacheGeneration, guard.cacheGeneration)
        assertEquals("engine-a", fence.engineBindingId)
        assertTrue(authority.isFenceCurrent(fence))
        assertTrue(authority.isGuardCurrent(guard))

        val newRoot = fixture.rootRecord(TEST_ACCOUNT, TEST_EPOCH, "synthetic-root-rotated")
        val refreshed = authority.applyRootRefresh(
            expectedAccountRevision = guard.accountRevision,
            newRootRecord = newRoot,
        )
        assertEquals(CampusAuthorityCode.OK, refreshed.code)
        assertEquals(2L, authority.snapshot().accountRevision)
        assertFalse(authority.isFenceCurrent(fence))
        assertFalse(authority.isGuardCurrent(guard))

        // There is no refreshFence/recapture API; only a newly captured fence
        // for the new revision is current.
        val newFence = assertNotNull(authority.captureFence("svc", "/scope", "engine-a").fence)
        assertEquals(2L, newFence.guard.accountRevision)
        assertNotEquals(guard, newFence.guard)
        assertTrue(authority.isFenceCurrent(newFence))
        assertFalse(authority.isFenceCurrent(fence))
    }

    @Test
    fun serviceInvalidationBumpsOnlyTargetScope() = runBlocking {
        val authority = AuthorityFixture().admittedKmp()
        val targetA = assertNotNull(authority.captureFence("svc", "/a").fence)
        val targetB = assertNotNull(authority.captureFence("svc", "/b").fence)
        val otherService = assertNotNull(authority.captureFence("other", "/a").fence)

        assertEquals(CampusAuthorityCode.OK, authority.invalidateService("svc", "/a").code)
        assertFalse(authority.isFenceCurrent(targetA))
        assertTrue(authority.isFenceCurrent(targetB))
        assertTrue(authority.isFenceCurrent(otherService))

        val newTargetA = assertNotNull(authority.captureFence("svc", "/a").fence)
        assertEquals(2L, newTargetA.guard.serviceGeneration)
        assertEquals(targetA.guard.accountRevision, newTargetA.guard.accountRevision)
        assertEquals(targetA.guard.ownerGeneration, newTargetA.guard.ownerGeneration)
        assertEquals(1L, newTargetA.guard.accountRevision)
        assertEquals(targetB, assertNotNull(authority.captureFence("svc", "/b").fence))
        assertEquals(otherService, assertNotNull(authority.captureFence("other", "/a").fence))
    }

    @Test
    fun engineAndLeaseLivenessAffectFenceWithoutChangingPersistentGenerations() = runBlocking {
        val authority = AuthorityFixture().admittedKmp()
        assertEquals(CampusAuthorityCode.OK, authority.registerEngine("engine-a").code)
        val lease = authority.createLease("svc", "/", engineBindingId = "engine-a").lease
        assertNotNull(lease)
        val fence = assertNotNull(
            authority.captureFence("svc", "/", engineBindingId = "engine-a", leaseId = lease.leaseId).fence,
        )
        assertTrue(authority.isFenceCurrent(fence))
        assertTrue(authority.isLeaseActive(lease.leaseId))

        val before = authority.snapshot()
        val detached = authority.detachEngine("engine-a")
        assertEquals(CampusAuthorityCode.OK, detached.code)
        assertEquals(1, detached.revokedLeases)
        assertFalse(authority.isFenceCurrent(fence))
        assertFalse(authority.isLeaseActive(lease.leaseId))
        // Engine detach does not bump persisted owner/account/privacy state.
        val after = authority.snapshot()
        assertEquals(before.ownerGeneration, after.ownerGeneration)
        assertEquals(before.accountRevision, after.accountRevision)
        assertEquals(before.privacyEpoch, after.privacyEpoch)
        assertEquals(CampusAuthorityCode.ENGINE_DETACHED, authority.registerEngine("engine-a").code)
        assertEquals(CampusAuthorityCode.ENGINE_DETACHED, authority.captureFence("svc", "/", "engine-a").code)

        assertTrue(authority.registerEngine("engine-b").ok)
        val newFence = assertNotNull(authority.captureFence("svc", "/", "engine-b").fence)
        assertEquals(fence.guard, newFence.guard)
        assertTrue(authority.isFenceCurrent(newFence))
    }

    @Test
    fun routeAndCacheGenerationsAreMonotonicAndInvalidateOldGuards() = runBlocking {
        val authority = AuthorityFixture().admittedKmp()
        val initial = authority.snapshot()
        val first = assertNotNull(authority.captureFence("svc").fence)
        assertEquals(initial.routeGeneration, first.guard.routeGeneration)
        assertEquals(initial.cacheGeneration, first.guard.cacheGeneration)

        assertTrue(authority.advanceCacheGeneration().ok)
        assertFalse(authority.isFenceCurrent(first))
        val cacheNext = assertNotNull(authority.captureFence("svc").fence)
        assertEquals(initial.cacheGeneration + 1L, cacheNext.guard.cacheGeneration)
        assertEquals(first.guard.accountRevision, cacheNext.guard.accountRevision)

        assertTrue(authority.setAcademicRoute(CampusAcademicRoute.T1_READ_ONLY).ok)
        assertFalse(authority.isFenceCurrent(cacheNext))
        val routeNext = assertNotNull(authority.captureFence("svc").fence)
        assertEquals(initial.routeGeneration + 1L, routeNext.guard.routeGeneration)
        assertEquals(CampusAcademicRoute.T1_READ_ONLY, authority.snapshot().academicRoute)

        assertTrue(authority.setAcademicRoute(CampusAcademicRoute.OFFLINE).ok)
        val routeAgain = assertNotNull(authority.captureFence("svc").fence)
        assertEquals(initial.routeGeneration + 2L, routeAgain.guard.routeGeneration)
        assertEquals(CampusAcademicRoute.OFFLINE, authority.snapshot().academicRoute)
    }
}
