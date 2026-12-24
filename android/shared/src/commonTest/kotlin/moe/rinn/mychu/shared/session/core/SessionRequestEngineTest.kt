package moe.rinn.mychu.shared.session.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking

class SessionRequestEngineTest {
    private class Harness(
        val guard: SessionScopeGuard,
        val targets: List<SessionNetworkTarget>,
        val transport: ScriptedTransport = ScriptedTransport(),
        val nowMs: Long = 1_000L,
    ) {
        val privacyGate = SessionGlobalPrivacyGate()
        val authority = AtomicGuardAuthority(guard, privacyGate)
        val jar = SessionCookieJar(guard.providerId)
        val governor = SessionConcurrencyGovernor()
        val ledger = SessionReconciliationLedger(guard.providerId)
        val engine = SessionRequestEngine(
            providerId = guard.providerId,
            dispatchAuthority = authority,
            networkPolicy = SessionNetworkPolicy(guard.providerId, targets),
            cookieJar = jar,
            governor = governor,
            transport = transport,
            reconciliationLedger = ledger,
            nowMs = { nowMs },
        )

        fun readOperation(
            allowAuthRecoveryForReadOnlyPost: Boolean = false,
            url: String = "https://api.example.test/v1/data",
            method: SessionHttpMethod = if (allowAuthRecoveryForReadOnlyPost) {
                SessionHttpMethod.POST
            } else {
                SessionHttpMethod.GET
            },
        ) =
            SessionReadOperation(
                contract = sessionTestReadContract(
                    guard,
                    url = url,
                    method = method,
                    allowAuthRecoveryForReadOnlyPost = allowAuthRecoveryForReadOnlyPost,
                ),
            )

        fun writeOperation(
            operationId: String = "op-1",
            resourceIds: List<String> = listOf("resource-1"),
            url: String = "https://api.example.test/v1/data",
            method: SessionHttpMethod = SessionHttpMethod.POST,
        ) = SessionWriteOperation(
            contract = sessionTestWriteContract(guard, url = url, method = method),
            operationId = operationId,
            resourceIds = resourceIds,
        )
    }

    private fun defaultTargets(provider: SessionProviderId): List<SessionNetworkTarget> =
        listOf(
            sessionTestTarget(
                provider,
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

    private fun response(status: Int, body: String = ""): SessionTransportOutcome =
        SessionTransportOutcome.Response(
            SessionHttpResponse(status, emptyList(), body.encodeToByteArray()),
        )

    @Test
    fun readRetryRebuildsRequestAndAcceptsFreshRootRevisionGuard() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val firstGuard = sessionTestGuard(provider)
        val harness = Harness(firstGuard, defaultTargets(provider))
        val rebuilt = mutableListOf<SessionHttpRequest>()
        harness.transport.handler = { request ->
            if (harness.transport.requests.size == 1) response(500) else response(200, "ok")
        }
        val outcome = harness.engine.executeRead(
            operation = harness.readOperation(),
            materialize = { attemptNumber, _ ->
                if (attemptNumber == 1) {
                    val request = sessionTestRequest(
                        providerId = provider,
                        headers = listOf(SessionHttpHeader("X-Attempt", "1")),
                    )
                    rebuilt += request
                    SessionReadAttempt(firstGuard, request)
                } else {
                    val refreshedGuard = firstGuard.copy(accountRevision = 2L)
                    harness.authority.replace(refreshedGuard)
                    val request = sessionTestRequest(
                        providerId = provider,
                        headers = listOf(SessionHttpHeader("X-Attempt", "2")),
                    )
                    rebuilt += request
                    SessionReadAttempt(
                        guard = refreshedGuard,
                        request = request,
                        setCookieEvents = {
                            listOf(
                                SessionSetCookieEvent(
                                    identity = SessionCookieIdentity(
                                        domain = "api.example.test",
                                        hostOnly = true,
                                        path = "/",
                                        name = "sid",
                                    ),
                                    value = "after-retry",
                                    secure = true,
                                ),
                            )
                        },
                    )
                }
            },
        )
        val completed = outcome as SessionReadOutcome.Completed
        assertEquals(2, completed.attempts)
        assertEquals(200, completed.response.statusCode)
        assertEquals(2, harness.transport.requests.size)
        assertEquals(listOf("1", "2"), rebuilt.map { it.headers.single().value })
        assertEquals(rebuilt[0].url, rebuilt[1].url)
        assertEquals(2L, harness.authority.current().accountRevision)
        val refreshed = firstGuard.copy(accountRevision = 2L)
        assertEquals(
            "sid=after-retry",
            harness.jar.cookieHeaderFor(
                refreshed,
                sessionTestRequest(providerId = provider),
                harness.nowMs,
            ),
        )
    }

    @Test
    fun transientAndAuthRetriesShareTheSingleRetryBudget() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)
        val harness = Harness(guard, defaultTargets(provider))
        harness.transport.handler = { _ -> if (harness.transport.requests.size == 1) response(500) else response(401) }
        val outcome = harness.engine.executeRead(
            operation = harness.readOperation(),
            materialize = { _, _ ->
                SessionReadAttempt(
                    guard,
                    sessionTestRequest(providerId = provider),
                )
            },
        )
        assertEquals(
            SessionReadOutcome.Failed(SessionRequestFailureReason.AUTHENTICATION_REQUIRED, attempts = 2),
            outcome,
        )
        assertEquals(2, harness.transport.requests.size)

        // Auth failure is retryable once for a catalog-approved read-only POST.
        val postHarness = Harness(guard, defaultTargets(provider))
        postHarness.transport.handler = { _ ->
            if (postHarness.transport.requests.size == 1) response(401) else response(200, "ok")
        }
        val postOutcome = postHarness.engine.executeRead(
            operation = postHarness.readOperation(allowAuthRecoveryForReadOnlyPost = true),
            materialize = { _, _ ->
                SessionReadAttempt(
                    guard,
                    sessionTestRequest(
                        providerId = provider,
                        method = SessionHttpMethod.POST,
                        body = "read-only-form".encodeToByteArray(),
                    ),
                )
            },
        )
        assertEquals(2, (postOutcome as SessionReadOutcome.Completed).attempts)
        assertEquals(2, postHarness.transport.requests.size)
        assertTrue(postHarness.transport.requests.all { it.method == SessionHttpMethod.POST })
    }

    @Test
    fun retryStopsOnStaleGuardScopeChangeOrNetworkPolicyRejection() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)

        // A changed identity scope cannot inherit a retry from the old guard.
        val staleHarness = Harness(guard, defaultTargets(provider))
        staleHarness.transport.handler = { _ -> response(500) }
        val staleOutcome = staleHarness.engine.executeRead(
            operation = staleHarness.readOperation(),
            materialize = { attemptNumber, _ ->
                if (attemptNumber == 1) {
                    SessionReadAttempt(guard, sessionTestRequest(providerId = provider))
                } else {
                    val changed = guard.copy(routeGeneration = 1L)
                    staleHarness.authority.replace(changed)
                    SessionReadAttempt(changed, sessionTestRequest(providerId = provider))
                }
            },
        )
        assertEquals(
            SessionReadOutcome.Failed(SessionRequestFailureReason.GUARD_NOT_CURRENT, attempts = 1),
            staleOutcome,
        )
        assertEquals(1, staleHarness.transport.requests.size)

        // A guard that changed before the first dispatch produces no send.
        val beforeDispatch = Harness(guard, defaultTargets(provider))
        beforeDispatch.authority.replace(guard.copy(accountRevision = 2L))
        val noSend = beforeDispatch.engine.executeRead(
            operation = beforeDispatch.readOperation(),
            materialize = { _, _ ->
                SessionReadAttempt(guard, sessionTestRequest(providerId = provider))
            },
        )
        assertEquals(
            SessionReadOutcome.Failed(SessionRequestFailureReason.GUARD_NOT_CURRENT, attempts = 0),
            noSend,
        )
        assertTrue(beforeDispatch.transport.requests.isEmpty())

        val policyHarness = Harness(guard, defaultTargets(provider))
        val denied = policyHarness.engine.executeRead(
            operation = policyHarness.readOperation(url = "https://api.example.test/admin"),
            materialize = { _, _ ->
                SessionReadAttempt(
                    guard,
                    sessionTestRequest(providerId = provider, url = "https://api.example.test/admin"),
                )
            },
        )
        assertEquals(
            SessionReadOutcome.Failed(SessionRequestFailureReason.NETWORK_REJECTED, attempts = 0),
            denied,
        )
        assertTrue(policyHarness.transport.requests.isEmpty())
    }

    @Test
    fun writeDispatchesOnceAndUnknownRecordIsIsolatedByStableIdentityScope() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)
        val harness = Harness(guard, defaultTargets(provider))
        harness.transport.handler = { _ -> response(200, "accepted") }
        var materializeCalls = 0
        val writeRequest = sessionTestRequest(
            providerId = provider,
            method = SessionHttpMethod.POST,
            body = "single-dispatch".encodeToByteArray(),
        )
        val unknown = harness.engine.executeWrite(
            operation = harness.writeOperation(operationId = "write-unknown", resourceIds = listOf("res-1")),
            materialize = {
                materializeCalls += 1
                SessionWriteAttempt(guard, writeRequest)
            },
            classifyResponse = { SessionWriteClassification.Unknown },
        )
        assertTrue(unknown is SessionWriteOutcome.Unknown)
        assertEquals(1, materializeCalls)
        assertEquals(1, harness.transport.requests.size)
        assertEquals(SessionHttpMethod.POST, harness.transport.requests.single().method)
        val unknownRecordId = unknown.reconciliationRecordId
        assertNotNull(unknownRecordId)
        val visible = harness.ledger.visibleFor(guard)
        assertEquals(1, visible.size)
        assertEquals("write-unknown", visible.single().operationId)
        assertEquals(listOf("res-1"), visible.single().resourceIds)
        assertEquals(harness.nowMs, visible.single().sentAtEpochMs)
        assertFalse(visible.single().toString().contains("single-dispatch"))

        // Root refresh changes accountRevision only: same identity scope sees
        // the Unknown record. Identity/privacy changes hide it; retain removes
        // abandoned records for this provider without touching another provider.
        val rootRefreshed = guard.copy(accountRevision = 2L)
        assertEquals(1, harness.ledger.visibleFor(rootRefreshed).size)
        val changedIdentity = guard.copy(identityEpoch = "epoch-2")
        assertTrue(harness.ledger.visibleFor(changedIdentity).isEmpty())
        val changedPrivacy = guard.copy(privacyEpoch = 1L)
        assertTrue(harness.ledger.visibleFor(changedPrivacy).isEmpty())
        harness.ledger.retainIdentity(changedIdentity.identityScope)
        assertTrue(harness.ledger.visibleFor(guard).isEmpty())
        assertTrue(harness.ledger.visibleFor(rootRefreshed).isEmpty())

        // A second provider's ledger is independent even with identical IDs.
        val otherProvider = sessionTestProvider("synthetic-b")
        val otherGuard = sessionTestGuard(otherProvider)
        val otherHarness = Harness(otherGuard, defaultTargets(otherProvider))
        val otherRecord = otherHarness.ledger.beginDispatch(
            otherGuard,
            otherHarness.writeOperation(operationId = "write-unknown"),
            500L,
        )
        assertEquals(1, otherHarness.ledger.visibleFor(otherGuard).size)
        assertTrue(harness.ledger.visibleFor(guard).isEmpty())
        assertEquals(otherGuard.providerId, otherRecord.providerId)
    }

    @Test
    fun writeFailureMatrixNeverRetriesAndOnlyProvenNotSentBecomesRejected() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)

        val confirmedHarness = Harness(guard, defaultTargets(provider))
        confirmedHarness.transport.handler = { _ -> response(200) }
        val confirmed = confirmedHarness.engine.executeWrite(
            operation = confirmedHarness.writeOperation(),
            materialize = { SessionWriteAttempt(guard, sessionTestRequest(providerId = provider, method = SessionHttpMethod.POST)) },
            classifyResponse = { SessionWriteClassification.Confirmed },
        )
        assertTrue(confirmed is SessionWriteOutcome.Confirmed)
        assertEquals(1, confirmedHarness.transport.requests.size)
        assertTrue(confirmedHarness.ledger.visibleFor(guard).isEmpty())

        val rejectedHarness = Harness(guard, defaultTargets(provider))
        rejectedHarness.transport.handler = { _ -> response(409) }
        val protocolRejected = rejectedHarness.engine.executeWrite(
            operation = rejectedHarness.writeOperation(),
            materialize = { SessionWriteAttempt(guard, sessionTestRequest(providerId = provider, method = SessionHttpMethod.POST)) },
            classifyResponse = { SessionWriteClassification.Rejected },
        )
        assertTrue(protocolRejected is SessionWriteOutcome.Rejected)
        assertEquals(SessionRequestFailureReason.PROTOCOL_REJECTED, protocolRejected.reason)
        assertEquals(409, protocolRejected.response?.statusCode)
        assertTrue(rejectedHarness.ledger.visibleFor(guard).isEmpty())

        val timeoutHarness = Harness(guard, defaultTargets(provider))
        timeoutHarness.transport.handler = { _ ->
            SessionTransportOutcome.Failure(SessionTransportFailureKind.TIMEOUT, definitelyNotSent = false)
        }
        val timeout = timeoutHarness.engine.executeWrite(
            operation = timeoutHarness.writeOperation(),
            materialize = { SessionWriteAttempt(guard, sessionTestRequest(providerId = provider, method = SessionHttpMethod.POST)) },
        )
        assertTrue(timeout is SessionWriteOutcome.Unknown)
        assertEquals(1, timeoutHarness.transport.requests.size)
        assertEquals(1, timeoutHarness.ledger.visibleFor(guard).size)

        // A server 401 or 3xx after dispatch is still ambiguous and must not
        // become Rejected or be retried; the default classifier is Unknown.
        for (status in listOf(401, 302)) {
            val ambiguousHarness = Harness(guard, defaultTargets(provider))
            ambiguousHarness.transport.handler = { _ -> response(status) }
            val ambiguous = ambiguousHarness.engine.executeWrite(
                operation = ambiguousHarness.writeOperation(),
                materialize = { SessionWriteAttempt(guard, sessionTestRequest(providerId = provider, method = SessionHttpMethod.POST)) },
            )
            assertTrue(ambiguous is SessionWriteOutcome.Unknown)
            assertEquals(1, ambiguousHarness.transport.requests.size)
            assertEquals(1, ambiguousHarness.ledger.visibleFor(guard).size)
        }

        val networkHarness = Harness(guard, defaultTargets(provider))
        val networkRejected = networkHarness.engine.executeWrite(
            operation = networkHarness.writeOperation(url = "https://api.example.test/admin"),
            materialize = {
                SessionWriteAttempt(
                    guard,
                    sessionTestRequest(providerId = provider, url = "https://api.example.test/admin", method = SessionHttpMethod.POST),
                )
            },
        )
        assertEquals(
            SessionWriteOutcome.Rejected(SessionRequestFailureReason.NETWORK_REJECTED),
            networkRejected,
        )
        assertTrue(networkHarness.transport.requests.isEmpty())
        assertTrue(networkHarness.ledger.visibleFor(guard).isEmpty())

        val tlsHarness = Harness(guard, defaultTargets(provider))
        tlsHarness.transport.handler = { _ ->
            SessionTransportOutcome.Failure(SessionTransportFailureKind.TLS_REJECTED, definitelyNotSent = true)
        }
        val tls = tlsHarness.engine.executeWrite(
            operation = tlsHarness.writeOperation(),
            materialize = { SessionWriteAttempt(guard, sessionTestRequest(providerId = provider, method = SessionHttpMethod.POST)) },
        )
        assertTrue(tls is SessionWriteOutcome.Rejected)
        assertEquals(SessionRequestFailureReason.TRANSPORT_TLS_REJECTED, tls.reason)
        assertEquals(1, tlsHarness.transport.requests.size)
        assertTrue(tlsHarness.ledger.visibleFor(guard).isEmpty())

        val cancelHarness = Harness(guard, defaultTargets(provider))
        cancelHarness.transport.handler = { throw CancellationException("synthetic cancel after dispatch") }
        val cancelOutcome = try {
            cancelHarness.engine.executeWrite(
                operation = cancelHarness.writeOperation(),
                materialize = { SessionWriteAttempt(guard, sessionTestRequest(providerId = provider, method = SessionHttpMethod.POST)) },
            )
            error("expected cancellation")
        } catch (_: CancellationException) {
            null
        }
        assertEquals(null, cancelOutcome)
        assertEquals(1, cancelHarness.transport.requests.size)
        assertEquals(1, cancelHarness.ledger.visibleFor(guard).size)
    }

    @Test
    fun guardOrPrivacyChangeDuringWriteCannotTurnIntoConfirmed() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)
        val harness = Harness(guard, defaultTargets(provider))
        val newGuard = guard.copy(accountRevision = 2L)
        harness.transport.handler = { _ ->
            harness.authority.replace(newGuard)
            response(200)
        }
        val outcome = harness.engine.executeWrite(
            operation = harness.writeOperation(operationId = "write-race"),
            materialize = { SessionWriteAttempt(guard, sessionTestRequest(providerId = provider, method = SessionHttpMethod.POST)) },
            classifyResponse = { SessionWriteClassification.Confirmed },
        )
        assertTrue(outcome is SessionWriteOutcome.Unknown)
        assertEquals(1, harness.transport.requests.size)
        assertEquals(1, harness.ledger.visibleFor(newGuard).size)
        assertEquals(1, harness.ledger.visibleFor(guard).size)

        val blockedHarness = Harness(guard, defaultTargets(provider))
        blockedHarness.privacyGate.block()
        var materialized = false
        val read = blockedHarness.engine.executeRead(
            operation = blockedHarness.readOperation(),
            materialize = { _, _ ->
                materialized = true
                SessionReadAttempt(guard, sessionTestRequest(providerId = provider))
            },
        )
        assertEquals(
            SessionReadOutcome.Failed(SessionRequestFailureReason.PRIVACY_BLOCKED, attempts = 0),
            read,
        )
        val write = blockedHarness.engine.executeWrite(
            operation = blockedHarness.writeOperation(),
            materialize = {
                materialized = true
                SessionWriteAttempt(guard, sessionTestRequest(providerId = provider, method = SessionHttpMethod.POST))
            },
        )
        assertEquals(SessionWriteOutcome.Rejected(SessionRequestFailureReason.PRIVACY_BLOCKED), write)
        assertFalse(materialized)
        assertTrue(blockedHarness.transport.requests.isEmpty())
        assertTrue(blockedHarness.ledger.visibleFor(guard).isEmpty())
    }
}
