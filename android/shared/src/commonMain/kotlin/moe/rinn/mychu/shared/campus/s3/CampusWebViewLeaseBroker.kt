package moe.rinn.mychu.shared.campus.s3

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityCode
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityOwner
import moe.rinn.mychu.shared.campus.authority.CampusOperationFence
import moe.rinn.mychu.shared.campus.authority.CampusSessionAuthority
import moe.rinn.mychu.shared.campus.transport.CampusSessionProvider
import moe.rinn.mychu.shared.campus.transport.toSessionScopeGuard
import moe.rinn.mychu.shared.session.core.SessionProviderId
import moe.rinn.mychu.shared.session.core.SessionScopeGuard
import moe.rinn.mychu.shared.session.core.SessionUrl

internal data class CampusWebViewLeaseRequest(
    val serviceId: CampusServiceId,
    val engineBindingId: String,
    val ttlMs: Long? = 60_000L,
) {
    init {
        require(engineBindingId.isNotBlank())
        require(ttlMs == null || ttlMs > 0L)
    }
}

/** Opaque business-facing handle; no URL, cookie, token, header, or script. */
internal class CampusWebViewLeaseHandle internal constructor(
    internal val leaseId: String,
    val serviceId: CampusServiceId,
) {
    override fun toString(): String = "CampusWebViewLeaseHandle(serviceId=${serviceId.value})"
}

internal class CampusWebViewPageSpec private constructor(
    val serviceId: CampusServiceId,
    val bootstrapMode: CampusWebViewBootstrapMode,
    val entryUrl: SessionUrl,
    val allowedNavigation: List<CampusNavigationRuleSpec>,
    val scriptIds: List<CampusFixedScriptId>,
    val materializations: List<CampusAuthMaterializationRule>,
) {
    fun allowsNavigation(url: SessionUrl): Boolean {
        if (url.scheme != "https") return false
        return allowedNavigation.any { rule ->
            url.host == rule.host && url.scheme in rule.schemes && url.port == rule.port &&
                if (rule.exact) url.path == rule.pathPrefix else pathAllowed(url.path, rule.pathPrefix)
        }
    }

    fun isReviewedEntry(url: SessionUrl): Boolean = url == entryUrl

    private fun pathAllowed(path: String, prefix: String): Boolean {
        if (prefix == "/") return true
        val trimmed = prefix.trimEnd('/')
        return path == trimmed || path.startsWith("$trimmed/")
    }

    internal companion object {
        fun fromReviewedDescriptor(service: CampusServiceDescriptor): CampusWebViewPageSpec? {
            val bootstrap = service.bootstrapMode ?: return null
            val entry = service.webViewEntryUrl ?: return null
            if (entry.scheme != "https" || entry.port != 443) return null
            return CampusWebViewPageSpec(
                serviceId = service.id,
                bootstrapMode = bootstrap,
                entryUrl = entry,
                allowedNavigation = CampusServiceCatalog.navigationRulesFor(service),
                scriptIds = service.fixedScripts,
                materializations = service.materializations,
            )
        }
    }
}

internal data class CampusWebViewCookieSeed(
    val name: String,
    val value: String,
    val domain: String,
    val path: String,
    val hostOnly: Boolean,
    val secure: Boolean,
) {
    override fun toString(): String =
        "CampusWebViewCookieSeed(name=$name, value=<redacted>, domain=$domain, path=$path)"
}

internal sealed interface CampusWebViewSeedLoad {
    data class Loaded(val cookies: List<CampusWebViewCookieSeed>) : CampusWebViewSeedLoad
    data class Unavailable(val code: String) : CampusWebViewSeedLoad
}

internal interface CampusWebViewSeedPort {
    suspend fun loadRootIdentitySeed(
        guard: SessionScopeGuard,
        allowedDomains: Set<String>,
    ): CampusWebViewSeedLoad
}

internal object UnavailableCampusWebViewSeedPort : CampusWebViewSeedPort {
    override suspend fun loadRootIdentitySeed(
        guard: SessionScopeGuard,
        allowedDomains: Set<String>,
    ): CampusWebViewSeedLoad = CampusWebViewSeedLoad.Unavailable("HOST_ROOT_SEED_NOT_WIRED")
}

internal fun interface CampusWebViewInjectionPort {
    fun apply(
        handle: CampusWebViewLeaseHandle,
        scriptIds: List<CampusFixedScriptId>,
        materializations: List<CampusAuthMaterializationRule>,
        cookies: List<CampusWebViewCookieSeed>,
    ): Boolean
}

internal sealed interface CampusWebViewLeaseResult {
    data class Granted(val grant: CampusWebViewLeaseGrant) : CampusWebViewLeaseResult
    data class Rejected(val code: String) : CampusWebViewLeaseResult
    data class Unavailable(val code: String) : CampusWebViewLeaseResult
}

internal data class CampusWebViewLeaseGrant(
    val handle: CampusWebViewLeaseHandle,
    val pageSpec: CampusWebViewPageSpec,
)

internal enum class CampusWebViewNavigationDecision {
    ALLOWED,
    LEASE_INACTIVE,
    URL_NOT_ALLOWED,
}

internal data class ParentBindingCheck(
    val parentLeaseId: String,
    val parentFence: CampusOperationFence,
    val isBindingCurrentLocked: () -> Boolean,
)

/**
 * Provider-bound WebView lease broker on the shared [CampusAuthorityHost]
 * trusted boundary. Seed loading may suspend outside the host mutex; the grant
 * is published only after reacquiring the same host boundary, revalidating the
 * S1 lease/fence/guard, optional parent binding, closed state and pending record,
 * and validating all seed cookies. Failure/cancel/revoke/close cleans the
 * authority lease.
 */
internal class CampusWebViewLeaseBroker(
    private val host: CampusAuthorityHost,
    private val seedPort: CampusWebViewSeedPort = UnavailableCampusWebViewSeedPort,
    val providerId: SessionProviderId = CampusSessionProvider.id,
) {
    init {
        require(providerId == CampusSessionProvider.id)
        host.addInvalidationListener { event -> onAuthorityInvalidation(event) }
    }

    private val leases = mutableMapOf<String, LocalLease>()
    private val pendingAuthorityRevocations = mutableSetOf<String>()
    private var closed = false

    suspend fun acquire(
        guard: SessionScopeGuard,
        request: CampusWebViewLeaseRequest,
    ): CampusWebViewLeaseResult = acquireInternal(
        parentCheck = null,
        guard = guard,
        request = request,
    )

    suspend fun acquireBound(
        parentCheck: ParentBindingCheck,
        guard: SessionScopeGuard,
        request: CampusWebViewLeaseRequest,
    ): CampusWebViewLeaseResult = acquireInternal(
        parentCheck = parentCheck,
        guard = guard,
        request = request,
    )

    private suspend fun acquireInternal(
        parentCheck: ParentBindingCheck?,
        guard: SessionScopeGuard,
        request: CampusWebViewLeaseRequest,
    ): CampusWebViewLeaseResult {
        if (guard.providerId != providerId || guard.ownerTag != CampusAuthorityOwner.KMP.name) {
            return CampusWebViewLeaseResult.Rejected("STALE_GUARD")
        }
        val service = CampusServiceCatalog.descriptor(request.serviceId)
            ?: return CampusWebViewLeaseResult.Unavailable("UNKNOWN_SERVICE")
        if (service.availability != CampusServiceAvailability.OFFLINE_WEBVIEW_IMPLEMENTED &&
            service.availability != CampusServiceAvailability.HOST_ROOT_IDENTITY_ONLY
        ) {
            return CampusWebViewLeaseResult.Unavailable(
                service.unavailableReason ?: "WEBVIEW_NOT_AVAILABLE",
            )
        }
        val pageSpec = CampusWebViewPageSpec.fromReviewedDescriptor(service)
            ?: return CampusWebViewLeaseResult.Unavailable("PAGE_SPEC_UNAVAILABLE")
        val leaseId: String = host.linearize { authority ->
            if (closed) return@linearize ""
            if (parentCheck != null && !isParentCurrentLocked(authority, parentCheck)) {
                return@linearize ""
            }
            val leaseResult = authority.createLease(
                serviceId = service.id.value,
                scopeKey = service.scopeKey,
                engineBindingId = request.engineBindingId,
                ttlMs = request.ttlMs,
            )
            val lease = leaseResult.lease
            if (leaseResult.code != CampusAuthorityCode.OK || lease == null) return@linearize ""
            val parentGuardMatches = parentCheck == null || lease.fence.guard == parentCheck.parentFence.guard
            if (!parentGuardMatches ||
                lease.fence.guard.toSessionScopeGuard() != guard ||
                !pageSpec.isReviewedEntry(pageSpec.entryUrl)
            ) {
                authority.revokeLease(lease.leaseId)
                return@linearize ""
            }
            leases[lease.leaseId] = LocalLease.Pending(
                guard = guard,
                pageSpec = pageSpec,
                serviceId = service.id,
                engineBindingId = request.engineBindingId,
                parentCheck = parentCheck,
            )
            lease.leaseId
        }
        if (leaseId.isEmpty()) return CampusWebViewLeaseResult.Rejected("LEASE_NOT_GRANTED")

        val seed = try {
            seedPort.loadRootIdentitySeed(
                guard,
                allowedDomains = setOf("ids.chd.edu.cn", "identity.chd.edu.cn"),
            )
        } catch (cancelled: CancellationException) {
            cleanupLease(leaseId)
            throw cancelled
        } catch (_: Exception) {
            cleanupLease(leaseId)
            return CampusWebViewLeaseResult.Unavailable("ROOT_SEED_LOAD_FAILED")
        }
        if (seed is CampusWebViewSeedLoad.Unavailable) {
            cleanupLease(leaseId)
            return CampusWebViewLeaseResult.Unavailable(seed.code)
        }
        val loaded = (seed as CampusWebViewSeedLoad.Loaded).cookies
        if (loaded.any { cookie ->
                cookie.domain !in setOf("ids.chd.edu.cn", "identity.chd.edu.cn") ||
                    cookie.name.isBlank() || cookie.path != "/" || !cookie.secure || !cookie.hostOnly
            }
        ) {
            cleanupLease(leaseId)
            return CampusWebViewLeaseResult.Rejected("ROOT_SEED_SCOPE_INVALID")
        }

        return try {
            host.linearize { authority ->
                if (closed) {
                    leases.remove(leaseId)
                    authority.revokeLease(leaseId)
                    return@linearize CampusWebViewLeaseResult.Rejected("BROKER_CLOSED")
                }
                val pending = leases[leaseId] as? LocalLease.Pending
                if (pending == null || pending.guard != guard || pending.serviceId != service.id ||
                    !authority.isLeaseActive(leaseId)
                ) {
                    leases.remove(leaseId)
                    authority.revokeLease(leaseId)
                    return@linearize CampusWebViewLeaseResult.Rejected("LEASE_STALE")
                }
                if (parentCheck != null && !isParentCurrentLocked(authority, parentCheck)) {
                    leases.remove(leaseId)
                    authority.revokeLease(leaseId)
                    return@linearize CampusWebViewLeaseResult.Rejected("PARENT_LEASE_INACTIVE")
                }
                val handle = CampusWebViewLeaseHandle(leaseId, service.id)
                val grant = CampusWebViewLeaseGrant(handle = handle, pageSpec = pageSpec)
                leases[leaseId] = LocalLease.Ready(grant, request.engineBindingId, loaded, parentCheck)
                CampusWebViewLeaseResult.Granted(grant)
            }
        } catch (cancelled: CancellationException) {
            cleanupLease(leaseId)
            throw cancelled
        } catch (_: Exception) {
            cleanupLease(leaseId)
            CampusWebViewLeaseResult.Unavailable("LEASE_PUBLISH_FAILED")
        }
    }

    private suspend fun isParentCurrentLocked(
        authority: CampusSessionAuthority,
        parentCheck: ParentBindingCheck,
    ): Boolean = parentCheck.isBindingCurrentLocked() &&
        authority.isLeaseActive(parentCheck.parentLeaseId) &&
        authority.isFenceCurrent(parentCheck.parentFence)

    private suspend fun cleanupLease(leaseId: String) {
        withContext(NonCancellable) {
            host.linearize { authority ->
                leases.remove(leaseId)
                authority.revokeLease(leaseId)
            }
        }
    }

    suspend fun isActive(handle: CampusWebViewLeaseHandle): Boolean =
        host.linearize { authority ->
            val ready = leases[handle.leaseId] as? LocalLease.Ready ?: return@linearize false
            val parentOk = ready.parentCheck == null || isParentCurrentLocked(authority, ready.parentCheck)
            if (!parentOk || !authority.isLeaseActive(handle.leaseId)) {
                leases.remove(handle.leaseId)
                authority.revokeLease(handle.leaseId)
                return@linearize false
            }
            true
        }

    suspend fun navigate(
        handle: CampusWebViewLeaseHandle,
        observedUrl: SessionUrl,
    ): CampusWebViewNavigationDecision = host.linearize { authority ->
        val ready = leases[handle.leaseId] as? LocalLease.Ready
            ?: return@linearize CampusWebViewNavigationDecision.LEASE_INACTIVE
        val parentOk = ready.parentCheck == null || isParentCurrentLocked(authority, ready.parentCheck)
        if (ready.grant.handle.serviceId != handle.serviceId ||
            !parentOk ||
            !authority.isLeaseActive(handle.leaseId)
        ) {
            leases.remove(handle.leaseId)
            authority.revokeLease(handle.leaseId)
            return@linearize CampusWebViewNavigationDecision.LEASE_INACTIVE
        }
        if (ready.grant.pageSpec.allowsNavigation(observedUrl)) {
            CampusWebViewNavigationDecision.ALLOWED
        } else {
            CampusWebViewNavigationDecision.URL_NOT_ALLOWED
        }
    }

    suspend fun injectInto(
        handle: CampusWebViewLeaseHandle,
        port: CampusWebViewInjectionPort,
    ): Boolean = host.linearize { authority ->
        val ready = leases[handle.leaseId] as? LocalLease.Ready ?: return@linearize false
        val parentOk = ready.parentCheck == null || isParentCurrentLocked(authority, ready.parentCheck)
        if (ready.grant.handle.serviceId != handle.serviceId ||
            !parentOk ||
            !authority.isLeaseActive(handle.leaseId)
        ) {
            leases.remove(handle.leaseId)
            authority.revokeLease(handle.leaseId)
            return@linearize false
        }
        port.apply(
            handle,
            ready.grant.pageSpec.scriptIds,
            ready.grant.pageSpec.materializations,
            ready.cookies,
        )
    }

    internal suspend fun flushPendingAuthorityRevocations() {
        host.linearize { authority ->
            val ids = pendingAuthorityRevocations.toList()
            pendingAuthorityRevocations.clear()
            ids.forEach { authority.revokeLease(it) }
        }
    }

    private fun onAuthorityInvalidation(event: CampusAuthorityInvalidation) {
        when (event) {
            is CampusAuthorityInvalidation.LeaseRevoked -> {
                val victims = leases.entries.filter {
                    it.key == event.leaseId || it.value.parentCheck?.parentLeaseId == event.leaseId
                }
                for (entry in victims) {
                    leases.remove(entry.key)
                    if (entry.key != event.leaseId) {
                        pendingAuthorityRevocations += entry.key
                    }
                }
            }
            is CampusAuthorityInvalidation.EngineDetached ->
                leases.entries.removeAll { it.value.engineBindingId == event.engineBindingId }
            is CampusAuthorityInvalidation.ServiceInvalidated ->
                leases.entries.removeAll { it.value.serviceId == CampusServiceId(event.serviceId) }
            CampusAuthorityInvalidation.All,
            CampusAuthorityInvalidation.PrivacyBlocked,
            -> leases.clear()
        }
    }

    suspend fun revoke(handle: CampusWebViewLeaseHandle, reason: String): Boolean =
        withContext(NonCancellable) {
            host.linearize { authority ->
                pendingAuthorityRevocations.remove(handle.leaseId)
                val removed = leases.remove(handle.leaseId)
                authority.revokeLease(handle.leaseId)
                when (removed) {
                    is LocalLease.Ready -> removed.grant.handle.serviceId == handle.serviceId
                    is LocalLease.Pending -> removed.serviceId == handle.serviceId
                    null -> false
                }
            }
        }

    suspend fun close() {
        withContext(NonCancellable) {
            host.linearize { authority ->
                closed = true
                val ids = (leases.keys + pendingAuthorityRevocations).toList()
                leases.clear()
                pendingAuthorityRevocations.clear()
                ids.forEach { authority.revokeLease(it) }
            }
        }
    }

    internal suspend fun leaseCountForTest(): Int = host.linearize { leases.size }

    private sealed interface LocalLease {
        val serviceId: CampusServiceId
        val engineBindingId: String
        val parentCheck: ParentBindingCheck?

        data class Pending(
            val guard: SessionScopeGuard,
            val pageSpec: CampusWebViewPageSpec,
            override val serviceId: CampusServiceId,
            override val engineBindingId: String,
            override val parentCheck: ParentBindingCheck?,
        ) : LocalLease

        data class Ready(
            val grant: CampusWebViewLeaseGrant,
            override val engineBindingId: String,
            val cookies: List<CampusWebViewCookieSeed>,
            override val parentCheck: ParentBindingCheck?,
        ) : LocalLease {
            override val serviceId: CampusServiceId get() = grant.handle.serviceId
        }
    }
}
