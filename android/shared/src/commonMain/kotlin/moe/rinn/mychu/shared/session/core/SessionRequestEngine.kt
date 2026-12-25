package moe.rinn.mychu.shared.session.core

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

internal enum class SessionRequestFailureReason {
    PRIVACY_BLOCKED,
    GUARD_NOT_CURRENT,
    OPERATION_SCOPE_MISMATCH,
    INVALID_ATTEMPT,
    NETWORK_REJECTED,
    TRANSPORT_TLS_REJECTED,
    TRANSPORT_CONNECTION,
    TRANSPORT_TIMEOUT,
    TRANSPORT_UNAVAILABLE,
    RESPONSE_TOO_LARGE,
    REDIRECT_REJECTED,
    COOKIE_COMMIT_REJECTED,
    HTTP_ERROR,
    AUTHENTICATION_REQUIRED,
    PROTOCOL_REJECTED,
    UNKNOWN,
    PERSISTENCE_FAILED,
    WAITER_NOT_LIVE,
    RESPONSE_CLASSIFICATION_FAILED,
}

internal sealed interface SessionReadClassification {
    data object Success : SessionReadClassification
    data object RetryableTransient : SessionReadClassification
    data object AuthenticationRequired : SessionReadClassification
    data class Fatal(val reason: SessionRequestFailureReason) : SessionReadClassification
}

internal sealed interface SessionWriteClassification {
    data object Confirmed : SessionWriteClassification
    data object Rejected : SessionWriteClassification
    data object Unknown : SessionWriteClassification
}

internal data class SessionReadOperation(
    val contract: SessionOperationContract,
    val serializationKey: String? = null,
) {
    init {
        require(contract.effect == SessionOperationEffect.READ_ONLY)
    }

    val key: SessionOperationKey get() = contract.key
}

internal data class SessionWriteOperation(
    val contract: SessionOperationContract,
    val operationId: String,
    val resourceIds: List<String> = emptyList(),
    val serializationKey: String? = null,
) {
    init {
        require(contract.effect == SessionOperationEffect.NON_IDEMPOTENT_WRITE)
        require(operationId.isNotBlank() && operationId.length <= 256)
        require(resourceIds.size <= 64 && resourceIds.all { it.isNotBlank() && it.length <= 512 })
    }

    val key: SessionOperationKey get() = contract.key
}

internal data class SessionReadAttempt(
    val guard: SessionScopeGuard,
    val request: SessionHttpRequest,
    val serializationKey: String? = null,
    /** Host parser hook; raw Set-Cookie headers stay opaque to core. */
    val setCookieEvents: (SessionHttpResponse) -> List<SessionSetCookieEvent> = { emptyList() },
)

internal data class SessionWriteAttempt(
    val guard: SessionScopeGuard,
    val request: SessionHttpRequest,
    val serializationKey: String? = null,
    val setCookieEvents: (SessionHttpResponse) -> List<SessionSetCookieEvent> = { emptyList() },
)

internal sealed interface SessionReadOutcome {
    data class Completed(
        val response: SessionHttpResponse,
        val attempts: Int,
    ) : SessionReadOutcome

    data class Failed(
        val reason: SessionRequestFailureReason,
        val attempts: Int,
    ) : SessionReadOutcome
}

internal sealed interface SessionWriteOutcome {
    data class Confirmed(val response: SessionHttpResponse) : SessionWriteOutcome

    data class Rejected(
        val reason: SessionRequestFailureReason,
        val response: SessionHttpResponse? = null,
    ) : SessionWriteOutcome

    data class Unknown(
        val reconciliationRecordId: String?,
    ) : SessionWriteOutcome
}

/** Non-sensitive, account-scoped reconciliation record; never holds secrets. */
internal data class SessionReconciliationRecord(
    val recordId: String,
    val providerId: SessionProviderId,
    val ownerTag: String,
    val ownerGeneration: Long,
    val accountKey: String,
    val identityEpoch: String,
    val privacyEpoch: Long,
    val serviceId: String,
    val scopeKey: String,
    val operationId: String,
    val resourceIds: List<String>,
    val sentAtEpochMs: Long,
) {
    val identityScope: SessionIdentityScope
        get() = SessionIdentityScope(
            providerId = providerId,
            ownerTag = ownerTag,
            ownerGeneration = ownerGeneration,
            accountKey = accountKey,
            identityEpoch = identityEpoch,
            privacyEpoch = privacyEpoch,
        )
}

internal data class SessionReconciliationSnapshot(
    val providerId: SessionProviderId,
    val nextId: Long,
    val records: Map<String, SessionReconciliationRecord>,
)

/**
 * Per-provider reconciliation ledger. With a durable snapshot store configured
 * the jar is fail-closed until [restore] succeeds, persists an Unknown record
 * before admitting the dispatch, and refuses to resolve unless the complete
 * next snapshot is committed atomically. In-memory use remains available for
 * the S2 synthetic default (no durable device persistence is claimed).
 */
internal class SessionReconciliationLedger(
    val providerId: SessionProviderId,
    private val durableStore: SessionDurableStateStore<SessionReconciliationSnapshot>? = null,
) {
    private val mutex = Mutex()
    private var loaded = durableStore == null
    private var state = SessionReconciliationSnapshot(providerId, 0L, emptyMap())
    private var persistedState: SessionReconciliationSnapshot? = null

    suspend fun restore(): Boolean = mutex.withLock {
        val store = durableStore
        if (store == null) {
            loaded = true
            return@withLock true
        }
        val snapshot = try {
            store.load()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            loaded = false
            return@withLock false
        }
        if (snapshot != null) {
            if (snapshot.providerId != providerId ||
                snapshot.records.any { (id, record) ->
                    id != record.recordId || record.providerId != providerId
                }
            ) {
                loaded = false
                return@withLock false
            }
        }
        state = snapshot ?: SessionReconciliationSnapshot(providerId, 0L, emptyMap())
        persistedState = snapshot
        loaded = true
        true
    }

    suspend fun beginDispatch(
        guard: SessionScopeGuard,
        operation: SessionWriteOperation,
        sentAtEpochMs: Long,
    ): SessionReconciliationRecord {
        require(guard.providerId == providerId && operation.contract.key.providerId == providerId)
        require(operation.contract.key.matches(guard)) { "reconciliation guard does not match operation" }
        return mutex.withLock {
            if (!loaded) throw SessionDurableStateException("reconciliation ledger is not restored")
            val nextId = state.nextId + 1L
            val record = SessionReconciliationRecord(
                recordId = "recon-$nextId",
                providerId = providerId,
                ownerTag = guard.ownerTag,
                ownerGeneration = guard.ownerGeneration,
                accountKey = guard.accountKey,
                identityEpoch = guard.identityEpoch,
                privacyEpoch = guard.privacyEpoch,
                serviceId = operation.key.serviceId,
                scopeKey = operation.key.scopeKey,
                operationId = operation.operationId,
                resourceIds = operation.resourceIds.toList(),
                sentAtEpochMs = sentAtEpochMs,
            )
            val next = state.copy(
                nextId = nextId,
                records = state.records + (record.recordId to record),
            )
            if (!replaceLocked(next)) {
                throw SessionDurableStateException("could not persist Unknown reconciliation before dispatch")
            }
            record
        }
    }

    suspend fun resolveConfirmed(recordId: String): Boolean = resolve(recordId)

    suspend fun resolveRejected(recordId: String): Boolean = resolve(recordId)

    private suspend fun resolve(recordId: String): Boolean = mutex.withLock {
        if (!loaded) return@withLock false
        if (recordId !in state.records) return@withLock true
        replaceLocked(state.copy(records = state.records - recordId))
    }

    suspend fun visibleFor(guard: SessionScopeGuard): List<SessionReconciliationRecord> {
        if (guard.providerId != providerId || !loaded) return emptyList()
        return mutex.withLock {
            state.records.values.filter { it.identityScope == guard.identityScope }
        }
    }

    /** Keep only records for the latest provider identity; root refresh keeps it. */
    suspend fun retainIdentity(identityScope: SessionIdentityScope): Boolean = mutex.withLock {
        if (identityScope.providerId != providerId || !loaded) return@withLock false
        val nextRecords = state.records.filterValues { it.identityScope == identityScope }
        if (nextRecords == state.records) return@withLock true
        replaceLocked(state.copy(records = nextRecords))
    }

    suspend fun clear(): Boolean = mutex.withLock {
        if (!loaded) return@withLock false
        if (state.records.isEmpty()) return@withLock true
        replaceLocked(state.copy(records = emptyMap()))
    }

    private suspend fun replaceLocked(next: SessionReconciliationSnapshot): Boolean {
        val store = durableStore
        if (store == null) {
            state = next
            persistedState = next
            return true
        }
        val saved = try {
            store.commit(persistedState, next)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            false
        }
        if (saved) {
            state = next
            persistedState = next
        }
        return saved
    }
}

/**
 * Provider-neutral S2 read/write lifecycle engine.
 *
 * Dispatch admission (guard, privacy, immutable operation contract, ticket
 * issue, write Unknown record) is performed by [SessionDispatchAuthority] in
 * one short linearization point; only an admitted call invokes transport.
 * Settlement is likewise checked atomically for live admission, current guard
 * and privacy, and publication of cookie/ledger state; network waits never hold
 * the admission/settlement lock. A read has at most two physical sends; every
 * retry re-materializes guard/session/request. A non-idempotent write is sent
 * once; after admission every uncertain outcome stays Unknown.
 */
internal class SessionRequestEngine(
    private val providerId: SessionProviderId,
    private val dispatchAuthority: SessionDispatchAuthority,
    private val networkPolicy: SessionNetworkPolicy,
    private val cookieJar: SessionCookieJar,
    private val governor: SessionConcurrencyGovernor,
    private val transport: SessionHttpTransport,
    private val reconciliationLedger: SessionReconciliationLedger,
    private val nowMs: () -> Long = ::sessionNowEpochMs,
) {
    init {
        require(dispatchAuthority.providerId == providerId)
        require(networkPolicy.providerId == providerId)
        require(cookieJar.providerId == providerId)
        require(reconciliationLedger.providerId == providerId)
    }

    suspend fun executeRead(
        operation: SessionReadOperation,
        materialize: suspend (attemptNumber: Int, previous: SessionReadAttempt?) -> SessionReadAttempt?,
        classifyResponse: (SessionHttpResponse) -> SessionReadClassification = {
            defaultReadClassification(it.statusCode)
        },
    ): SessionReadOutcome {
        if (dispatchAuthority.isBlocked()) {
            return SessionReadOutcome.Failed(SessionRequestFailureReason.PRIVACY_BLOCKED, attempts = 0)
        }
        var attempts = 0
        var previous: SessionReadAttempt? = null
        var baseline: SessionScopeGuard? = null
        while (attempts < MAX_READ_SENDS) {
            val attempt = materialize(attempts + 1, previous)
                ?: return SessionReadOutcome.Failed(SessionRequestFailureReason.INVALID_ATTEMPT, attempts)
            val guard = attempt.guard
            if (!validateAttempt(operation.contract, guard, attempt.request)) {
                return SessionReadOutcome.Failed(
                    SessionRequestFailureReason.OPERATION_SCOPE_MISMATCH,
                    attempts,
                )
            }
            val originalGuard = baseline
            if (originalGuard == null) {
                baseline = guard
            } else if (!guard.canRetryFrom(originalGuard)) {
                return SessionReadOutcome.Failed(SessionRequestFailureReason.GUARD_NOT_CURRENT, attempts)
            }
            if (networkPolicy.evaluateRequest(attempt.request) is SessionNetworkDecision.Rejected) {
                return SessionReadOutcome.Failed(SessionRequestFailureReason.NETWORK_REJECTED, attempts)
            }
            val serializationKey = attempt.serializationKey ?: operation.serializationKey
            var rejectedBeforeSend: SessionRequestFailureReason? = null
            var issuedTicket: SessionCookieWriteTicket? = null
            var admittedCall: AdmittedReadCall? = null
            try {
                governor.withBusinessPermit(guard.permitScope, serializationKey) {
                    val decision = dispatchAuthority.admitDispatch(
                        guard,
                        operation.contract,
                        attempt.request,
                    ) {
                        val ticket = cookieJar.issueDispatchTicket(guard, attempt.request)
                        issuedTicket = ticket
                        SessionDispatchReservation(cookieTicket = ticket)
                    }
                    val admitted = when (decision) {
                        is SessionAdmissionDecision.Rejected -> {
                            rejectedBeforeSend = decision.reason
                            return@withBusinessPermit
                        }
                        is SessionAdmissionDecision.Admitted -> decision
                    }
                    val ticket = admitted.cookieTicket
                    if (ticket == null) {
                        withContext(NonCancellable) {
                            dispatchAuthority.abandonDispatch(admitted.admission)
                            issuedTicket?.let { cookieJar.abandonTicket(it) }
                        }
                        rejectedBeforeSend = SessionRequestFailureReason.INVALID_ATTEMPT
                        return@withBusinessPermit
                    }
                    // This is the first suspension after atomic admission: no
                    // further guard/privacy/ticket re-check gap exists.
                    val outcome = try {
                        transport.execute(attempt.request)
                    } catch (cancelled: CancellationException) {
                        withContext(NonCancellable) {
                            dispatchAuthority.abandonDispatch(admitted.admission)
                            cookieJar.abandonTicket(ticket)
                        }
                        throw cancelled
                    } catch (_: Exception) {
                        SessionTransportOutcome.Failure(SessionTransportFailureKind.UNAVAILABLE, false)
                    }
                    admittedCall = AdmittedReadCall(admitted.admission, ticket, outcome)
                }
            } catch (cancelled: CancellationException) {
                withContext(NonCancellable) {
                    issuedTicket?.let { cookieJar.abandonTicket(it) }
                }
                throw cancelled
            }
            rejectedBeforeSend?.let { reason ->
                withContext(NonCancellable) {
                    issuedTicket?.let { cookieJar.abandonTicket(it) }
                }
                return SessionReadOutcome.Failed(reason, attempts)
            }
            val call = admittedCall
                ?: return SessionReadOutcome.Failed(SessionRequestFailureReason.INVALID_ATTEMPT, attempts)
            attempts += 1
            previous = attempt
            when (val outcome = call.outcome) {
                is SessionTransportOutcome.Failure -> {
                    withContext(NonCancellable) {
                        dispatchAuthority.abandonDispatch(call.admission)
                        cookieJar.abandonTicket(call.ticket)
                    }
                    val reason = failureReason(outcome.kind)
                    if (isRetryableTransportFailure(outcome.kind) &&
                        attempt.request.method.isReadSafeMethod &&
                        attempts < MAX_READ_SENDS
                    ) {
                        continue
                    }
                    return SessionReadOutcome.Failed(reason, attempts)
                }
                is SessionTransportOutcome.Response -> {
                    val response = outcome.response
                    val settlement = try {
                        dispatchAuthority.settleDispatch(call.admission) {
                            if (!commitCookieEvents(attempt, call.ticket, response)) {
                                SessionReadClassification.Fatal(SessionRequestFailureReason.COOKIE_COMMIT_REJECTED)
                            } else {
                                classifyReadSafely(response.statusCode, response, classifyResponse)
                            }
                        }
                    } catch (cancelled: CancellationException) {
                        withContext(NonCancellable) {
                            dispatchAuthority.abandonDispatch(call.admission)
                            cookieJar.abandonTicket(call.ticket)
                        }
                        throw cancelled
                    } catch (_: Exception) {
                        withContext(NonCancellable) {
                            dispatchAuthority.abandonDispatch(call.admission)
                            cookieJar.abandonTicket(call.ticket)
                        }
                        return SessionReadOutcome.Failed(
                            SessionRequestFailureReason.RESPONSE_CLASSIFICATION_FAILED,
                            attempts,
                        )
                    }
                    val classified = when (settlement) {
                        is SessionSettlementOutcome.Applied -> settlement.value
                        SessionSettlementOutcome.GuardNotCurrent -> {
                            withContext(NonCancellable) { cookieJar.abandonTicket(call.ticket) }
                            return SessionReadOutcome.Failed(SessionRequestFailureReason.GUARD_NOT_CURRENT, attempts)
                        }
                        SessionSettlementOutcome.PrivacyBlocked -> {
                            withContext(NonCancellable) { cookieJar.abandonTicket(call.ticket) }
                            return SessionReadOutcome.Failed(SessionRequestFailureReason.PRIVACY_BLOCKED, attempts)
                        }
                        SessionSettlementOutcome.WaiterNotLive -> {
                            withContext(NonCancellable) { cookieJar.abandonTicket(call.ticket) }
                            return SessionReadOutcome.Failed(SessionRequestFailureReason.WAITER_NOT_LIVE, attempts)
                        }
                    }
                    // Make a failed/partially committed cookie ticket unusable
                    // even when settlement itself had to fail closed.
                    withContext(NonCancellable) { cookieJar.abandonTicket(call.ticket) }
                    when (classified) {
                        SessionReadClassification.Success ->
                            return SessionReadOutcome.Completed(response, attempts)
                        SessionReadClassification.RetryableTransient -> {
                            if (attempt.request.method.isReadSafeMethod && attempts < MAX_READ_SENDS) {
                                continue
                            }
                            return SessionReadOutcome.Failed(SessionRequestFailureReason.HTTP_ERROR, attempts)
                        }
                        SessionReadClassification.AuthenticationRequired -> {
                            val canRetryForAuth =
                                attempt.request.method.isReadSafeMethod ||
                                    operation.contract.allowAuthRecoveryForReadOnlyPost
                            if (canRetryForAuth && attempts < MAX_READ_SENDS) continue
                            return SessionReadOutcome.Failed(
                                SessionRequestFailureReason.AUTHENTICATION_REQUIRED,
                                attempts,
                            )
                        }
                        is SessionReadClassification.Fatal ->
                            return SessionReadOutcome.Failed(classified.reason, attempts)
                    }
                }
            }
        }
        return SessionReadOutcome.Failed(SessionRequestFailureReason.HTTP_ERROR, attempts)
    }

    suspend fun executeWrite(
        operation: SessionWriteOperation,
        materialize: suspend (attemptNumber: Int) -> SessionWriteAttempt?,
        classifyResponse: (SessionHttpResponse) -> SessionWriteClassification = { SessionWriteClassification.Unknown },
    ): SessionWriteOutcome {
        if (dispatchAuthority.isBlocked()) {
            return SessionWriteOutcome.Rejected(SessionRequestFailureReason.PRIVACY_BLOCKED)
        }
        val attempt = materialize(1)
            ?: return SessionWriteOutcome.Rejected(SessionRequestFailureReason.INVALID_ATTEMPT)
        if (!validateAttempt(operation.contract, attempt.guard, attempt.request)) {
            return SessionWriteOutcome.Rejected(SessionRequestFailureReason.OPERATION_SCOPE_MISMATCH)
        }
        if (networkPolicy.evaluateRequest(attempt.request) is SessionNetworkDecision.Rejected) {
            return SessionWriteOutcome.Rejected(SessionRequestFailureReason.NETWORK_REJECTED)
        }
        val guard = attempt.guard
        val serializationKey = attempt.serializationKey ?: operation.serializationKey
        var rejectedBeforeSend: SessionRequestFailureReason? = null
        var issuedTicket: SessionCookieWriteTicket? = null
        var admittedCall: AdmittedWriteCall? = null
        try {
            governor.withBusinessPermit(guard.permitScope, serializationKey) {
                val decision = dispatchAuthority.admitDispatch(
                    guard,
                    operation.contract,
                    attempt.request,
                ) {
                    // Ticket watermarks are persisted by the jar. The Unknown
                    // record is durably committed before admission returns.
                    val ticket = cookieJar.issueDispatchTicket(guard, attempt.request)
                    issuedTicket = ticket
                    val record = reconciliationLedger.beginDispatch(guard, operation, nowMs())
                    SessionDispatchReservation(
                        cookieTicket = ticket,
                        reconciliationRecordId = record.recordId,
                    )
                }
                val admitted = when (decision) {
                    is SessionAdmissionDecision.Rejected -> {
                        rejectedBeforeSend = decision.reason
                        return@withBusinessPermit
                    }
                    is SessionAdmissionDecision.Admitted -> decision
                }
                val ticket = admitted.cookieTicket
                val recordId = admitted.reconciliationRecordId
                if (ticket == null || recordId == null) {
                    withContext(NonCancellable) {
                        dispatchAuthority.abandonDispatch(admitted.admission)
                        issuedTicket?.let { cookieJar.abandonTicket(it) }
                    }
                    rejectedBeforeSend = SessionRequestFailureReason.PERSISTENCE_FAILED
                    return@withBusinessPermit
                }
                // No suspension between atomic admission and transport handoff.
                val outcome = try {
                    transport.execute(attempt.request)
                } catch (cancelled: CancellationException) {
                    withContext(NonCancellable) {
                        dispatchAuthority.abandonDispatch(admitted.admission)
                        cookieJar.abandonTicket(ticket)
                    }
                    throw cancelled
                } catch (_: Exception) {
                    SessionTransportOutcome.Failure(SessionTransportFailureKind.UNAVAILABLE, false)
                }
                admittedCall = AdmittedWriteCall(admitted.admission, ticket, recordId, outcome)
            }
        } catch (cancelled: CancellationException) {
            withContext(NonCancellable) {
                issuedTicket?.let { cookieJar.abandonTicket(it) }
            }
            throw cancelled
        }
        rejectedBeforeSend?.let { reason ->
            withContext(NonCancellable) {
                issuedTicket?.let { cookieJar.abandonTicket(it) }
            }
            return SessionWriteOutcome.Rejected(reason)
        }
        val call = admittedCall
            ?: return SessionWriteOutcome.Rejected(SessionRequestFailureReason.INVALID_ATTEMPT)

        return when (val outcome = call.outcome) {
            is SessionTransportOutcome.Failure -> {
                if (!outcome.definitelyNotSent) {
                    withContext(NonCancellable) {
                        dispatchAuthority.abandonDispatch(call.admission)
                        cookieJar.abandonTicket(call.ticket)
                    }
                    SessionWriteOutcome.Unknown(call.reconciliationRecordId)
                } else {
                    val reason = failureReason(outcome.kind)
                    val settlement = try {
                        dispatchAuthority.settleDispatch(call.admission) {
                            cookieJar.abandonTicket(call.ticket)
                            val resolved = safeLedgerResolve {
                                reconciliationLedger.resolveRejected(call.reconciliationRecordId)
                            }
                            if (resolved) SessionWriteSettlement.Rejected(reason) else SessionWriteSettlement.Unknown
                        }
                    } catch (cancelled: CancellationException) {
                        withContext(NonCancellable) {
                            dispatchAuthority.abandonDispatch(call.admission)
                            cookieJar.abandonTicket(call.ticket)
                        }
                        throw cancelled
                    } catch (_: Exception) {
                        withContext(NonCancellable) {
                            dispatchAuthority.abandonDispatch(call.admission)
                            cookieJar.abandonTicket(call.ticket)
                        }
                        return SessionWriteOutcome.Unknown(call.reconciliationRecordId)
                    }
                    withContext(NonCancellable) { cookieJar.abandonTicket(call.ticket) }
                    when (settlement) {
                        is SessionSettlementOutcome.Applied ->
                            when (val value = settlement.value) {
                                is SessionWriteSettlement.Confirmed ->
                                    SessionWriteOutcome.Unknown(call.reconciliationRecordId)
                                is SessionWriteSettlement.Rejected ->
                                    SessionWriteOutcome.Rejected(value.reason)
                                SessionWriteSettlement.Unknown ->
                                    SessionWriteOutcome.Unknown(call.reconciliationRecordId)
                            }
                        else -> SessionWriteOutcome.Unknown(call.reconciliationRecordId)
                    }
                }
            }
            is SessionTransportOutcome.Response -> {
                val response = outcome.response
                val settlement = try {
                    dispatchAuthority.settleDispatch(call.admission) {
                        val cookieOk = commitCookieEvents(attempt, call.ticket, response)
                        if (!cookieOk) {
                            SessionWriteSettlement.Unknown
                        } else {
                            when (classifyWriteSafely(response.statusCode, response, classifyResponse)) {
                                SessionWriteClassification.Confirmed -> {
                                    val resolved = safeLedgerResolve {
                                        reconciliationLedger.resolveConfirmed(call.reconciliationRecordId)
                                    }
                                    if (resolved) SessionWriteSettlement.Confirmed else SessionWriteSettlement.Unknown
                                }
                                SessionWriteClassification.Rejected -> {
                                    val resolved = safeLedgerResolve {
                                        reconciliationLedger.resolveRejected(call.reconciliationRecordId)
                                    }
                                    if (resolved) SessionWriteSettlement.Rejected(SessionRequestFailureReason.PROTOCOL_REJECTED)
                                    else SessionWriteSettlement.Unknown
                                }
                                SessionWriteClassification.Unknown -> SessionWriteSettlement.Unknown
                            }
                        }
                    }
                } catch (cancelled: CancellationException) {
                    withContext(NonCancellable) {
                        dispatchAuthority.abandonDispatch(call.admission)
                        cookieJar.abandonTicket(call.ticket)
                    }
                    throw cancelled
                } catch (_: Exception) {
                    withContext(NonCancellable) {
                        dispatchAuthority.abandonDispatch(call.admission)
                        cookieJar.abandonTicket(call.ticket)
                    }
                    return SessionWriteOutcome.Unknown(call.reconciliationRecordId)
                }
                withContext(NonCancellable) { cookieJar.abandonTicket(call.ticket) }
                when (settlement) {
                    is SessionSettlementOutcome.Applied -> when (val value = settlement.value) {
                        is SessionWriteSettlement.Confirmed ->
                            SessionWriteOutcome.Confirmed(response)
                        is SessionWriteSettlement.Rejected ->
                            SessionWriteOutcome.Rejected(value.reason, response = response)
                        SessionWriteSettlement.Unknown ->
                            SessionWriteOutcome.Unknown(call.reconciliationRecordId)
                    }
                    else -> SessionWriteOutcome.Unknown(call.reconciliationRecordId)
                }
            }
        }
    }

    private suspend fun commitCookieEvents(
        attempt: SessionReadAttempt,
        ticket: SessionCookieWriteTicket,
        response: SessionHttpResponse,
    ): Boolean = commitCookieEvents(ticket, response) { attempt.setCookieEvents(response) }

    private suspend fun commitCookieEvents(
        attempt: SessionWriteAttempt,
        ticket: SessionCookieWriteTicket,
        response: SessionHttpResponse,
    ): Boolean = commitCookieEvents(ticket, response) { attempt.setCookieEvents(response) }

    private suspend fun commitCookieEvents(
        ticket: SessionCookieWriteTicket,
        @Suppress("UNUSED_PARAMETER") response: SessionHttpResponse,
        events: () -> List<SessionSetCookieEvent>,
    ): Boolean {
        val parsed = try {
            events()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            return false
        }
        return try {
            val result = cookieJar.commit(ticket, ticket.guard, parsed, nowMs())
            result is SessionCookieCommitResult.Applied
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            false
        }
    }

    private suspend fun safeLedgerResolve(block: suspend () -> Boolean): Boolean =
        try {
            block()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            false
        }

    private fun validateAttempt(
        contract: SessionOperationContract,
        guard: SessionScopeGuard,
        request: SessionHttpRequest,
    ): Boolean = guard.providerId == providerId &&
        contract.key == guard.operationKey &&
        contract.matches(request)

    private fun classifyReadSafely(
        statusCode: Int,
        response: SessionHttpResponse,
        classifier: (SessionHttpResponse) -> SessionReadClassification,
    ): SessionReadClassification {
        hardReadClassification(statusCode)?.let { return it }
        return try {
            classifier(response)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            SessionReadClassification.Fatal(SessionRequestFailureReason.RESPONSE_CLASSIFICATION_FAILED)
        }
    }

    private fun hardReadClassification(statusCode: Int): SessionReadClassification? = when {
        statusCode in 300..399 ->
            SessionReadClassification.Fatal(SessionRequestFailureReason.REDIRECT_REJECTED)
        statusCode == 401 || statusCode == 403 ->
            SessionReadClassification.AuthenticationRequired
        statusCode == 408 || statusCode == 425 || statusCode == 429 || statusCode in 500..599 ->
            SessionReadClassification.RetryableTransient
        else -> null
    }

    private fun classifyWriteSafely(
        statusCode: Int,
        response: SessionHttpResponse,
        classifier: (SessionHttpResponse) -> SessionWriteClassification,
    ): SessionWriteClassification {
        if (statusCode < 200 || statusCode in 300..399 || statusCode == 401 || statusCode == 403 ||
            statusCode == 408 || statusCode == 425 || statusCode == 429 || statusCode in 500..599
        ) {
            return SessionWriteClassification.Unknown
        }
        return try {
            classifier(response)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            SessionWriteClassification.Unknown
        }
    }

    private fun failureReason(kind: SessionTransportFailureKind): SessionRequestFailureReason =
        when (kind) {
            SessionTransportFailureKind.TLS_REJECTED -> SessionRequestFailureReason.TRANSPORT_TLS_REJECTED
            SessionTransportFailureKind.CONNECTION -> SessionRequestFailureReason.TRANSPORT_CONNECTION
            SessionTransportFailureKind.TIMEOUT -> SessionRequestFailureReason.TRANSPORT_TIMEOUT
            SessionTransportFailureKind.RESPONSE_TOO_LARGE -> SessionRequestFailureReason.RESPONSE_TOO_LARGE
            SessionTransportFailureKind.REDIRECT_NOT_ALLOWED -> SessionRequestFailureReason.REDIRECT_REJECTED
            SessionTransportFailureKind.PROTOCOL_ERROR -> SessionRequestFailureReason.HTTP_ERROR
            SessionTransportFailureKind.UNAVAILABLE -> SessionRequestFailureReason.TRANSPORT_UNAVAILABLE
        }

    private fun isRetryableTransportFailure(kind: SessionTransportFailureKind): Boolean =
        kind == SessionTransportFailureKind.CONNECTION ||
            kind == SessionTransportFailureKind.TIMEOUT ||
            kind == SessionTransportFailureKind.UNAVAILABLE

    private data class AdmittedReadCall(
        val admission: SessionDispatchAdmission,
        val ticket: SessionCookieWriteTicket,
        val outcome: SessionTransportOutcome,
    )

    private data class AdmittedWriteCall(
        val admission: SessionDispatchAdmission,
        val ticket: SessionCookieWriteTicket,
        val reconciliationRecordId: String,
        val outcome: SessionTransportOutcome,
    )

    private sealed interface SessionWriteSettlement {
        data object Confirmed : SessionWriteSettlement
        data class Rejected(val reason: SessionRequestFailureReason) : SessionWriteSettlement
        data object Unknown : SessionWriteSettlement
    }

    companion object {
        const val MAX_READ_SENDS: Int = 2

        fun defaultReadClassification(statusCode: Int): SessionReadClassification = when {
            statusCode in 200..299 -> SessionReadClassification.Success
            statusCode == 401 || statusCode == 403 -> SessionReadClassification.AuthenticationRequired
            statusCode == 408 || statusCode == 425 || statusCode == 429 ||
                statusCode in 500..599 -> SessionReadClassification.RetryableTransient
            statusCode in 300..399 ->
                SessionReadClassification.Fatal(SessionRequestFailureReason.REDIRECT_REJECTED)
            else -> SessionReadClassification.Fatal(SessionRequestFailureReason.HTTP_ERROR)
        }
    }
}
