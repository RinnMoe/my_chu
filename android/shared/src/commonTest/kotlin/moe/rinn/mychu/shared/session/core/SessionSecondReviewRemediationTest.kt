package moe.rinn.mychu.shared.session.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield

private class GatedCookieStore(
    private val delegate: TestDurableStateStore<SessionCookieDurableSnapshot>,
) : SessionDurableStateStore<SessionCookieDurableSnapshot> {
    var beforeCommit: (suspend (SessionCookieDurableSnapshot) -> Unit)? = null

    override suspend fun load(): SessionCookieDurableSnapshot? = delegate.load()

    override suspend fun commit(
        expected: SessionCookieDurableSnapshot?,
        next: SessionCookieDurableSnapshot,
    ): Boolean {
        beforeCommit?.invoke(next)
        return delegate.commit(expected, next)
    }
}

private class EngineHarness(
    val guard: SessionScopeGuard,
    val targets: List<SessionNetworkTarget>,
    val transport: ScriptedTransport = ScriptedTransport(),
    val jar: SessionCookieJar = SessionCookieJar(guard.providerId),
    val ledger: SessionReconciliationLedger = SessionReconciliationLedger(guard.providerId),
    val privacyGate: SessionGlobalPrivacyGate = SessionGlobalPrivacyGate(),
    val governor: SessionConcurrencyGovernor = SessionConcurrencyGovernor(),
) {
    val authority = AtomicGuardAuthority(guard, privacyGate)
    val engine = SessionRequestEngine(
        providerId = guard.providerId,
        dispatchAuthority = authority,
        networkPolicy = SessionNetworkPolicy(guard.providerId, targets),
        cookieJar = jar,
        governor = governor,
        transport = transport,
        reconciliationLedger = ledger,
    )

    fun readOperation(
        url: String = "https://api.example.test/v1/data",
        method: SessionHttpMethod = SessionHttpMethod.GET,
        allowAuthRecoveryForReadOnlyPost: Boolean = false,
    ) = SessionReadOperation(
        sessionTestReadContract(guard, url, method, allowAuthRecoveryForReadOnlyPost),
    )

    fun writeOperation(
        operationId: String = "op-1",
        url: String = "https://api.example.test/v1/data",
    ) = SessionWriteOperation(
        sessionTestWriteContract(guard, url = url, method = SessionHttpMethod.POST),
        operationId = operationId,
        resourceIds = listOf("resource-1"),
    )
}

private fun testTargets(provider: SessionProviderId): List<SessionNetworkTarget> = listOf(
    sessionTestTarget(
        provider,
        serviceId = "same-service",
        host = "api.example.test",
        port = 443,
        pathPrefix = "/v1",
        methods = setOf(SessionHttpMethod.GET, SessionHttpMethod.HEAD, SessionHttpMethod.POST),
    ),
)

private fun testResponse(status: Int): SessionTransportOutcome =
    SessionTransportOutcome.Response(SessionHttpResponse(status, emptyList(), ByteArray(0)))

private suspend fun awaitGovernorState(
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

class SessionSecondReviewRemediationTest {
    @Test
    fun atomicAdmissionBlocksPrivacyTransitionUntilTicketAndLedgerReservationCompletes() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)
        val cookieStore = GatedCookieStore(TestDurableStateStore())
        val jar = SessionCookieJar(provider, durableStore = cookieStore)
        assertTrue(jar.restore())
        val harness = EngineHarness(guard, testTargets(provider), jar = jar)
        val entered = CompletableDeferred<Unit>()
        val releaseAdmission = CompletableDeferred<Unit>()
        val privacyBlocked = CompletableDeferred<Unit>()
        cookieStore.beforeCommit = {
            entered.complete(Unit)
            releaseAdmission.await()
        }
        harness.transport.handler = {
            privacyBlocked.await()
            testResponse(200)
        }
        val operation = harness.writeOperation("atomic-privacy")
        val pending = async(Dispatchers.Default) {
            harness.engine.executeWrite(
                operation,
                materialize = {
                    SessionWriteAttempt(
                        guard,
                        sessionTestRequest(
                            providerId = provider,
                            method = SessionHttpMethod.POST,
                        ),
                    )
                },
                classifyResponse = { SessionWriteClassification.Confirmed },
            )
        }
        withTimeout(5_000L) { entered.await() }
        val blockJob = async(Dispatchers.Default) {
            harness.privacyGate.block()
            privacyBlocked.complete(Unit)
        }
        delay(50)
        // The privacy gate lock is held for the whole short admission
        // reservation; block() cannot linearize between guard check and ticket.
        assertFalse(blockJob.isCompleted)
        releaseAdmission.complete(Unit)
        withTimeout(5_000L) { blockJob.await() }
        val outcome = withTimeout(5_000L) { pending.await() }
        assertTrue(outcome is SessionWriteOutcome.Unknown)
        assertEquals(1, harness.transport.requests.size)
        assertEquals(1, harness.ledger.visibleFor(guard).size)
    }

    @Test
    fun atomicAdmissionSerializesGuardReplacementAndOldResultStaysUnknown() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)
        val cookieStore = GatedCookieStore(TestDurableStateStore())
        val jar = SessionCookieJar(provider, durableStore = cookieStore)
        assertTrue(jar.restore())
        val harness = EngineHarness(guard, testTargets(provider), jar = jar)
        val entered = CompletableDeferred<Unit>()
        val releaseAdmission = CompletableDeferred<Unit>()
        val guardReplaced = CompletableDeferred<Unit>()
        cookieStore.beforeCommit = {
            entered.complete(Unit)
            releaseAdmission.await()
        }
        harness.transport.handler = {
            guardReplaced.await()
            testResponse(200)
        }
        val pending = async(Dispatchers.Default) {
            harness.engine.executeWrite(
                harness.writeOperation("atomic-guard"),
                materialize = {
                    SessionWriteAttempt(
                        guard,
                        sessionTestRequest(providerId = provider, method = SessionHttpMethod.POST),
                    )
                },
                classifyResponse = { SessionWriteClassification.Confirmed },
            )
        }
        withTimeout(5_000L) { entered.await() }
        val newGuard = guard.copy(accountRevision = 2L)
        val replaceJob = async(Dispatchers.Default) {
            harness.authority.replace(newGuard)
            guardReplaced.complete(Unit)
        }
        delay(50)
        assertFalse(replaceJob.isCompleted)
        releaseAdmission.complete(Unit)
        withTimeout(5_000L) { replaceJob.await() }
        val outcome = withTimeout(5_000L) { pending.await() }
        assertTrue(outcome is SessionWriteOutcome.Unknown)
        assertEquals(1, harness.transport.requests.size)
        assertEquals(1, harness.ledger.visibleFor(newGuard).size)
    }

    @Test
    fun readContractFixMethodAndTargetDriftAndHardStatusPrecedence() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)
        assertFailsWith<IllegalArgumentException> {
            SessionReadOperation(
                SessionOperationContract(
                    key = guard.operationKey,
                    effect = SessionOperationEffect.READ_ONLY,
                    method = SessionHttpMethod.POST,
                    target = sessionTestUrl("https://api.example.test/v1/data"),
                    allowAuthRecoveryForReadOnlyPost = false,
                ),
            )
        }
        assertFailsWith<IllegalArgumentException> {
            sessionTestReadContract(guard, allowAuthRecoveryForReadOnlyPost = true)
        }

        val methodDrift = EngineHarness(guard, testTargets(provider))
        methodDrift.transport.handler = { _ -> testResponse(500) }
        val methodOutcome = methodDrift.engine.executeRead(
            operation = methodDrift.readOperation(),
            materialize = { attempt, _ ->
                if (attempt == 1) {
                    SessionReadAttempt(guard, sessionTestRequest(providerId = provider))
                } else {
                    SessionReadAttempt(
                        guard,
                        sessionTestRequest(providerId = provider, method = SessionHttpMethod.PUT),
                    )
                }
            },
        )
        assertEquals(
            SessionReadOutcome.Failed(SessionRequestFailureReason.OPERATION_SCOPE_MISMATCH, attempts = 1),
            methodOutcome,
        )
        assertEquals(1, methodDrift.transport.requests.size)

        val targetDrift = EngineHarness(guard, testTargets(provider))
        targetDrift.transport.handler = { _ -> testResponse(500) }
        val targetOutcome = targetDrift.engine.executeRead(
            operation = targetDrift.readOperation(),
            materialize = { attempt, _ ->
                if (attempt == 1) {
                    SessionReadAttempt(guard, sessionTestRequest(providerId = provider))
                } else {
                    SessionReadAttempt(
                        guard,
                        sessionTestRequest(
                            providerId = provider,
                            url = "https://api.example.test/v1/other",
                        ),
                    )
                }
            },
        )
        assertEquals(
            SessionReadOutcome.Failed(SessionRequestFailureReason.OPERATION_SCOPE_MISMATCH, attempts = 1),
            targetOutcome,
        )
        assertEquals(1, targetDrift.transport.requests.size)

        for (status in listOf(401, 403, 302, 500)) {
            val harness = EngineHarness(guard, testTargets(provider))
            harness.transport.handler = { _ -> testResponse(status) }
            val outcome = harness.engine.executeWrite(
                operation = harness.writeOperation("hard-write-$status"),
                materialize = {
                    SessionWriteAttempt(
                        guard,
                        sessionTestRequest(providerId = provider, method = SessionHttpMethod.POST),
                    )
                },
                classifyResponse = { SessionWriteClassification.Confirmed },
            )
            assertTrue(outcome is SessionWriteOutcome.Unknown, "status=$status must stay Unknown")
            assertEquals(1, harness.transport.requests.size)
            assertEquals(1, harness.ledger.visibleFor(guard).size)
        }

        val readHard = EngineHarness(guard, testTargets(provider))
        readHard.transport.handler = { _ -> testResponse(500) }
        val readOutcome = readHard.engine.executeRead(
            operation = readHard.readOperation(),
            materialize = { _, _ -> SessionReadAttempt(guard, sessionTestRequest(providerId = provider)) },
            classifyResponse = { SessionReadClassification.Success },
        )
        assertEquals(
            SessionReadOutcome.Failed(SessionRequestFailureReason.HTTP_ERROR, attempts = 2),
            readOutcome,
        )
        assertEquals(2, readHard.transport.requests.size)

        val redirectRead = EngineHarness(guard, testTargets(provider))
        redirectRead.transport.handler = { _ -> testResponse(302) }
        val redirectOutcome = redirectRead.engine.executeRead(
            operation = redirectRead.readOperation(),
            materialize = { _, _ -> SessionReadAttempt(guard, sessionTestRequest(providerId = provider)) },
            classifyResponse = { SessionReadClassification.Success },
        )
        assertEquals(
            SessionReadOutcome.Failed(SessionRequestFailureReason.REDIRECT_REJECTED, attempts = 1),
            redirectOutcome,
        )
    }

    @Test
    fun readRetryCannotLowerAccountRevision() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider, accountRevision = 2L)
        val harness = EngineHarness(guard, testTargets(provider))
        harness.transport.handler = { _ -> testResponse(500) }
        val outcome = harness.engine.executeRead(
            operation = harness.readOperation(),
            materialize = { attempt, _ ->
                if (attempt == 1) {
                    SessionReadAttempt(guard, sessionTestRequest(providerId = provider))
                } else {
                    val rolledBack = guard.copy(accountRevision = 1L)
                    harness.authority.replace(rolledBack)
                    SessionReadAttempt(rolledBack, sessionTestRequest(providerId = provider))
                }
            },
        )
        assertEquals(
            SessionReadOutcome.Failed(SessionRequestFailureReason.GUARD_NOT_CURRENT, attempts = 1),
            outcome,
        )
        assertEquals(1, harness.transport.requests.size)
    }

    @Test
    fun cookieWritesVerifyRequestOriginPathSecureRootParentAndClearReplay() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)
        val request = sessionTestRequest(providerId = provider)
        val jar = SessionCookieJar(provider, rootCookieDomains = setOf("ids.chd.edu.cn"))

        val wrongHost = SessionSetCookieEvent(
            SessionCookieIdentity("other.example.test", true, "/", "sid"),
            value = "wrong",
            secure = true,
        )
        assertEquals(
            SessionCookieCommitResult.Rejected(SessionCookieRejectReason.INVALID_COOKIE),
            jar.commit(jar.issueDispatchTicket(guard, request), guard, listOf(wrongHost), 100L),
        )
        val wrongPath = SessionSetCookieEvent(
            SessionCookieIdentity("api.example.test", true, "/v2", "sid"),
            value = "wrong",
            secure = true,
        )
        assertEquals(
            SessionCookieCommitResult.Rejected(SessionCookieRejectReason.INVALID_COOKIE),
            jar.commit(jar.issueDispatchTicket(guard, request), guard, listOf(wrongPath), 100L),
        )
        val insecureRequest = sessionTestRequest(
            providerId = provider,
            url = "http://api.example.test/v1/data",
        )
        val secureOnHttp = SessionSetCookieEvent(
            SessionCookieIdentity("api.example.test", true, "/", "sid"),
            value = "wrong",
            secure = true,
        )
        assertEquals(
            SessionCookieCommitResult.Rejected(SessionCookieRejectReason.INVALID_COOKIE),
            jar.commit(jar.issueDispatchTicket(guard, insecureRequest), guard, listOf(secureOnHttp), 100L),
        )
        assertNull(jar.cookieHeaderFor(guard, request, 100L))

        val rootRequest = sessionTestRequest(
            providerId = provider,
            url = "https://ids.chd.edu.cn/v1/data",
        )
        val rootParent = SessionSetCookieEvent(
            SessionCookieIdentity("chd.edu.cn", hostOnly = false, path = "/", name = "sid"),
            value = "parent",
            secure = true,
        )
        assertEquals(
            SessionCookieCommitResult.Rejected(SessionCookieRejectReason.ROOT_COOKIE_REQUIRES_ROOT_REFRESH),
            jar.commit(jar.issueDispatchTicket(guard, rootRequest), guard, listOf(rootParent), 100L),
        )
        assertNull(jar.cookieHeaderFor(guard, rootRequest, 100L))

        val valid = SessionSetCookieEvent(
            SessionCookieIdentity("api.example.test", true, "/", "sid"),
            value = "valid",
            secure = true,
        )
        val ticket = jar.issueDispatchTicket(guard, request)
        assertTrue(jar.commit(ticket, guard, listOf(valid), 100L) is SessionCookieCommitResult.Applied)
        assertEquals("sid=valid", jar.cookieHeaderFor(guard, request, 100L))
        val staleTicket = jar.issueDispatchTicket(guard, request)
        assertTrue(jar.clearIdentity(guard.identityScope))
        assertEquals(
            SessionCookieCommitResult.Rejected(SessionCookieRejectReason.INVALID_TICKET),
            jar.commit(staleTicket, guard, listOf(valid.copy(value = "revive")), 100L),
        )
        assertNull(jar.cookieHeaderFor(guard, request, 100L))
        val newerTicket = jar.issueDispatchTicket(guard, request)
        assertTrue(newerTicket.dispatchSeq > staleTicket.dispatchSeq)
        assertTrue(jar.commit(newerTicket, guard, listOf(valid), 100L) is SessionCookieCommitResult.Applied)
        assertEquals("sid=valid", jar.cookieHeaderFor(guard, request, 100L))

        val otherServiceRequest = sessionTestRequest(providerId = provider, serviceId = "svc-b")
        assertNull(jar.cookieHeaderFor(guard, otherServiceRequest, 100L))
        assertFailsWith<IllegalArgumentException> {
            SessionCookieHeaderMaterializer(jar).materialize(guard, otherServiceRequest, 100L)
        }
        assertFailsWith<IllegalArgumentException> {
            jar.issueDispatchTicket(guard, otherServiceRequest)
        }
        Unit
    }

    @Test
    fun authFlightNonLastCancelKeepsPhysicalAndLastCancelOrTimeoutReleasesAuthSlot() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)
        val authority = AtomicGuardAuthority(guard)
        val governor = SessionConcurrencyGovernor()
        val scope = guard.permitScope
        val registry = SessionAuthFlightRegistry(provider, authority, governor)
        try {
            val entered = CompletableDeferred<Unit>()
            val gate = CompletableDeferred<Unit>()
            var executions = 0
            val first = async(Dispatchers.Default) {
                registry.join(guard, "detached-exchange", "first") {
                    executions += 1
                    entered.complete(Unit)
                    gate.await()
                    "secret-token"
                }
            }
            withTimeout(5_000L) { entered.await() }
            val second = async(Dispatchers.Default) {
                registry.join(guard, "detached-exchange", "second") { error("second waiter must reuse flight") }
            }
            delay(30)
            first.cancelAndJoin()
            delay(30)
            assertFalse(second.isCompleted)
            assertEquals(1, executions)
            awaitGovernorState(governor, scope) { it.authActive == 1 }
            gate.complete(Unit)
            val result = withTimeout(5_000L) { second.await() }
            assertTrue(result is SessionAuthFlightResult.Success)
            assertEquals("secret-token", result.value)
            assertEquals(1, executions)
            awaitGovernorState(governor, scope) { it.authActive == 0 }

            val enteredLast = CompletableDeferred<Unit>()
            val last = async(Dispatchers.Default) {
                registry.join(guard, "last-cancel", "last") {
                    enteredLast.complete(Unit)
                    awaitCancellation()
                }
            }
            withTimeout(5_000L) { enteredLast.await() }
            awaitGovernorState(governor, scope) { it.authActive == 1 }
            assertTrue(registry.cancelWaiter(guard, "last-cancel", "last"))
            val cancelledResult = withTimeout(5_000L) { last.await() }
            assertTrue(cancelledResult is SessionAuthFlightResult.Failed)
            assertEquals(SessionAuthFlightFailureReason.CANCELLED, cancelledResult.reason)
            awaitGovernorState(governor, scope) { it.authActive == 0 }

            val enteredStale = CompletableDeferred<Unit>()
            val staleGate = CompletableDeferred<Unit>()
            val staleFlight = async(Dispatchers.Default) {
                registry.join(guard, "stale-guard", "stale") {
                    enteredStale.complete(Unit)
                    staleGate.await()
                    "must-not-publish"
                }
            }
            withTimeout(5_000L) { enteredStale.await() }
            authority.replace(guard.copy(accountRevision = 2L))
            staleGate.complete(Unit)
            val staleResult = withTimeout(5_000L) { staleFlight.await() }
            assertTrue(staleResult is SessionAuthFlightResult.Failed)
            assertEquals(SessionAuthFlightFailureReason.GUARD_NOT_CURRENT, staleResult.reason)
            assertNull(staleResult.value)
            awaitGovernorState(governor, scope) { it.authActive == 0 }
        } finally {
            registry.invalidateAll()
            registry.close()
        }

        val timeoutRegistry = SessionAuthFlightRegistry(
            provider,
            authority = AtomicGuardAuthority(guard.copy(accountRevision = 2L)),
            governor = governor,
            maxFlightDurationMs = 200L,
        )
        try {
            val timeoutResult = withTimeout(5_000L) {
                timeoutRegistry.join(guard.copy(accountRevision = 2L), "timeout", "timeout-waiter") {
                    delay(60_000L)
                    "never"
                }
            }
            assertTrue(timeoutResult is SessionAuthFlightResult.Failed)
            assertEquals(SessionAuthFlightFailureReason.TIMEOUT, timeoutResult.reason)
            awaitGovernorState(governor, scope) { it.authActive == 0 }
        } finally {
            timeoutRegistry.close()
        }
    }

    @Test
    fun governorCancellationCleanupCompletesWhileCountsSerializationIsSuspended() = runBlocking {
        val scope = sessionTestGuard(sessionTestProvider("synthetic-a")).permitScope
        val hookGate = CompletableDeferred<Unit>()
        var suspendCountsMutation = false
        val governor = SessionConcurrencyGovernor(
            beforeCountsMutation = { if (suspendCountsMutation) hookGate.await() },
        )
        val holderGates = List(4) { CompletableDeferred<Unit>() }
        val holderStarted = List(4) { CompletableDeferred<Unit>() }
        val holders = holderGates.mapIndexed { index, gate ->
            async(Dispatchers.Default) {
                governor.withBusinessPermit(scope) {
                    holderStarted[index].complete(Unit)
                    gate.await()
                }
            }
        }
        for (started in holderStarted) withTimeout(5_000L) { started.await() }
        awaitGovernorState(governor, scope) { it.businessActive == 4 && it.businessWaiting == 0 }

        val waiter = async(Dispatchers.Default) {
            governor.withBusinessPermit(scope) { error("cancelled waiter must not acquire") }
        }
        awaitGovernorState(governor, scope) { it.businessWaiting == 1 }
        suspendCountsMutation = true
        waiter.cancel()
        delay(50)
        assertFalse(waiter.isCompleted)
        awaitGovernorState(governor, scope) { it.businessActive == 4 && it.businessWaiting == 1 }
        hookGate.complete(Unit)
        withTimeout(5_000L) { waiter.join() }
        awaitGovernorState(governor, scope) { it.businessActive == 4 && it.businessWaiting == 0 }
        suspendCountsMutation = false
        for (gate in holderGates) gate.complete(Unit)
        for (holder in holders) withTimeout(5_000L) { holder.await() }
        awaitGovernorState(governor, scope) {
            it.businessActive == 0 && it.businessWaiting == 0 && it.authActive == 0 && it.authWaiting == 0
        }
        // All four permits are reusable after the cancelled cleanup.
        for (i in 0 until 4) {
            governor.withBusinessPermit(scope) { /* free */ }
        }
    }

    @Test
    fun authFlightInvalidateAllCancelsPhysicalWaiterAndReleasesAuthPermit() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)
        val authority = AtomicGuardAuthority(guard)
        val governor = SessionConcurrencyGovernor()
        val registry = SessionAuthFlightRegistry(provider, authority, governor)
        val entered = CompletableDeferred<Unit>()
        try {
            val waiter = async(Dispatchers.Default) {
                registry.join(guard, "engine-detach", "waiter-detach") {
                    entered.complete(Unit)
                    awaitCancellation()
                }
            }
            withTimeout(5_000L) { entered.await() }
            awaitGovernorState(governor, guard.permitScope) { it.authActive == 1 }
            assertEquals(1, registry.invalidateAll())
            val result = withTimeout(5_000L) { waiter.await() }
            assertTrue(result is SessionAuthFlightResult.Failed)
            assertEquals(SessionAuthFlightFailureReason.CANCELLED, result.reason)
            assertNull(result.value)
            awaitGovernorState(governor, guard.permitScope) { it.authActive == 0 }
        } finally {
            registry.close()
        }
    }

    @Test
    fun durableCookieSnapshotRestoresTombstoneWatermarkAndFailsClosedOnStoreFailure() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)
        val request = sessionTestRequest(providerId = provider)
        val store = TestDurableStateStore<SessionCookieDurableSnapshot>()
        val jar1 = SessionCookieJar(provider, durableStore = store)
        assertTrue(jar1.restore())
        val set = SessionSetCookieEvent(
            SessionCookieIdentity("api.example.test", true, "/", "sid"),
            value = "old",
            secure = true,
        )
        val delete = set.copy(value = "", delete = true)
        assertTrue(
            jar1.commit(jar1.issueDispatchTicket(guard, request), guard, listOf(set), 100L)
                is SessionCookieCommitResult.Applied,
        )
        assertEquals("sid=old", jar1.cookieHeaderFor(guard, request, 100L))
        assertTrue(
            jar1.commit(jar1.issueDispatchTicket(guard, request), guard, listOf(delete), 100L)
                is SessionCookieCommitResult.Applied,
        )
        assertNull(jar1.cookieHeaderFor(guard, request, 100L))
        val staleTicket = jar1.issueDispatchTicket(guard, request)
        val highestIssued = staleTicket.dispatchSeq

        val jar2 = SessionCookieJar(provider, durableStore = store)
        assertTrue(jar2.restore())
        assertNull(jar2.cookieHeaderFor(guard, request, 100L))
        assertEquals(
            SessionCookieCommitResult.Rejected(SessionCookieRejectReason.INVALID_TICKET),
            jar2.commit(staleTicket, guard, listOf(set.copy(value = "revive")), 100L),
        )
        assertNull(jar2.cookieHeaderFor(guard, request, 100L))
        val freshTicket = jar2.issueDispatchTicket(guard, request)
        assertTrue(freshTicket.dispatchSeq > highestIssued)
        assertTrue(
            jar2.commit(freshTicket, guard, listOf(set.copy(value = "fresh")), 100L)
                is SessionCookieCommitResult.Applied,
        )
        assertEquals("sid=fresh", jar2.cookieHeaderFor(guard, request, 100L))

        val failedDeleteTicket = jar2.issueDispatchTicket(guard, request)
        store.failNextCommit = true
        assertFailsWith<SessionDurableStateException> {
            jar2.commit(failedDeleteTicket, guard, listOf(delete), 100L)
        }
        assertEquals("sid=fresh", jar2.cookieHeaderFor(guard, request, 100L))
        val jar3 = SessionCookieJar(provider, durableStore = store)
        assertTrue(jar3.restore())
        assertEquals("sid=fresh", jar3.cookieHeaderFor(guard, request, 100L))

        store.failNextCommit = true
        assertFalse(jar3.clearIdentity(guard.identityScope))
        assertEquals("sid=fresh", jar3.cookieHeaderFor(guard, request, 100L))
        val jar4 = SessionCookieJar(provider, durableStore = store)
        assertTrue(jar4.restore())
        assertEquals("sid=fresh", jar4.cookieHeaderFor(guard, request, 100L))

        val badStore = TestDurableStateStore<SessionCookieDurableSnapshot>()
        badStore.failLoad = true
        val unopened = SessionCookieJar(provider, durableStore = badStore)
        assertFalse(unopened.restore())
        assertNull(unopened.cookieHeaderFor(guard, request, 100L))
        assertFailsWith<SessionDurableStateException> {
            unopened.issueDispatchTicket(guard, request)
        }
        Unit
    }

    @Test
    fun durableReconciliationRestoresUnknownWithScopeRulesAndPersistenceFailurePreventsSend() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)
        val store = TestDurableStateStore<SessionReconciliationSnapshot>()
        val ledger1 = SessionReconciliationLedger(provider, store)
        assertTrue(ledger1.restore())
        val operation = SessionWriteOperation(
            sessionTestWriteContract(guard),
            "op-1",
            listOf("resource-1"),
        )
        val record = ledger1.beginDispatch(guard, operation, 100L)
        val ledger2 = SessionReconciliationLedger(provider, store)
        assertTrue(ledger2.restore())
        val refreshed = guard.copy(accountRevision = 2L)
        assertEquals(listOf(record), ledger2.visibleFor(refreshed))
        assertTrue(ledger2.visibleFor(guard.copy(identityEpoch = "epoch-2")).isEmpty())
        assertTrue(ledger2.visibleFor(guard.copy(privacyEpoch = 1L)).isEmpty())
        val second = ledger2.beginDispatch(guard, SessionWriteOperation(sessionTestWriteContract(guard), "op-2"), 101L)
        assertTrue(second.recordId != record.recordId)
        assertTrue(ledger2.retainIdentity(guard.copy(identityEpoch = "epoch-2").identityScope))
        assertTrue(ledger2.visibleFor(guard).isEmpty())
        val ledger3 = SessionReconciliationLedger(provider, store)
        assertTrue(ledger3.restore())
        assertTrue(ledger3.visibleFor(guard).isEmpty())

        val persistStore = TestDurableStateStore<SessionReconciliationSnapshot>()
        val persistLedger = SessionReconciliationLedger(provider, persistStore)
        assertTrue(persistLedger.restore())
        persistStore.failNextCommit = true
        val transport = ScriptedTransport()
        val authority = AtomicGuardAuthority(guard)
        val governor = SessionConcurrencyGovernor()
        val jar = SessionCookieJar(provider)
        val engine = SessionRequestEngine(
            providerId = provider,
            dispatchAuthority = authority,
            networkPolicy = SessionNetworkPolicy(provider, testTargets(provider)),
            cookieJar = jar,
            governor = governor,
            transport = transport,
            reconciliationLedger = persistLedger,
        )
        val outcome = engine.executeWrite(
            operation = SessionWriteOperation(sessionTestWriteContract(guard), "op-persist"),
            materialize = {
                SessionWriteAttempt(
                    guard,
                    sessionTestRequest(providerId = provider, method = SessionHttpMethod.POST),
                )
            },
            classifyResponse = { SessionWriteClassification.Confirmed },
        )
        assertEquals(
            SessionWriteOutcome.Rejected(SessionRequestFailureReason.PERSISTENCE_FAILED),
            outcome,
        )
        assertTrue(transport.requests.isEmpty())
        assertTrue(persistLedger.visibleFor(guard).isEmpty())
        assertEquals(0, persistStore.commitCount)

        val unknownStore = TestDurableStateStore<SessionReconciliationSnapshot>()
        val unknownLedger = SessionReconciliationLedger(provider, unknownStore)
        assertTrue(unknownLedger.restore())
        val unknownTransport = ScriptedTransport().apply {
            handler = { SessionTransportOutcome.Failure(SessionTransportFailureKind.TIMEOUT, false) }
        }
        val unknownEngine = SessionRequestEngine(
            providerId = provider,
            dispatchAuthority = AtomicGuardAuthority(guard),
            networkPolicy = SessionNetworkPolicy(provider, testTargets(provider)),
            cookieJar = SessionCookieJar(provider),
            governor = SessionConcurrencyGovernor(),
            transport = unknownTransport,
            reconciliationLedger = unknownLedger,
        )
        val unknown = unknownEngine.executeWrite(
            operation = SessionWriteOperation(sessionTestWriteContract(guard), "op-timeout"),
            materialize = {
                SessionWriteAttempt(
                    guard,
                    sessionTestRequest(providerId = provider, method = SessionHttpMethod.POST),
                )
            },
        )
        assertTrue(unknown is SessionWriteOutcome.Unknown)
        assertEquals(1, unknownTransport.requests.size)
        val restarted = SessionReconciliationLedger(provider, unknownStore)
        assertTrue(restarted.restore())
        assertEquals(1, restarted.visibleFor(refreshed).size)
        assertTrue(restarted.visibleFor(guard.copy(identityEpoch = "epoch-2")).isEmpty())
        assertTrue(restarted.visibleFor(guard.copy(privacyEpoch = 1L)).isEmpty())
    }

    @Test
    fun policyFailClosedForPlaintextCredentialHopDowngradeAndRedactedDiagnostics() {
        val provider = sessionTestProvider("synthetic-a")
        val service = "legacy-synthetic"
        val legacy = sessionTestTarget(
            provider,
            serviceId = service,
            scheme = "http",
            host = "legacy.example.test",
            port = 80,
            pathPrefix = "/legacy",
            methods = setOf(SessionHttpMethod.GET),
        )
        val exception = SessionNetworkException(
            id = "synthetic-http",
            providerId = provider,
            serviceId = service,
            scheme = "http",
            host = "legacy.example.test",
            port = 80,
            pathPrefix = "/",
            approvedByHost = true,
            expiresAtEpochMs = 10_000L,
        )
        val policy = SessionNetworkPolicy(
            providerId = provider,
            targets = listOf(legacy),
            exceptions = listOf(exception),
            nowMs = { 0L },
        )
        val httpRequest = SessionHttpRequest(
            providerId = provider,
            serviceId = service,
            scopeKey = "/",
            method = SessionHttpMethod.GET,
            url = sessionTestUrl("http://legacy.example.test/legacy/data"),
            headers = listOf(SessionHttpHeader("Cookie", "sid=secret")),
        )
        assertEquals(
            SessionNetworkDecision.Rejected(SessionNetworkRejectReason.PLAINTEXT_CREDENTIALS_FORBIDDEN),
            policy.evaluateRequest(httpRequest),
        )
        val secretUrl = sessionTestUrl("https://api.example.test/v1/data?token=super-secret")
        assertFalse(secretUrl.toString().contains("super-secret"))
        val derived = SessionHttpHeader("X-Service-Token", "derived-secret")
        assertFalse(derived.toString().contains("derived-secret"))
        val secretRequest = sessionTestRequest(
            providerId = provider,
            url = secretUrl.toUriString(),
            headers = listOf(derived),
        )
        assertFalse(secretRequest.toString().contains("super-secret"))
        assertFalse(secretRequest.toString().contains("derived-secret"))

        val https = sessionTestTarget(
            provider,
            serviceId = service,
            scheme = "https",
            host = "secure.example.test",
            port = 443,
            pathPrefix = "/",
            methods = setOf(SessionHttpMethod.GET),
        )
        val downgradePolicy = SessionNetworkPolicy(
            providerId = provider,
            targets = listOf(https, legacy),
            exceptions = listOf(exception),
            hops = listOf(
                SessionNetworkHop(
                    id = "synthetic-downgrade-edge",
                    providerId = provider,
                    serviceId = service,
                    from = sessionTestUrl("https://secure.example.test/").origin,
                    fromPathPrefix = "/",
                    to = sessionTestUrl("http://legacy.example.test/legacy/data").origin,
                    toPathPrefix = "/legacy",
                ),
            ),
            nowMs = { 0L },
        )
        assertEquals(
            SessionNetworkDecision.Rejected(SessionNetworkRejectReason.HTTPS_REQUIRED),
            downgradePolicy.evaluateExplicitHop(
                sessionTestUrl("https://secure.example.test/"),
                sessionTestUrl("http://legacy.example.test/legacy/data"),
                SessionHttpMethod.GET,
                service,
            ),
        )
        assertEquals(
            SessionNetworkDecision.Rejected(SessionNetworkRejectReason.PATH_REJECTED),
            policy.evaluate(
                sessionTestUrl("http://legacy.example.test/other/data"),
                SessionHttpMethod.GET,
                service,
            ),
        )
    }
}
