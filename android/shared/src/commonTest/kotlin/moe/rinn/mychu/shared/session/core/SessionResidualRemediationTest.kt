package moe.rinn.mychu.shared.session.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield

private class ResidualHarness(
    val guard: SessionScopeGuard,
    val transport: ScriptedTransport = ScriptedTransport(),
) {
    val jar = SessionCookieJar(guard.providerId)
    val authority = AtomicGuardAuthority(guard)
    val governor = SessionConcurrencyGovernor()
    val ledger = SessionReconciliationLedger(guard.providerId)
    private val targets = listOf(
        sessionTestTarget(
            guard.providerId,
            serviceId = "same-service",
            host = "api.example.test",
            port = 443,
            pathPrefix = "/v1",
            methods = setOf(
                SessionHttpMethod.GET,
                SessionHttpMethod.HEAD,
                SessionHttpMethod.POST,
            ),
        ),
    )
    val engine = SessionRequestEngine(
        providerId = guard.providerId,
        dispatchAuthority = authority,
        networkPolicy = SessionNetworkPolicy(guard.providerId, targets),
        cookieJar = jar,
        governor = governor,
        transport = transport,
        reconciliationLedger = ledger,
    )

    fun writeOperation(operationId: String) = SessionWriteOperation(
        contract = sessionTestWriteContract(guard),
        operationId = operationId,
        resourceIds = listOf("resource-1"),
    )

    fun readOperation() = SessionReadOperation(sessionTestReadContract(guard))
}

private fun residualResponse(status: Int): SessionTransportOutcome =
    SessionTransportOutcome.Response(SessionHttpResponse(status, emptyList(), ByteArray(0)))

private suspend fun awaitResidualGovernor(
    governor: SessionConcurrencyGovernor,
    scope: SessionPermitScope,
    predicate: (SessionGovernorSnapshot) -> Boolean,
) {
    withTimeout(5_000L) {
        while (true) {
            if (predicate(governor.snapshot(scope))) return@withTimeout
            yield()
        }
    }
}

class SessionResidualRemediationTest {
    @Test
    fun hardStatusesSkipClassifierAndRemainTypedUnknownOrFailure() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)

        for (status in listOf(401, 403, 302, 500)) {
            val harness = ResidualHarness(guard)
            harness.transport.handler = { _ -> residualResponse(status) }
            var classifierCalls = 0
            val outcome = harness.engine.executeWrite(
                operation = harness.writeOperation("hard-$status"),
                materialize = {
                    SessionWriteAttempt(
                        guard,
                        sessionTestRequest(providerId = provider, method = SessionHttpMethod.POST),
                    )
                },
                classifyResponse = {
                    classifierCalls += 1
                    error("classifier must not run for hard status $status")
                },
            )
            assertTrue(outcome is SessionWriteOutcome.Unknown, "status=$status outcome=$outcome")
            val recordId = assertNotNull(outcome.reconciliationRecordId)
            assertEquals(0, classifierCalls)
            assertEquals(1, harness.transport.requests.size)
            assertEquals(listOf(recordId), harness.ledger.visibleFor(guard).map { it.recordId })
            assertEquals(0, harness.authority.activeAdmissionCountForTest())
            assertEquals(0, harness.jar.activeIssuedTicketCountForTest())
        }

        val readHarness = ResidualHarness(guard)
        readHarness.transport.handler = { _ -> residualResponse(302) }
        var readClassifierCalls = 0
        val readOutcome = readHarness.engine.executeRead(
            operation = readHarness.readOperation(),
            materialize = { _, _ ->
                SessionReadAttempt(guard, sessionTestRequest(providerId = provider))
            },
            classifyResponse = {
                readClassifierCalls += 1
                error("classifier must not run for hard read status")
            },
        )
        assertEquals(
            SessionReadOutcome.Failed(SessionRequestFailureReason.REDIRECT_REJECTED, attempts = 1),
            readOutcome,
        )
        assertEquals(0, readClassifierCalls)
        assertEquals(1, readHarness.transport.requests.size)
        assertEquals(0, readHarness.authority.activeAdmissionCountForTest())
        assertEquals(0, readHarness.jar.activeIssuedTicketCountForTest())
    }

    @Test
    fun classifierFailureIsTypedRetainsUnknownAndCancellationCleansAdmissionAndTicket() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)

        val writeHarness = ResidualHarness(guard)
        writeHarness.transport.handler = { _ -> residualResponse(200) }
        var writeClassifierCalls = 0
        val writeOutcome = writeHarness.engine.executeWrite(
            operation = writeHarness.writeOperation("parse-write"),
            materialize = {
                SessionWriteAttempt(
                    guard,
                    sessionTestRequest(providerId = provider, method = SessionHttpMethod.POST),
                )
            },
            classifyResponse = {
                writeClassifierCalls += 1
                error("synthetic response parser failure")
            },
        )
        assertTrue(writeOutcome is SessionWriteOutcome.Unknown)
        val recordId = assertNotNull(writeOutcome.reconciliationRecordId)
        assertEquals(1, writeClassifierCalls)
        assertEquals(1, writeHarness.transport.requests.size)
        assertEquals(listOf(recordId), writeHarness.ledger.visibleFor(guard).map { it.recordId })
        assertEquals(0, writeHarness.authority.activeAdmissionCountForTest())
        assertEquals(0, writeHarness.jar.activeIssuedTicketCountForTest())

        val readHarness = ResidualHarness(guard)
        readHarness.transport.handler = { _ -> residualResponse(200) }
        val readOutcome = readHarness.engine.executeRead(
            operation = readHarness.readOperation(),
            materialize = { _, _ ->
                SessionReadAttempt(guard, sessionTestRequest(providerId = provider))
            },
            classifyResponse = { error("synthetic read parser failure") },
        )
        assertEquals(
            SessionReadOutcome.Failed(
                SessionRequestFailureReason.RESPONSE_CLASSIFICATION_FAILED,
                attempts = 1,
            ),
            readOutcome,
        )
        assertEquals(1, readHarness.transport.requests.size)
        assertEquals(0, readHarness.authority.activeAdmissionCountForTest())
        assertEquals(0, readHarness.jar.activeIssuedTicketCountForTest())

        val writeCancelHarness = ResidualHarness(guard)
        writeCancelHarness.transport.handler = { _ -> residualResponse(200) }
        assertFailsWith<CancellationException> {
            writeCancelHarness.engine.executeWrite(
                operation = writeCancelHarness.writeOperation("cancel-write-classifier"),
                materialize = {
                    SessionWriteAttempt(
                        guard,
                        sessionTestRequest(providerId = provider, method = SessionHttpMethod.POST),
                    )
                },
                classifyResponse = { throw CancellationException("synthetic classifier cancellation") },
            )
        }
        assertEquals(1, writeCancelHarness.transport.requests.size)
        assertEquals(1, writeCancelHarness.ledger.visibleFor(guard).size)
        assertEquals(0, writeCancelHarness.authority.activeAdmissionCountForTest())
        assertEquals(0, writeCancelHarness.jar.activeIssuedTicketCountForTest())

        val readCancelHarness = ResidualHarness(guard)
        readCancelHarness.transport.handler = { _ -> residualResponse(200) }
        assertFailsWith<CancellationException> {
            readCancelHarness.engine.executeRead(
                operation = readCancelHarness.readOperation(),
                materialize = { _, _ ->
                    SessionReadAttempt(guard, sessionTestRequest(providerId = provider))
                },
                classifyResponse = { throw CancellationException("synthetic read cancellation") },
            )
        }
        assertEquals(1, readCancelHarness.transport.requests.size)
        assertEquals(0, readCancelHarness.authority.activeAdmissionCountForTest())
        assertEquals(0, readCancelHarness.jar.activeIssuedTicketCountForTest())
    }

    @Test
    fun explicitNonLastWaiterDetachReturnsFailedToThatWaiterAndSuccessToLiveWaiter() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)
        val authority = AtomicGuardAuthority(guard)
        val governor = SessionConcurrencyGovernor()
        val registry = SessionAuthFlightRegistry(provider, authority, governor)
        val entered = CompletableDeferred<Unit>()
        val gate = CompletableDeferred<Unit>()
        var executions = 0
        try {
            val waiterA = async(Dispatchers.Default) {
                registry.join(guard, "detach-exchange", "A") {
                    executions += 1
                    entered.complete(Unit)
                    gate.await()
                    "secret-token"
                }
            }
            withTimeout(5_000L) { entered.await() }
            val waiterB = async(Dispatchers.Default) {
                registry.join(guard, "detach-exchange", "B") {
                    error("B must reuse the single physical flight")
                }
            }
            delay(30)
            assertTrue(registry.cancelWaiter(guard, "detach-exchange", "A"))
            val resultA = withTimeout(5_000L) { waiterA.await() }
            assertTrue(resultA is SessionAuthFlightResult.Failed)
            assertEquals(SessionAuthFlightFailureReason.CANCELLED, resultA.reason)
            assertNull(resultA.value)
            assertFalse(waiterB.isCompleted)
            assertEquals(1, executions)
            assertEquals(1, governor.snapshot(guard.permitScope).authActive)
            gate.complete(Unit)
            val resultB = withTimeout(5_000L) { waiterB.await() }
            assertTrue(resultB is SessionAuthFlightResult.Success)
            assertEquals("secret-token", resultB.value)
            assertEquals(1, executions)
            awaitResidualGovernor(governor, guard.permitScope) { it.authActive == 0 }
        } finally {
            gate.complete(Unit)
            registry.close()
        }
    }

    @Test
    fun closeAndCancellationCompeteWithoutHangReleaseAuthSlotAndRejectClosedJoin() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)
        val authority = AtomicGuardAuthority(guard)
        val governor = SessionConcurrencyGovernor()
        val registry = SessionAuthFlightRegistry(provider, authority, governor)
        val entered = CompletableDeferred<Unit>()
        try {
            val waiter = async(Dispatchers.Default) {
                registry.join(guard, "close-running", "running-waiter") {
                    entered.complete(Unit)
                    awaitCancellation()
                }
            }
            withTimeout(5_000L) { entered.await() }
            awaitResidualGovernor(governor, guard.permitScope) { it.authActive == 1 }
            val closing = async(Dispatchers.Default) { registry.close() }
            waiter.cancel()
            withTimeout(5_000L) { closing.await() }
            withTimeout(5_000L) { waiter.join() }
            awaitResidualGovernor(governor, guard.permitScope) {
                it.authActive == 0 && it.authWaiting == 0
            }
            val late = withTimeout(2_000L) {
                registry.join(guard, "after-close", "late-waiter") {
                    error("join after close must not create a lazy physical job")
                }
            }
            assertTrue(late is SessionAuthFlightResult.Failed)
            assertEquals(SessionAuthFlightFailureReason.CANCELLED, late.reason)
            assertNull(late.value)
        } finally {
            registry.close()
        }
    }

    @Test
    fun queuedAuthFlightRechecksGuardAndPrivacyAfterPermitBeforeExecute() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)
        val scope = guard.permitScope

        suspend fun runQueuedScenario(
            activeGuard: SessionScopeGuard,
            expectedReason: SessionAuthFlightFailureReason,
            mutate: suspend (AtomicGuardAuthority) -> Unit,
        ) {
            val authority = AtomicGuardAuthority(activeGuard)
            val governor = SessionConcurrencyGovernor()
            val registry = SessionAuthFlightRegistry(provider, authority, governor)
            val holdGates = List(2) { CompletableDeferred<Unit>() }
            val holdStarted = List(2) { CompletableDeferred<Unit>() }
            val holders = holdGates.mapIndexed { index, gate ->
                async(Dispatchers.Default) {
                    governor.withAuthenticationPermit(scope) {
                        holdStarted[index].complete(Unit)
                        gate.await()
                    }
                }
            }
            try {
                for (started in holdStarted) withTimeout(5_000L) { started.await() }
                awaitResidualGovernor(governor, scope) { it.authActive == 2 && it.authWaiting == 0 }
                var executeCalls = 0
                val waiter = async(Dispatchers.Default) {
                    registry.join(activeGuard, "queued-${expectedReason.name}", "queued-waiter") {
                        executeCalls += 1
                        "must-not-execute"
                    }
                }
                awaitResidualGovernor(governor, scope) { it.authWaiting == 1 }
                mutate(authority)
                for (gate in holdGates) gate.complete(Unit)
                for (holder in holders) withTimeout(5_000L) { holder.await() }
                val result = withTimeout(5_000L) { waiter.await() }
                assertTrue(result is SessionAuthFlightResult.Failed)
                assertEquals(expectedReason, result.reason)
                assertNull(result.value)
                assertEquals(0, executeCalls)
                awaitResidualGovernor(governor, scope) {
                    it.authActive == 0 && it.authWaiting == 0
                }
            } finally {
                for (gate in holdGates) gate.complete(Unit)
                for (holder in holders) runCatching { withTimeout(5_000L) { holder.await() } }
                registry.close()
            }
        }

        runQueuedScenario(guard, SessionAuthFlightFailureReason.GUARD_NOT_CURRENT) { authority ->
            authority.replace(guard.copy(accountRevision = 2L))
        }
        val refreshed = guard.copy(accountRevision = 2L)
        runQueuedScenario(refreshed, SessionAuthFlightFailureReason.PRIVACY_BLOCKED) { authority ->
            authority.privacyGate.block()
        }
    }
}
