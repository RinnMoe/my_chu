package moe.rinn.mychu.shared.campus.s3

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import moe.rinn.mychu.shared.campus.authority.CampusAcademicRoute
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityCode
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityCommandResult
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityIdSource
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityJournalStore
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityLeasePort
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityOpenResult
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityOwner
import moe.rinn.mychu.shared.campus.authority.CampusAuthoritySnapshot
import moe.rinn.mychu.shared.campus.authority.CampusAuthoritySwitchPort
import moe.rinn.mychu.shared.campus.authority.CampusCredentialVault
import moe.rinn.mychu.shared.campus.authority.CampusLegacyNamespaceProbe
import moe.rinn.mychu.shared.campus.authority.CampusOperationFence
import moe.rinn.mychu.shared.campus.authority.CampusPrivacyCleanupPort
import moe.rinn.mychu.shared.campus.authority.CampusPrivacyState
import moe.rinn.mychu.shared.campus.authority.CampusScopeGuard
import moe.rinn.mychu.shared.campus.authority.CampusScopedReadResult
import moe.rinn.mychu.shared.campus.authority.CampusScopedStorePort
import moe.rinn.mychu.shared.campus.authority.CampusSessionAuthority
import moe.rinn.mychu.shared.campus.authority.UnavailableCampusAuthorityLeasePort
import moe.rinn.mychu.shared.campus.authority.UnavailableCampusScopedStorePort
import moe.rinn.mychu.shared.campus.authority.UnverifiedCampusAuthoritySwitchPort
import moe.rinn.mychu.shared.campus.authority.UnverifiedCampusLegacyNamespaceProbe
import moe.rinn.mychu.shared.campus.authority.UnverifiedCampusPrivacyCleanupPort
import moe.rinn.mychu.shared.campus.transport.CampusSessionProvider
import moe.rinn.mychu.shared.campus.transport.toSessionScopeGuard
import moe.rinn.mychu.shared.session.core.SessionConcurrencyGovernor
import moe.rinn.mychu.shared.session.core.SessionCookieIdentity
import moe.rinn.mychu.shared.session.core.SessionCookieJar
import moe.rinn.mychu.shared.session.core.SessionDurableStateStore
import moe.rinn.mychu.shared.session.core.SessionGlobalPrivacyGate
import moe.rinn.mychu.shared.session.core.SessionGovernorSnapshot
import moe.rinn.mychu.shared.session.core.SessionHttpRequest
import moe.rinn.mychu.shared.session.core.SessionHttpResponse
import moe.rinn.mychu.shared.session.core.SessionNetworkPolicy
import moe.rinn.mychu.shared.session.core.SessionReconciliationLedger
import moe.rinn.mychu.shared.session.core.SessionReconciliationSnapshot
import moe.rinn.mychu.shared.session.core.SessionRequestEngine
import moe.rinn.mychu.shared.session.core.SessionRequestFailureReason
import moe.rinn.mychu.shared.session.core.SessionScopeGuard
import moe.rinn.mychu.shared.session.core.SessionSetCookieEvent
import moe.rinn.mychu.shared.session.core.SessionTransportFailureKind
import moe.rinn.mychu.shared.session.core.SessionTransportOutcome
import moe.rinn.mychu.shared.session.core.SessionHttpTransport
import moe.rinn.mychu.shared.session.core.SessionUrl
import moe.rinn.mychu.shared.session.core.sessionNowEpochMs

internal object UnavailableSessionHttpTransport : SessionHttpTransport {
    override suspend fun execute(request: SessionHttpRequest): SessionTransportOutcome =
        SessionTransportOutcome.Failure(
            kind = SessionTransportFailureKind.UNAVAILABLE,
            definitelyNotSent = true,
        )
}

internal data class CampusIsolatedHostConfig(
    val journalStore: CampusAuthorityJournalStore,
    val vault: CampusCredentialVault,
    val legacyProbe: CampusLegacyNamespaceProbe = UnverifiedCampusLegacyNamespaceProbe,
    val switchPort: CampusAuthoritySwitchPort = UnverifiedCampusAuthoritySwitchPort,
    val privacyPort: CampusPrivacyCleanupPort = UnverifiedCampusPrivacyCleanupPort,
    val scopedPort: CampusScopedStorePort = UnavailableCampusScopedStorePort,
    val leasePort: CampusAuthorityLeasePort = UnavailableCampusAuthorityLeasePort,
    val ids: CampusAuthorityIdSource? = null,
    val nowMs: () -> Long = ::sessionNowEpochMs,
    val transport: SessionHttpTransport = UnavailableSessionHttpTransport,
    val fixturePort: CampusOfflineAuthFixturePort = UnavailableCampusOfflineAuthFixturePort,
    val webViewSeedPort: CampusWebViewSeedPort = UnavailableCampusWebViewSeedPort,
    val responseSetCookieParser: (SessionHttpResponse) -> List<SessionSetCookieEvent> = { emptyList() },
    val reconciliationDurableStore: SessionDurableStateStore<SessionReconciliationSnapshot>? = null,
    val postExchangeSettle: suspend (Long) -> Unit = { delay(it) },
    val authFlightTimeoutMs: Long = 15_000L,
    val beforeAuthCommitForTest: (suspend () -> Unit)? = null,
    val accountInstallValidator: ((accountKey: String, rootSecret: String) -> Boolean)? = null,
    val rootRefreshValidator: ((currentAccountKey: String?, rootSecret: String) -> Boolean)? = null,
    val globalPrivacyGate: SessionGlobalPrivacyGate? = null,
)

internal data class CampusWebViewDrainStatus(
    val physicallyDrained: Boolean,
    val cleanupVerified: Boolean,
) {
    val ok: Boolean get() = physicallyDrained && cleanupVerified
}

internal interface CampusWebViewPlatformHostHook {
    fun onHostInvalidationLocked(event: CampusAuthorityInvalidation)
    fun onHostCloseLocked()
    fun blocksAdmissionLocked(): Boolean
    fun isClosedAndClean(): Boolean
    suspend fun awaitPlatformDrained(timeoutMs: Long): CampusWebViewDrainStatus
    fun shutdownScope()
}

internal data class CampusHostLifecycleResult(
    val code: CampusAuthorityCode,
    val drained: Boolean,
) {
    val ok: Boolean get() = code == CampusAuthorityCode.OK && drained
}

internal data class CampusHostDetachResult(
    val code: CampusAuthorityCode,
    val removedWaiters: Int,
    val cancelledFlights: Int,
    val revokedLeases: Int,
    val drained: Boolean,
)

/**
 * Opaque read-only handle representing one active engine/lease/service/scope
 * binding. It exposes no authority, vault, cookie jar, token store, or
 * transport reference.
 */
internal class CampusComposedBinding internal constructor(
    val engineBindingId: String,
    val hostLeaseId: String,
    val serviceId: CampusServiceId,
    val scopeKey: String,
    val guard: SessionScopeGuard,
) {
    override fun toString(): String =
        "CampusComposedBinding(engineBindingId=$engineBindingId, serviceId=${serviceId.value}, scopeKey=$scopeKey)"
}

internal sealed interface CampusComposedBindingResult {
    data class Bound(val binding: CampusComposedBinding) : CampusComposedBindingResult
    data class Rejected(val code: String) : CampusComposedBindingResult
    data class Unavailable(val code: String) : CampusComposedBindingResult
}

internal class CampusComposedDartAdapter internal constructor(
    private val enabled: Boolean,
    private val composition: CampusIsolatedHostComposition,
    private val bindingProvider: () -> CampusComposedBinding?,
) {
    suspend fun execute(request: CampusDartTypedRequest): CampusDartConsumptionResult {
        if (!enabled) return CampusDartConsumptionResult.Disabled
        val service = CampusServiceCatalog.serviceForOperation(request.operationId)
            ?: return CampusDartConsumptionResult.Invalid("UNKNOWN_OPERATION")
        if (request.arguments.isNotEmpty()) {
            return CampusDartConsumptionResult.Invalid("ARGUMENTS_NOT_SUPPORTED_IN_THIS_BATCH")
        }
        if (service.availability != CampusServiceAvailability.OFFLINE_TYPED_IMPLEMENTED) {
            return CampusDartConsumptionResult.Unavailable(
                service.unavailableReason ?: "NO_TYPED_HTTP_OPERATION",
            )
        }
        val binding = bindingProvider()
            ?: return CampusDartConsumptionResult.Unavailable("NO_ACTIVE_HOST_BINDING")
        return when (val outcome = composition.executeRead(binding, request.operationId)) {
            is CampusTypedHostResult.Success ->
                CampusDartConsumptionResult.Success(request.operationId, outcome.value)
            is CampusTypedHostResult.Unavailable ->
                CampusDartConsumptionResult.Unavailable(outcome.reason)
            is CampusTypedHostResult.InvalidOperation ->
                CampusDartConsumptionResult.Invalid(outcome.reason)
            is CampusTypedHostResult.Failed ->
                CampusDartConsumptionResult.Failed(outcome.reason)
            is CampusTypedHostResult.Unknown ->
                CampusDartConsumptionResult.Unavailable("UNEXPECTED_WRITE_UNKNOWN")
        }
    }
}

/**
 * Single isolated offline S3 host composition owning:
 * - one private [CampusAuthorityHost] wrapping one private S1 authority (zero raw alias);
 * - one shared [SessionConcurrencyGovernor] (4 business + 2 auth + serial gates);
 * - one strict HTTPS [SessionNetworkPolicy] from [CampusServiceCatalog.networkTargets];
 * - one [SessionCookieJar], one [CampusServiceTokenStore], one [CampusMaterialStateRegistry];
 * - one [SessionReconciliationLedger] and one [CampusWebViewLeaseBroker];
 * - unified linearization and real job drain for all lifecycle transitions.
 *
 * It is NOT registered in SharedAppContainer/AppContainer, Dart, Pigeon, or
 * Android platform WebView/Vault wiring.
 */
internal class CampusIsolatedHostComposition(
    private val config: CampusIsolatedHostConfig,
) {
    private val governor = SessionConcurrencyGovernor()
    private val host: CampusAuthorityHost = CampusAuthorityHost.createOwned(
        journalStore = config.journalStore,
        vault = config.vault,
        legacyProbe = config.legacyProbe,
        switchPort = config.switchPort,
        privacyPort = config.privacyPort,
        scopedPort = config.scopedPort,
        leasePort = config.leasePort,
        ids = config.ids,
        nowMs = config.nowMs,
        authGovernor = governor,
        authFlightTimeoutMs = config.authFlightTimeoutMs,
        beforeAuthCommitForTest = config.beforeAuthCommitForTest,
    )
    private val networkPolicy = SessionNetworkPolicy(
        providerId = CampusSessionProvider.id,
        targets = CampusServiceCatalog.networkTargets(),
        nowMs = config.nowMs,
    )
    private val cookieJar = SessionCookieJar(
        providerId = CampusSessionProvider.id,
        rootCookieDomains = CampusSessionProvider.rootCookieDomains,
    )
    private val tokenStore = CampusServiceTokenStore(CampusSessionProvider.id)
    private val stateRegistry = CampusMaterialStateRegistry()
    private val authDriver = CampusAuthDriver(nowMs = config.nowMs)
    private val reconciliationLedger = SessionReconciliationLedger(
        providerId = CampusSessionProvider.id,
        durableStore = config.reconciliationDurableStore,
    )
    private val webViewBroker = CampusWebViewLeaseBroker(
        host = host,
        seedPort = config.webViewSeedPort,
        providerId = CampusSessionProvider.id,
    )
    private val requestScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val settleScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val activeBindings = mutableMapOf<String, InternalBinding>()
    private val activeRequests = mutableSetOf<ActiveRequest>()
    private val allRequestJobs = mutableSetOf<Job>()
    private val stoppedRequestJobs = mutableSetOf<Job>()
    private val allSettleJobs = mutableSetOf<Job>()
    private val stoppedSettleJobs = mutableSetOf<Job>()
    private var requestDrainIncomplete = false
    private var settleDrainIncomplete = false
    private var webViewPlatformHook: CampusWebViewPlatformHostHook? = null
    private var registrationSeq = 0L
    private var closed = false

    init {
        host.setExternalDrainBlocked {
            pruneRequestJobsLocked()
            pruneSettleJobsLocked()
            requestDrainIncomplete || settleDrainIncomplete ||
                stoppedRequestJobs.isNotEmpty() || stoppedSettleJobs.isNotEmpty() ||
                (webViewPlatformHook?.blocksAdmissionLocked() == true)
        }
        host.addInvalidationListener { event ->
            webViewPlatformHook?.onHostInvalidationLocked(event)
        }
    }

    internal fun attachWebViewPlatformHook(hook: CampusWebViewPlatformHostHook) {
        val existing = webViewPlatformHook
        if (existing != null && !existing.isClosedAndClean()) {
            throw IllegalStateException("WEBVIEW_PLATFORM_HOOK_ALREADY_ATTACHED")
        }
        webViewPlatformHook = hook
    }

    internal suspend fun isAuthorityLeaseActiveForTest(leaseId: String): Boolean =
        host.isLeaseActive(leaseId)

    // ------------------------------------------------------------------
    // Lifecycle (linearized through host + real drain outside lock)
    // ------------------------------------------------------------------

    suspend fun open(): CampusAuthorityOpenResult {
        if (config.reconciliationDurableStore != null) {
            val restored = reconciliationLedger.restore()
            if (!restored) {
                val snap = host.snapshot()
                return CampusAuthorityOpenResult(CampusAuthorityCode.JOURNAL_UNAVAILABLE, snap)
            }
        }
        return host.open()
    }

    suspend fun recover(drainTimeoutMs: Long = 5_000L): CampusHostLifecycleResult {
        var shouldDrain = false
        val result = host.recover { _, snap ->
            if (snap.admissionBlocked) {
                clearRuntimeStateLocked(SessionRequestFailureReason.GUARD_NOT_CURRENT, clearCookies = true, clearLedger = false)
                shouldDrain = true
            }
        }
        val drained = if (shouldDrain) awaitDrained(drainTimeoutMs) else true
        return CampusHostLifecycleResult(result.code, drained)
    }

    suspend fun snapshot(): CampusAuthoritySnapshot = host.snapshot()

    suspend fun grantConsent(version: String, hash: String): CampusAuthorityCommandResult =
        host.grantConsent(version, hash)

    suspend fun upgradeConsent(version: String, hash: String): CampusAuthorityCommandResult =
        host.upgradeConsent(version, hash)

    suspend fun installAccount(
        accountKey: String,
        identityEpoch: String,
        rootSecret: String,
        drainTimeoutMs: Long = 5_000L,
    ): CampusHostLifecycleResult {
        config.accountInstallValidator?.let { validator ->
            if (!validator(accountKey, rootSecret)) {
                return CampusHostLifecycleResult(CampusAuthorityCode.INVALID_ARGUMENT, drained = true)
            }
        }
        var invalidated = false
        val result = host.installAccountWithSecret(accountKey, identityEpoch, rootSecret) { _, didInvalidate ->
            if (didInvalidate) {
                clearRuntimeStateLocked(
                    reason = SessionRequestFailureReason.GUARD_NOT_CURRENT,
                    clearCookies = true,
                    clearLedger = true,
                )
                invalidated = true
            }
        }
        val drained = if (invalidated) awaitDrained(drainTimeoutMs) else true
        return CampusHostLifecycleResult(result.code, drained)
    }

    suspend fun applyRootRefresh(
        expectedAccountRevision: Long,
        rootSecret: String,
        drainTimeoutMs: Long = 5_000L,
    ): CampusHostLifecycleResult {
        config.rootRefreshValidator?.let { validator ->
            val currentAccountKey = host.snapshot().accountKey
            if (!validator(currentAccountKey, rootSecret)) {
                return CampusHostLifecycleResult(CampusAuthorityCode.INVALID_ARGUMENT, drained = true)
            }
        }
        var invalidated = false
        var retainIdentity: moe.rinn.mychu.shared.session.core.SessionIdentityScope? = null
        val result = host.applyRootRefreshWithSecret(expectedAccountRevision, rootSecret) { res, didInvalidate ->
            if (didInvalidate) {
                val sampleGuard = activeBindings.values.firstOrNull()?.public?.guard
                if (res.code == CampusAuthorityCode.OK && sampleGuard != null) {
                    retainIdentity = sampleGuard.identityScope
                }
                clearRuntimeStateLocked(
                    reason = SessionRequestFailureReason.GUARD_NOT_CURRENT,
                    clearCookies = false,
                    clearLedger = false,
                )
                invalidated = true
            }
        }
        retainIdentity?.let { reconciliationLedger.retainIdentity(it) }
        val drained = if (invalidated) awaitDrained(drainTimeoutMs) else true
        return CampusHostLifecycleResult(result.code, drained)
    }

    suspend fun switchOwner(
        targetOwner: CampusAuthorityOwner,
        drainTimeoutMs: Long = 5_000L,
    ): CampusHostLifecycleResult {
        var invalidated = false
        val result = host.switchOwner(targetOwner) { _, didInvalidate ->
            if (didInvalidate) {
                clearRuntimeStateLocked(
                    reason = SessionRequestFailureReason.GUARD_NOT_CURRENT,
                    clearCookies = true,
                    clearLedger = true,
                )
                invalidated = true
            }
        }
        val drained = if (invalidated) awaitDrained(drainTimeoutMs) else true
        return CampusHostLifecycleResult(result.code, drained)
    }

    suspend fun beginPrivacyWithdrawal(drainTimeoutMs: Long = 5_000L): CampusHostLifecycleResult {
        val result = host.beginPrivacyWithdrawal {
            // Invalidate active in-memory bindings, flights, and WebView sessions and
            // block all new requests. Persistent vault credentials, account records,
            // and root seeds are intentionally preserved by the local privacy gate.
            clearRuntimeStateLocked(
                reason = SessionRequestFailureReason.PRIVACY_BLOCKED,
                clearCookies = true,
                clearLedger = true,
            )
        }
        // WebView platform teardown jobs (triggered by invalidation) are best-effort
        // runtime cleanup and never block a subsequent local grantConsent().
        val drained = awaitDrained(drainTimeoutMs)
        return CampusHostLifecycleResult(result.code, drained)
    }

    suspend fun invalidateService(
        serviceId: CampusServiceId,
        scopeKey: String = "/",
        drainTimeoutMs: Long = 5_000L,
    ): CampusHostLifecycleResult {
        val result = host.invalidateService(serviceId.value, scopeKey) {
            val matching = activeBindings.values.filter {
                it.public.serviceId == serviceId && it.public.scopeKey == scopeKey
            }
            val sampleGuard = matching.firstOrNull()?.public?.guard
            cancelRequestsLocked(SessionRequestFailureReason.GUARD_NOT_CURRENT) { req ->
                req.binding.serviceId == serviceId && req.binding.scopeKey == scopeKey
            }
            stateRegistry.tombstoneScopeLocked(
                cookieJar = cookieJar,
                guard = sampleGuard,
                serviceId = serviceId.value,
                scopeKey = scopeKey,
                nowMs = config.nowMs(),
            )
            tokenStore.clearServiceScopeLocked(serviceId.value, scopeKey)
            stateRegistry.clearScopeLocked(serviceId.value, scopeKey) { gate ->
                cancelSettleGateLocked(gate)
            }
            for (item in matching) {
                item.revoked = true
                activeBindings.remove(item.public.hostLeaseId)
            }
        }
        val drained = awaitDrained(drainTimeoutMs)
        return CampusHostLifecycleResult(result.code, drained)
    }

    suspend fun advanceCacheGeneration(drainTimeoutMs: Long = 5_000L): CampusHostLifecycleResult {
        var invalidated = false
        val result = host.advanceCacheGeneration { _, didInvalidate ->
            if (didInvalidate) {
                clearRuntimeStateLocked(
                    reason = SessionRequestFailureReason.GUARD_NOT_CURRENT,
                    clearCookies = false,
                    clearLedger = false,
                )
                invalidated = true
            }
        }
        val drained = if (invalidated) awaitDrained(drainTimeoutMs) else true
        return CampusHostLifecycleResult(result.code, drained)
    }

    private suspend fun setAcademicRoute(
        route: CampusAcademicRoute,
        drainTimeoutMs: Long = 5_000L,
    ): CampusHostLifecycleResult {
        var invalidated = false
        val result = host.setAcademicRoute(route) { _, didInvalidate ->
            if (didInvalidate) {
                clearRuntimeStateLocked(
                    reason = SessionRequestFailureReason.GUARD_NOT_CURRENT,
                    clearCookies = false,
                    clearLedger = false,
                )
                invalidated = true
            }
        }
        val drained = if (invalidated) awaitDrained(drainTimeoutMs) else true
        return CampusHostLifecycleResult(result.code, drained)
    }

    /**
     * RIN-40 route-admission gate: S1's [setAcademicRoute] is only a generation
     * primitive and never enables a route on its own. Non-offline routes must
     * stay fail-closed until the caller supplies independently verified
     * protocol and account-identity evidence. Rejection performs no journal
     * CAS, invalidates no fence, and performs zero network sends.
     */
    suspend fun requestAcademicRoute(
        route: CampusAcademicRoute,
        protocolVerified: Boolean = false,
        identityVerified: Boolean = false,
        drainTimeoutMs: Long = 5_000L,
    ): CampusHostLifecycleResult {
        if (route != CampusAcademicRoute.OFFLINE) {
            if (!protocolVerified) {
                return CampusHostLifecycleResult(CampusAuthorityCode.PROTOCOL_UNVERIFIED, drained = true)
            }
            if (!identityVerified) {
                return CampusHostLifecycleResult(CampusAuthorityCode.IDENTITY_UNVERIFIED, drained = true)
            }
        }
        return setAcademicRoute(route, drainTimeoutMs)
    }

    // ------------------------------------------------------------------
    // Engine & binding management
    // ------------------------------------------------------------------

    suspend fun registerEngine(engineBindingId: String): CampusAuthorityCommandResult =
        host.linearize { authority ->
            if (closed || host.authDrainBlocksNewRegistrationLocked()) {
                return@linearize CampusAuthorityCommandResult(CampusAuthorityCode.AUTHORITY_CLOSING)
            }
            authority.registerEngine(engineBindingId)
        }

    suspend fun openBinding(
        engineBindingId: String,
        serviceId: CampusServiceId,
        scopeKey: String? = null,
        ttlMs: Long? = 60_000L,
    ): CampusComposedBindingResult {
        val service = CampusServiceCatalog.descriptor(serviceId)
            ?: return CampusComposedBindingResult.Unavailable("UNKNOWN_SERVICE")
        val resolvedScope = scopeKey ?: service.scopeKey
        if (!service.allowsScopeKey(resolvedScope)) {
            return CampusComposedBindingResult.Rejected("SCOPE_NOT_ALLOWED")
        }
        return host.linearize { authority ->
            if (closed || host.authDrainBlocksNewRegistrationLocked()) {
                return@linearize CampusComposedBindingResult.Rejected("AUTH_FLIGHT_DRAIN_PENDING")
            }
            createBindingOnRegisteredEngineLocked(authority, engineBindingId, service, resolvedScope, ttlMs)
        }
    }

    suspend fun openStandaloneBinding(
        engineBindingId: String,
        serviceId: CampusServiceId,
        scopeKey: String? = null,
        ttlMs: Long? = 60_000L,
    ): CampusComposedBindingResult {
        val service = CampusServiceCatalog.descriptor(serviceId)
            ?: return CampusComposedBindingResult.Unavailable("UNKNOWN_SERVICE")
        val resolvedScope = scopeKey ?: service.scopeKey
        if (!service.allowsScopeKey(resolvedScope)) {
            return CampusComposedBindingResult.Rejected("SCOPE_NOT_ALLOWED")
        }
        return host.linearize { authority ->
            if (closed || host.authDrainBlocksNewRegistrationLocked()) {
                return@linearize CampusComposedBindingResult.Rejected("AUTH_FLIGHT_DRAIN_PENDING")
            }
            val reg = authority.registerEngine(engineBindingId)
            if (reg.code != CampusAuthorityCode.OK) {
                return@linearize CampusComposedBindingResult.Rejected(reg.code.name)
            }
            val result = createBindingOnRegisteredEngineLocked(
                authority,
                engineBindingId,
                service,
                resolvedScope,
                ttlMs,
            )
            if (result !is CampusComposedBindingResult.Bound) {
                authority.detachEngine(engineBindingId)
            }
            result
        }
    }

    private suspend fun createBindingOnRegisteredEngineLocked(
        authority: CampusSessionAuthority,
        engineBindingId: String,
        service: CampusServiceDescriptor,
        scopeKey: String,
        ttlMs: Long?,
    ): CampusComposedBindingResult {
        val leaseResult = authority.createLease(service.id.value, scopeKey, engineBindingId, ttlMs)
        val lease = leaseResult.lease
        if (leaseResult.code != CampusAuthorityCode.OK || lease == null) {
            return CampusComposedBindingResult.Rejected(leaseResult.code.name)
        }
        val capture = authority.captureFence(service.id.value, scopeKey, engineBindingId, lease.leaseId)
        val fence = capture.fence
        if (capture.code != CampusAuthorityCode.OK || fence == null) {
            authority.revokeLease(lease.leaseId)
            return CampusComposedBindingResult.Rejected(capture.code.name)
        }
        val guard = fence.guard.toSessionScopeGuard()
        val public = CampusComposedBinding(
            engineBindingId = engineBindingId,
            hostLeaseId = lease.leaseId,
            serviceId = service.id,
            scopeKey = scopeKey,
            guard = guard,
        )
        lateinit var internalBinding: InternalBinding
        val bridge = CampusAuthorityDispatchBridge(
            host = host,
            providerId = CampusSessionProvider.id,
            engineBindingId = engineBindingId,
            hostLeaseId = lease.leaseId,
            onAfterSettlementLocked = { admission ->
                val pending = internalBinding.pendingCookieSettlement
                internalBinding.pendingCookieSettlement = null
                if (pending != null) {
                    stateRegistry.reconcileCommittedCookiesLocked(
                        cookieJar = cookieJar,
                        guard = admission.guard,
                        serviceId = service.id.value,
                        scopeKey = scopeKey,
                        requestUrl = pending.requestUrl,
                        candidateEvents = pending.events,
                    )
                }
            },
            onAfterAbandonLocked = {
                internalBinding.pendingCookieSettlement = null
            },
            globalPrivacyGate = config.globalPrivacyGate,
        )
        val engine = SessionRequestEngine(
            providerId = CampusSessionProvider.id,
            dispatchAuthority = bridge,
            networkPolicy = networkPolicy,
            cookieJar = cookieJar,
            governor = governor,
            transport = config.transport,
            reconciliationLedger = reconciliationLedger,
            nowMs = config.nowMs,
        )
        val materializer = CampusProviderMaterializer(
            host = host,
            cookieJar = cookieJar,
            tokenStore = tokenStore,
            stateRegistry = stateRegistry,
            authDriver = authDriver,
            fixturePort = config.fixturePort,
            engineBindingId = engineBindingId,
            hostLeaseId = lease.leaseId,
            isCompositionClosed = { closed },
            isBindingClosed = { closed || internalBinding.revoked },
            allocateRegistrationIdLocked = {
                registrationSeq += 1L
                "reg-$engineBindingId-${lease.leaseId}-$registrationSeq"
            },
            launchSettleGateLocked = { gate -> launchSettleGateLocked(gate) },
            cancelSettleGateLocked = { gate -> cancelSettleGateLocked(gate) },
            onPendingResponseCookiesLocked = { url, events ->
                internalBinding.pendingCookieSettlement = PendingCookieSettlement(url, events)
            },
            responseSetCookieParser = config.responseSetCookieParser,
            nowMs = config.nowMs,
        )
        val gateway = CampusTypedHostGateway(
            engine = engine,
            providerId = CampusSessionProvider.id,
            setCookieEvents = config.responseSetCookieParser,
            operationMaterializer = materializer,
        )
        internalBinding = InternalBinding(
            public = public,
            fence = fence,
            materializer = materializer,
            gateway = gateway,
        )
        activeBindings[lease.leaseId] = internalBinding
        return CampusComposedBindingResult.Bound(public)
    }

    suspend fun detachEngine(
        engineBindingId: String,
        drainTimeoutMs: Long = 5_000L,
    ): CampusHostDetachResult {
        val result = host.detachEngine(engineBindingId) {
            cancelRequestsLocked(SessionRequestFailureReason.GUARD_NOT_CURRENT) { req ->
                req.binding.engineBindingId == engineBindingId
            }
            val victims = activeBindings.values.filter { it.public.engineBindingId == engineBindingId }
            for (victim in victims) {
                victim.revoked = true
                activeBindings.remove(victim.public.hostLeaseId)
            }
        }
        val drained = awaitDrained(drainTimeoutMs)
        return CampusHostDetachResult(
            code = result.code,
            removedWaiters = result.removedWaiters,
            cancelledFlights = result.cancelledFlights,
            revokedLeases = result.revokedLeases,
            drained = drained,
        )
    }

    suspend fun revokeBinding(
        binding: CampusComposedBinding,
        drainTimeoutMs: Long = 5_000L,
    ): CampusHostLifecycleResult {
        val result = host.revokeLease(binding.hostLeaseId) {
            cancelRequestsLocked(SessionRequestFailureReason.GUARD_NOT_CURRENT) { req ->
                req.binding.hostLeaseId == binding.hostLeaseId
            }
            activeBindings.remove(binding.hostLeaseId)?.revoked = true
        }
        webViewBroker.flushPendingAuthorityRevocations()
        val drained = awaitDrained(drainTimeoutMs)
        return CampusHostLifecycleResult(result.code, drained)
    }

    // ------------------------------------------------------------------
    // Typed operations, scope materialization, scoped store, WebView
    // ------------------------------------------------------------------

    suspend fun executeRead(
        binding: CampusComposedBinding,
        operationId: String,
    ): CampusTypedHostResult<CampusTypedHostDto> {
        val service = CampusServiceCatalog.serviceForOperation(operationId)
            ?: return CampusTypedHostResult.InvalidOperation(operationId, "unknown_operation")
        if (service.availability == CampusServiceAvailability.UNAVAILABLE) {
            return CampusTypedHostResult.Unavailable(
                service.id,
                service.unavailableReason ?: "unavailable",
            )
        }
        if (service.availability != CampusServiceAvailability.OFFLINE_TYPED_IMPLEMENTED) {
            return CampusTypedHostResult.Unavailable(service.id, "no_typed_http_operation")
        }
        val operation = CampusServiceCatalog.operation(operationId)
            ?: return CampusTypedHostResult.InvalidOperation(operationId, "unknown_operation")
        if (operation.fixtureOnly) {
            return CampusTypedHostResult.Unavailable(
                service.id,
                "READ_ONLY_POST_AUTH_REPLAY_NOT_APPROVED",
            )
        }
        if (binding.serviceId != service.id || binding.scopeKey != operation.scopeKey) {
            return CampusTypedHostResult.InvalidOperation(operationId, "scope_mismatch")
        }

        var launched: ActiveRequest? = null
        val preFailure: CampusTypedHostResult<CampusTypedHostDto>? = host.linearize { authority ->
            if (closed) {
                return@linearize CampusTypedHostResult.Failed(
                    service.id,
                    SessionRequestFailureReason.GUARD_NOT_CURRENT,
                    0,
                )
            }
            if (config.globalPrivacyGate?.isBlocked() == true) {
                return@linearize CampusTypedHostResult.Failed(
                    service.id,
                    SessionRequestFailureReason.PRIVACY_BLOCKED,
                    0,
                )
            }
            val snap = authority.snapshot()
            if (snap.privacyState != null &&
                snap.privacyState != moe.rinn.mychu.shared.campus.authority.CampusPrivacyState.GRANTED
            ) {
                return@linearize CampusTypedHostResult.Failed(
                    service.id,
                    SessionRequestFailureReason.PRIVACY_BLOCKED,
                    0,
                )
            }
            val internal = activeBindings[binding.hostLeaseId]
            if (internal == null || internal.revoked || internal.public !== binding ||
                !authority.isFenceCurrent(internal.fence)
            ) {
                return@linearize CampusTypedHostResult.Failed(
                    service.id,
                    SessionRequestFailureReason.GUARD_NOT_CURRENT,
                    0,
                )
            }
            val req = ActiveRequest(binding)
            val job = requestScope.launch(Dispatchers.Default, start = CoroutineStart.LAZY) {
                try {
                    val outcome = internal.gateway.executeRead(operationId, binding.guard)
                    req.deferred.complete(outcome)
                } catch (cancelled: CancellationException) {
                    req.deferred.complete(
                        CampusTypedHostResult.Failed(
                            service.id,
                            req.cancelReason ?: SessionRequestFailureReason.GUARD_NOT_CURRENT,
                            0,
                        ),
                    )
                    throw cancelled
                } catch (_: Throwable) {
                    req.deferred.complete(
                        CampusTypedHostResult.Failed(
                            service.id,
                            SessionRequestFailureReason.UNKNOWN,
                            0,
                        ),
                    )
                } finally {
                    val currentJob = kotlin.coroutines.coroutineContext[Job]
                    withContext(NonCancellable) {
                        host.linearize {
                            activeRequests.remove(req)
                            if (currentJob != null) {
                                allRequestJobs.remove(currentJob)
                                stoppedRequestJobs.remove(currentJob)
                            }
                        }
                    }
                }
            }
            req.job = job
            activeRequests += req
            allRequestJobs += job
            launched = req
            null
        }
        if (preFailure != null) return preFailure
        val req = launched!!
        val job = req.job!!
        if (job.isCompleted || job.isCancelled) {
            withContext(NonCancellable) {
                host.linearize {
                    activeRequests.remove(req)
                    allRequestJobs.remove(job)
                    stoppedRequestJobs.remove(job)
                }
            }
        } else {
            job.start()
        }
        return try {
            req.deferred.await()
        } catch (cancelled: CancellationException) {
            withContext(NonCancellable) {
                host.linearize {
                    stopRequestLocked(req, SessionRequestFailureReason.GUARD_NOT_CURRENT)
                }
            }
            throw cancelled
        }
    }

    suspend fun executeWrite(
        @Suppress("UNUSED_PARAMETER") binding: CampusComposedBinding,
        operationId: String,
    ): CampusTypedHostResult<CampusTypedHostDto> =
        CampusTypedHostResult.InvalidOperation(operationId, "UNREGISTERED_WRITE")

    suspend fun materializeScope(
        binding: CampusComposedBinding,
        targetUrl: SessionUrl,
        reason: CampusAuthMaterializeReason = CampusAuthMaterializeReason.INITIAL,
    ): CampusMaterializedScopeResult {
        val service = CampusServiceCatalog.descriptor(binding.serviceId)
            ?: return CampusMaterializedScopeResult.Failed(SessionRequestFailureReason.OPERATION_SCOPE_MISMATCH)
        val internal = host.linearize { authority ->
            if (closed) return@linearize null
            val candidate = activeBindings[binding.hostLeaseId] ?: return@linearize null
            if (candidate.revoked || candidate.public !== binding || !authority.isFenceCurrent(candidate.fence)) {
                return@linearize null
            }
            candidate
        } ?: return CampusMaterializedScopeResult.Failed(SessionRequestFailureReason.GUARD_NOT_CURRENT)
        return internal.materializer.materializeScope(
            guard = binding.guard,
            service = service,
            scopeKey = binding.scopeKey,
            targetUrl = targetUrl,
            reason = reason,
        )
    }

    suspend fun scopedPut(
        binding: CampusComposedBinding,
        key: String,
        value: String,
    ): CampusAuthorityCommandResult = host.linearize { authority ->
        val internal = activeBindings[binding.hostLeaseId]
            ?: return@linearize CampusAuthorityCommandResult(CampusAuthorityCode.STALE_FENCE)
        if (closed || internal.revoked || internal.public !== binding) {
            return@linearize CampusAuthorityCommandResult(CampusAuthorityCode.STALE_FENCE)
        }
        authority.scopedPutAsTrustedHost(internal.fence, key, value)
    }

    suspend fun scopedGet(
        binding: CampusComposedBinding,
        key: String,
    ): CampusScopedReadResult = host.linearize { authority ->
        val internal = activeBindings[binding.hostLeaseId]
            ?: return@linearize CampusScopedReadResult(CampusAuthorityCode.STALE_FENCE)
        if (closed || internal.revoked || internal.public !== binding) {
            return@linearize CampusScopedReadResult(CampusAuthorityCode.STALE_FENCE)
        }
        authority.scopedGet(internal.fence.guard, key)
    }

    suspend fun scopedRemove(
        binding: CampusComposedBinding,
        key: String,
    ): CampusAuthorityCommandResult = host.linearize { authority ->
        val internal = activeBindings[binding.hostLeaseId]
            ?: return@linearize CampusAuthorityCommandResult(CampusAuthorityCode.STALE_FENCE)
        if (closed || internal.revoked || internal.public !== binding) {
            return@linearize CampusAuthorityCommandResult(CampusAuthorityCode.STALE_FENCE)
        }
        authority.scopedRemove(internal.fence.guard, key)
    }

    suspend fun acquireWebViewLease(
        binding: CampusComposedBinding,
        request: CampusWebViewLeaseRequest,
    ): CampusWebViewLeaseResult {
        var privacyBlocked = false
        val parentCheck = host.linearize { authority ->
            if (config.globalPrivacyGate?.isBlocked() == true) {
                privacyBlocked = true
                return@linearize null
            }
            if (closed) return@linearize null
            val internal = activeBindings[binding.hostLeaseId] ?: return@linearize null
            if (internal.revoked ||
                internal.public !== binding ||
                internal.public.engineBindingId != request.engineBindingId ||
                internal.public.serviceId != request.serviceId ||
                !authority.isLeaseActive(binding.hostLeaseId) ||
                !authority.isFenceCurrent(internal.fence)
            ) {
                return@linearize null
            }
            ParentBindingCheck(
                parentLeaseId = binding.hostLeaseId,
                parentFence = internal.fence,
                isBindingCurrentLocked = {
                    !closed &&
                        !internal.revoked &&
                        activeBindings[binding.hostLeaseId] === internal
                },
            )
        } ?: return CampusWebViewLeaseResult.Rejected(
            if (privacyBlocked) "PRIVACY_BLOCKED" else "PARENT_LEASE_INACTIVE",
        )
        return webViewBroker.acquireBound(parentCheck, binding.guard, request)
    }

    internal suspend fun acquireWebViewLeaseById(
        engineBindingId: String,
        bindingLeaseId: String,
        request: CampusWebViewLeaseRequest,
    ): Pair<CampusComposedBinding?, CampusWebViewLeaseResult> {
        var privacyBlocked = false
        val resolved = host.linearize { authority ->
            if (config.globalPrivacyGate?.isBlocked() == true) {
                privacyBlocked = true
                return@linearize null
            }
            if (closed) return@linearize null
            val internal = activeBindings[bindingLeaseId] ?: return@linearize null
            if (internal.revoked ||
                internal.public.engineBindingId != engineBindingId ||
                internal.public.serviceId != request.serviceId ||
                !authority.isLeaseActive(bindingLeaseId) ||
                !authority.isFenceCurrent(internal.fence)
            ) {
                return@linearize null
            }
            internal.public to ParentBindingCheck(
                parentLeaseId = bindingLeaseId,
                parentFence = internal.fence,
                isBindingCurrentLocked = {
                    !closed &&
                        !internal.revoked &&
                        activeBindings[bindingLeaseId] === internal
                },
            )
        } ?: return null to CampusWebViewLeaseResult.Rejected(
            if (privacyBlocked) "PRIVACY_BLOCKED" else "PARENT_LEASE_INACTIVE",
        )
        val (binding, parentCheck) = resolved
        return binding to webViewBroker.acquireBound(parentCheck, binding.guard, request)
    }

    internal suspend fun <T> linearizePlatformState(block: suspend (CampusSessionAuthority) -> T): T =
        host.linearize(block)

    internal suspend fun isParentBindingCurrentLocked(
        authority: CampusSessionAuthority,
        parentLeaseId: String,
    ): Boolean {
        if (closed) return false
        val internal = activeBindings[parentLeaseId] ?: return false
        return !internal.revoked &&
            authority.isLeaseActive(parentLeaseId) &&
            authority.isFenceCurrent(internal.fence)
    }

    internal suspend fun isGuardCurrentForTrustedSeed(guard: SessionScopeGuard): Boolean =
        host.linearize { authority ->
            if (closed || config.globalPrivacyGate?.isBlocked() == true) return@linearize false
            val snap = authority.snapshot()
            if (snap.privacyState != null && snap.privacyState != CampusPrivacyState.GRANTED) {
                return@linearize false
            }
            val campusGuard = campusGuardOf(guard) ?: return@linearize false
            authority.isGuardCurrent(campusGuard)
        }

    suspend fun navigateWebView(
        handle: CampusWebViewLeaseHandle,
        observedUrl: SessionUrl,
    ): CampusWebViewNavigationDecision = webViewBroker.navigate(handle, observedUrl)

    suspend fun injectWebView(
        handle: CampusWebViewLeaseHandle,
        port: CampusWebViewInjectionPort,
    ): Boolean = webViewBroker.injectInto(handle, port)

    suspend fun revokeWebViewLease(
        handle: CampusWebViewLeaseHandle,
        reason: String,
    ): Boolean = webViewBroker.revoke(handle, reason)

    internal suspend fun isWebViewLeaseActive(handle: CampusWebViewLeaseHandle): Boolean =
        webViewBroker.isActive(handle)

    internal fun addInvalidationListener(listener: (CampusAuthorityInvalidation) -> Unit) {
        host.addInvalidationListener(listener)
    }

    internal suspend fun resolveBindingForPlatform(
        engineBindingId: String,
        bindingLeaseId: String,
    ): CampusComposedBinding? = host.linearize { authority ->
        if (closed) return@linearize null
        val internal = activeBindings[bindingLeaseId] ?: return@linearize null
        if (internal.revoked ||
            internal.public.engineBindingId != engineBindingId ||
            !authority.isFenceCurrent(internal.fence)
        ) {
            return@linearize null
        }
        internal.public
    }

    fun createDartAdapter(
        enabled: Boolean = false,
        bindingProvider: () -> CampusComposedBinding? = { null },
    ): CampusComposedDartAdapter = CampusComposedDartAdapter(
        enabled = enabled,
        composition = this,
        bindingProvider = bindingProvider,
    )

    // ------------------------------------------------------------------
    // Drain, close & inspection seams (internal test only)
    // ------------------------------------------------------------------

    suspend fun awaitDrained(timeoutMs: Long = 5_000L): Boolean {
        val authDrained = host.awaitAuthFlightsStopped(timeoutMs)
        val (reqSnapshot, settleSnapshot) = host.linearize {
            pruneRequestJobsLocked()
            pruneSettleJobsLocked()
            stoppedRequestJobs.toList() to stoppedSettleJobs.toList()
        }
        val reqDrained = awaitRequestJobs(reqSnapshot, timeoutMs)
        val settleDrained = awaitSettleJobs(settleSnapshot, timeoutMs)
        val webViewDrain = webViewPlatformHook?.awaitPlatformDrained(timeoutMs)
            ?: CampusWebViewDrainStatus(physicallyDrained = true, cleanupVerified = true)
        host.linearize {
            requestDrainIncomplete = !reqDrained
            settleDrainIncomplete = !settleDrained
        }
        return authDrained && reqDrained && settleDrained && webViewDrain.ok
    }

    suspend fun close(drainTimeoutMs: Long = 5_000L): Boolean {
        val (reqSnapshot, settleSnapshot) = withContext(NonCancellable) {
            host.linearize {
                closed = true
                webViewPlatformHook?.onHostCloseLocked()
                clearRuntimeStateLocked(
                    reason = SessionRequestFailureReason.GUARD_NOT_CURRENT,
                    clearCookies = true,
                    clearLedger = false,
                )
                for (job in allRequestJobs.toList()) {
                    if (!job.isCompleted) {
                        stoppedRequestJobs += job
                        job.cancel()
                    }
                }
                for (job in allSettleJobs.toList()) {
                    if (!job.isCompleted) {
                        stoppedSettleJobs += job
                        job.cancel()
                    }
                }
                pruneRequestJobsLocked()
                pruneSettleJobsLocked()
                stoppedRequestJobs.toList() to stoppedSettleJobs.toList()
            }
        }
        webViewBroker.close()
        val authDrained = host.closeAuthFlights(drainTimeoutMs)
        val reqDrained = awaitRequestJobs(reqSnapshot, drainTimeoutMs)
        val settleDrained = awaitSettleJobs(settleSnapshot, drainTimeoutMs)
        val webViewDrain = webViewPlatformHook?.awaitPlatformDrained(drainTimeoutMs)
            ?: CampusWebViewDrainStatus(physicallyDrained = true, cleanupVerified = true)
        host.linearize {
            requestDrainIncomplete = !reqDrained
            settleDrainIncomplete = !settleDrained
        }
        if (authDrained && reqDrained && settleDrained && webViewDrain.physicallyDrained) {
            requestScope.cancel()
            settleScope.cancel()
            webViewPlatformHook?.shutdownScope()
            if (webViewDrain.cleanupVerified) {
                host.closeAuthority()
                return true
            }
        }
        return false
    }

    internal suspend fun governorSnapshotForTest(binding: CampusComposedBinding): SessionGovernorSnapshot =
        governor.snapshot(binding.guard.permitScope)

    internal suspend fun cookieHeaderForTest(
        binding: CampusComposedBinding,
        url: SessionUrl,
    ): String? = host.linearize {
        cookieJar.cookieHeaderFor(
            guard = binding.guard,
            request = SessionHttpRequest(
                providerId = binding.guard.providerId,
                serviceId = binding.serviceId.value,
                scopeKey = binding.scopeKey,
                method = moe.rinn.mychu.shared.session.core.SessionHttpMethod.GET,
                url = url,
            ),
            nowMs = config.nowMs(),
        )
    }

    internal suspend fun cookieHeaderForScopeTest(
        guard: SessionScopeGuard,
        url: SessionUrl,
    ): String? = host.linearize {
        cookieJar.cookieHeaderFor(
            guard = guard,
            request = SessionHttpRequest(
                providerId = guard.providerId,
                serviceId = guard.serviceId,
                scopeKey = guard.scopeKey,
                method = moe.rinn.mychu.shared.session.core.SessionHttpMethod.GET,
                url = url,
            ),
            nowMs = config.nowMs(),
        )
    }

    internal suspend fun hasCookieRecordForScopeTest(
        guard: SessionScopeGuard,
        identity: SessionCookieIdentity,
    ): Boolean = host.linearize { cookieJar.recordFor(guard, identity) != null }

    internal suspend fun isSettleActiveForTest(
        serviceId: CampusServiceId,
        scopeKey: String,
    ): Boolean = host.linearize { stateRegistry.stateForLocked(serviceId.value, scopeKey).activeSettle != null }

    internal suspend fun tokenCountForTest(): Int = host.linearize { tokenStore.sizeLocked() }

    internal suspend fun ledgerCountForTest(guard: SessionScopeGuard): Int =
        reconciliationLedger.visibleFor(guard).size

    internal suspend fun trackedCookieCountForTest(serviceId: CampusServiceId, scopeKey: String): Int =
        host.linearize { stateRegistry.trackedCookieCountLocked(serviceId.value, scopeKey) }

    internal suspend fun materialVersionForTest(serviceId: CampusServiceId, scopeKey: String): Long =
        host.linearize { stateRegistry.versionLocked(serviceId.value, scopeKey) }

    internal suspend fun activeBindingCountForTest(): Int =
        host.linearize { activeBindings.size }

    internal suspend fun webViewLeaseCountForTest(): Int = webViewBroker.leaseCountForTest()

    internal suspend fun injectNonCampusGuardTest(
        foreignGuard: SessionScopeGuard,
        operationId: String,
    ): CampusTypedHostResult<CampusTypedHostDto> {
        val service = CampusServiceCatalog.serviceForOperation(operationId)
            ?: return CampusTypedHostResult.InvalidOperation(operationId, "unknown_operation")
        val bridge = CampusAuthorityDispatchBridge(
            host = host,
            providerId = CampusSessionProvider.id,
            engineBindingId = "foreign-check",
            hostLeaseId = "foreign-lease",
        )
        val engine = SessionRequestEngine(
            providerId = CampusSessionProvider.id,
            dispatchAuthority = bridge,
            networkPolicy = networkPolicy,
            cookieJar = cookieJar,
            governor = governor,
            transport = config.transport,
            reconciliationLedger = reconciliationLedger,
            nowMs = config.nowMs,
        )
        return CampusTypedHostGateway(engine, CampusSessionProvider.id)
            .executeRead(operationId, foreignGuard)
    }

    // ------------------------------------------------------------------
    // Internal helpers (must hold host.linearize)
    // ------------------------------------------------------------------

    private suspend fun clearRuntimeStateLocked(
        reason: SessionRequestFailureReason,
        clearCookies: Boolean,
        clearLedger: Boolean,
    ) {
        cancelRequestsLocked(reason) { true }
        for (item in activeBindings.values) {
            item.revoked = true
        }
        activeBindings.clear()
        tokenStore.clearLocked()
        if (clearCookies) {
            val cleared = cookieJar.clear()
            if (cleared) {
                stateRegistry.clearAllLocked { gate -> cancelSettleGateLocked(gate) }
            } else {
                stateRegistry.resetFreshnessAndSettlesLocked { gate -> cancelSettleGateLocked(gate) }
            }
        } else {
            stateRegistry.resetFreshnessAndSettlesLocked { gate -> cancelSettleGateLocked(gate) }
        }
        if (clearLedger) reconciliationLedger.clear()
    }

    private fun cancelRequestsLocked(
        reason: SessionRequestFailureReason,
        predicate: (ActiveRequest) -> Boolean,
    ) {
        val victims = activeRequests.filter(predicate)
        for (req in victims) {
            stopRequestLocked(req, reason)
        }
    }

    private fun stopRequestLocked(req: ActiveRequest, reason: SessionRequestFailureReason) {
        activeRequests.remove(req)
        req.cancelReason = reason
        req.deferred.complete(
            CampusTypedHostResult.Failed(req.binding.serviceId, reason, 0),
        )
        req.job?.let { job ->
            if (!job.isCompleted) {
                stoppedRequestJobs += job
                job.cancel()
            }
        }
    }

    private fun launchSettleGateLocked(gate: CampusMaterialStateRegistry.SettleGate) {
        val job = settleScope.launch(Dispatchers.Default, start = CoroutineStart.LAZY) {
            var allowed = false
            try {
                config.postExchangeSettle(gate.settleMs)
                allowed = host.linearize { authority ->
                    if (closed) return@linearize false
                    val snap = authority.snapshot()
                    if (snap.privacyState != null && snap.privacyState != CampusPrivacyState.GRANTED) {
                        return@linearize false
                    }
                    val campusGuard = campusGuardOf(gate.guard) ?: return@linearize false
                    authority.isGuardCurrent(campusGuard)
                }
            } catch (cancelled: CancellationException) {
                allowed = false
                throw cancelled
            } catch (_: Throwable) {
                allowed = false
            } finally {
                val currentJob = kotlin.coroutines.coroutineContext[Job]
                withContext(NonCancellable) {
                    host.linearize {
                        stateRegistry.completeSettleGateLocked(gate, allowed)
                        if (currentJob != null) {
                            allSettleJobs.remove(currentJob)
                            stoppedSettleJobs.remove(currentJob)
                        }
                    }
                }
            }
        }
        gate.job = job
        allSettleJobs += job
        job.start()
    }

    private fun cancelSettleGateLocked(gate: CampusMaterialStateRegistry.SettleGate) {
        gate.ready.complete(false)
        gate.job?.let { job ->
            if (!job.isCompleted) {
                stoppedSettleJobs += job
                job.cancel()
            } else {
                allSettleJobs.remove(job)
                stoppedSettleJobs.remove(job)
            }
        }
    }

    private fun campusGuardOf(guard: SessionScopeGuard): CampusScopeGuard? {
        if (guard.providerId != CampusSessionProvider.id) return null
        val owner = CampusAuthorityOwner.entries.firstOrNull { it.name == guard.ownerTag } ?: return null
        return CampusScopeGuard(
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
    }

    private fun pruneRequestJobsLocked() {
        allRequestJobs.removeAll { it.isCompleted }
        stoppedRequestJobs.removeAll { it.isCompleted }
    }

    private fun pruneSettleJobsLocked() {
        allSettleJobs.removeAll { it.isCompleted }
        stoppedSettleJobs.removeAll { it.isCompleted }
    }

    private suspend fun awaitRequestJobs(jobsSnapshot: List<Job>, timeoutMs: Long): Boolean =
        withContext(NonCancellable) {
            if (jobsSnapshot.isEmpty()) return@withContext true
            (withTimeoutOrNull(timeoutMs) {
                jobsSnapshot.forEach { it.join() }
                true
            } ?: false) && host.linearize {
                pruneRequestJobsLocked()
                jobsSnapshot.none { !it.isCompleted }
            }
        }

    private suspend fun awaitSettleJobs(jobsSnapshot: List<Job>, timeoutMs: Long): Boolean =
        withContext(NonCancellable) {
            if (jobsSnapshot.isEmpty()) return@withContext true
            (withTimeoutOrNull(timeoutMs) {
                jobsSnapshot.forEach { it.join() }
                true
            } ?: false) && host.linearize {
                pruneSettleJobsLocked()
                jobsSnapshot.none { !it.isCompleted }
            }
        }

    private data class PendingCookieSettlement(
        val requestUrl: SessionUrl,
        val events: List<SessionSetCookieEvent>,
    )

    private class InternalBinding(
        val public: CampusComposedBinding,
        val fence: CampusOperationFence,
        val materializer: CampusProviderMaterializer,
        val gateway: CampusTypedHostGateway,
        var revoked: Boolean = false,
        var pendingCookieSettlement: PendingCookieSettlement? = null,
    )

    private class ActiveRequest(
        val binding: CampusComposedBinding,
    ) {
        val deferred = CompletableDeferred<CampusTypedHostResult<CampusTypedHostDto>>()
        var job: Job? = null
        var cancelReason: SessionRequestFailureReason? = null
    }
}
