package moe.rinn.mychu.shared.campus.s3

import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityCode
import moe.rinn.mychu.shared.campus.transport.toSessionScopeGuard
import moe.rinn.mychu.shared.session.core.SessionScopeGuard

internal sealed interface CampusHostBindingResult {
    data class Bound(val binding: CampusHostSessionBinding) : CampusHostBindingResult
    data class Rejected(val code: String) : CampusHostBindingResult
}

/**
 * Host-owned S1 lifecycle binding for one S2 engine/lease. All lifecycle steps
 * share [CampusAuthorityHost]'s trusted linearization mutex with S2 admission
 * and settlement. Closing revokes the lease and detaches the engine; a reopened
 * binding must use a new engine id (old physical leases are never reused).
 */
internal class CampusHostSessionBinding private constructor(
    private val host: CampusAuthorityHost,
    val engineBindingId: String,
    val hostLeaseId: String,
    val guard: SessionScopeGuard,
    val dispatchAuthority: CampusAuthorityDispatchBridge,
) {
    suspend fun close(timeoutMs: Long = 5_000L): Boolean {
        withContext(NonCancellable) {
            host.revokeLease(hostLeaseId)
            host.detachEngine(engineBindingId)
        }
        return host.awaitAuthFlightsStopped(timeoutMs)
    }

    internal companion object {
        suspend fun open(
            host: CampusAuthorityHost,
            engineBindingId: String,
            serviceId: String,
            scopeKey: String = "/",
            ttlMs: Long? = 60_000L,
        ): CampusHostBindingResult = host.linearize { authority ->
            if (host.authDrainBlocksNewRegistrationLocked()) {
                return@linearize CampusHostBindingResult.Rejected("AUTH_FLIGHT_DRAIN_PENDING")
            }
            val registered = authority.registerEngine(engineBindingId)
            if (registered.code != CampusAuthorityCode.OK) {
                return@linearize CampusHostBindingResult.Rejected(registered.code.name)
            }
            val leaseResult = authority.createLease(serviceId, scopeKey, engineBindingId, ttlMs)
            val lease = leaseResult.lease
            if (leaseResult.code != CampusAuthorityCode.OK || lease == null) {
                authority.detachEngine(engineBindingId)
                return@linearize CampusHostBindingResult.Rejected(leaseResult.code.name)
            }
            val capture = authority.captureFence(serviceId, scopeKey, engineBindingId, lease.leaseId)
            val fence = capture.fence
            if (capture.code != CampusAuthorityCode.OK || fence == null) {
                authority.revokeLease(lease.leaseId)
                authority.detachEngine(engineBindingId)
                return@linearize CampusHostBindingResult.Rejected(capture.code.name)
            }
            val guard = fence.guard.toSessionScopeGuard()
            CampusHostBindingResult.Bound(
                CampusHostSessionBinding(
                    host = host,
                    engineBindingId = engineBindingId,
                    hostLeaseId = lease.leaseId,
                    guard = guard,
                    dispatchAuthority = CampusAuthorityDispatchBridge(
                        host = host,
                        engineBindingId = engineBindingId,
                        hostLeaseId = lease.leaseId,
                    ),
                ),
            )
        }
    }
}
