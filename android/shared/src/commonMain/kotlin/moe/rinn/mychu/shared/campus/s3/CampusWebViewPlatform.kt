package moe.rinn.mychu.shared.campus.s3

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import moe.rinn.mychu.shared.campus.authority.CampusSessionAuthority
import moe.rinn.mychu.shared.session.core.SessionUrl

/**
 * Reports whether the current WebView runtime can prove isolated cookie and
 * storage ownership separate from legacy Dart/Chaoxing WebViews.
 */
internal enum class CampusWebViewIsolationStatus {
    ISOLATED_VERIFIED,
    UNVERIFIED_SHARED_GLOBAL_STORE,
    PLATFORM_UNAVAILABLE,
}

internal enum class CampusWebViewPlatformStatus(val code: String) {
    OK("OK"),
    ISOLATION_UNVERIFIED("UNVERIFIED_SHARED_GLOBAL_STORE"),
    PLATFORM_UNAVAILABLE("PLATFORM_UNAVAILABLE"),
    NAMESPACE_INVALID("NAMESPACE_INVALID"),
    NAMESPACE_BUSY("WEBVIEW_NAMESPACE_BUSY"),
    HOST_CLOSED("HOST_CLOSED"),
    CLEANUP_IN_PROGRESS("WEBVIEW_CLEANUP_IN_PROGRESS"),
    CLEANUP_UNVERIFIED("WEBVIEW_CLEANUP_UNVERIFIED"),
    LEASE_REJECTED("LEASE_REJECTED"),
    LEASE_UNAVAILABLE("LEASE_UNAVAILABLE"),
    INSTANCE_CREATE_FAILED("INSTANCE_CREATE_FAILED"),
    COOKIE_SEED_FAILED("COOKIE_SEED_FAILED"),
    LOAD_FAILED("LOAD_FAILED"),
    LEASE_REVOKED("LEASE_REVOKED"),
    REVOKED_DURING_INJECTION("REVOKED_DURING_INJECTION"),
    NAVIGATION_BLOCKED("NAVIGATION_BLOCKED"),
    SUBFRAME_BLOCKED("SUBFRAME_BLOCKED"),
    STALE_NAVIGATION_GENERATION("STALE_NAVIGATION_GENERATION"),
    INJECTION_BLOCKED("INJECTION_BLOCKED"),
}

internal data class CampusWebViewOpenResult(
    val status: CampusWebViewPlatformStatus,
    val detailCode: String = status.code,
    val handle: CampusWebViewLeaseHandle? = null,
    val navigationGeneration: Long = 0L,
) {
    val ok: Boolean get() = status == CampusWebViewPlatformStatus.OK && handle != null
}

internal data class CampusWebViewNavigationResult(
    val allowed: Boolean,
    val status: CampusWebViewPlatformStatus,
)

internal data class CampusWebViewInjectionResult(
    val ok: Boolean,
    val status: CampusWebViewPlatformStatus,
    val appliedScripts: List<CampusFixedScriptId> = emptyList(),
)

internal data class CampusWebViewTeardownResult(
    val revoked: Boolean,
    val cleanupVerified: Boolean,
    val status: CampusWebViewPlatformStatus,
)

/**
 * Constrained platform WebView runtime contract. Intentionally exposes no
 * generic `evaluateJavascript`, no arbitrary URL loader, and no raw cookie or
 * header bridge.
 */
internal interface CampusWebViewRuntimeDriver {
    val isolationStatus: CampusWebViewIsolationStatus
    val namespace: String

    suspend fun createInstance(instanceId: String, namespace: String): Boolean
    suspend fun seedCookiesAndVerify(instanceId: String, cookies: List<CampusWebViewCookieSeed>): Boolean
    suspend fun loadReviewedEntry(instanceId: String, entryUrl: SessionUrl, navigationGeneration: Long): Boolean
    suspend fun applyFixedScript(
        instanceId: String,
        scriptId: CampusFixedScriptId,
        targetUrl: SessionUrl,
        navigationGeneration: Long,
    ): Boolean

    suspend fun stopLoading(instanceId: String): Boolean
    suspend fun destroyInstance(instanceId: String): Boolean
    suspend fun clearIsolatedCookiesAndVerify(instanceId: String, namespace: String): Boolean
    suspend fun clearIsolatedStorageAndVerify(instanceId: String, namespace: String): Boolean
}

internal fun validateCampusWebViewNamespace(namespace: String): Boolean {
    if (namespace.isBlank()) return false
    if (namespace.any { it.isWhitespace() || it == '/' || it == '\\' }) return false
    if (namespace.contains("..")) return false
    val lower = namespace.lowercase()
    if (lower == "default" || lower == "global" || lower.contains("chaoxing")) return false
    return lower.all { it in 'a'..'z' || it in '0'..'9' || it == '-' || it == '_' || it == '.' }
}

/**
 * Isolated WebView platform controller bound to one [CampusIsolatedHostComposition]
 * and one [CampusWebViewRuntimeDriver].
 *
 * Concurrency & drain contract:
 * - All mutable controller state is linearized exclusively under
 *   [CampusIsolatedHostComposition.linearizePlatformState] (same host lock as S1
 *   lifecycle/leases/revocations; no separate controller mutex or async pump).
 * - Lock order is strictly `session.lifecycleMutex` -> `host.linearize`.
 * - Shared namespace allows at most one active/opening session until physical
 *   teardown completes and cleanup is verified.
 * - All invalidation/close/revoke/rollback teardowns are tracked in
 *   `pendingTeardownJobs` & `inFlightTeardowns`, surfaced directly through
 *   [CampusWebViewPlatformHostHook] into the host's single drain/close/admission
 *   gate. Any cleanup failure permanently sets `cleanupFailed = true`.
 */
internal class CampusWebViewPlatformController(
    private val composition: CampusIsolatedHostComposition,
    private val driver: CampusWebViewRuntimeDriver,
) : CampusWebViewPlatformHostHook {
    private val teardownScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val activeSessions = mutableMapOf<String, PlatformSession>()
    private val openingSessions = mutableMapOf<String, PlatformSession>()
    private val pendingTeardownJobs = mutableSetOf<Job>()
    private val inFlightTeardowns = mutableMapOf<String, Job>()
    private var instanceSeq = 0L
    private var cleanupFailed = false
    private var closed = false
    private var teardownDrainIncomplete = false
    internal var onAfterGrantBeforeRegisterForTest: (suspend (CampusWebViewLeaseHandle) -> Unit)? = null

    init {
        composition.attachWebViewPlatformHook(this)
    }

    override fun blocksAdmissionLocked(): Boolean {
        prunePendingJobsLocked()
        return pendingTeardownJobs.isNotEmpty() || teardownDrainIncomplete || cleanupFailed
    }

    override fun isClosedAndClean(): Boolean {
        prunePendingJobsLocked()
        return closed &&
            activeSessions.isEmpty() &&
            openingSessions.isEmpty() &&
            pendingTeardownJobs.isEmpty() &&
            !teardownDrainIncomplete &&
            !cleanupFailed
    }

    override fun onHostInvalidationLocked(event: CampusAuthorityInvalidation) {
        val all = activeSessions.values.toList() + openingSessions.values.toList()
        val victims = when (event) {
            is CampusAuthorityInvalidation.LeaseRevoked ->
                all.filter { it.handle.leaseId == event.leaseId || it.parentBindingLeaseId == event.leaseId }
            is CampusAuthorityInvalidation.EngineDetached ->
                all.filter { it.engineBindingId == event.engineBindingId }
            is CampusAuthorityInvalidation.ServiceInvalidated ->
                all.filter { it.serviceId == CampusServiceId(event.serviceId) }
            CampusAuthorityInvalidation.All,
            CampusAuthorityInvalidation.PrivacyBlocked,
            -> all
        }
        val failClosedOnCleanupError = event != CampusAuthorityInvalidation.PrivacyBlocked
        for (victim in victims) {
            removeAndCancelSessionLocked(victim)
            scheduleTeardownLocked(victim, failClosedOnCleanupError = failClosedOnCleanupError)
        }
    }

    override fun onHostCloseLocked() {
        closed = true
        val victims = activeSessions.values.toList() + openingSessions.values.toList()
        for (victim in victims) {
            removeAndCancelSessionLocked(victim)
            scheduleTeardownLocked(victim)
        }
    }

    override suspend fun awaitPlatformDrained(timeoutMs: Long): CampusWebViewDrainStatus {
        val jobsSnapshot = composition.linearizePlatformState {
            prunePendingJobsLocked()
            pendingTeardownJobs.toList()
        }
        val joined = withContext(NonCancellable) {
            if (jobsSnapshot.isEmpty()) {
                true
            } else {
                withTimeoutOrNull(timeoutMs) {
                    jobsSnapshot.forEach { it.join() }
                    true
                } ?: false
            }
        }
        return composition.linearizePlatformState {
            prunePendingJobsLocked()
            val physicallyDrained = joined && pendingTeardownJobs.isEmpty()
            teardownDrainIncomplete = !physicallyDrained
            CampusWebViewDrainStatus(
                physicallyDrained = physicallyDrained,
                cleanupVerified = !cleanupFailed,
            )
        }
    }

    override fun shutdownScope() {
        teardownScope.cancel()
    }

    suspend fun openSession(
        binding: CampusComposedBinding,
        request: CampusWebViewLeaseRequest,
    ): CampusWebViewOpenResult = openSessionInternal(
        request = request,
        acquire = {
            binding.hostLeaseId to composition.acquireWebViewLease(binding, request)
        },
    )

    internal suspend fun openSessionByBindingId(
        engineBindingId: String,
        bindingLeaseId: String,
        request: CampusWebViewLeaseRequest,
    ): CampusWebViewOpenResult = openSessionInternal(
        request = request,
        acquire = {
            val (binding, leaseResult) = composition.acquireWebViewLeaseById(
                engineBindingId = engineBindingId,
                bindingLeaseId = bindingLeaseId,
                request = request,
            )
            (binding?.hostLeaseId ?: bindingLeaseId) to leaseResult
        },
    )

    private suspend fun openSessionInternal(
        request: CampusWebViewLeaseRequest,
        acquire: suspend () -> Pair<String, CampusWebViewLeaseResult>,
    ): CampusWebViewOpenResult {
        val precheck = composition.linearizePlatformState {
            precheckOpenLocked()
        }
        if (precheck != null) {
            return CampusWebViewOpenResult(status = precheck)
        }

        val (parentLeaseId, leaseResult) = acquire()
        val grant = when (leaseResult) {
            is CampusWebViewLeaseResult.Granted -> leaseResult.grant
            is CampusWebViewLeaseResult.Rejected -> {
                return CampusWebViewOpenResult(
                    status = CampusWebViewPlatformStatus.LEASE_REJECTED,
                    detailCode = leaseResult.code,
                )
            }
            is CampusWebViewLeaseResult.Unavailable -> {
                return CampusWebViewOpenResult(
                    status = CampusWebViewPlatformStatus.LEASE_UNAVAILABLE,
                    detailCode = leaseResult.code,
                )
            }
        }

        val handle = grant.handle
        val pageSpec = grant.pageSpec
        var registeredSession: PlatformSession? = null
        val session = try {
            if (pageSpec.entryUrl.scheme != "https" || pageSpec.entryUrl.port != 443) {
                composition.revokeWebViewLease(handle, "non_https_entry")
                return CampusWebViewOpenResult(
                    status = CampusWebViewPlatformStatus.NAVIGATION_BLOCKED,
                    detailCode = "NON_HTTPS_ENTRY",
                )
            }

            var capturedCookies: List<CampusWebViewCookieSeed> = emptyList()
            var capturedScripts: List<CampusFixedScriptId> = emptyList()
            val staged = composition.injectWebView(handle) { _, scriptIds, _, cookies ->
                capturedCookies = cookies.toList()
                capturedScripts = scriptIds.toList()
                true
            }
            if (!staged || !composition.isWebViewLeaseActive(handle)) {
                composition.revokeWebViewLease(handle, "lease_inactive_before_create")
                return CampusWebViewOpenResult(
                    status = CampusWebViewPlatformStatus.LEASE_REVOKED,
                    detailCode = "LEASE_INACTIVE_BEFORE_CREATE",
                )
            }

            onAfterGrantBeforeRegisterForTest?.invoke(handle)

            val callerJob = kotlin.coroutines.coroutineContext[Job]
            var blockReason: CampusWebViewPlatformStatus? = null
            val createdSession = composition.linearizePlatformState { authority ->
                val blocked = precheckOpenLocked()
                if (blocked != null) {
                    blockReason = blocked
                    return@linearizePlatformState null
                }
                if (!composition.isParentBindingCurrentLocked(authority, parentLeaseId) ||
                    !authority.isLeaseActive(handle.leaseId)
                ) {
                    blockReason = CampusWebViewPlatformStatus.LEASE_REVOKED
                    return@linearizePlatformState null
                }
                instanceSeq += 1L
                val created = PlatformSession(
                    handle = handle,
                    parentBindingLeaseId = parentLeaseId,
                    engineBindingId = request.engineBindingId,
                    serviceId = request.serviceId,
                    scopeKey = pageSpec.entryUrl.path,
                    pageSpec = pageSpec,
                    instanceId = "wv-${driver.namespace}-$instanceSeq",
                    namespace = driver.namespace,
                    navigationGeneration = 1L,
                    scriptIds = capturedScripts,
                    capturedCookies = capturedCookies,
                    openJob = callerJob,
                )
                openingSessions[handle.leaseId] = created
                created
            }
            if (createdSession == null) {
                composition.revokeWebViewLease(handle, "controller_blocked")
                return CampusWebViewOpenResult(
                    status = blockReason ?: CampusWebViewPlatformStatus.HOST_CLOSED,
                )
            }
            registeredSession = createdSession
            createdSession
        } catch (cancelled: CancellationException) {
            if (registeredSession == null) {
                withContext(NonCancellable) {
                    composition.revokeWebViewLease(handle, "open_cancelled_before_register")
                }
            }
            throw cancelled
        } catch (_: Exception) {
            if (registeredSession == null) {
                withContext(NonCancellable) {
                    composition.revokeWebViewLease(handle, "open_failed_before_register")
                }
            }
            return CampusWebViewOpenResult(status = CampusWebViewPlatformStatus.INSTANCE_CREATE_FAILED)
        }
        val capturedCookies = session.capturedCookies

        return try {
            val createdOk = session.lifecycleMutex.withLock {
                if (!isSessionUsable(session, allowOpening = true)) return@withLock null
                runDriverBoolean { driver.createInstance(session.instanceId, session.namespace) }
            }
            if (createdOk == null) {
                rollbackSession(session, "revoked_before_create")
                return CampusWebViewOpenResult(status = CampusWebViewPlatformStatus.LEASE_REVOKED)
            }
            if (!createdOk) {
                rollbackSession(session, "instance_create_failed")
                return CampusWebViewOpenResult(status = CampusWebViewPlatformStatus.INSTANCE_CREATE_FAILED)
            }
            if (capturedCookies.isNotEmpty()) {
                val seededOk = session.lifecycleMutex.withLock {
                    if (!isSessionUsable(session, allowOpening = true)) return@withLock null
                    runDriverBoolean {
                        driver.seedCookiesAndVerify(session.instanceId, capturedCookies)
                    }
                }
                if (seededOk == null) {
                    rollbackSession(session, "revoked_before_seed")
                    return CampusWebViewOpenResult(status = CampusWebViewPlatformStatus.LEASE_REVOKED)
                }
                if (!seededOk) {
                    rollbackSession(session, "cookie_seed_failed")
                    return CampusWebViewOpenResult(status = CampusWebViewPlatformStatus.COOKIE_SEED_FAILED)
                }
            }
            val loadedOk = session.lifecycleMutex.withLock {
                if (!isSessionUsable(session, allowOpening = true)) return@withLock null
                runDriverBoolean {
                    driver.loadReviewedEntry(session.instanceId, pageSpec.entryUrl, session.navigationGeneration)
                }
            }
            if (loadedOk == null) {
                rollbackSession(session, "revoked_before_load")
                return CampusWebViewOpenResult(status = CampusWebViewPlatformStatus.LEASE_REVOKED)
            }
            if (!loadedOk) {
                rollbackSession(session, "entry_load_failed")
                return CampusWebViewOpenResult(status = CampusWebViewPlatformStatus.LOAD_FAILED)
            }
            val promoted = composition.linearizePlatformState { authority ->
                if (!isSessionUsableLocked(authority, session, allowOpening = true)) {
                    false
                } else {
                    openingSessions.remove(session.handle.leaseId)
                    session.openJob = null
                    activeSessions[session.handle.leaseId] = session
                    true
                }
            }
            if (!promoted) {
                rollbackSession(session, "revoked_before_publish")
                return CampusWebViewOpenResult(status = CampusWebViewPlatformStatus.LEASE_REVOKED)
            }
            CampusWebViewOpenResult(
                status = CampusWebViewPlatformStatus.OK,
                handle = handle,
                navigationGeneration = session.navigationGeneration,
            )
        } catch (cancelled: CancellationException) {
            withContext(NonCancellable) {
                rollbackSession(session, "open_cancelled")
            }
            throw cancelled
        } catch (_: Exception) {
            rollbackSession(session, "open_exception")
            val blocked = composition.linearizePlatformState { cleanupFailed }
            CampusWebViewOpenResult(
                status = if (blocked) CampusWebViewPlatformStatus.CLEANUP_UNVERIFIED
                else CampusWebViewPlatformStatus.INSTANCE_CREATE_FAILED,
            )
        }
    }

    suspend fun onNavigationRequest(
        handle: CampusWebViewLeaseHandle,
        observedUrl: SessionUrl,
        isMainFrame: Boolean,
        navigationGeneration: Long,
    ): CampusWebViewNavigationResult {
        if (!isMainFrame) {
            return CampusWebViewNavigationResult(
                allowed = false,
                status = CampusWebViewPlatformStatus.SUBFRAME_BLOCKED,
            )
        }
        val checkStatus = composition.linearizePlatformState { authority ->
            val session = activeSessions[handle.leaseId]
                ?: return@linearizePlatformState CampusWebViewPlatformStatus.LEASE_REVOKED
            if (session.serviceId != handle.serviceId || !isSessionUsableLocked(authority, session, allowOpening = false)) {
                removeAndCancelSessionLocked(session)
                scheduleTeardownLocked(session)
                return@linearizePlatformState CampusWebViewPlatformStatus.LEASE_REVOKED
            }
            if (session.navigationGeneration != navigationGeneration) {
                return@linearizePlatformState CampusWebViewPlatformStatus.STALE_NAVIGATION_GENERATION
            }
            if (observedUrl.scheme != "https" || observedUrl.port != 443) {
                return@linearizePlatformState CampusWebViewPlatformStatus.NAVIGATION_BLOCKED
            }
            null
        }
        if (checkStatus != null) {
            return CampusWebViewNavigationResult(allowed = false, status = checkStatus)
        }
        return when (composition.navigateWebView(handle, observedUrl)) {
            CampusWebViewNavigationDecision.ALLOWED ->
                CampusWebViewNavigationResult(allowed = true, status = CampusWebViewPlatformStatus.OK)
            CampusWebViewNavigationDecision.LEASE_INACTIVE -> {
                composition.linearizePlatformState {
                    activeSessions[handle.leaseId]?.let { session ->
                        removeAndCancelSessionLocked(session)
                        scheduleTeardownLocked(session)
                    }
                }
                CampusWebViewNavigationResult(allowed = false, status = CampusWebViewPlatformStatus.LEASE_REVOKED)
            }
            CampusWebViewNavigationDecision.URL_NOT_ALLOWED ->
                CampusWebViewNavigationResult(allowed = false, status = CampusWebViewPlatformStatus.NAVIGATION_BLOCKED)
        }
    }

    suspend fun applyFixedScripts(
        handle: CampusWebViewLeaseHandle,
        targetUrl: SessionUrl,
        isMainFrame: Boolean,
        navigationGeneration: Long,
    ): CampusWebViewInjectionResult {
        if (!isMainFrame) {
            return CampusWebViewInjectionResult(false, CampusWebViewPlatformStatus.SUBFRAME_BLOCKED)
        }
        val (session, rejectStatus) = composition.linearizePlatformState { authority ->
            val existing = activeSessions[handle.leaseId]
                ?: return@linearizePlatformState null to CampusWebViewPlatformStatus.LEASE_REVOKED
            if (existing.serviceId != handle.serviceId ||
                !isSessionUsableLocked(authority, existing, allowOpening = false)
            ) {
                removeAndCancelSessionLocked(existing)
                scheduleTeardownLocked(existing)
                return@linearizePlatformState null to CampusWebViewPlatformStatus.LEASE_REVOKED
            }
            if (existing.navigationGeneration != navigationGeneration) {
                return@linearizePlatformState null to CampusWebViewPlatformStatus.STALE_NAVIGATION_GENERATION
            }
            if (!existing.pageSpec.allowsNavigation(targetUrl) ||
                targetUrl.scheme != "https" || targetUrl.port != 443
            ) {
                return@linearizePlatformState null to CampusWebViewPlatformStatus.INJECTION_BLOCKED
            }
            existing to null
        }
        if (session == null) {
            return CampusWebViewInjectionResult(
                ok = false,
                status = rejectStatus ?: CampusWebViewPlatformStatus.LEASE_REVOKED,
            )
        }
        val applied = mutableListOf<CampusFixedScriptId>()
        for (scriptId in session.scriptIds) {
            val ok = try {
                session.lifecycleMutex.withLock {
                    if (!isSessionUsable(session, allowOpening = false) ||
                        session.navigationGeneration != navigationGeneration
                    ) {
                        return@withLock null
                    }
                    driver.applyFixedScript(session.instanceId, scriptId, targetUrl, navigationGeneration)
                }
            } catch (cancelled: CancellationException) {
                withContext(NonCancellable) {
                    rollbackSession(session, "injection_cancelled")
                }
                throw cancelled
            } catch (_: Exception) {
                false
            }
            if (ok == null || !isSessionUsable(session, allowOpening = false) ||
                session.navigationGeneration != navigationGeneration
            ) {
                rollbackSession(session, "revoked_during_injection")
                return CampusWebViewInjectionResult(
                    ok = false,
                    status = CampusWebViewPlatformStatus.REVOKED_DURING_INJECTION,
                    appliedScripts = applied,
                )
            }
            if (!ok) {
                return CampusWebViewInjectionResult(
                    ok = false,
                    status = CampusWebViewPlatformStatus.INJECTION_BLOCKED,
                    appliedScripts = applied,
                )
            }
            applied += scriptId
        }
        return CampusWebViewInjectionResult(
            ok = true,
            status = CampusWebViewPlatformStatus.OK,
            appliedScripts = applied,
        )
    }

    suspend fun advanceNavigationGenerationForTest(handle: CampusWebViewLeaseHandle): Long? =
        composition.linearizePlatformState {
            val session = activeSessions[handle.leaseId] ?: return@linearizePlatformState null
            session.navigationGeneration += 1L
            session.navigationGeneration
        }

    suspend fun revokeSession(
        handle: CampusWebViewLeaseHandle,
        reason: String,
        drainTimeoutMs: Long = 5_000L,
    ): CampusWebViewTeardownResult {
        val teardownJob = composition.linearizePlatformState {
            prunePendingJobsLocked()
            val active = activeSessions[handle.leaseId]
            val opening = openingSessions[handle.leaseId]
            val existing = active ?: opening
            if (existing != null) {
                if (existing.serviceId != handle.serviceId) {
                    return@linearizePlatformState null
                }
                removeAndCancelSessionLocked(existing)
                scheduleTeardownLocked(existing)
            } else {
                inFlightTeardowns[handle.leaseId]
            }
        }
        if (teardownJob != null) {
            val drained = withContext(NonCancellable) {
                withTimeoutOrNull(drainTimeoutMs) {
                    teardownJob.join()
                    true
                } ?: false
            }
            if (!drained) {
                composition.linearizePlatformState {
                    prunePendingJobsLocked()
                    teardownDrainIncomplete = true
                }
                return CampusWebViewTeardownResult(
                    revoked = true,
                    cleanupVerified = false,
                    status = CampusWebViewPlatformStatus.CLEANUP_IN_PROGRESS,
                )
            }
        }
        val brokerRevoked = composition.revokeWebViewLease(handle, reason)
        val (failed, drainIncomplete) = composition.linearizePlatformState {
            prunePendingJobsLocked()
            if (pendingTeardownJobs.isEmpty()) {
                teardownDrainIncomplete = false
            }
            cleanupFailed to (teardownDrainIncomplete || pendingTeardownJobs.isNotEmpty())
        }
        return when {
            failed -> CampusWebViewTeardownResult(
                revoked = brokerRevoked || teardownJob != null,
                cleanupVerified = false,
                status = CampusWebViewPlatformStatus.CLEANUP_UNVERIFIED,
            )
            drainIncomplete -> CampusWebViewTeardownResult(
                revoked = brokerRevoked || teardownJob != null,
                cleanupVerified = false,
                status = CampusWebViewPlatformStatus.CLEANUP_IN_PROGRESS,
            )
            else -> CampusWebViewTeardownResult(
                revoked = brokerRevoked || teardownJob != null,
                cleanupVerified = true,
                status = CampusWebViewPlatformStatus.OK,
            )
        }
    }

    suspend fun awaitDrainStatus(timeoutMs: Long = 5_000L): CampusWebViewDrainStatus =
        awaitPlatformDrained(timeoutMs)

    suspend fun awaitDrained(timeoutMs: Long = 5_000L): Boolean =
        awaitPlatformDrained(timeoutMs).ok

    suspend fun close(timeoutMs: Long = 5_000L): Boolean {
        val leaseHandles = withContext(NonCancellable) {
            composition.linearizePlatformState {
                val handles = (activeSessions.values + openingSessions.values).map { it.handle }.distinct()
                onHostCloseLocked()
                handles
            }
        }
        val drain = awaitPlatformDrained(timeoutMs)
        for (handle in leaseHandles) {
            composition.revokeWebViewLease(handle, "controller_closed")
        }
        if (drain.physicallyDrained) {
            shutdownScope()
        }
        return drain.ok
    }

    internal suspend fun activeSessionCountForTest(): Int =
        composition.linearizePlatformState { activeSessions.size + openingSessions.size }

    internal suspend fun isCleanupFailedForTest(): Boolean =
        composition.linearizePlatformState { cleanupFailed }

    internal suspend fun isSessionActive(handle: CampusWebViewLeaseHandle): Boolean =
        composition.linearizePlatformState { authority ->
            val session = activeSessions[handle.leaseId] ?: return@linearizePlatformState false
            isSessionUsableLocked(authority, session, allowOpening = false)
        }

    // ------------------------------------------------------------------
    // Internal helpers
    // ------------------------------------------------------------------

    private fun precheckOpenLocked(): CampusWebViewPlatformStatus? {
        prunePendingJobsLocked()
        return when {
            closed -> CampusWebViewPlatformStatus.HOST_CLOSED
            cleanupFailed -> CampusWebViewPlatformStatus.CLEANUP_UNVERIFIED
            pendingTeardownJobs.isNotEmpty() || teardownDrainIncomplete ->
                CampusWebViewPlatformStatus.CLEANUP_IN_PROGRESS
            activeSessions.isNotEmpty() || openingSessions.isNotEmpty() ->
                CampusWebViewPlatformStatus.NAMESPACE_BUSY
            driver.isolationStatus == CampusWebViewIsolationStatus.PLATFORM_UNAVAILABLE ->
                CampusWebViewPlatformStatus.PLATFORM_UNAVAILABLE
            driver.isolationStatus != CampusWebViewIsolationStatus.ISOLATED_VERIFIED ->
                CampusWebViewPlatformStatus.ISOLATION_UNVERIFIED
            !validateCampusWebViewNamespace(driver.namespace) ->
                CampusWebViewPlatformStatus.NAMESPACE_INVALID
            else -> null
        }
    }

    private fun removeAndCancelSessionLocked(session: PlatformSession) {
        session.revoked = true
        activeSessions.remove(session.handle.leaseId)
        openingSessions.remove(session.handle.leaseId)
        session.openJob?.let { job ->
            if (!job.isCompleted && !job.isCancelled) {
                job.cancel()
            }
        }
        session.openJob = null
    }

    private fun scheduleTeardownLocked(
        session: PlatformSession,
        failClosedOnCleanupError: Boolean = true,
    ): Job {
        session.teardownJob?.let { return it }
        inFlightTeardowns[session.handle.leaseId]?.let { existing ->
            session.teardownJob = existing
            return existing
        }
        val job = teardownScope.launch(Dispatchers.Default, start = CoroutineStart.LAZY) {
            withContext(NonCancellable) {
                var clean = false
                try {
                    val driverClean = teardownInstanceAndMark(session, failClosedOnCleanupError)
                    val leaseRevokedOk = try {
                        composition.revokeWebViewLease(session.handle, "platform_session_teardown")
                        true
                    } catch (_: Exception) {
                        false
                    }
                    clean = driverClean && leaseRevokedOk
                } finally {
                    val currentJob = kotlin.coroutines.coroutineContext[Job]
                    composition.linearizePlatformState {
                        if (!clean && failClosedOnCleanupError) {
                            cleanupFailed = true
                        }
                        if (currentJob != null) {
                            pendingTeardownJobs.remove(currentJob)
                            if (inFlightTeardowns[session.handle.leaseId] === currentJob) {
                                inFlightTeardowns.remove(session.handle.leaseId)
                            }
                        }
                        prunePendingJobsLocked()
                        if (pendingTeardownJobs.isEmpty()) {
                            teardownDrainIncomplete = false
                        }
                    }
                }
            }
        }
        session.teardownJob = job
        pendingTeardownJobs += job
        inFlightTeardowns[session.handle.leaseId] = job
        job.start()
        return job
    }

    private fun prunePendingJobsLocked() {
        pendingTeardownJobs.removeAll { it.isCompleted }
        inFlightTeardowns.entries.removeAll { it.value.isCompleted }
    }

    private suspend fun isSessionUsable(session: PlatformSession, allowOpening: Boolean): Boolean =
        composition.linearizePlatformState { authority ->
            isSessionUsableLocked(authority, session, allowOpening)
        }

    private suspend fun isSessionUsableLocked(
        authority: CampusSessionAuthority,
        session: PlatformSession,
        allowOpening: Boolean,
    ): Boolean {
        if (closed || cleanupFailed || session.revoked) return false
        val registered = activeSessions[session.handle.leaseId] === session ||
            (allowOpening && openingSessions[session.handle.leaseId] === session)
        if (!registered) return false
        return composition.isParentBindingCurrentLocked(authority, session.parentBindingLeaseId) &&
            authority.isLeaseActive(session.handle.leaseId)
    }

    private suspend fun rollbackSession(
        session: PlatformSession,
        reason: String,
        drainTimeoutMs: Long = 5_000L,
    ) {
        withContext(NonCancellable) {
            val job = composition.linearizePlatformState {
                removeAndCancelSessionLocked(session)
                if (session.tornDown) null else scheduleTeardownLocked(session)
            }
            if (job != null) {
                val drained = withTimeoutOrNull(drainTimeoutMs) {
                    job.join()
                    true
                } ?: false
                if (!drained) {
                    composition.linearizePlatformState {
                        prunePendingJobsLocked()
                        teardownDrainIncomplete = true
                    }
                }
            }
            composition.revokeWebViewLease(session.handle, reason)
        }
    }

    private suspend fun teardownInstanceAndMark(
        session: PlatformSession,
        failClosedOnCleanupError: Boolean,
    ): Boolean =
        withContext(NonCancellable) {
            session.lifecycleMutex.withLock {
                val alreadyDone = composition.linearizePlatformState {
                    if (session.tornDown) return@linearizePlatformState true
                    session.tornDown = true
                    false
                }
                if (alreadyDone) {
                    return@withLock !composition.linearizePlatformState { cleanupFailed }
                }
                var verified = false
                try {
                    val stopOk = runCleanupStep { driver.stopLoading(session.instanceId) }
                    val destroyOk = runCleanupStep { driver.destroyInstance(session.instanceId) }
                    val cookiesOk = runCleanupStep {
                        driver.clearIsolatedCookiesAndVerify(session.instanceId, session.namespace)
                    }
                    val storageOk = runCleanupStep {
                        driver.clearIsolatedStorageAndVerify(session.instanceId, session.namespace)
                    }
                    verified = stopOk && destroyOk && cookiesOk && storageOk
                } finally {
                    if (!verified && failClosedOnCleanupError) {
                        composition.linearizePlatformState {
                            cleanupFailed = true
                        }
                    }
                }
                verified
            }
        }

    private suspend fun runCleanupStep(block: suspend () -> Boolean): Boolean =
        try {
            block()
        } catch (_: Exception) {
            // NonCancellable teardown boundary: a single step failure/cancellation must not
            // skip subsequent cookie/storage clearing and lease revocation; the caller's finally
            // sets cleanupFailed = true when failClosedOnCleanupError is enabled.
            false
        }

    private suspend fun runDriverBoolean(block: suspend () -> Boolean): Boolean =
        try {
            block()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            false
        }

    private class PlatformSession(
        val handle: CampusWebViewLeaseHandle,
        val parentBindingLeaseId: String,
        val engineBindingId: String,
        val serviceId: CampusServiceId,
        val scopeKey: String,
        val pageSpec: CampusWebViewPageSpec,
        val instanceId: String,
        val namespace: String,
        var navigationGeneration: Long,
        val scriptIds: List<CampusFixedScriptId>,
        val capturedCookies: List<CampusWebViewCookieSeed> = emptyList(),
        val lifecycleMutex: Mutex = Mutex(),
        var openJob: Job? = null,
        var teardownJob: Job? = null,
        var revoked: Boolean = false,
        var tornDown: Boolean = false,
    )
}
