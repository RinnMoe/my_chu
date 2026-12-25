package moe.rinn.mychu.shared.campus.s3

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityOwner
import moe.rinn.mychu.shared.campus.authority.CampusOperationFence
import moe.rinn.mychu.shared.campus.authority.CampusPrivacyState
import moe.rinn.mychu.shared.campus.authority.CampusSessionAuthority
import moe.rinn.mychu.shared.campus.authority.CampusScopeGuard
import moe.rinn.mychu.shared.campus.transport.CampusSessionProvider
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

private enum class BridgeState {
    CURRENT,
    GUARD_NOT_CURRENT,
    PRIVACY_BLOCKED,
}

/**
 * S1/S2 host dispatch bridge using [CampusAuthorityHost]'s exclusive trusted
 * boundary. Every lifecycle mutation routed through the host shares the same
 * mutex as reservation and settlement (including local durable ledger/cookie
 * settlement); authority mailbox methods remain short and never span network
 * work. A guard/lease/privacy withdrawal therefore cannot interleave inside a
 * reservation or settlement and commit an old cookie/ledger/secret.
 */
internal class CampusAuthorityDispatchBridge(
    private val host: CampusAuthorityHost,
    override val providerId: SessionProviderId = CampusSessionProvider.id,
    private val engineBindingId: String,
    private val hostLeaseId: String,
    private val onAfterSettlementLocked: (suspend (SessionDispatchAdmission) -> Unit)? = null,
    private val onAfterAbandonLocked: (suspend (SessionDispatchAdmission) -> Unit)? = null,
    private val globalPrivacyGate: SessionGlobalPrivacyGate? = null,
) : SessionDispatchAuthority {
    init {
        require(providerId == CampusSessionProvider.id) { "bridge is bound to the campus provider" }
        require(engineBindingId.isNotBlank() && hostLeaseId.isNotBlank())
    }

    private val active = mutableMapOf<Long, ActiveAdmission>()
    private var nextAdmissionId = 0L

    override suspend fun isBlocked(): Boolean {
        if (globalPrivacyGate?.isBlocked() == true) return true
        return host.linearize { authority ->
            val snapshot = authority.snapshot()
            snapshot.admissionBlocked || snapshot.privacyState != CampusPrivacyState.GRANTED
        }
    }

    override suspend fun admitDispatch(
        guard: SessionScopeGuard,
        contract: SessionOperationContract,
        request: SessionHttpRequest,
        reservation: suspend () -> SessionDispatchReservation,
    ): SessionAdmissionDecision {
        if (globalPrivacyGate?.isBlocked() == true) {
            return SessionAdmissionDecision.Rejected(SessionRequestFailureReason.PRIVACY_BLOCKED)
        }
        return host.linearize { authority ->
        if (guard.providerId != providerId || contract.key != guard.operationKey ||
            !contract.matches(request)
        ) {
            return@linearize SessionAdmissionDecision.Rejected(
                SessionRequestFailureReason.OPERATION_SCOPE_MISMATCH,
            )
        }
        val fence = fenceFor(guard) ?: return@linearize SessionAdmissionDecision.Rejected(
            SessionRequestFailureReason.GUARD_NOT_CURRENT,
        )
        val before = currentState(authority, fence)
        if (before != BridgeState.CURRENT) {
            return@linearize SessionAdmissionDecision.Rejected(before.failureReason())
        }
        val reserved = try {
            reservation()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Throwable) {
            return@linearize SessionAdmissionDecision.Rejected(
                SessionRequestFailureReason.PERSISTENCE_FAILED,
            )
        }
        // Same host linearization mutex covers guard-changing lifecycle
        // mutations; this final S1 mailbox fence check is the admission point.
        val after = currentState(authority, fence)
        if (after != BridgeState.CURRENT) {
            return@linearize SessionAdmissionDecision.Rejected(after.failureReason())
        }
        nextAdmissionId += 1L
        val admission = SessionDispatchAdmission(
            admissionId = nextAdmissionId,
            guard = guard,
            effect = contract.effect,
            request = request,
        )
        active[nextAdmissionId] = ActiveAdmission(admission, fence)
        SessionAdmissionDecision.Admitted(
            admission = admission,
            cookieTicket = reserved.cookieTicket,
            reconciliationRecordId = reserved.reconciliationRecordId,
        )
        }
    }

    override suspend fun <T> settleDispatch(
        admission: SessionDispatchAdmission,
        settlement: suspend () -> T,
    ): SessionSettlementOutcome<T> {
        if (globalPrivacyGate?.isBlocked() == true) {
            host.linearize {
                val record = active[admission.admissionId]
                if (record?.admission == admission) active.remove(admission.admissionId)
            }
            return SessionSettlementOutcome.PrivacyBlocked
        }
        return host.linearize { authority ->
        val record = active.remove(admission.admissionId)
        if (record == null || record.admission != admission) {
            return@linearize SessionSettlementOutcome.WaiterNotLive
        }
        when (currentState(authority, record.fence)) {
            BridgeState.CURRENT -> Unit
            BridgeState.GUARD_NOT_CURRENT -> return@linearize SessionSettlementOutcome.GuardNotCurrent
            BridgeState.PRIVACY_BLOCKED -> return@linearize SessionSettlementOutcome.PrivacyBlocked
        }
        val outcome = try {
            settlement()
        } finally {
            withContext(NonCancellable) {
                onAfterSettlementLocked?.invoke(admission)
            }
        }
        SessionSettlementOutcome.Applied(outcome)
        }
    }

    override suspend fun abandonDispatch(admission: SessionDispatchAdmission) {
        host.linearize {
            val record = active[admission.admissionId]
            if (record?.admission == admission) active.remove(admission.admissionId)
            withContext(NonCancellable) {
                onAfterAbandonLocked?.invoke(admission)
            }
        }
    }

    override suspend fun <T> withCurrentAllowed(
        guard: SessionScopeGuard,
        block: suspend () -> T,
    ): T? = host.linearize { authority ->
        val fence = fenceFor(guard) ?: return@linearize null
        if (currentState(authority, fence) != BridgeState.CURRENT) return@linearize null
        block()
    }

    suspend fun activeAdmissionCountForTest(): Int =
        host.linearize { active.size }

    private suspend fun currentState(
        authority: CampusSessionAuthority,
        fence: CampusOperationFence,
    ): BridgeState {
        if (globalPrivacyGate?.isBlocked() == true) {
            return BridgeState.PRIVACY_BLOCKED
        }
        val snapshot = authority.snapshot()
        if (snapshot.privacyState != null &&
            snapshot.privacyState != CampusPrivacyState.GRANTED
        ) {
            return BridgeState.PRIVACY_BLOCKED
        }
        return if (authority.isFenceCurrent(fence)) BridgeState.CURRENT
        else BridgeState.GUARD_NOT_CURRENT
    }

    private fun BridgeState.failureReason(): SessionRequestFailureReason = when (this) {
        BridgeState.CURRENT -> SessionRequestFailureReason.UNKNOWN
        BridgeState.GUARD_NOT_CURRENT -> SessionRequestFailureReason.GUARD_NOT_CURRENT
        BridgeState.PRIVACY_BLOCKED -> SessionRequestFailureReason.PRIVACY_BLOCKED
    }

    private fun fenceFor(guard: SessionScopeGuard): CampusOperationFence? {
        if (guard.providerId != providerId) return null
        val owner = CampusAuthorityOwner.entries.firstOrNull { it.name == guard.ownerTag } ?: return null
        val campusGuard = CampusScopeGuard(
            processBootId = guard.processBootId,
            owner = owner,
            ownerGeneration = guard.ownerGeneration,
            accountKey = guard.accountKey,
            identityEpoch = guard.identityEpoch,
            accountRevision = guard.accountRevision,
            serviceId = guard.serviceId,
            scopeKey = guard.scopeKey,
            serviceGeneration = guard.serviceGeneration,
            privacyEpoch = guard.privacyEpoch,
            routeGeneration = guard.routeGeneration,
            cacheGeneration = guard.cacheGeneration,
        )
        return CampusOperationFence(campusGuard, engineBindingId, hostLeaseId)
    }

    private data class ActiveAdmission(
        val admission: SessionDispatchAdmission,
        val fence: CampusOperationFence,
    )
}
