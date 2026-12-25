package moe.rinn.mychu.shared.session.host

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import moe.rinn.mychu.shared.session.core.SessionAdmissionDecision
import moe.rinn.mychu.shared.session.core.SessionDispatchAdmission
import moe.rinn.mychu.shared.session.core.SessionDispatchAuthority
import moe.rinn.mychu.shared.session.core.SessionDispatchReservation
import moe.rinn.mychu.shared.session.core.SessionGlobalPrivacyGate
import moe.rinn.mychu.shared.session.core.SessionHttpRequest
import moe.rinn.mychu.shared.session.core.SessionOperationContract
import moe.rinn.mychu.shared.session.core.SessionProviderId
import moe.rinn.mychu.shared.session.core.SessionRequestFailureReason
import moe.rinn.mychu.shared.session.core.SessionScopeGuard
import moe.rinn.mychu.shared.session.core.SessionSettlementOutcome

/**
 * Provider-neutral bridge between an S1-backed provider authority and the S2
 * [SessionDispatchAuthority] contract. The bound [SessionAuthorityBridgePort]
 * implementation must keep methods invoked inside `linearize` free of
 * re-acquiring the same linearization mutex (S1's own mailbox is separate).
 */
internal interface SessionAuthorityBridgePort {
    suspend fun <T> linearize(block: suspend () -> T): T
    suspend fun isBridgeAdmissionBlocked(): Boolean
    suspend fun isBridgeGuardCurrent(guard: SessionScopeGuard): Boolean
}

private enum class BridgeCheckState {
    CURRENT,
    GUARD_NOT_CURRENT,
    PRIVACY_BLOCKED,
}

/**
 * Parameterized dispatch bridge with exact [providerId] matching plus optional
 * cross-provider [SessionGlobalPrivacyGate] blocking. Existing
 * `CampusAuthorityDispatchBridge` is intentionally left untouched.
 */
internal class SessionAuthorityDispatchBridge(
    override val providerId: SessionProviderId,
    private val authorityPort: SessionAuthorityBridgePort,
    private val globalPrivacyGate: SessionGlobalPrivacyGate? = null,
) : SessionDispatchAuthority {
    private val admissionMutex = Mutex()
    private val active = mutableMapOf<Long, SessionDispatchAdmission>()
    private var nextAdmissionId = 0L

    override suspend fun isBlocked(): Boolean {
        val gate = globalPrivacyGate
        if (gate != null && gate.isBlocked()) return true
        return authorityPort.linearize { authorityPort.isBridgeAdmissionBlocked() }
    }

    override suspend fun admitDispatch(
        guard: SessionScopeGuard,
        contract: SessionOperationContract,
        request: SessionHttpRequest,
        reservation: suspend () -> SessionDispatchReservation,
    ): SessionAdmissionDecision {
        if (guard.providerId != providerId) {
            return SessionAdmissionDecision.Rejected(SessionRequestFailureReason.OPERATION_SCOPE_MISMATCH)
        }
        val gate = globalPrivacyGate
        val run: suspend () -> SessionAdmissionDecision = {
            admissionMutex.withLock {
                authorityPort.linearize { admitLocked(guard, contract, request, reservation) }
            }
        }
        return if (gate != null) {
            gate.withAllowed { run() }
                ?: SessionAdmissionDecision.Rejected(SessionRequestFailureReason.PRIVACY_BLOCKED)
        } else {
            run()
        }
    }

    override suspend fun <T> settleDispatch(
        admission: SessionDispatchAdmission,
        settlement: suspend () -> T,
    ): SessionSettlementOutcome<T> {
        if (admission.guard.providerId != providerId) return SessionSettlementOutcome.GuardNotCurrent
        val gate = globalPrivacyGate
        val run: suspend () -> SessionSettlementOutcome<T> = {
            admissionMutex.withLock {
                authorityPort.linearize { settleLocked(admission, settlement) }
            }
        }
        return if (gate != null) {
            gate.withAllowed { run() } ?: run {
                admissionMutex.withLock {
                    if (active[admission.admissionId] == admission) active.remove(admission.admissionId)
                }
                SessionSettlementOutcome.PrivacyBlocked
            }
        } else {
            run()
        }
    }

    override suspend fun abandonDispatch(admission: SessionDispatchAdmission) {
        admissionMutex.withLock {
            val registered = active[admission.admissionId]
            if (registered == admission) active.remove(admission.admissionId)
        }
    }

    override suspend fun <T> withCurrentAllowed(
        guard: SessionScopeGuard,
        block: suspend () -> T,
    ): T? {
        if (guard.providerId != providerId) return null
        val run: suspend () -> T? = {
            authorityPort.linearize {
                if (currentState(guard) != BridgeCheckState.CURRENT) null else block()
            }
        }
        val gate = globalPrivacyGate ?: return run()
        return gate.withAllowed { run() }
    }

    suspend fun activeAdmissionCountForTest(): Int = admissionMutex.withLock { active.size }

    private suspend fun admitLocked(
        guard: SessionScopeGuard,
        contract: SessionOperationContract,
        request: SessionHttpRequest,
        reservation: suspend () -> SessionDispatchReservation,
    ): SessionAdmissionDecision {
        if (guard.providerId != providerId || contract.key != guard.operationKey ||
            !contract.matches(request)
        ) {
            return SessionAdmissionDecision.Rejected(SessionRequestFailureReason.OPERATION_SCOPE_MISMATCH)
        }
        val before = currentState(guard)
        if (before != BridgeCheckState.CURRENT) {
            return SessionAdmissionDecision.Rejected(before.failureReason())
        }
        val reserved = try {
            reservation()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: IllegalStateException) {
            return SessionAdmissionDecision.Rejected(SessionRequestFailureReason.PERSISTENCE_FAILED)
        } catch (_: IllegalArgumentException) {
            return SessionAdmissionDecision.Rejected(SessionRequestFailureReason.PERSISTENCE_FAILED)
        }
        val after = currentState(guard)
        if (after != BridgeCheckState.CURRENT) {
            return SessionAdmissionDecision.Rejected(after.failureReason())
        }
        nextAdmissionId += 1L
        val admission = SessionDispatchAdmission(
            admissionId = nextAdmissionId,
            guard = guard,
            effect = contract.effect,
            request = request,
        )
        active[nextAdmissionId] = admission
        return SessionAdmissionDecision.Admitted(
            admission = admission,
            cookieTicket = reserved.cookieTicket,
            reconciliationRecordId = reserved.reconciliationRecordId,
        )
    }

    private suspend fun <T> settleLocked(
        admission: SessionDispatchAdmission,
        settlement: suspend () -> T,
    ): SessionSettlementOutcome<T> {
        val registered = active.remove(admission.admissionId)
        if (registered == null || registered != admission) {
            return SessionSettlementOutcome.WaiterNotLive
        }
        return when (currentState(admission.guard)) {
            BridgeCheckState.CURRENT -> SessionSettlementOutcome.Applied(settlement())
            BridgeCheckState.GUARD_NOT_CURRENT -> SessionSettlementOutcome.GuardNotCurrent
            BridgeCheckState.PRIVACY_BLOCKED -> SessionSettlementOutcome.PrivacyBlocked
        }
    }

    private suspend fun currentState(guard: SessionScopeGuard): BridgeCheckState {
        if (guard.providerId != providerId) return BridgeCheckState.GUARD_NOT_CURRENT
        if (authorityPort.isBridgeAdmissionBlocked()) return BridgeCheckState.PRIVACY_BLOCKED
        return if (authorityPort.isBridgeGuardCurrent(guard)) {
            BridgeCheckState.CURRENT
        } else {
            BridgeCheckState.GUARD_NOT_CURRENT
        }
    }

    private fun BridgeCheckState.failureReason(): SessionRequestFailureReason = when (this) {
        BridgeCheckState.CURRENT -> SessionRequestFailureReason.UNKNOWN
        BridgeCheckState.GUARD_NOT_CURRENT -> SessionRequestFailureReason.GUARD_NOT_CURRENT
        BridgeCheckState.PRIVACY_BLOCKED -> SessionRequestFailureReason.PRIVACY_BLOCKED
    }
}
