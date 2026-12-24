package moe.rinn.mychu.shared.campus.authority

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.runBlocking

class CampusFlightTest {
    @Test
    fun flightKeyIncludesNormalizedParametersAndEquivalentScopeFence() = runBlocking {
        val authority = AuthorityFixture().admittedKmp()
        assertTrue(authority.registerEngine("engine-a").ok)
        assertTrue(authority.registerEngine("engine-b").ok)
        val fenceA = assertNotNull(authority.captureFence("svc", "/", "engine-a").fence)
        val fenceB = assertNotNull(authority.captureFence("svc", "/", "engine-b").fence)
        val first = authority.beginOrJoinFlight(fenceA, "op.read", "q=1&page=2")
        assertEquals(CampusAuthorityCode.OK, first.code)
        assertFalse(first.joinedExisting)
        val ticketA = assertNotNull(first.ticket)
        val completionToken = assertNotNull(first.completionToken)
        val joined = authority.beginOrJoinFlight(fenceB, "op.read", "q=1&page=2")
        assertEquals(CampusAuthorityCode.OK, joined.code)
        assertTrue(joined.joinedExisting)
        val ticketB = assertNotNull(joined.ticket)
        assertEquals(ticketA.flightId, ticketB.flightId)
        assertNotEquals(ticketA.waiterId, ticketB.waiterId)
        // Joining waiters never receive the non-transferable completion token.
        assertNull(joined.completionToken)

        // Different normalized parameters or operation id never coalesce.
        val otherParams = authority.beginOrJoinFlight(fenceA, "op.read", "q=1&page=3")
        assertFalse(otherParams.joinedExisting)
        assertNotEquals(ticketA.flightId, assertNotNull(otherParams.ticket).flightId)
        assertNotNull(otherParams.completionToken)
        val otherOperation = authority.beginOrJoinFlight(fenceA, "op.other", "q=1&page=2")
        assertFalse(otherOperation.joinedExisting)
        assertNotEquals(ticketA.flightId, assertNotNull(otherOperation.ticket).flightId)
        val otherScope = authority.beginOrJoinFlight(
            assertNotNull(authority.captureFence("svc", "/other", "engine-a").fence),
            "op.read",
            "q=1&page=2",
        )
        assertFalse(otherScope.joinedExisting)
        assertNotEquals(ticketA.flightId, assertNotNull(otherScope.ticket).flightId)

        val completed = authority.completeFlight(completionToken)
        assertEquals(CampusAuthorityCode.OK, completed.code)
        assertEquals(setOf(ticketA.waiterId, ticketB.waiterId), completed.deliveredWaiterIds.toSet())
        assertEquals(CampusAuthorityCode.FLIGHT_NOT_FOUND, authority.completeFlight(completionToken).code)
    }

    @Test
    fun cancelNonLastKeepsFlightAndCreatorTokenCompletesForRemainingWaiter() = runBlocking {
        val authority = AuthorityFixture().admittedKmp()
        assertTrue(authority.registerEngine("engine-a").ok)
        assertTrue(authority.registerEngine("engine-b").ok)
        val fenceA = assertNotNull(authority.captureFence("svc", "/", "engine-a").fence)
        val fenceB = assertNotNull(authority.captureFence("svc", "/", "engine-b").fence)
        val admissionA = authority.beginOrJoinFlight(fenceA, "op.read", "p")
        val ticketA = assertNotNull(admissionA.ticket)
        val completionToken = assertNotNull(admissionA.completionToken)
        val ticketB = assertNotNull(authority.beginOrJoinFlight(fenceB, "op.read", "p").ticket)
        val cancelFirst = authority.cancelWaiter(ticketA)
        assertEquals(CampusAuthorityCode.OK, cancelFirst.code)
        assertFalse(cancelFirst.flightCancelled)
        // Cancelling the creator's waiter does not destroy the physical
        // flight's completion capability while another waiter remains.
        val completed = authority.completeFlight(completionToken)
        assertEquals(CampusAuthorityCode.OK, completed.code)
        assertEquals(listOf(ticketB.waiterId), completed.deliveredWaiterIds)
        assertFalse(ticketA.waiterId in completed.deliveredWaiterIds)

        val admissionC = authority.beginOrJoinFlight(fenceA, "op.read", "q")
        val ticketC = assertNotNull(admissionC.ticket)
        val tokenC = assertNotNull(admissionC.completionToken)
        val ticketD = assertNotNull(authority.beginOrJoinFlight(fenceB, "op.read", "q").ticket)
        assertEquals(CampusAuthorityCode.OK, authority.cancelWaiter(ticketC).code)
        val cancelLast = authority.cancelWaiter(ticketD)
        assertEquals(CampusAuthorityCode.OK, cancelLast.code)
        assertTrue(cancelLast.flightCancelled)
        assertEquals(CampusAuthorityCode.FLIGHT_CANCELLED, authority.completeFlight(tokenC).code)
        assertEquals(CampusAuthorityCode.FLIGHT_CANCELLED, authority.cancelWaiter(ticketD).code)
        val fresh = authority.beginOrJoinFlight(fenceA, "op.read", "q")
        assertEquals(CampusAuthorityCode.OK, fresh.code)
        assertFalse(fresh.joinedExisting)
        assertNotEquals(ticketD.flightId, assertNotNull(fresh.ticket).flightId)
    }

    @Test
    fun engineDetachRemovesOnlyItsWaitersAndLastDetachCancelsFlight() = runBlocking {
        val authority = AuthorityFixture().admittedKmp()
        assertTrue(authority.registerEngine("engine-a").ok)
        assertTrue(authority.registerEngine("engine-b").ok)
        val fenceA = assertNotNull(authority.captureFence("svc", "/", "engine-a").fence)
        val fenceB = assertNotNull(authority.captureFence("svc", "/", "engine-b").fence)
        val admissionA = authority.beginOrJoinFlight(fenceA, "op.read", "p")
        val ticketA = assertNotNull(admissionA.ticket)
        val completionToken = assertNotNull(admissionA.completionToken)
        val ticketB = assertNotNull(authority.beginOrJoinFlight(fenceB, "op.read", "p").ticket)
        val detached = authority.detachEngine("engine-a")
        assertEquals(CampusAuthorityCode.OK, detached.code)
        assertEquals(1, detached.removedWaiters)
        assertEquals(0, detached.cancelledFlights)
        // The detached Engine's waiter is gone, but the physical flight still
        // completes once for the remaining live waiter; the old waiter is not
        // included in delivery.
        val completed = authority.completeFlight(completionToken)
        assertEquals(CampusAuthorityCode.OK, completed.code)
        assertEquals(listOf(ticketB.waiterId), completed.deliveredWaiterIds)
        assertFalse(ticketA.waiterId in completed.deliveredWaiterIds)
        assertEquals(CampusAuthorityCode.ENGINE_DETACHED, authority.registerEngine("engine-a").code)
        assertEquals(CampusAuthorityCode.ENGINE_DETACHED, authority.captureFence("svc", "/", "engine-a").code)

        assertTrue(authority.registerEngine("engine-c").ok)
        val fenceC = assertNotNull(authority.captureFence("svc", "/", "engine-c").fence)
        val admissionC = authority.beginOrJoinFlight(fenceC, "op.read", "r")
        val tokenC = assertNotNull(admissionC.completionToken)
        val lastDetach = authority.detachEngine("engine-c")
        assertEquals(1, lastDetach.cancelledFlights)
        assertEquals(CampusAuthorityCode.FLIGHT_CANCELLED, authority.completeFlight(tokenC).code)
    }

    @Test
    fun creatorWaiterCancellationStillAllowsOneAtomicPublication() = runBlocking {
        val fixture = AuthorityFixture()
        val authority = fixture.admittedKmp()
        assertTrue(authority.registerEngine("engine-a").ok)
        assertTrue(authority.registerEngine("engine-b").ok)
        val fenceA = assertNotNull(authority.captureFence("svc", "/", "engine-a").fence)
        val fenceB = assertNotNull(authority.captureFence("svc", "/", "engine-b").fence)
        val admission = authority.beginOrJoinFlight(fenceA, "op.read", "publication")
        val ticketA = assertNotNull(admission.ticket)
        val token = assertNotNull(admission.completionToken)
        val ticketB = assertNotNull(authority.beginOrJoinFlight(fenceB, "op.read", "publication").ticket)
        assertEquals(CampusAuthorityCode.OK, authority.cancelWaiter(ticketA).code)

        val completed = authority.completeFlight(
            token,
            CampusFlightCachePublication("result-key", "result-value"),
        )
        assertEquals(CampusAuthorityCode.OK, completed.code)
        assertTrue(completed.cacheWritten)
        assertEquals(listOf(ticketB.waiterId), completed.deliveredWaiterIds)
        assertEquals(
            "result-value",
            authority.scopedStore.get(fenceB.guard, "result-key").value,
        )

        // A late completion/publication with the spent capability cannot
        // overwrite the accepted result.
        val late = authority.completeFlight(
            token,
            CampusFlightCachePublication("result-key", "late-value"),
        )
        assertEquals(CampusAuthorityCode.FLIGHT_NOT_FOUND, late.code)
        assertEquals(
            "result-value",
            authority.scopedStore.get(fenceB.guard, "result-key").value,
        )
    }

    @Test
    fun cancelledOrStaleWaitersCannotPublishAndFailedPublicationLeavesFlightRetryable() = runBlocking {
        val fixture = AuthorityFixture()
        val authority = fixture.admittedKmp()
        assertTrue(authority.registerEngine("engine-a").ok)
        val fenceA = assertNotNull(authority.captureFence("svc", "/", "engine-a").fence)
        // Last waiter cancelled -> flight cancelled, no late cache publication.
        val cancelledAdmission = authority.beginOrJoinFlight(fenceA, "op.read", "cancelled")
        val cancelledTicket = assertNotNull(cancelledAdmission.ticket)
        val cancelledToken = assertNotNull(cancelledAdmission.completionToken)
        assertTrue(authority.cancelWaiter(cancelledTicket).flightCancelled)
        val cancelledCompletion = authority.completeFlight(
            cancelledToken,
            CampusFlightCachePublication("cancelled-key", "must-not-write"),
        )
        assertEquals(CampusAuthorityCode.FLIGHT_CANCELLED, cancelledCompletion.code)
        assertFalse(cancelledCompletion.cacheWritten)
        assertTrue(fixture.scopedPort.entries.values.none { it == "must-not-write" })

        // A waiter whose lease became stale is not live; completion cannot
        // publish just because the flight completion token is valid.
        val lease = assertNotNull(authority.createLease("svc", "/", "engine-a").lease)
        val leasedFence = assertNotNull(
            authority.captureFence("svc", "/", "engine-a", lease.leaseId).fence,
        )
        val staleAdmission = authority.beginOrJoinFlight(leasedFence, "op.read", "stale")
        val staleToken = assertNotNull(staleAdmission.completionToken)
        assertTrue(authority.revokeLease(lease.leaseId).ok)
        val staleCompletion = authority.completeFlight(
            staleToken,
            CampusFlightCachePublication("stale-key", "must-not-write-either"),
        )
        assertEquals(CampusAuthorityCode.FLIGHT_STALE, staleCompletion.code)
        assertFalse(staleCompletion.cacheWritten)
        assertTrue(fixture.scopedPort.entries.values.none { it == "must-not-write-either" })

        // Store failure is part of the same commit: the flight stays active
        // and can be retried; no partial result is delivered.
        val retryAdmission = authority.beginOrJoinFlight(fenceA, "op.read", "retry")
        val retryToken = assertNotNull(retryAdmission.completionToken)
        fixture.scopedPort.failWrites = true
        val failed = authority.completeFlight(
            retryToken,
            CampusFlightCachePublication("retry-key", "retry-value"),
        )
        assertEquals(CampusAuthorityCode.SCOPED_STORE_FAILED, failed.code)
        assertTrue(failed.deliveredWaiterIds.isEmpty())
        fixture.scopedPort.failWrites = false
        val retried = authority.completeFlight(
            retryToken,
            CampusFlightCachePublication("retry-key", "retry-value"),
        )
        assertEquals(CampusAuthorityCode.OK, retried.code)
        assertTrue(retried.cacheWritten)
        assertEquals(
            "retry-value",
            authority.scopedStore.get(fenceA.guard, "retry-key").value,
        )
    }

    @Test
    fun lifecycleChangesInvalidateOnlyAffectedOldFlights() = runBlocking {
        val fixture = AuthorityFixture()
        val authority = fixture.admittedKmp()
        assertTrue(authority.registerEngine("engine-a").ok)
        val fenceA = assertNotNull(authority.captureFence("svc", "/a", "engine-a").fence)
        val fenceB = assertNotNull(authority.captureFence("svc", "/b", "engine-a").fence)
        val fenceC = assertNotNull(authority.captureFence("other", "/a", "engine-a").fence)
        val tokenA = assertNotNull(authority.beginOrJoinFlight(fenceA, "op.read", "p").completionToken)
        val tokenB = assertNotNull(authority.beginOrJoinFlight(fenceB, "op.read", "p").completionToken)
        val tokenC = assertNotNull(authority.beginOrJoinFlight(fenceC, "op.read", "p").completionToken)
        assertTrue(authority.invalidateService("svc", "/a").ok)
        assertEquals(CampusAuthorityCode.FLIGHT_STALE, authority.completeFlight(tokenA).code)
        assertEquals(CampusAuthorityCode.OK, authority.completeFlight(tokenB).code)
        assertEquals(CampusAuthorityCode.OK, authority.completeFlight(tokenC).code)
        assertTrue(authority.isFenceCurrent(assertNotNull(authority.captureFence("svc", "/b", "engine-a").fence)))
        assertTrue(authority.isFenceCurrent(assertNotNull(authority.captureFence("other", "/a", "engine-a").fence)))

        // A root refresh invalidates all old flights; no old response can be
        // re-labeled with the new accountRevision.
        val oldFence = assertNotNull(authority.captureFence("svc", "/a", "engine-a").fence)
        val oldToken = assertNotNull(authority.beginOrJoinFlight(oldFence, "op.read", "p").completionToken)
        assertEquals(
            CampusAuthorityCode.OK,
            authority.applyRootRefresh(
                1L,
                fixture.rootRecord(TEST_ACCOUNT, TEST_EPOCH, "root-for-flights"),
            ).code,
        )
        assertEquals(CampusAuthorityCode.FLIGHT_STALE, authority.completeFlight(oldToken).code)
        assertFalse(authority.isFenceCurrent(oldFence))
        val newFence = assertNotNull(authority.captureFence("svc", "/a", "engine-a").fence)
        assertEquals(2L, newFence.guard.accountRevision)
        val newToken = assertNotNull(authority.beginOrJoinFlight(newFence, "op.read", "p").completionToken)
        assertEquals(CampusAuthorityCode.OK, authority.completeFlight(newToken).code)

        // Explicit cache/route changes also drop old flights.
        val cacheToken = assertNotNull(
            authority.beginOrJoinFlight(
                assertNotNull(authority.captureFence("svc", "/b", "engine-a").fence),
                "op.read",
                "cache",
            ).completionToken,
        )
        assertTrue(authority.advanceCacheGeneration().ok)
        assertEquals(CampusAuthorityCode.FLIGHT_STALE, authority.completeFlight(cacheToken).code)
        val routeToken = assertNotNull(
            authority.beginOrJoinFlight(
                assertNotNull(authority.captureFence("svc", "/b", "engine-a").fence),
                "op.read",
                "route",
            ).completionToken,
        )
        assertTrue(authority.setAcademicRoute(CampusAcademicRoute.T1_READ_ONLY).ok)
        assertEquals(CampusAuthorityCode.FLIGHT_STALE, authority.completeFlight(routeToken).code)
    }
}
