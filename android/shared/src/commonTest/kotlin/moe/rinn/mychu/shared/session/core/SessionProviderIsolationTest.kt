package moe.rinn.mychu.shared.session.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout

class SessionProviderIsolationTest {
    @Test
    fun cookiesCachesTicketsAndReconciliationAreIsolatedDespiteIdenticalAccountAndServiceIds() = runBlocking {
        val providerA = sessionTestProvider("synthetic-a")
        val providerB = sessionTestProvider("synthetic-b")
        val guardA = sessionTestGuard(providerA)
        val guardB = sessionTestGuard(providerB)
        assertEquals(guardA.accountKey, guardB.accountKey)
        assertEquals(guardA.serviceId, guardB.serviceId)
        assertEquals(guardA.scopeKey, guardB.scopeKey)
        assertEquals(guardA.identityEpoch, guardB.identityEpoch)
        assertTrue(
            sessionProviderScopedKey("cache", guardA, "same-key") !=
                sessionProviderScopedKey("cache", guardB, "same-key"),
        )
        assertTrue(
            sessionProviderScopedKey("cache", guardA, "same-key") !=
                sessionProviderScopedKey("cache", guardA.copy(privacyEpoch = 1L), "same-key"),
        )

        val jarA = SessionCookieJar(providerA)
        val jarB = SessionCookieJar(providerB)
        val requestA = sessionTestRequest(providerId = providerA)
        val requestB = sessionTestRequest(providerId = providerB)
        val ticketA = jarA.issueDispatchTicket(guardA, requestA)
        val ticketB = jarB.issueDispatchTicket(guardB, requestB)
        val cookie = SessionCookieIdentity("api.example.test", true, "/", "sid")
        val event = SessionSetCookieEvent(cookie, value = "value", secure = true)
        assertTrue(jarA.commit(ticketA, guardA, listOf(event.copy(value = "cookie-a")), 100L) is SessionCookieCommitResult.Applied)
        assertTrue(jarB.commit(ticketB, guardB, listOf(event.copy(value = "cookie-b")), 100L) is SessionCookieCommitResult.Applied)
        assertEquals("sid=cookie-a", jarA.cookieHeaderFor(guardA, requestA, 100L))
        assertEquals("sid=cookie-b", jarB.cookieHeaderFor(guardB, requestB, 100L))
        assertNull(jarA.cookieHeaderFor(guardB, requestA, 100L))
        assertNull(jarB.cookieHeaderFor(guardA, requestB, 100L))
        // Same ticket sequence number under another provider is not accepted.
        assertEquals(
            SessionCookieCommitResult.Rejected(SessionCookieRejectReason.PROVIDER_MISMATCH),
            jarA.commit(ticketB, guardA, listOf(event.copy(value = "cross-provider")), 100L),
        )
        assertEquals("sid=cookie-a", jarA.cookieHeaderFor(guardA, requestA, 100L))

        val cacheA = SessionScopedCache(providerA)
        val cacheB = SessionScopedCache(providerB)
        assertTrue(cacheA.put(guardA, "same-key", "result-a"))
        assertTrue(cacheB.put(guardB, "same-key", "result-b"))
        assertEquals("result-a", cacheA.get(guardA, "same-key"))
        assertEquals("result-b", cacheB.get(guardB, "same-key"))
        assertFalse(cacheA.put(guardB, "same-key", "forbidden"))
        assertNull(cacheA.get(guardB, "same-key"))
        assertNull(cacheB.get(guardA, "same-key"))

        val ledgerA = SessionReconciliationLedger(providerA)
        val ledgerB = SessionReconciliationLedger(providerB)
        val operation = SessionWriteOperation(
            contract = sessionTestWriteContract(guardA),
            operationId = "op-1",
            resourceIds = listOf("resource-1"),
        )
        val recordA = ledgerA.beginDispatch(guardA, operation, 100L)
        assertTrue(ledgerA.visibleFor(guardA).isNotEmpty())
        assertTrue(ledgerA.visibleFor(guardB).isEmpty())
        assertTrue(ledgerB.visibleFor(guardB).isEmpty())
        val operationB = SessionWriteOperation(
            contract = sessionTestWriteContract(guardB),
            operationId = "op-1",
            resourceIds = listOf("resource-1"),
        )
        val recordB = ledgerB.beginDispatch(guardB, operationB, 100L)
        assertEquals("synthetic-a", recordA.providerId.value)
        assertEquals("synthetic-b", recordB.providerId.value)

        // Single-provider logout/invalidation removes only that provider's
        // state. The other provider's credential, cache and Unknown record
        // remain visible and byte-for-byte distinct.
        jarA.clearIdentity(guardA.identityScope)
        cacheA.remove(guardA, "same-key")
        ledgerA.retainIdentity(guardA.copy(identityEpoch = "new-epoch").identityScope)
        assertNull(jarA.cookieHeaderFor(guardA, requestA, 100L))
        assertNull(cacheA.get(guardA, "same-key"))
        assertTrue(ledgerA.visibleFor(guardA).isEmpty())
        assertEquals("sid=cookie-b", jarB.cookieHeaderFor(guardB, requestB, 100L))
        assertEquals("result-b", cacheB.get(guardB, "same-key"))
        assertEquals(1, ledgerB.visibleFor(guardB).size)
    }

    @Test
    fun authFlightsSingleFlightWithinOneProviderButNeverCrossProviders() = runBlocking {
        val providerA = sessionTestProvider("synthetic-a")
        val providerB = sessionTestProvider("synthetic-b")
        val guardA = sessionTestGuard(providerA)
        val guardB = sessionTestGuard(providerB)
        val authorityA = AtomicGuardAuthority(guardA)
        val authorityB = AtomicGuardAuthority(guardB)
        val governor = SessionConcurrencyGovernor()
        val registryA = SessionAuthFlightRegistry(providerA, authorityA, governor)
        val registryB = SessionAuthFlightRegistry(providerB, authorityB, governor)
        var rejectedCrossProvider = false
        try {
            registryA.join(guardB, "service-exchange", "foreign-waiter") { "must-not-run" }
        } catch (_: IllegalArgumentException) {
            rejectedCrossProvider = true
        }
        assertTrue(rejectedCrossProvider)
        val entered = CompletableDeferred<Unit>()
        val gate = CompletableDeferred<Unit>()
        var executionsA = 0
        val flightA1 = async(Dispatchers.Default) {
            registryA.join(guardA, "service-exchange", "waiter-a1") {
                executionsA += 1
                entered.complete(Unit)
                gate.await()
                "token-a"
            }
        }
        withTimeout(5_000L) { entered.await() }
        val flightA2 = async(Dispatchers.Default) {
            registryA.join(guardA, "service-exchange", "waiter-a2") { "must-not-run" }
        }
        delay(50)
        assertEquals(1, executionsA)
        assertFalse(flightA2.isCompleted)

        // Provider B uses identical account/service strings, but a separate
        // flight registry/key namespace; it completes while A is still gated.
        var executionsB = 0
        val resultB = withTimeout(5_000L) {
            registryB.join(guardB, "service-exchange", "waiter-b") {
                executionsB += 1
                "token-b"
            }
        }
        assertEquals("token-b", resultB.value)
        assertEquals(1, executionsB)

        gate.complete(Unit)
        val resultA1 = withTimeout(5_000L) { flightA1.await() }
        assertEquals("token-a", resultA1.value)
        assertEquals("token-a", flightA2.await().value)
        assertEquals(1, executionsA)

        // A different guard (root refresh revision) starts a fresh flight
        // rather than joining/reusing the old flight's result.
        var refreshedExecutions = 0
        val refreshedGuard = guardA.copy(accountRevision = 2L)
        authorityA.replace(refreshedGuard)
        val refreshed = registryA.join(refreshedGuard, "service-exchange", "waiter-refresh") {
            refreshedExecutions += 1
            "token-refreshed"
        }
        assertEquals("token-refreshed", refreshed.value)
        assertEquals(1, refreshedExecutions)
    }

    @Test
    fun globalPrivacyGateBlocksEveryProviderButCredentialStateStaysSeparate() = runBlocking {
        val providerA = sessionTestProvider("synthetic-a")
        val providerB = sessionTestProvider("synthetic-b")
        val guardA = sessionTestGuard(providerA)
        val guardB = sessionTestGuard(providerB)
        val globalGate = SessionGlobalPrivacyGate()
        val governor = SessionConcurrencyGovernor()
        fun engine(guard: SessionScopeGuard, transport: ScriptedTransport): SessionRequestEngine {
            val authority = AtomicGuardAuthority(guard, globalGate)
            return SessionRequestEngine(
                providerId = guard.providerId,
                dispatchAuthority = authority,
                networkPolicy = SessionNetworkPolicy(
                    guard.providerId,
                    listOf(sessionTestTarget(guard.providerId)),
                ),
                cookieJar = SessionCookieJar(guard.providerId),
                governor = governor,
                transport = transport,
                reconciliationLedger = SessionReconciliationLedger(guard.providerId),
            )
        }
        val transportA = ScriptedTransport()
        val transportB = ScriptedTransport()
        val engineA = engine(guardA, transportA)
        val engineB = engine(guardB, transportB)
        globalGate.block()
        for ((guard, engine, transport) in listOf(
            Triple(guardA, engineA, transportA),
            Triple(guardB, engineB, transportB),
        )) {
            val read = engine.executeRead(
                SessionReadOperation(sessionTestReadContract(guard)),
                materialize = { _, _ -> error("privacy block must happen before materialization") },
            )
            assertEquals(
                SessionReadOutcome.Failed(SessionRequestFailureReason.PRIVACY_BLOCKED, attempts = 0),
                read,
            )
            val write = engine.executeWrite(
                SessionWriteOperation(sessionTestWriteContract(guard), "op-1"),
                materialize = { error("privacy block must happen before materialization") },
            )
            assertEquals(SessionWriteOutcome.Rejected(SessionRequestFailureReason.PRIVACY_BLOCKED), write)
            assertTrue(transport.requests.isEmpty())
        }
    }
}
