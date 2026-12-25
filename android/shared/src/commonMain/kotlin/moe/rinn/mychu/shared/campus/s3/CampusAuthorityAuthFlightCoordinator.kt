package moe.rinn.mychu.shared.campus.s3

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
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityCode
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityOwner
import moe.rinn.mychu.shared.campus.authority.CampusFlightCompletionToken
import moe.rinn.mychu.shared.campus.authority.CampusFlightTicket
import moe.rinn.mychu.shared.campus.authority.CampusOperationFence
import moe.rinn.mychu.shared.campus.authority.CampusScopeGuard
import moe.rinn.mychu.shared.campus.authority.CampusSessionAuthority
import moe.rinn.mychu.shared.campus.transport.CampusSessionProvider
import moe.rinn.mychu.shared.session.core.SessionAuthFlightFailureReason
import moe.rinn.mychu.shared.session.core.SessionAuthFlightResult
import moe.rinn.mychu.shared.session.core.SessionConcurrencyGovernor
import moe.rinn.mychu.shared.session.core.SessionScopeGuard

/**
 * Single host-owned coordinator shared by all engine/lease bindings. The S1
 * flightId/token is the key; waiter links from different bindings share the
 * same physical job/result latch. All lifecycle callbacks run while the host
 * linearization mutex is held, so provider/guard/fence/live sets cannot race.
 */
internal class CampusAuthorityAuthFlightCoordinator(
    private val host: CampusAuthorityHost,
    private val governor: SessionConcurrencyGovernor,
    private val maxFlightDurationMs: Long = 15_000L,
    private val beforeCommitForTest: (suspend () -> Unit)? = null,
) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val flightsByAuthorityId = mutableMapOf<String, SharedFlight>()
    private val jobs = mutableSetOf<Job>()
    private val stoppedJobs = mutableSetOf<Job>()
    private var closed = false

    suspend fun join(
        guard: SessionScopeGuard,
        operationId: String,
        normalizedParameters: String,
        registrationId: String,
        engineBindingId: String,
        hostLeaseId: String,
        registrationAllowed: () -> Boolean = { true },
        alreadySatisfiedLocked: (suspend (CampusSessionAuthority) -> String?)? = null,
        onCommitLocked: (suspend (CampusSessionAuthority, String, List<CampusOperationFence>) -> Boolean)? = null,
        execute: suspend () -> String,
    ): SessionAuthFlightResult = joinStaged(
        guard = guard,
        operationId = operationId,
        normalizedParameters = normalizedParameters,
        registrationId = registrationId,
        engineBindingId = engineBindingId,
        hostLeaseId = hostLeaseId,
        registrationAllowed = registrationAllowed,
        alreadySatisfiedLocked = alreadySatisfiedLocked,
        onCommitLocked = onCommitLocked?.let { callback ->
            { authority, value, _, deliveredFences ->
                callback(authority, value, deliveredFences)
            }
        },
        execute = { execute() to Unit },
    )

    /**
     * Variant whose staged payload is owned exclusively by the physical flight
     * coroutine and cleared only in that physical job's terminal path. Waiters
     * (including the creator) cannot prematurely wipe the payload on cancel.
     */
    suspend fun <P : Any> joinStaged(
        guard: SessionScopeGuard,
        operationId: String,
        normalizedParameters: String,
        registrationId: String,
        engineBindingId: String,
        hostLeaseId: String,
        registrationAllowed: () -> Boolean = { true },
        alreadySatisfiedLocked: (suspend (CampusSessionAuthority) -> String?)? = null,
        onCommitLocked: (suspend (CampusSessionAuthority, String, P, List<CampusOperationFence>) -> Boolean)? = null,
        execute: suspend () -> Pair<String, P>,
    ): SessionAuthFlightResult {
        if (guard.providerId != CampusSessionProvider.id) {
            return SessionAuthFlightResult.Failed(SessionAuthFlightFailureReason.GUARD_NOT_CURRENT)
        }
        require(guard.ownerTag == CampusAuthorityOwner.KMP.name)
        require(registrationId.isNotBlank() && operationId.isNotBlank())
        var link: Link? = null
        var sharedToStart: SharedFlight? = null
        var shortCircuitResult: String? = null
        val code = host.linearize { authority ->
            if (closed || !registrationAllowed()) return@linearize CampusAuthorityCode.AUTHORITY_CLOSING
            val fence = fenceFor(guard, engineBindingId, hostLeaseId) ?: return@linearize CampusAuthorityCode.STALE_GUARD
            if (alreadySatisfiedLocked != null && authority.isFenceCurrent(fence)) {
                val satisfied = alreadySatisfiedLocked.invoke(authority)
                if (satisfied != null) {
                    shortCircuitResult = satisfied
                    return@linearize CampusAuthorityCode.OK
                }
            }
            val admission = authority.beginOrJoinFlight(fence, operationId, normalizedParameters)
            val ticket = admission.ticket
            if (admission.code != CampusAuthorityCode.OK || ticket == null) return@linearize admission.code
            val existing = flightsByAuthorityId[ticket.flightId]
            val commitAdapter: (suspend (CampusSessionAuthority, String, Any?, List<CampusOperationFence>) -> Boolean)? =
                onCommitLocked?.let { callback ->
                    { authorityArg, valueArg, payloadArg, fencesArg ->
                        @Suppress("UNCHECKED_CAST")
                        val typed = payloadArg as? P
                        if (typed == null) {
                            false
                        } else {
                            callback(authorityArg, valueArg, typed, fencesArg)
                        }
                    }
                }
            val shared = existing ?: SharedFlight(
                ticket.flightId,
                ticket,
                admission.completionToken,
                guard,
                fence,
                alreadySatisfiedLocked,
                commitAdapter,
            )
            if (existing == null && admission.completionToken == null) {
                // A new flight from S1 always has a completion token; defensive only.
                authority.cancelWaiter(ticket)
                return@linearize CampusAuthorityCode.FLIGHT_STALE
            }
            if (shared.links.values.any { it.registrationId == registrationId }) {
                authority.cancelWaiter(ticket)
                return@linearize CampusAuthorityCode.WAITER_NOT_FOUND
            }
            val newLink = Link(ticket, registrationId, registrationAllowed)
            shared.links[ticket.waiterId] = newLink
            link = newLink
            if (existing == null) {
                flightsByAuthorityId[ticket.flightId] = shared
                val token = admission.completionToken!!
                val job = scope.launch(Dispatchers.Default, start = CoroutineStart.LAZY) {
                    runPhysical(shared, token, execute)
                }
                shared.job = job
                jobs += job
                sharedToStart = shared
            }
            admission.code
        }
        shortCircuitResult?.let { return SessionAuthFlightResult.Success(it) }
        if (code != CampusAuthorityCode.OK || link == null) {
            return SessionAuthFlightResult.Failed(SessionAuthFlightFailureReason.GUARD_NOT_CURRENT)
        }
        sharedToStart?.let { shared ->
            val job = shared.job
            if (job != null) {
                if (job.isCompleted || job.isCancelled) {
                    withContext(NonCancellable) { host.linearize { jobs.remove(job) } }
                } else {
                    job.start()
                }
            }
        }
        val chosen = link!!
        return try {
            chosen.result.await()
        } catch (cancelled: CancellationException) {
            withContext(NonCancellable) {
                host.linearize { authority ->
                    val shared = flightsByAuthorityId[chosen.ticket.flightId]
                    if (shared != null) {
                        authority.cancelWaiter(chosen.ticket)
                        shared.links.remove(chosen.ticket.waiterId)
                        chosen.result.complete(
                            SessionAuthFlightResult.Failed(SessionAuthFlightFailureReason.CANCELLED),
                        )
                        if (shared.links.isEmpty()) {
                            stopFlightLocked(shared)
                        }
                    }
                }
            }
            throw cancelled
        }
    }

    private suspend fun <P : Any> runPhysical(
        shared: SharedFlight,
        token: CampusFlightCompletionToken,
        execute: suspend () -> Pair<String, P>,
    ) {
        var stagedPayload: P? = null
        try {
            val outcome = withTimeout(maxFlightDurationMs) {
                governor.withAuthenticationPermit(shared.guard.permitScope) {
                    val allowed = host.linearize { authority -> liveAndCurrentLocked(shared, authority) }
                    if (!allowed) return@withAuthenticationPermit PhysicalOutcome.Stopped
                    // Recheck current guard/privacy, live S1 waiter fences, and
                    // whether a newer recovery already satisfied this flight
                    // immediately before running execute.
                    val preExecute = host.linearize { authority ->
                        if (!liveAndCurrentLocked(shared, authority)) {
                            return@linearize PreExecuteDecision.Stop
                        }
                        val satisfied = shared.alreadySatisfiedLocked?.invoke(authority)
                        if (satisfied != null) {
                            val completion = authority.completeFlight(token)
                            if (completion.code != CampusAuthorityCode.OK) {
                                failFlightLocked(shared, SessionAuthFlightFailureReason.GUARD_NOT_CURRENT, authority)
                                return@linearize PreExecuteDecision.Stop
                            }
                            val deliveredIds = completion.deliveredWaiterIds.toSet()
                            val success = SessionAuthFlightResult.Success(satisfied)
                            for ((id, link) in shared.links) {
                                val canDeliver = id in deliveredIds &&
                                    link.registrationAllowed() &&
                                    authority.isFenceCurrent(link.ticket.fence)
                                link.result.complete(
                                    if (canDeliver) success
                                    else SessionAuthFlightResult.Failed(SessionAuthFlightFailureReason.CANCELLED),
                                )
                            }
                            shared.links.clear()
                            flightsByAuthorityId.remove(shared.flightId)
                            return@linearize PreExecuteDecision.ShortCircuited
                        }
                        PreExecuteDecision.Proceed
                    }
                    when (preExecute) {
                        PreExecuteDecision.Stop -> PhysicalOutcome.Stopped
                        PreExecuteDecision.ShortCircuited -> PhysicalOutcome.ShortCircuited
                        PreExecuteDecision.Proceed -> {
                            val (tag, payload) = execute()
                            stagedPayload = payload
                            PhysicalOutcome.Value(tag)
                        }
                    }
                }
            }
            val value = when (outcome) {
                PhysicalOutcome.ShortCircuited -> return
                PhysicalOutcome.Stopped -> {
                    failFlight(shared, SessionAuthFlightFailureReason.GUARD_NOT_CURRENT)
                    return
                }
                is PhysicalOutcome.Value -> outcome.value
            }
            beforeCommitForTest?.invoke()
            host.linearize { authority ->
                val completion = authority.completeFlight(token)
                if (completion.code != CampusAuthorityCode.OK) {
                    failFlightLocked(shared, SessionAuthFlightFailureReason.GUARD_NOT_CURRENT, authority)
                    return@linearize
                }
                val deliveredIds = completion.deliveredWaiterIds.toSet()
                val deliveredLinks = shared.links.entries
                    .filter { (id, link) ->
                        id in deliveredIds &&
                            link.registrationAllowed() &&
                            authority.isFenceCurrent(link.ticket.fence)
                    }
                    .map { it.key to it.value }
                    .toMap()
                if (deliveredLinks.isEmpty()) {
                    val cancelled = SessionAuthFlightResult.Failed(SessionAuthFlightFailureReason.CANCELLED)
                    for (link in shared.links.values) {
                        link.result.complete(cancelled)
                    }
                    shared.links.clear()
                    flightsByAuthorityId.remove(shared.flightId)
                    return@linearize
                }
                val deliveredFences = deliveredLinks.values.map { it.ticket.fence }
                val payloadForCommit = stagedPayload
                stagedPayload = null
                val commitOk = if (shared.onCommitLocked != null) {
                    try {
                        shared.onCommitLocked.invoke(authority, value, payloadForCommit, deliveredFences)
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Exception) {
                        false
                    }
                } else {
                    true
                }
                if (!commitOk) {
                    val failed = SessionAuthFlightResult.Failed(SessionAuthFlightFailureReason.EXECUTION_FAILED)
                    for (link in shared.links.values) {
                        link.result.complete(failed)
                    }
                    shared.links.clear()
                    flightsByAuthorityId.remove(shared.flightId)
                    return@linearize
                }
                val success = SessionAuthFlightResult.Success(value)
                for ((id, link) in shared.links) {
                    link.result.complete(
                        if (id in deliveredLinks) success
                        else SessionAuthFlightResult.Failed(SessionAuthFlightFailureReason.CANCELLED),
                    )
                }
                shared.links.clear()
                flightsByAuthorityId.remove(shared.flightId)
            }
        } catch (_: TimeoutCancellationException) {
            failFlight(shared, SessionAuthFlightFailureReason.TIMEOUT)
        } catch (_: CancellationException) {
            failFlight(shared, SessionAuthFlightFailureReason.CANCELLED)
        } catch (_: Exception) {
            failFlight(shared, SessionAuthFlightFailureReason.EXECUTION_FAILED)
        } finally {
            stagedPayload = null
            val job = kotlin.coroutines.coroutineContext[Job]
            withContext(NonCancellable) {
                host.linearize {
                    if (job != null) {
                        jobs.remove(job)
                        stoppedJobs.remove(job)
                    }
                }
            }
        }
    }

    private suspend fun liveAndCurrentLocked(
        shared: SharedFlight,
        authority: CampusSessionAuthority,
    ): Boolean {
        if (flightsByAuthorityId[shared.flightId] !== shared) return false
        if (!authority.isGuardCurrent(shared.fence.guard)) return false
        for ((id, link) in shared.links.toMap()) {
            if (!authority.isFenceCurrent(link.ticket.fence)) {
                authority.cancelWaiter(link.ticket)
                link.result.complete(
                    SessionAuthFlightResult.Failed(SessionAuthFlightFailureReason.GUARD_NOT_CURRENT),
                )
                shared.links.remove(id)
            }
        }
        if (shared.links.isEmpty()) {
            stopFlightLocked(shared)
            return false
        }
        return true
    }

    private suspend fun failFlight(shared: SharedFlight, reason: SessionAuthFlightFailureReason) {
        withContext(NonCancellable) {
            host.linearize { authority -> failFlightLocked(shared, reason, authority) }
        }
    }

    private suspend fun failFlightLocked(
        shared: SharedFlight,
        reason: SessionAuthFlightFailureReason,
        authority: CampusSessionAuthority,
    ) {
        if (flightsByAuthorityId[shared.flightId] !== shared) return
        flightsByAuthorityId.remove(shared.flightId)
        val failed = SessionAuthFlightResult.Failed(reason)
        for (link in shared.links.values) {
            authority.cancelWaiter(link.ticket)
            link.result.complete(failed)
        }
        shared.links.clear()
    }

    suspend fun onLeaseRevokedLocked(leaseId: String, authority: CampusSessionAuthority) {
        removeLinksLocked(authority) { it.ticket.fence.leaseId == leaseId }
    }

    suspend fun onEngineDetachedLocked(engineBindingId: String, authority: CampusSessionAuthority) {
        removeLinksLocked(authority) { it.ticket.fence.engineBindingId == engineBindingId }
    }

    suspend fun onServiceInvalidatedLocked(
        serviceId: String,
        scopeKey: String,
        authority: CampusSessionAuthority,
    ) {
        removeLinksLocked(authority) {
            it.ticket.fence.guard.serviceId == serviceId && it.ticket.fence.guard.scopeKey == scopeKey
        }
    }

    suspend fun onAuthorityBlockedLocked(authority: CampusSessionAuthority) {
        removeLinksLocked(authority) { true }
    }

    private suspend fun removeLinksLocked(
        authority: CampusSessionAuthority,
        predicate: (Link) -> Boolean,
    ) {
        for (shared in flightsByAuthorityId.values.toList()) {
            val victims = shared.links.filterValues(predicate)
            for ((id, link) in victims) {
                authority.cancelWaiter(link.ticket)
                link.result.complete(
                    SessionAuthFlightResult.Failed(SessionAuthFlightFailureReason.CANCELLED),
                )
                shared.links.remove(id)
            }
            if (shared.links.isEmpty()) {
                stopFlightLocked(shared)
            }
        }
    }

    private fun stopFlightLocked(shared: SharedFlight) {
        flightsByAuthorityId.remove(shared.flightId)
        shared.job?.let { job ->
            stoppedJobs += job
            if (!job.isCompleted) job.cancel()
        }
    }

    suspend fun detachBinding(engineBindingId: String, leaseId: String) {
        withContext(NonCancellable) {
            host.linearize { authority ->
                removeLinksLocked(authority) {
                    it.ticket.fence.engineBindingId == engineBindingId || it.ticket.fence.leaseId == leaseId
                }
            }
        }
    }

    private suspend fun awaitJobs(jobsSnapshot: List<Job>, timeoutMs: Long = 5_000L): Boolean =
        withContext(NonCancellable) {
            if (jobsSnapshot.isEmpty()) return@withContext true
            (withTimeoutOrNull(timeoutMs) {
                jobsSnapshot.forEach { it.join() }
                true
            } ?: false) && host.linearize {
                pruneCompletedLocked()
                jobsSnapshot.none { !it.isCompleted }
            }
        }

    private fun pruneCompletedLocked() {
        jobs.removeAll { it.isCompleted }
        stoppedJobs.removeAll { it.isCompleted }
    }

    suspend fun awaitIdle(timeoutMs: Long = 5_000L): Boolean {
        val snapshot = host.linearize {
            pruneCompletedLocked()
            jobs.toList()
        }
        return awaitJobs(snapshot, timeoutMs)
    }

    suspend fun awaitStoppedJobs(timeoutMs: Long = 5_000L): Boolean {
        val snapshot = host.linearize {
            pruneCompletedLocked()
            stoppedJobs.toList()
        }
        return awaitJobs(snapshot, timeoutMs)
    }

    fun hasActiveJobsLocked(): Boolean {
        pruneCompletedLocked()
        return jobs.isNotEmpty() || flightsByAuthorityId.isNotEmpty()
    }

    fun hasStoppedJobsLocked(): Boolean {
        pruneCompletedLocked()
        return stoppedJobs.isNotEmpty()
    }

    suspend fun authActiveForTest(scope: moe.rinn.mychu.shared.session.core.SessionPermitScope): Int =
        governor.snapshot(scope).authActive

    suspend fun closeAll(timeoutMs: Long = 5_000L): Boolean {
        withContext(NonCancellable) {
            host.linearize { authority ->
                closed = true
                removeLinksLocked(authority) { true }
                jobs.toList().forEach {
                    stoppedJobs += it
                    it.cancel()
                }
            }
        }
        val drained = awaitIdle(timeoutMs)
        if (drained) scope.cancel()
        return drained
    }

    private fun fenceFor(
        guard: SessionScopeGuard,
        engineBindingId: String,
        leaseId: String,
    ): CampusOperationFence? {
        if (guard.providerId != CampusSessionProvider.id) return null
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
        return CampusOperationFence(campusGuard, engineBindingId, leaseId)
    }

    private class Link(
        val ticket: CampusFlightTicket,
        val registrationId: String,
        val registrationAllowed: () -> Boolean,
    ) {
        val result = CompletableDeferred<SessionAuthFlightResult>()
    }

    private class SharedFlight(
        val flightId: String,
        val creatorTicket: CampusFlightTicket,
        val completionToken: CampusFlightCompletionToken?,
        val guard: SessionScopeGuard,
        val fence: CampusOperationFence,
        val alreadySatisfiedLocked: (suspend (CampusSessionAuthority) -> String?)?,
        val onCommitLocked: (suspend (CampusSessionAuthority, String, Any?, List<CampusOperationFence>) -> Boolean)?,
    ) {
        val links = mutableMapOf<String, Link>()
        var job: Job? = null
    }

    private enum class PreExecuteDecision {
        Proceed,
        Stop,
        ShortCircuited,
    }

    private sealed interface PhysicalOutcome {
        data object Stopped : PhysicalOutcome
        data object ShortCircuited : PhysicalOutcome
        data class Value(val value: String) : PhysicalOutcome
    }
}
