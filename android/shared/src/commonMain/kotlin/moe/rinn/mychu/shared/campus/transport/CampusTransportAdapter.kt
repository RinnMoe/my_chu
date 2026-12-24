package moe.rinn.mychu.shared.campus.transport

import moe.rinn.mychu.shared.campus.authority.CampusOperationFence
import moe.rinn.mychu.shared.campus.authority.CampusScopeGuard
import moe.rinn.mychu.shared.session.core.SessionCookieHeaderMaterializer
import moe.rinn.mychu.shared.session.core.SessionCookieJar
import moe.rinn.mychu.shared.session.core.SessionHttpHeader
import moe.rinn.mychu.shared.session.core.SessionHttpRequest
import moe.rinn.mychu.shared.session.core.SessionNetworkPolicy
import moe.rinn.mychu.shared.session.core.SessionProviderId
import moe.rinn.mychu.shared.session.core.SessionScopeGuard
import moe.rinn.mychu.shared.session.core.matchesRequestScope
import moe.rinn.mychu.shared.session.core.sessionNowEpochMs

/**
 * The single real target adapter for S2. The stable provider id is bound here
 * by trusted host compilation, never accepted from a business request. No
 * Chaoxing provider, endpoint, login flow, or credential is implemented here.
 */
internal object CampusSessionProvider {
    val id: SessionProviderId = SessionProviderId.trustedHostBinding("campus")

    /**
     * Campus identity domains. Service responses carrying these cookies are
     * proposals, never direct root-jar mutations; only a RootRefreshTxn may
     * change them. These values are policy constants, not network calls.
     */
    val rootCookieDomains: Set<String> = setOf("ids.chd.edu.cn", "identity.chd.edu.cn")
}

internal fun CampusScopeGuard.toSessionScopeGuard(): SessionScopeGuard = SessionScopeGuard(
    providerId = CampusSessionProvider.id,
    processBootId = processBootId,
    ownerTag = owner.name,
    ownerGeneration = ownerGeneration,
    accountKey = accountKey,
    identityEpoch = identityEpoch,
    accountRevision = accountRevision,
    privacyEpoch = privacyEpoch,
    serviceId = serviceId,
    scopeKey = scopeKey,
    serviceGeneration = serviceGeneration,
    routeGeneration = routeGeneration,
    cacheGeneration = cacheGeneration,
)

internal fun CampusOperationFence.toSessionScopeGuard(): SessionScopeGuard = guard.toSessionScopeGuard()

/**
 * S2 campus policy starts from an empty manifest: no host, path, HTTP, or TLS
 * exception is approved. S3 adds exact targets from the reviewed service
 * catalog; until then every request is denied by this policy.
 */
internal fun campusNetworkPolicy(
    targets: List<moe.rinn.mychu.shared.session.core.SessionNetworkTarget> = emptyList(),
    nowMs: () -> Long = ::sessionNowEpochMs,
): SessionNetworkPolicy = SessionNetworkPolicy(
    providerId = CampusSessionProvider.id,
    targets = targets,
    nowMs = nowMs,
)

internal fun campusCookieJar(): SessionCookieJar =
    SessionCookieJar(CampusSessionProvider.id, CampusSessionProvider.rootCookieDomains)

/**
 * Campus-only declarative materialization rules for S2. Token-from-JSON/OIDC
 * exchange and WebView session storage seeding remain S3 work; S2 implements
 * the cookie/header-from-cookie subset needed for the S2 lifecycle tests and
 * synthetic materialization evidence.
 */
internal sealed interface CampusMaterializationRule {
    data object Cookie : CampusMaterializationRule

    data class HeaderFromCookie(
        val headerName: String,
        val cookieName: String,
        val fallbackCookieName: String? = null,
    ) : CampusMaterializationRule
}

/**
 * Campus credential materializer. It accepts only declared fixed rules and
 * never lets a caller supply Cookie/Authorization/Origin/Content-Length or
 * any raw secret. Root identity cookie mutations are rejected by the jar and
 * require the S1 RootRefresh transaction instead.
 */
internal class CampusAuthMaterializer(
    private val cookieJar: SessionCookieJar,
) {
    private val cookieMaterializer = SessionCookieHeaderMaterializer(cookieJar)

    init {
        require(cookieJar.providerId == CampusSessionProvider.id)
    }

    suspend fun materialize(
        guard: SessionScopeGuard,
        request: SessionHttpRequest,
        rules: List<CampusMaterializationRule>,
        nowMs: Long = sessionNowEpochMs(),
    ): SessionHttpRequest {
        require(guard.providerId == CampusSessionProvider.id) { "not a campus provider scope" }
        require(request.providerId == CampusSessionProvider.id) { "not a campus request" }
        require(guard.matchesRequestScope(request)) { "campus request service/scope does not match guard" }
        require(
            request.headers.none { header ->
                header.name.equals("Cookie", true) ||
                    header.name.equals("Authorization", true) ||
                    header.name.equals("Proxy-Authorization", true) ||
                    header.name.equals("Origin", true) ||
                    header.name.equals("Host", true) ||
                    header.name.equals("Content-Length", true)
            },
        ) { "campus materializer forbids caller-supplied credential/ownership headers" }
        var result = request
        for (rule in rules) {
            when (rule) {
                CampusMaterializationRule.Cookie -> {
                    result = cookieMaterializer.materialize(guard, result, nowMs)
                }
                is CampusMaterializationRule.HeaderFromCookie -> {
                    require(rule.headerName.isNotBlank() && rule.headerName.length <= 128)
                    require(
                        !rule.headerName.equals("Cookie", true) &&
                            !rule.headerName.equals("Set-Cookie", true) &&
                            !rule.headerName.equals("Host", true) &&
                            !rule.headerName.equals("Origin", true) &&
                            !rule.headerName.equals("Content-Length", true),
                    ) { "derived header is not allowed" }
                    if (result.headers.any { it.name.equals(rule.headerName, true) }) {
                        continue
                    }
                    val value = cookieJar.cookieValueFor(guard, result, rule.cookieName, nowMs)
                        ?: rule.fallbackCookieName?.let {
                            cookieJar.cookieValueFor(guard, result, it, nowMs)
                        }
                        ?: continue
                    result = result.copy(
                        headers = result.headers + SessionHttpHeader(rule.headerName, value),
                    )
                }
            }
        }
        return result
    }
}
