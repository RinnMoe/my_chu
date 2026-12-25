package moe.rinn.mychu.shared.campus.s3

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityOwner
import moe.rinn.mychu.shared.campus.authority.CampusOperationFence
import moe.rinn.mychu.shared.campus.authority.CampusPrivacyState
import moe.rinn.mychu.shared.campus.authority.CampusScopeGuard
import moe.rinn.mychu.shared.campus.authority.CampusSessionAuthority
import moe.rinn.mychu.shared.campus.transport.CampusAuthMaterializer
import moe.rinn.mychu.shared.campus.transport.CampusMaterializationRule
import moe.rinn.mychu.shared.campus.transport.CampusSessionProvider
import moe.rinn.mychu.shared.campus.transport.toSessionScopeGuard
import moe.rinn.mychu.shared.session.core.SessionAuthFlightFailureReason
import moe.rinn.mychu.shared.session.core.SessionAuthFlightResult
import moe.rinn.mychu.shared.session.core.SessionCookieCommitResult
import moe.rinn.mychu.shared.session.core.SessionCookieIdentity
import moe.rinn.mychu.shared.session.core.SessionCookieJar
import moe.rinn.mychu.shared.session.core.SessionHttpHeader
import moe.rinn.mychu.shared.session.core.SessionHttpMethod
import moe.rinn.mychu.shared.session.core.SessionHttpRequest
import moe.rinn.mychu.shared.session.core.SessionHttpResponse
import moe.rinn.mychu.shared.session.core.SessionProviderId
import moe.rinn.mychu.shared.session.core.SessionReadAttempt
import moe.rinn.mychu.shared.session.core.SessionRequestFailureReason
import moe.rinn.mychu.shared.session.core.SessionScopeGuard
import moe.rinn.mychu.shared.session.core.SessionSetCookieEvent
import moe.rinn.mychu.shared.session.core.SessionUrl
import moe.rinn.mychu.shared.session.core.matchesRequestScope
import moe.rinn.mychu.shared.session.core.sessionNowEpochMs

internal enum class CampusAuthMaterializeReason {
    INITIAL,
    EXPIRED,
    RECOVERY,
}

/** Non-secret description passed to the offline fixture port. */
internal data class CampusAuthMaterializeRequest(
    val providerId: SessionProviderId,
    val serviceId: CampusServiceId,
    val scopeKey: String,
    val targetUrl: SessionUrl,
    val reason: CampusAuthMaterializeReason,
)

internal fun interface CampusOfflineAuthFixturePort {
    suspend fun loadFixture(request: CampusAuthMaterializeRequest): CampusAuthFixture?
}

internal object UnavailableCampusOfflineAuthFixturePort : CampusOfflineAuthFixturePort {
    override suspend fun loadFixture(request: CampusAuthMaterializeRequest): CampusAuthFixture? = null
}

internal enum class CampusReadRetryCause {
    INITIAL,
    AUTH_REQUIRED,
    TRANSIENT,
}

/** Immutable per-attempt context carried by each logical read call. */
internal data class CampusAttemptMaterialContext(
    val materialVersion: Long,
    val guard: SessionScopeGuard,
)

internal sealed interface CampusMaterializedAttemptResult {
    data class Ready(
        val attempt: SessionReadAttempt,
        val context: CampusAttemptMaterialContext,
    ) : CampusMaterializedAttemptResult

    data class Failed(val reason: SessionRequestFailureReason) : CampusMaterializedAttemptResult
}

internal interface CampusOperationMaterializer {
    suspend fun materializeReadAttempt(
        guard: SessionScopeGuard,
        service: CampusServiceDescriptor,
        operation: CampusTypedOperationDescriptor,
        attemptNumber: Int,
        retryCause: CampusReadRetryCause,
        previous: SessionReadAttempt?,
        previousContext: CampusAttemptMaterialContext? = null,
    ): CampusMaterializedAttemptResult
}

internal data class StoredBearerToken(
    val headerName: String,
    val headerValue: String,
    val expiresAtEpochMs: Long,
    val materializedAtEpochMs: Long,
) {
    override fun toString(): String =
        "StoredBearerToken(headerName=$headerName, headerValue=<redacted>, expiresAtEpochMs=$expiresAtEpochMs)"
}

/**
 * Provider-bound in-memory bearer token store keyed by the full
 * [SessionScopeGuard]. Any change in provider, boot, owner, account, identity
 * epoch, revision, privacy, service, scope, route, or cache generation makes
 * older tokens unaddressable.
 */
internal class CampusServiceTokenStore(
    val providerId: SessionProviderId = CampusSessionProvider.id,
) {
    private val tokens = mutableMapOf<SessionScopeGuard, StoredBearerToken>()

    fun putLocked(guard: SessionScopeGuard, materialized: CampusAuthMaterialized.OidcBearer, nowMs: Long) {
        if (guard.providerId != providerId) return
        tokens.entries.removeAll { (existing, _) ->
            existing.providerId == providerId &&
                existing.serviceId == guard.serviceId &&
                existing.scopeKey == guard.scopeKey
        }
        tokens[guard] = StoredBearerToken(
            headerName = materialized.headerName,
            headerValue = materialized.headerValue,
            expiresAtEpochMs = materialized.expiresAtEpochMs,
            materializedAtEpochMs = nowMs,
        )
    }

    fun getValidLocked(guard: SessionScopeGuard, nowMs: Long): StoredBearerToken? {
        if (guard.providerId != providerId) return null
        val token = tokens[guard] ?: return null
        if (nowMs >= token.expiresAtEpochMs) {
            tokens.remove(guard)
            return null
        }
        return token
    }

    fun clearServiceScopeLocked(serviceId: String, scopeKey: String) {
        tokens.entries.removeAll { (guard, _) ->
            guard.serviceId == serviceId && guard.scopeKey == scopeKey
        }
    }

    fun clearLocked() {
        tokens.clear()
    }

    fun sizeLocked(): Int = tokens.size
}

/**
 * Host-locked materialization state registry tracking versions, proactive
 * refresh timestamps, version-scoped settle gates, and committed cookie
 * identities per `(serviceId, scopeKey)`. Every method must be invoked while
 * [CampusAuthorityHost.linearize] is held.
 */
internal class CampusMaterialStateRegistry {
    internal class SettleGate(
        val serviceId: String,
        val scopeKey: String,
        val guard: SessionScopeGuard,
        val materialVersion: Long,
        val settleMs: Long,
    ) {
        val ready = CompletableDeferred<Boolean>()
        var job: Job? = null
    }

    private class CookieCleanupBucket(
        var lastGuard: SessionScopeGuard,
        val cookies: MutableMap<SessionCookieIdentity, SessionUrl> = mutableMapOf(),
    )

    data class ScopeState(
        var materialVersion: Long = 0L,
        var materializedAtMs: Long = 0L,
        var materializedGuard: SessionScopeGuard? = null,
        var settledVersion: Long = 0L,
        var activeSettle: SettleGate? = null,
    )

    private val states = mutableMapOf<Pair<String, String>, ScopeState>()
    private val cookieBuckets = mutableMapOf<Pair<String, String>, CookieCleanupBucket>()

    fun stateForLocked(serviceId: String, scopeKey: String): ScopeState =
        states.getOrPut(serviceId to scopeKey) { ScopeState() }

    private fun cookieBucketForLocked(serviceId: String, scopeKey: String, guard: SessionScopeGuard): CookieCleanupBucket =
        cookieBuckets.getOrPut(serviceId to scopeKey) { CookieCleanupBucket(guard) }.also {
            it.lastGuard = guard
        }

    fun versionLocked(serviceId: String, scopeKey: String): Long =
        states[serviceId to scopeKey]?.materialVersion ?: 0L

    fun isFreshLocked(
        guard: SessionScopeGuard,
        service: CampusServiceDescriptor,
        scopeKey: String,
        nowMs: Long,
    ): Boolean {
        val state = states[service.id.value to scopeKey] ?: return false
        if (state.materialVersion <= 0L || state.materializedGuard != guard) return false
        val refreshAfter = service.sessionRefreshAfterMs ?: return true
        return (nowMs - state.materializedAtMs) < refreshAfter
    }

    suspend fun recordMaterializedCookiesLocked(
        cookieJar: SessionCookieJar,
        guard: SessionScopeGuard,
        serviceId: String,
        scopeKey: String,
        terminalUrl: SessionUrl,
        cookies: List<SessionSetCookieEvent>,
        settleMs: Long,
        nowMs: Long,
        onCancelSettleLocked: (SettleGate) -> Unit,
    ): SettleGate? {
        val state = stateForLocked(serviceId, scopeKey)
        val bucket = cookieBucketForLocked(serviceId, scopeKey, guard)
        val previousIdentities = bucket.cookies.keys.toList()
        for (identity in previousIdentities) {
            if (cookieJar.recordFor(guard, identity) == null) {
                bucket.cookies.remove(identity)
            }
        }
        for (cookie in cookies) {
            if (cookieJar.recordFor(guard, cookie.identity) != null) {
                bucket.cookies[cookie.identity] = terminalUrl
            } else {
                bucket.cookies.remove(cookie.identity)
            }
        }
        return advanceVersionAndCreateSettleLocked(state, guard, serviceId, scopeKey, settleMs, nowMs, onCancelSettleLocked)
    }

    fun recordMaterializedTokenLocked(
        guard: SessionScopeGuard,
        serviceId: String,
        scopeKey: String,
        settleMs: Long,
        nowMs: Long,
        onCancelSettleLocked: (SettleGate) -> Unit,
    ): SettleGate? {
        val state = stateForLocked(serviceId, scopeKey)
        return advanceVersionAndCreateSettleLocked(state, guard, serviceId, scopeKey, settleMs, nowMs, onCancelSettleLocked)
    }

    private fun advanceVersionAndCreateSettleLocked(
        state: ScopeState,
        guard: SessionScopeGuard,
        serviceId: String,
        scopeKey: String,
        settleMs: Long,
        nowMs: Long,
        onCancelSettleLocked: (SettleGate) -> Unit,
    ): SettleGate? {
        state.activeSettle?.let { old ->
            state.activeSettle = null
            onCancelSettleLocked(old)
        }
        state.materializedGuard = guard
        state.materializedAtMs = nowMs
        state.materialVersion += 1L
        return if (settleMs > 0L) {
            val gate = SettleGate(
                serviceId = serviceId,
                scopeKey = scopeKey,
                guard = guard,
                materialVersion = state.materialVersion,
                settleMs = settleMs,
            )
            state.activeSettle = gate
            gate
        } else {
            state.settledVersion = state.materialVersion
            null
        }
    }

    fun completeSettleGateLocked(gate: SettleGate, allowed: Boolean) {
        val state = states[gate.serviceId to gate.scopeKey]
        val isCurrent = state != null &&
            state.activeSettle === gate &&
            state.materialVersion == gate.materialVersion &&
            state.materializedGuard == gate.guard
        if (isCurrent) {
            state!!.activeSettle = null
            if (allowed) {
                state.settledVersion = gate.materialVersion
                gate.ready.complete(true)
            } else {
                gate.ready.complete(false)
            }
        } else {
            gate.ready.complete(false)
        }
    }

    /**
     * Reconciles the cleanup index against actual committed records in
     * [cookieJar]. Older ignored deletes or rejected Set-Cookie batches can
     * never erase a live cookie from the index or introduce an unstored one.
     */
    suspend fun reconcileCommittedCookiesLocked(
        cookieJar: SessionCookieJar,
        guard: SessionScopeGuard,
        serviceId: String,
        scopeKey: String,
        requestUrl: SessionUrl,
        candidateEvents: List<SessionSetCookieEvent>,
    ) {
        if (candidateEvents.isEmpty()) return
        val bucket = cookieBucketForLocked(serviceId, scopeKey, guard)
        for (event in candidateEvents) {
            val actual = cookieJar.recordFor(guard, event.identity)
            if (actual != null) {
                if (event.identity !in bucket.cookies) {
                    bucket.cookies[event.identity] = requestUrl
                }
            } else {
                bucket.cookies.remove(event.identity)
            }
        }
    }

    suspend fun tombstoneScopeLocked(
        cookieJar: SessionCookieJar,
        guard: SessionScopeGuard?,
        serviceId: String,
        scopeKey: String,
        nowMs: Long,
        keepIdentities: Set<SessionCookieIdentity> = emptySet(),
    ) {
        val key = serviceId to scopeKey
        val bucket = cookieBuckets[key] ?: return
        val effectiveGuard = guard ?: bucket.lastGuard
        val toDelete = bucket.cookies.entries.filter { it.key !in keepIdentities }
        val groupedByUrl = toDelete.groupBy({ it.value }, { it.key })
        for ((url, identities) in groupedByUrl) {
            val syntheticRequest = SessionHttpRequest(
                providerId = effectiveGuard.providerId,
                serviceId = serviceId,
                scopeKey = scopeKey,
                method = SessionHttpMethod.GET,
                url = url,
            )
            if (!effectiveGuard.matchesRequestScope(syntheticRequest)) continue
            val ticket = try {
                cookieJar.issueDispatchTicket(effectiveGuard, syntheticRequest)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                continue
            }
            try {
                val deleteEvents = identities.map { identity ->
                    SessionSetCookieEvent(
                        identity = identity,
                        value = "",
                        maxAgeSeconds = 0L,
                        delete = true,
                    )
                }
                cookieJar.commit(ticket, effectiveGuard, deleteEvents, nowMs)
            } finally {
                cookieJar.abandonTicket(ticket)
            }
        }
        for (identity in toDelete.map { it.key }) {
            if (cookieJar.recordFor(effectiveGuard, identity) == null) {
                bucket.cookies.remove(identity)
            }
        }
        if (bucket.cookies.isEmpty()) {
            cookieBuckets.remove(key)
        }
    }

    /**
     * Resets material freshness and cancels active settle gates while keeping
     * [cookieBuckets] intact for transitions that preserve cookies in the jar
     * (root refresh, cache generation, academic route).
     */
    fun resetFreshnessAndSettlesLocked(onCancelSettleLocked: (SettleGate) -> Unit = {}) {
        for (state in states.values) {
            state.activeSettle?.let { old ->
                state.activeSettle = null
                onCancelSettleLocked(old)
            }
            state.materializedGuard = null
            state.materializedAtMs = 0L
            state.settledVersion = 0L
        }
    }

    fun clearScopeLocked(
        serviceId: String,
        scopeKey: String,
        onCancelSettleLocked: (SettleGate) -> Unit = {},
    ) {
        val removed = states.remove(serviceId to scopeKey) ?: return
        removed.activeSettle?.let { onCancelSettleLocked(it) }
    }

    fun clearAllLocked(onCancelSettleLocked: (SettleGate) -> Unit = {}) {
        val all = states.values.toList()
        states.clear()
        cookieBuckets.clear()
        for (state in all) {
            state.activeSettle?.let { onCancelSettleLocked(it) }
        }
    }

    fun trackedCookieCountLocked(serviceId: String, scopeKey: String): Int =
        cookieBuckets[serviceId to scopeKey]?.cookies?.size ?: 0
}

/**
 * Offline provider-bound auth materializer and request builder for one
 * host-owned engine/lease binding.
 * - Per-attempt version context is returned immutably per logical read call.
 * - Shared flight commits validate delivered live waiter fences, never the
 *   creator's binding lease.
 * - Services with `postExchangeSettleMs > 0` enforce a version-scoped shared
 *   settle gate before any concurrent caller can build and send a request.
 * - Response cookie events are buffered for settlement reconciliation against
 *   the true [SessionCookieJar] state under `host.linearize`.
 */
internal class CampusProviderMaterializer(
    private val host: CampusAuthorityHost,
    private val cookieJar: SessionCookieJar,
    private val tokenStore: CampusServiceTokenStore,
    private val stateRegistry: CampusMaterialStateRegistry,
    private val authDriver: CampusAuthDriver,
    private val fixturePort: CampusOfflineAuthFixturePort,
    private val engineBindingId: String,
    private val hostLeaseId: String,
    private val isCompositionClosed: () -> Boolean,
    private val isBindingClosed: () -> Boolean,
    private val allocateRegistrationIdLocked: () -> String,
    private val launchSettleGateLocked: (CampusMaterialStateRegistry.SettleGate) -> Unit,
    private val cancelSettleGateLocked: (CampusMaterialStateRegistry.SettleGate) -> Unit,
    private val onPendingResponseCookiesLocked: (SessionUrl, List<SessionSetCookieEvent>) -> Unit = { _, _ -> },
    private val responseSetCookieParser: (SessionHttpResponse) -> List<SessionSetCookieEvent> = { emptyList() },
    private val nowMs: () -> Long = ::sessionNowEpochMs,
) : CampusOperationMaterializer {
    private val cookieMaterializer = CampusAuthMaterializer(cookieJar)

    override suspend fun materializeReadAttempt(
        guard: SessionScopeGuard,
        service: CampusServiceDescriptor,
        operation: CampusTypedOperationDescriptor,
        attemptNumber: Int,
        retryCause: CampusReadRetryCause,
        previous: SessionReadAttempt?,
        previousContext: CampusAttemptMaterialContext?,
    ): CampusMaterializedAttemptResult {
        if (guard.providerId != CampusSessionProvider.id || guard.ownerTag != CampusAuthorityOwner.KMP.name) {
            return CampusMaterializedAttemptResult.Failed(SessionRequestFailureReason.GUARD_NOT_CURRENT)
        }
        if (!service.allowsScopeKey(operation.scopeKey) || guard.scopeKey != operation.scopeKey) {
            return CampusMaterializedAttemptResult.Failed(SessionRequestFailureReason.OPERATION_SCOPE_MISMATCH)
        }

        val initialState = host.linearize { authority ->
            if (isBindingClosed()) return@linearize PreCheck.Failed(SessionRequestFailureReason.GUARD_NOT_CURRENT)
            val snap = authority.snapshot()
            if (snap.privacyState != null && snap.privacyState != CampusPrivacyState.GRANTED) {
                return@linearize PreCheck.Failed(SessionRequestFailureReason.PRIVACY_BLOCKED)
            }
            val fence = fenceFor(guard)
                ?: return@linearize PreCheck.Failed(SessionRequestFailureReason.GUARD_NOT_CURRENT)
            if (!authority.isFenceCurrent(fence)) {
                return@linearize PreCheck.Failed(SessionRequestFailureReason.GUARD_NOT_CURRENT)
            }
            val now = nowMs()
            val version = stateRegistry.versionLocked(service.id.value, operation.scopeKey)
            val hasUsable = hasUsableMaterialLocked(guard, service, operation.scopeKey, operation.url, now)
            PreCheck.Ok(
                version = version,
                hasUsable = hasUsable,
                registrationId = allocateRegistrationIdLocked(),
            )
        }
        val check = when (initialState) {
            is PreCheck.Failed -> return CampusMaterializedAttemptResult.Failed(initialState.reason)
            is PreCheck.Ok -> initialState
        }

        if (attemptNumber == 1 || retryCause == CampusReadRetryCause.INITIAL) {
            if (!check.hasUsable) {
                val reason = if (check.version == 0L) {
                    CampusAuthMaterializeReason.INITIAL
                } else {
                    CampusAuthMaterializeReason.EXPIRED
                }
                val failure = runMaterializeFlight(
                    guard = guard,
                    service = service,
                    scopeKey = operation.scopeKey,
                    targetUrl = operation.url,
                    reason = reason,
                    fromVersion = check.version,
                    registrationId = check.registrationId,
                    minSatisfiedVersion = null,
                )
                if (failure != null) return CampusMaterializedAttemptResult.Failed(failure)
            }
        } else if (retryCause == CampusReadRetryCause.AUTH_REQUIRED) {
            val fromVersion = previousContext?.materialVersion ?: 0L
            if (check.version > fromVersion && check.hasUsable) {
                // Another concurrent request already completed recovery beyond the
                // version this call actually sent (or a late 401 arrived): reuse it.
            } else if (check.version > fromVersion) {
                val failure = runMaterializeFlight(
                    guard = guard,
                    service = service,
                    scopeKey = operation.scopeKey,
                    targetUrl = operation.url,
                    reason = CampusAuthMaterializeReason.EXPIRED,
                    fromVersion = check.version,
                    registrationId = check.registrationId,
                    minSatisfiedVersion = check.version + 1L,
                )
                if (failure != null) return CampusMaterializedAttemptResult.Failed(failure)
            } else {
                val failure = runMaterializeFlight(
                    guard = guard,
                    service = service,
                    scopeKey = operation.scopeKey,
                    targetUrl = operation.url,
                    reason = CampusAuthMaterializeReason.RECOVERY,
                    fromVersion = fromVersion,
                    registrationId = check.registrationId,
                    minSatisfiedVersion = fromVersion + 1L,
                )
                if (failure != null) return CampusMaterializedAttemptResult.Failed(failure)
                val afterVersion = host.linearize {
                    stateRegistry.versionLocked(service.id.value, operation.scopeKey)
                }
                if (afterVersion <= fromVersion) {
                    return CampusMaterializedAttemptResult.Failed(SessionRequestFailureReason.AUTHENTICATION_REQUIRED)
                }
            }
        } else {
            // Transient retry: never blindly resend previous request; ensure fresh material if expired.
            if (!check.hasUsable) {
                val failure = runMaterializeFlight(
                    guard = guard,
                    service = service,
                    scopeKey = operation.scopeKey,
                    targetUrl = operation.url,
                    reason = CampusAuthMaterializeReason.EXPIRED,
                    fromVersion = check.version,
                    registrationId = check.registrationId,
                    minSatisfiedVersion = null,
                )
                if (failure != null) return CampusMaterializedAttemptResult.Failed(failure)
            }
        }

        return awaitSettleAndBuildFreshAttempt(guard, service, operation)
    }

    /**
     * Explicit scope materialization for reviewed exact-exchange paths such as
     * `information-portal` `/qljfwapp/` that have no business read operation
     * in this batch.
     */
    suspend fun materializeScope(
        guard: SessionScopeGuard,
        service: CampusServiceDescriptor,
        scopeKey: String,
        targetUrl: SessionUrl,
        reason: CampusAuthMaterializeReason = CampusAuthMaterializeReason.INITIAL,
    ): CampusMaterializedScopeResult {
        if (guard.providerId != CampusSessionProvider.id || guard.ownerTag != CampusAuthorityOwner.KMP.name) {
            return CampusMaterializedScopeResult.Failed(SessionRequestFailureReason.GUARD_NOT_CURRENT)
        }
        if (!service.allowsScopeKey(scopeKey) || guard.scopeKey != scopeKey) {
            return CampusMaterializedScopeResult.Failed(SessionRequestFailureReason.OPERATION_SCOPE_MISMATCH)
        }
        val pre = host.linearize { authority ->
            if (isBindingClosed()) return@linearize null
            val fence = fenceFor(guard) ?: return@linearize null
            if (!authority.isFenceCurrent(fence)) return@linearize null
            stateRegistry.versionLocked(service.id.value, scopeKey) to allocateRegistrationIdLocked()
        } ?: return CampusMaterializedScopeResult.Failed(SessionRequestFailureReason.GUARD_NOT_CURRENT)

        val failure = runMaterializeFlight(
            guard = guard,
            service = service,
            scopeKey = scopeKey,
            targetUrl = targetUrl,
            reason = reason,
            fromVersion = pre.first,
            registrationId = pre.second,
            minSatisfiedVersion = null,
        )
        if (failure != null) return CampusMaterializedScopeResult.Failed(failure)

        if (service.postExchangeSettleMs > 0L) {
            while (true) {
                val gate = host.linearize { authority ->
                    val fence = fenceFor(guard) ?: return@linearize SettleCheck.Failed(
                        SessionRequestFailureReason.GUARD_NOT_CURRENT,
                    )
                    if (isBindingClosed() || !authority.isFenceCurrent(fence)) {
                        return@linearize SettleCheck.Failed(SessionRequestFailureReason.GUARD_NOT_CURRENT)
                    }
                    val state = stateRegistry.stateForLocked(service.id.value, scopeKey)
                    if (state.settledVersion == state.materialVersion) {
                        SettleCheck.Ready
                    } else {
                        val active = state.activeSettle
                        if (active != null && active.guard == guard && active.materialVersion == state.materialVersion) {
                            SettleCheck.Wait(active)
                        } else {
                            SettleCheck.Failed(SessionRequestFailureReason.GUARD_NOT_CURRENT)
                        }
                    }
                }
                when (gate) {
                    is SettleCheck.Failed -> return CampusMaterializedScopeResult.Failed(gate.reason)
                    SettleCheck.Ready -> break
                    is SettleCheck.Wait -> if (!gate.gate.ready.await()) {
                        return CampusMaterializedScopeResult.Failed(SessionRequestFailureReason.GUARD_NOT_CURRENT)
                    }
                }
            }
        }

        val currentVersion = host.linearize { authority ->
            val fence = fenceFor(guard) ?: return@linearize null
            if (isBindingClosed() || !authority.isFenceCurrent(fence)) return@linearize null
            stateRegistry.versionLocked(service.id.value, scopeKey)
        } ?: return CampusMaterializedScopeResult.Failed(SessionRequestFailureReason.GUARD_NOT_CURRENT)
        return CampusMaterializedScopeResult.Ready(currentVersion)
    }

    private suspend fun runMaterializeFlight(
        guard: SessionScopeGuard,
        service: CampusServiceDescriptor,
        scopeKey: String,
        targetUrl: SessionUrl,
        reason: CampusAuthMaterializeReason,
        fromVersion: Long,
        registrationId: String,
        minSatisfiedVersion: Long?,
    ): SessionRequestFailureReason? {
        var driverFailure: SessionRequestFailureReason? = null
        val alreadySatisfied: suspend (CampusSessionAuthority) -> String? = {
            val now = nowMs()
            val curVersion = stateRegistry.versionLocked(service.id.value, scopeKey)
            val versionOk = if (minSatisfiedVersion != null) {
                curVersion >= minSatisfiedVersion
            } else {
                curVersion > fromVersion
            }
            if (versionOk && hasUsableMaterialLocked(guard, service, scopeKey, targetUrl, now)) {
                "reused"
            } else {
                null
            }
        }
        val flightResult = host.authFlights.joinStaged<CampusAuthMaterialized>(
            guard = guard,
            operationId = "auth-materialize:${service.id.value}",
            normalizedParameters = "scope=$scopeKey;reason=${reason.name};fromVersion=$fromVersion",
            registrationId = registrationId,
            engineBindingId = engineBindingId,
            hostLeaseId = hostLeaseId,
            registrationAllowed = { !isBindingClosed() },
            alreadySatisfiedLocked = alreadySatisfied,
            onCommitLocked = { authority, _, material, deliveredFences ->
                if (isCompositionClosed()) return@joinStaged false
                // Commit depends on S1 completion + at least one live
                // delivered waiter fence matching guard, never creator lease.
                val hasLiveDelivered = deliveredFences.isNotEmpty() &&
                    deliveredFences.all { it.guard.toSessionScopeGuard() == guard } &&
                    deliveredFences.any { authority.isFenceCurrent(it) }
                if (!hasLiveDelivered) return@joinStaged false
                val now = nowMs()
                commitMaterialLocked(guard, service, scopeKey, material, now)
            },
            execute = {
                val fixture = fixturePort.loadFixture(
                    CampusAuthMaterializeRequest(
                        providerId = guard.providerId,
                        serviceId = service.id,
                        scopeKey = scopeKey,
                        targetUrl = targetUrl,
                        reason = reason,
                    ),
                )
                if (fixture == null) {
                    driverFailure = SessionRequestFailureReason.AUTHENTICATION_REQUIRED
                    error("auth fixture unavailable")
                }
                when (val driven = authDriver.drive(service, fixture, scopeKey)) {
                    is CampusAuthDriverResult.Ready -> "materialized" to driven.material
                    is CampusAuthDriverResult.Rejected,
                    is CampusAuthDriverResult.Unavailable,
                    -> {
                        driverFailure = SessionRequestFailureReason.AUTHENTICATION_REQUIRED
                        error("auth driver rejected")
                    }
                }
            },
        )
        return when (flightResult) {
            is SessionAuthFlightResult.Success -> null
            is SessionAuthFlightResult.Failed -> when (flightResult.reason) {
                SessionAuthFlightFailureReason.PRIVACY_BLOCKED ->
                    SessionRequestFailureReason.PRIVACY_BLOCKED
                SessionAuthFlightFailureReason.GUARD_NOT_CURRENT ->
                    SessionRequestFailureReason.GUARD_NOT_CURRENT
                SessionAuthFlightFailureReason.TIMEOUT ->
                    SessionRequestFailureReason.TRANSPORT_TIMEOUT
                SessionAuthFlightFailureReason.CANCELLED ->
                    SessionRequestFailureReason.GUARD_NOT_CURRENT
                SessionAuthFlightFailureReason.EXECUTION_FAILED ->
                    driverFailure ?: SessionRequestFailureReason.AUTHENTICATION_REQUIRED
            }
        }
    }

    private suspend fun commitMaterialLocked(
        guard: SessionScopeGuard,
        service: CampusServiceDescriptor,
        scopeKey: String,
        material: CampusAuthMaterialized,
        now: Long,
    ): Boolean = when (material) {
        is CampusAuthMaterialized.CasCookies -> {
            if (service.authKind != CampusAuthKind.CAS) return false
            val keep = material.cookies.filterNot { it.delete }.map { it.identity }.toSet()
            stateRegistry.tombstoneScopeLocked(cookieJar, guard, service.id.value, scopeKey, now, keep)
            val syntheticRequest = SessionHttpRequest(
                providerId = guard.providerId,
                serviceId = service.id.value,
                scopeKey = scopeKey,
                method = SessionHttpMethod.GET,
                url = material.terminalUrl,
            )
            if (!guard.matchesRequestScope(syntheticRequest)) return false
            val ticket = try {
                cookieJar.issueDispatchTicket(guard, syntheticRequest)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                return false
            }
            val result = try {
                cookieJar.commit(ticket, guard, material.cookies, now)
            } finally {
                withContext(NonCancellable) { cookieJar.abandonTicket(ticket) }
            }
            if (result is SessionCookieCommitResult.Applied) {
                val gate = stateRegistry.recordMaterializedCookiesLocked(
                    cookieJar = cookieJar,
                    guard = guard,
                    serviceId = service.id.value,
                    scopeKey = scopeKey,
                    terminalUrl = material.terminalUrl,
                    cookies = material.cookies,
                    settleMs = service.postExchangeSettleMs,
                    nowMs = now,
                    onCancelSettleLocked = cancelSettleGateLocked,
                )
                gate?.let { launchSettleGateLocked(it) }
                true
            } else {
                false
            }
        }
        is CampusAuthMaterialized.OidcBearer -> {
            if (service.authKind != CampusAuthKind.OIDC) return false
            tokenStore.putLocked(guard, material, now)
            val gate = stateRegistry.recordMaterializedTokenLocked(
                guard = guard,
                serviceId = service.id.value,
                scopeKey = scopeKey,
                settleMs = service.postExchangeSettleMs,
                nowMs = now,
                onCancelSettleLocked = cancelSettleGateLocked,
            )
            gate?.let { launchSettleGateLocked(it) }
            true
        }
        is CampusAuthMaterialized.BrowserRelaySeed -> false
    }

    private suspend fun hasUsableMaterialLocked(
        guard: SessionScopeGuard,
        service: CampusServiceDescriptor,
        scopeKey: String,
        targetUrl: SessionUrl,
        now: Long,
    ): Boolean {
        if (!stateRegistry.isFreshLocked(guard, service, scopeKey, now)) return false
        return when (service.authKind) {
            CampusAuthKind.OIDC -> tokenStore.getValidLocked(guard, now) != null
            CampusAuthKind.CAS -> {
                val probe = SessionHttpRequest(
                    providerId = guard.providerId,
                    serviceId = service.id.value,
                    scopeKey = scopeKey,
                    method = SessionHttpMethod.GET,
                    url = targetUrl,
                )
                !cookieJar.cookieHeaderFor(guard, probe, now).isNullOrEmpty()
            }
            else -> false
        }
    }

    private suspend fun awaitSettleAndBuildFreshAttempt(
        guard: SessionScopeGuard,
        service: CampusServiceDescriptor,
        operation: CampusTypedOperationDescriptor,
    ): CampusMaterializedAttemptResult {
        while (true) {
            val outcome = host.linearize { authority ->
                if (isBindingClosed()) {
                    return@linearize BuildOrWait.Failed(SessionRequestFailureReason.GUARD_NOT_CURRENT)
                }
                val snap = authority.snapshot()
                if (snap.privacyState != null && snap.privacyState != CampusPrivacyState.GRANTED) {
                    return@linearize BuildOrWait.Failed(SessionRequestFailureReason.PRIVACY_BLOCKED)
                }
                val fence = fenceFor(guard)
                    ?: return@linearize BuildOrWait.Failed(SessionRequestFailureReason.GUARD_NOT_CURRENT)
                if (!authority.isFenceCurrent(fence)) {
                    return@linearize BuildOrWait.Failed(SessionRequestFailureReason.GUARD_NOT_CURRENT)
                }
                val state = stateRegistry.stateForLocked(service.id.value, operation.scopeKey)
                if (state.materialVersion <= 0L || state.materializedGuard != guard) {
                    return@linearize BuildOrWait.Failed(SessionRequestFailureReason.AUTHENTICATION_REQUIRED)
                }
                if (service.postExchangeSettleMs > 0L && state.settledVersion != state.materialVersion) {
                    val gate = state.activeSettle
                    if (gate != null && gate.guard == guard && gate.materialVersion == state.materialVersion) {
                        return@linearize BuildOrWait.Wait(gate)
                    }
                    return@linearize BuildOrWait.Failed(SessionRequestFailureReason.GUARD_NOT_CURRENT)
                }
                val now = nowMs()
                val initialHeaders = if (service.closeConnection) {
                    listOf(SessionHttpHeader("Connection", "close"))
                } else {
                    emptyList()
                }
                val baseRequest = SessionHttpRequest(
                    providerId = guard.providerId,
                    serviceId = operation.serviceId.value,
                    scopeKey = operation.scopeKey,
                    method = operation.method,
                    url = operation.url,
                    headers = initialHeaders,
                    body = operation.requestBody?.encodeToByteArray(),
                )
                val built = when (service.authKind) {
                    CampusAuthKind.OIDC -> {
                        val token = tokenStore.getValidLocked(guard, now)
                            ?: return@linearize BuildOrWait.Failed(
                                SessionRequestFailureReason.AUTHENTICATION_REQUIRED,
                            )
                        val headers = baseRequest.headers + SessionHttpHeader(token.headerName, token.headerValue)
                        if (headers.any { it.name.equals("Cookie", ignoreCase = true) }) {
                            return@linearize BuildOrWait.Failed(
                                SessionRequestFailureReason.OPERATION_SCOPE_MISMATCH,
                            )
                        }
                        baseRequest.copy(headers = headers)
                    }
                    CampusAuthKind.CAS -> {
                        val rules = service.materializations.mapNotNull { rule ->
                            when (rule) {
                                CampusAuthMaterializationRule.Cookie -> CampusMaterializationRule.Cookie
                                is CampusAuthMaterializationRule.HeaderFromCookie ->
                                    CampusMaterializationRule.HeaderFromCookie(
                                        headerName = rule.headerName,
                                        cookieName = rule.cookieName,
                                        fallbackCookieName = rule.fallbackCookieName,
                                    )
                                else -> null
                            }
                        }
                        val materialized = cookieMaterializer.materialize(guard, baseRequest, rules, now)
                        if (rules.any { it is CampusMaterializationRule.Cookie } &&
                            materialized.headers.none { it.name.equals("Cookie", ignoreCase = true) }
                        ) {
                            return@linearize BuildOrWait.Failed(
                                SessionRequestFailureReason.AUTHENTICATION_REQUIRED,
                            )
                        }
                        materialized
                    }
                    else -> return@linearize BuildOrWait.Failed(
                        SessionRequestFailureReason.OPERATION_SCOPE_MISMATCH,
                    )
                }
                val context = CampusAttemptMaterialContext(
                    materialVersion = state.materialVersion,
                    guard = guard,
                )
                BuildOrWait.Ready(
                    CampusMaterializedAttemptResult.Ready(
                        attempt = SessionReadAttempt(
                            guard = guard,
                            request = built,
                            serializationKey = service.serializationKey,
                            setCookieEvents = { response ->
                                val events = responseSetCookieParser(response)
                                if (events.isNotEmpty()) {
                                    // Buffer only: reconciliation against actual
                                    // SessionCookieJar happens in bridge settlement
                                    // under the same host.linearize mutex.
                                    onPendingResponseCookiesLocked(built.url, events)
                                }
                                events
                            },
                        ),
                        context = context,
                    ),
                )
            }
            when (outcome) {
                is BuildOrWait.Failed -> return CampusMaterializedAttemptResult.Failed(outcome.reason)
                is BuildOrWait.Ready -> return outcome.result
                is BuildOrWait.Wait -> {
                    val settledOk = outcome.gate.ready.await()
                    if (!settledOk) {
                        return CampusMaterializedAttemptResult.Failed(SessionRequestFailureReason.GUARD_NOT_CURRENT)
                    }
                }
            }
        }
    }

    private fun fenceFor(guard: SessionScopeGuard): CampusOperationFence? {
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
        return CampusOperationFence(campusGuard, engineBindingId, hostLeaseId)
    }

    private sealed interface PreCheck {
        data class Ok(
            val version: Long,
            val hasUsable: Boolean,
            val registrationId: String,
        ) : PreCheck

        data class Failed(val reason: SessionRequestFailureReason) : PreCheck
    }

    private sealed interface SettleCheck {
        data object Ready : SettleCheck
        data class Wait(val gate: CampusMaterialStateRegistry.SettleGate) : SettleCheck
        data class Failed(val reason: SessionRequestFailureReason) : SettleCheck
    }

    private sealed interface BuildOrWait {
        data class Ready(val result: CampusMaterializedAttemptResult.Ready) : BuildOrWait
        data class Wait(val gate: CampusMaterialStateRegistry.SettleGate) : BuildOrWait
        data class Failed(val reason: SessionRequestFailureReason) : BuildOrWait
    }
}

internal sealed interface CampusMaterializedScopeResult {
    data class Ready(val materialVersion: Long) : CampusMaterializedScopeResult
    data class Failed(val reason: SessionRequestFailureReason) : CampusMaterializedScopeResult
}
