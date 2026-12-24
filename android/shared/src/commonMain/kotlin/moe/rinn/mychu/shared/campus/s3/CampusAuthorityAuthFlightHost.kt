package moe.rinn.mychu.shared.campus.s3

import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import moe.rinn.mychu.shared.session.core.SessionAuthFlightResult
import moe.rinn.mychu.shared.session.core.SessionConcurrencyGovernor
import moe.rinn.mychu.shared.session.core.SessionScopeGuard

/**
 * Per-binding facade over the unique [CampusAuthorityHost.authFlights]
 * coordinator. The coordinator key is the S1 flightId/token, so waiters from
 * different engine/lease bindings share one physical job and one result latch.
 * [SessionConcurrencyGovernor] is accepted for source compatibility with the
 * previous facade; the host-owned coordinator owns the actual auth permit
 * budget for this host composition.
 */
internal class CampusAuthorityAuthFlightHost(
    private val host: CampusAuthorityHost,
    @Suppress("UNUSED_PARAMETER") governor: SessionConcurrencyGovernor,
    private val engineBindingId: String,
    private val hostLeaseId: String,
) {
    private var closed = false

    suspend fun join(
        guard: SessionScopeGuard,
        operationId: String,
        normalizedParameters: String,
        registrationId: String,
        execute: suspend () -> String,
    ): SessionAuthFlightResult {
        if (closed) {
            return SessionAuthFlightResult.Failed(
                moe.rinn.mychu.shared.session.core.SessionAuthFlightFailureReason.GUARD_NOT_CURRENT,
            )
        }
        return host.authFlights.join(
            guard = guard,
            operationId = operationId,
            normalizedParameters = normalizedParameters,
            registrationId = registrationId,
            engineBindingId = engineBindingId,
            hostLeaseId = hostLeaseId,
            registrationAllowed = { !closed },
            execute = execute,
        )
    }

    suspend fun close(timeoutMs: Long = 5_000L): Boolean {
        withContext(NonCancellable) {
            host.linearize { closed = true }
            host.authFlights.detachBinding(engineBindingId, hostLeaseId)
        }
        return host.awaitAuthFlightsStopped(timeoutMs)
    }
}
