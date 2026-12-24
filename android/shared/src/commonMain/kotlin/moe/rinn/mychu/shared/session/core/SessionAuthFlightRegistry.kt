package moe.rinn.mychu.shared.session.core

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout

internal data class SessionAuthFlightKey(
    val guard: SessionScopeGuard,
    val purpose: String,
) {
    init {
        require(purpose.isNotBlank() && purpose.length <= 512)
    }
}

internal sealed interface SessionAuthFlightResult {
    val value: String? get() = null

    data class Success(override val value: String) : SessionAuthFlightResult {
        override fun toString(): String = "SessionAuthFlightResult.Success(<redacted>)"
    }

    data class Failed(val reason: SessionAuthFlightFailureReason) : SessionAuthFlightResult {
        override fun toString(): String = "SessionAuthFlightResult.Failed($reason)"
    }
}

internal enum class SessionAuthFlightFailureReason {
    GUARD_NOT_CURRENT,
    PRIVACY_BLOCKED,
    CANCELLED,
    TIMEOUT,
    EXECUTION_FAILED,
}

/**
 * S2 synthetic auth-flight port. It is intentionally separate from the S1
 * authority implementation (S3/S4 binds the physical execution/waiter contract
 * to the real authority); no real CAS/OIDC flow is implemented here.
 *
 * The physical executor runs in a registry-owned coroutine, never as the first
 * waiter's coroutine. Each waiter owns an independent completion signal and
 * can be explicitly detached at the registry linearization point without
 * cancelling other waiters or waking it with a later success. Only the last
 * live waiter detach/invalidation cancels the physical job. A successful result
 * is published only under the authority's current-guard/privacy point and only
 * to waiters still live in the flight; detached waiters were already completed
 * Failed. After an authentication permit is acquired, guard/privacy/live state
 * is atomically rechecked before execute and no network call holds an
 * authority lock. One join performs at most one bounded physical execution.
 */
internal class SessionAuthFlightRegistry(
    val providerId: SessionProviderId,
    private val authority: SessionDispatchAuthority,
    private val governor: SessionConcurrencyGovernor,
    private val maxFlightDurationMs: Long = 15_000L,
) {
    init {
        require(authority.providerId == providerId)
        require(maxFlightDurationMs in 1L..120_000L)
    }

    private val mutex = Mutex()
    private val flights = mutableMapOf<SessionAuthFlightKey, Flight>()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private var closed = false

    suspend fun join(
        guard: SessionScopeGuard,
        purpose: String,
        waiterId: String,
        execute: suspend () -> String,
    ): SessionAuthFlightResult {
        require(guard.providerId == providerId) { "auth flight provider mismatch" }
        require(waiterId.isNotBlank() && waiterId.length <= 256)
        val key = SessionAuthFlightKey(guard, purpose)
        var chosenWaiter: Waiter? = null
        var chosenFlight: Flight? = null
        var created: Flight? = null
        val rejectedClosed: Boolean = mutex.withLock {
            if (closed) return@withLock true
            val existing = flights[key]
            if (existing != null && !existing.terminal) {
                if (existing.waiters.containsKey(waiterId)) {
                    throw IllegalArgumentException("duplicate auth-flight waiter")
                }
                val waiter = Waiter(waiterId)
                existing.waiters[waiterId] = waiter
                chosenWaiter = waiter
                chosenFlight = existing
            } else {
                val waiter = Waiter(waiterId)
                val flight = Flight(key)
                flight.waiters[waiterId] = waiter
                flights[key] = flight
                flight.job = scope.launch(Dispatchers.Default, start = CoroutineStart.LAZY) {
                    runFlight(flight, execute)
                }
                chosenWaiter = waiter
                chosenFlight = flight
                created = flight
            }
            false
        }
        if (rejectedClosed) return SessionAuthFlightResult.Failed(SessionAuthFlightFailureReason.CANCELLED)
        created?.job?.start()
        val waiter = chosenWaiter ?: error("auth-flight waiter was not registered")
        val flight = chosenFlight ?: error("auth-flight was not registered")
        return try {
            waiter.result.await()
        } catch (cancelled: CancellationException) {
            withContext(NonCancellable) {
                // Bind cleanup to the exact registration, not a reusable id:
                // an id reattached after explicit detach is a new Waiter.
                mutex.withLock { leaveFlightLocked(key, flight, waiterId, expectedWaiter = waiter) }
            }
            throw cancelled
        }
    }

    /** Explicit engine/window detach for one waiter (join cancellation does the same). */
    suspend fun cancelWaiter(
        guard: SessionScopeGuard,
        purpose: String,
        waiterId: String,
    ): Boolean {
        if (guard.providerId != providerId) return false
        val key = SessionAuthFlightKey(guard, purpose)
        return withContext(NonCancellable) {
            mutex.withLock {
                val flight = flights[key] ?: return@withLock false
                leaveFlightLocked(key, flight, waiterId)
            }
        }
    }

    /** Guard invalidation / engine teardown: no waiter receives an old secret. */
    suspend fun invalidateAll(): Int = withContext(NonCancellable) {
        mutex.withLock {
            val targets = flights.values.toList()
            flights.clear()
            for (flight in targets) {
                terminateFlightLocked(flight, SessionAuthFlightFailureReason.CANCELLED)
            }
            targets.size
        }
    }

    /**
     * Close the registry. Waiting/registered waiters are terminated with a
     * Failed(CANCELLED) result at the registry linearization point, jobs are
     * cancelled and no later join can create a lazy job. All cleanup uses
     * NonCancellable so lock contention or an already-cancelled caller cannot
     * skip terminal completion; permits are released by the jobs' own
     * NonCancellable governor cleanup.
     */
    suspend fun close() {
        withContext(NonCancellable) {
            mutex.withLock {
                closed = true
                val targets = flights.values.toList()
                flights.clear()
                for (flight in targets) {
                    terminateFlightLocked(flight, SessionAuthFlightFailureReason.CANCELLED)
                }
            }
        }
        scope.cancel()
    }

    private fun leaveFlightLocked(
        key: SessionAuthFlightKey,
        flight: Flight,
        waiterId: String,
        expectedWaiter: Waiter? = null,
    ): Boolean {
        val current = flight.waiters[waiterId] ?: return false
        if (expectedWaiter != null && current !== expectedWaiter) return false
        val waiter = flight.waiters.remove(waiterId) ?: return false
        waiter.result.complete(SessionAuthFlightResult.Failed(SessionAuthFlightFailureReason.CANCELLED))
        if (!flight.terminal && flight.waiters.isEmpty()) {
            flight.terminal = true
            flight.cancelled = true
            if (flights[key] === flight) flights.remove(key)
            flight.job?.cancel()
        }
        return true
    }

    private fun terminateFlightLocked(
        flight: Flight,
        failure: SessionAuthFlightFailureReason,
    ) {
        if (flight.terminal) return
        flight.terminal = true
        flight.cancelled = failure == SessionAuthFlightFailureReason.CANCELLED
        val failed = SessionAuthFlightResult.Failed(failure)
        for (waiter in flight.waiters.values) {
            waiter.result.complete(failed)
        }
        flight.waiters.clear()
        flight.job?.cancel()
    }

    private fun isFlightLiveLocked(flight: Flight): Boolean =
        !closed && !flight.terminal && !flight.cancelled && flight.waiters.isNotEmpty()

    private suspend fun gateFailureReason(state: Boolean?): SessionAuthFlightFailureReason =
        when {
            state == false -> SessionAuthFlightFailureReason.CANCELLED
            authority.isBlocked() -> SessionAuthFlightFailureReason.PRIVACY_BLOCKED
            else -> SessionAuthFlightFailureReason.GUARD_NOT_CURRENT
        }

    private suspend fun runFlight(
        flight: Flight,
        execute: suspend () -> String,
    ) {
        try {
            withTimeout(maxFlightDurationMs) {
                val preflight: Boolean? = authority.withCurrentAllowed(flight.key.guard) {
                    mutex.withLock { isFlightLiveLocked(flight) }
                }
                if (preflight != true) {
                    finalizeFailure(flight, gateFailureReason(preflight))
                    return@withTimeout
                }
                val attempt: SessionAuthFlightResult = governor.withAuthenticationPermit(
                    flight.key.guard.permitScope,
                ) {
                    // Revalidate after acquiring the permit, atomically with
                    // guard/privacy/live waiter state, immediately before the
                    // physical execute. No authority lock spans execute().
                    val afterPermit: Boolean? = authority.withCurrentAllowed(flight.key.guard) {
                        mutex.withLock { isFlightLiveLocked(flight) }
                    }
                    if (afterPermit != true) {
                        SessionAuthFlightResult.Failed(gateFailureReason(afterPermit))
                    } else {
                        SessionAuthFlightResult.Success(execute())
                    }
                }
                when (attempt) {
                    is SessionAuthFlightResult.Success -> publishSuccess(flight, attempt.value)
                    is SessionAuthFlightResult.Failed -> finalizeFailure(flight, attempt.reason)
                }
            }
        } catch (timeout: TimeoutCancellationException) {
            finalizeFailure(flight, SessionAuthFlightFailureReason.TIMEOUT)
        } catch (_: CancellationException) {
            finalizeFailure(flight, SessionAuthFlightFailureReason.CANCELLED)
        } catch (_: Throwable) {
            finalizeFailure(flight, SessionAuthFlightFailureReason.EXECUTION_FAILED)
        }
    }

    private suspend fun publishSuccess(
        flight: Flight,
        value: String,
    ) {
        val gate: Boolean? = authority.withCurrentAllowed(flight.key.guard) {
            mutex.withLock {
                if (!isFlightLiveLocked(flight)) {
                    false
                } else {
                    flight.terminal = true
                    if (flights[flight.key] === flight) flights.remove(flight.key)
                    val success = SessionAuthFlightResult.Success(value)
                    for (waiter in flight.waiters.values) {
                        waiter.result.complete(success)
                    }
                    flight.waiters.clear()
                    true
                }
            }
        }
        if (gate != true) {
            finalizeFailure(flight, gateFailureReason(gate))
        }
    }

    private suspend fun finalizeFailure(
        flight: Flight,
        reason: SessionAuthFlightFailureReason,
    ) {
        withContext(NonCancellable) {
            mutex.withLock {
                if (flight.terminal) return@withLock
                flight.terminal = true
                if (flights[flight.key] === flight) flights.remove(flight.key)
                val failed = SessionAuthFlightResult.Failed(reason)
                for (waiter in flight.waiters.values) {
                    waiter.result.complete(failed)
                }
                flight.waiters.clear()
            }
        }
    }

    private class Waiter(
        val waiterId: String,
    ) {
        val result = CompletableDeferred<SessionAuthFlightResult>()
    }

    private class Flight(
        val key: SessionAuthFlightKey,
    ) {
        val waiters = mutableMapOf<String, Waiter>()
        var job: Job? = null
        var terminal = false
        var cancelled = false
    }
}
