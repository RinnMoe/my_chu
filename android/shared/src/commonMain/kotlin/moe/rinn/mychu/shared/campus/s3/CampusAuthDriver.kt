package moe.rinn.mychu.shared.campus.s3

import moe.rinn.mychu.shared.campus.transport.CampusSessionProvider
import moe.rinn.mychu.shared.session.core.SessionCookieIdentity
import moe.rinn.mychu.shared.session.core.SessionHttpMethod
import moe.rinn.mychu.shared.session.core.SessionSetCookieEvent
import moe.rinn.mychu.shared.session.core.SessionUrl
import moe.rinn.mychu.shared.session.core.sessionNowEpochMs

internal data class CampusCasAuthProfile(
    val startUrl: SessionUrl,
    val terminalHosts: Set<String>,
    val allowedServicePaths: List<String>,
)

internal data class CampusOidcAuthProfile(
    val authorizationUrl: SessionUrl,
    val callbackUrl: SessionUrl,
    val tokenUrl: SessionUrl,
    val conversionUrl: SessionUrl,
    val clientId: String,
    val sessionRefreshAfterMs: Long = 30L * 60L * 1_000L,
)

internal object CampusAuthProfiles {
    private fun url(raw: String): SessionUrl = requireNotNull(SessionUrl.parse(raw))

    fun oidc(service: CampusServiceDescriptor): CampusOidcAuthProfile? =
        if (service.id == CampusServices.roomisSchedule) {
            CampusOidcAuthProfile(
                authorizationUrl = url(
                    "https://identity.chd.edu.cn/auth/realms/chd/protocol/openid-connect/auth",
                ),
                callbackUrl = url("https://roomis-mobile.chd.edu.cn/login/identity"),
                tokenUrl = url(
                    "https://identity.chd.edu.cn/auth/realms/chd/protocol/openid-connect/token",
                ),
                conversionUrl = url("https://roomis.chd.edu.cn/identity/tokens"),
                clientId = "roomis-h5",
                sessionRefreshAfterMs = service.sessionRefreshAfterMs ?: (30L * 60L * 1_000L),
            )
        } else {
            null
        }

    fun cas(service: CampusServiceDescriptor): CampusCasAuthProfile? =
        if (service.id == CampusServices.informationPortal) {
            CampusCasAuthProfile(
                startUrl = url("https://portal.chd.edu.cn/login"),
                terminalHosts = service.hosts.toSet(),
                allowedServicePaths = listOf("/login", "/getLoginUser", "/qljfwapp/"),
            )
        } else if (service.id == CampusServices.courseOnline) {
            CampusCasAuthProfile(
                startUrl = url("https://course-online.chd.edu.cn/login?next=%2Fuser%2Findex"),
                terminalHosts = service.hosts.toSet(),
                allowedServicePaths = listOf("/login", "/api/profile", "/api/my-courses", "/user/"),
            )
        } else if (service.id == CampusServices.graduateAcademicAffairs) {
            CampusCasAuthProfile(
                startUrl = url("https://yjs.chd.edu.cn/py/page/student/grkcgl.htm"),
                terminalHosts = service.hosts.toSet(),
                allowedServicePaths = listOf("/py/"),
            )
        } else if (service.id == CampusServices.campusApp) {
            CampusCasAuthProfile(
                startUrl = url("https://ids.chd.edu.cn/authserver/login?service=https%3A%2F%2Fgwwzxy.chd.edu.cn%2Fbasicinfo%2Fmobile%2Flogin%2FcasLogin%3FopenId%3D%26unionId%3D"),
                terminalHosts = service.hosts.toSet(),
                allowedServicePaths = listOf("/basicinfo/mobile/home/getHomeApps", "/basicinfo/mobile/login/", "/h5/"),
            )
        } else {
            null
        }
}

internal data class CampusAuthHop(
    val from: SessionUrl,
    val to: SessionUrl,
    val method: SessionHttpMethod = SessionHttpMethod.GET,
)

internal data class CampusOidcToken(
    val accessToken: String,
    val tokenType: String = "Bearer",
    val expiresInSeconds: Long,
    val scope: String? = null,
) {
    override fun toString(): String = "CampusOidcToken(accessToken=<redacted>, tokenType=$tokenType)"
}

internal sealed interface CampusAuthFixture {
    data class Cas(
        val startUrl: SessionUrl,
        val hops: List<CampusAuthHop>,
        val terminalUrl: SessionUrl,
        val terminalCookies: List<SessionSetCookieEvent> = emptyList(),
    ) : CampusAuthFixture

    data class Oidc(
        val authorizationUrl: SessionUrl,
        val callbackUrl: SessionUrl,
        val returnedState: String,
        val expectedState: String,
        val authorizationCode: String,
        val tokenUrl: SessionUrl,
        val conversionUrl: SessionUrl,
        val clientId: String,
        val token: CampusOidcToken,
        val convertedToken: CampusOidcToken,
    ) : CampusAuthFixture

    data class BrowserRelay(val entryUrl: SessionUrl) : CampusAuthFixture
}

internal sealed interface CampusAuthMaterialized {
    data class CasCookies(
        val terminalUrl: SessionUrl,
        val cookies: List<SessionSetCookieEvent>,
    ) : CampusAuthMaterialized

    data class OidcBearer(
        val headerName: String,
        val headerValue: String,
        val expiresAtEpochMs: Long,
    ) : CampusAuthMaterialized {
        override fun toString(): String = "OidcBearer(headerName=$headerName, headerValue=<redacted>)"
    }

    data class BrowserRelaySeed(
        val serviceId: CampusServiceId,
        val entryUrl: SessionUrl,
        val scriptIds: List<CampusFixedScriptId>,
    ) : CampusAuthMaterialized
}

internal sealed interface CampusAuthDriverResult {
    data class Ready(val material: CampusAuthMaterialized) : CampusAuthDriverResult
    data class Rejected(val code: String) : CampusAuthDriverResult
    data class Unavailable(val code: String) : CampusAuthDriverResult
}

/**
 * Offline-only CAS/OIDC/browser-relay driver. No HTTP call is made. A fixture
 * must prove the fixed profile, same-origin HTTPS hops, OIDC state equality,
 * exact token endpoint/client and non-expired typed token; anything else is
 * unavailable/rejected. Browser-relay only returns a host script bootstrap
 * plan, never a caller-supplied URL or script.
 */
internal class CampusAuthDriver(
    private val nowMs: () -> Long = ::sessionNowEpochMs,
) {
    fun drive(
        service: CampusServiceDescriptor,
        fixture: CampusAuthFixture,
        scopeKey: String = service.scopeKey,
    ): CampusAuthDriverResult {
        if (service.availability == CampusServiceAvailability.UNAVAILABLE) {
            return CampusAuthDriverResult.Unavailable("SERVICE_UNAVAILABLE")
        }
        return when (fixture) {
            is CampusAuthFixture.BrowserRelay -> driveBrowserRelay(service, fixture)
            is CampusAuthFixture.Cas -> driveCas(service, fixture, scopeKey)
            is CampusAuthFixture.Oidc -> driveOidc(service, fixture)
        }
    }

    private fun driveBrowserRelay(
        service: CampusServiceDescriptor,
        fixture: CampusAuthFixture.BrowserRelay,
    ): CampusAuthDriverResult {
        if (service.authKind != CampusAuthKind.BROWSER_RELAY ||
            service.bootstrapMode != CampusWebViewBootstrapMode.BROWSER_RELAY
        ) {
            return CampusAuthDriverResult.Rejected("NOT_BROWSER_RELAY")
        }
        if (service.availability != CampusServiceAvailability.OFFLINE_WEBVIEW_IMPLEMENTED) {
            return CampusAuthDriverResult.Unavailable("WEBVIEW_NOT_REVIEWED")
        }
        if (service.webViewEntryUrl == null || fixture.entryUrl != service.webViewEntryUrl) {
            return CampusAuthDriverResult.Rejected("ENTRY_NOT_REVIEWED")
        }
        if (!navigationAllowed(service, fixture.entryUrl)) {
            return CampusAuthDriverResult.Rejected("ENTRY_NOT_ALLOWED")
        }
        return CampusAuthDriverResult.Ready(
            CampusAuthMaterialized.BrowserRelaySeed(
                service.id,
                fixture.entryUrl,
                service.fixedScripts,
            ),
        )
    }

    private fun driveCas(
        service: CampusServiceDescriptor,
        fixture: CampusAuthFixture.Cas,
        scopeKey: String,
    ): CampusAuthDriverResult {
        if (service.authKind != CampusAuthKind.CAS) {
            return CampusAuthDriverResult.Rejected("NOT_CAS_SERVICE")
        }
        val profile = CampusAuthProfiles.cas(service)
            ?: return CampusAuthDriverResult.Unavailable("CAS_PROFILE_NOT_REVIEWED")
        if (!service.allowsScopeKey(scopeKey)) {
            return CampusAuthDriverResult.Rejected("CAS_SCOPE_NOT_ALLOWED")
        }
        val isExactExchange = scopeKey in service.exactExchangePaths
        if (isExactExchange) {
            if (fixture.startUrl.scheme != "https" ||
                fixture.startUrl.port != 443 ||
                fixture.startUrl.host !in service.hosts ||
                !pathAllowed(fixture.startUrl.path, scopeKey)
            ) {
                return CampusAuthDriverResult.Rejected("CAS_START_MISMATCH")
            }
        } else if (fixture.startUrl != profile.startUrl) {
            return CampusAuthDriverResult.Rejected("CAS_START_MISMATCH")
        }
        if (fixture.hops.isEmpty() || fixture.terminalCookies.isEmpty()) {
            return CampusAuthDriverResult.Rejected("CAS_MATERIAL_EMPTY")
        }
        var current = fixture.startUrl
        for (hop in fixture.hops) {
            if (hop.method != SessionHttpMethod.GET || hop.from != current) {
                return CampusAuthDriverResult.Rejected("CAS_HOP_INVALID")
            }
            if (hop.from.scheme != "https" || hop.to.scheme != "https") {
                return CampusAuthDriverResult.Rejected("CAS_PLAINTEXT_FORBIDDEN")
            }
            if (!isAllowedAuthTarget(service, profile, hop.to)) {
                return CampusAuthDriverResult.Rejected("CAS_HOP_NOT_ALLOWED")
            }
            current = hop.to
        }
        if (current != fixture.terminalUrl) {
            return CampusAuthDriverResult.Rejected("CAS_TERMINAL_MISMATCH")
        }
        if (fixture.terminalUrl.scheme != "https" ||
            fixture.terminalUrl.host !in profile.terminalHosts ||
            fixture.terminalUrl.port != 443 ||
            !profile.allowedServicePaths.any { pathAllowed(fixture.terminalUrl.path, it) } ||
            (scopeKey != "/" && !pathAllowed(fixture.terminalUrl.path, scopeKey))
        ) {
            return CampusAuthDriverResult.Rejected("CAS_TERMINAL_NOT_ALLOWED")
        }
        for (cookie in fixture.terminalCookies) {
            if (!isCookieAllowedForTerminal(cookie.identity, fixture.terminalUrl, scopeKey)) {
                return CampusAuthDriverResult.Rejected("CAS_COOKIE_SCOPE_INVALID")
            }
        }
        return CampusAuthDriverResult.Ready(
            CampusAuthMaterialized.CasCookies(fixture.terminalUrl, fixture.terminalCookies),
        )
    }

    private fun isCookieAllowedForTerminal(
        identity: SessionCookieIdentity,
        terminalUrl: SessionUrl,
        scopeKey: String,
    ): Boolean {
        val coversRoot = if (identity.hostOnly) {
            identity.domain in CampusSessionProvider.rootCookieDomains
        } else {
            CampusSessionProvider.rootCookieDomains.any { root ->
                root == identity.domain || root.endsWith("." + identity.domain)
            }
        }
        if (coversRoot) return false
        val domainAllowed = if (identity.hostOnly) {
            identity.domain == terminalUrl.host
        } else {
            identity.domain.contains('.') &&
                (terminalUrl.host == identity.domain || terminalUrl.host.endsWith("." + identity.domain))
        }
        if (!domainAllowed) return false
        if (!pathAllowed(terminalUrl.path, identity.path)) return false
        if (scopeKey != "/" && !pathAllowed(identity.path, scopeKey)) return false
        return true
    }

    private fun driveOidc(
        service: CampusServiceDescriptor,
        fixture: CampusAuthFixture.Oidc,
    ): CampusAuthDriverResult {
        if (service.authKind != CampusAuthKind.OIDC) {
            return CampusAuthDriverResult.Rejected("NOT_OIDC_SERVICE")
        }
        val profile = CampusAuthProfiles.oidc(service)
            ?: return CampusAuthDriverResult.Unavailable("OIDC_PROFILE_NOT_REVIEWED")
        if (fixture.authorizationUrl != profile.authorizationUrl ||
            fixture.callbackUrl != profile.callbackUrl ||
            fixture.tokenUrl != profile.tokenUrl ||
            fixture.conversionUrl != profile.conversionUrl ||
            fixture.clientId != profile.clientId ||
            fixture.authorizationUrl.scheme != "https" || fixture.authorizationUrl.port != 443 ||
            fixture.callbackUrl.scheme != "https" || fixture.callbackUrl.port != 443 ||
            fixture.tokenUrl.scheme != "https" || fixture.tokenUrl.port != 443 ||
            fixture.conversionUrl.scheme != "https" || fixture.conversionUrl.port != 443
        ) {
            return CampusAuthDriverResult.Rejected("OIDC_PROFILE_MISMATCH")
        }
        if (fixture.expectedState.isBlank() || fixture.returnedState != fixture.expectedState) {
            return CampusAuthDriverResult.Rejected("OIDC_STATE_MISMATCH")
        }
        if (fixture.authorizationCode.isBlank()) {
            return CampusAuthDriverResult.Rejected("OIDC_CODE_MISSING")
        }
        val token = fixture.token
        val converted = fixture.convertedToken
        if (token.accessToken.isBlank() || token.tokenType != "Bearer" || token.expiresInSeconds <= 0L ||
            converted.accessToken.isBlank() || converted.tokenType != "Bearer" || converted.expiresInSeconds <= 0L
        ) {
            return CampusAuthDriverResult.Rejected("OIDC_TOKEN_INVALID")
        }
        if (converted.accessToken == token.accessToken) {
            return CampusAuthDriverResult.Rejected("OIDC_TOKEN_NOT_CONVERTED")
        }
        val minSeconds = minOf(token.expiresInSeconds, converted.expiresInSeconds)
        val refreshSeconds = maxOf(1L, profile.sessionRefreshAfterMs / 1_000L)
        val effectiveTtlMs = minOf(
            if (minSeconds > Long.MAX_VALUE / 1_000L) Long.MAX_VALUE else minSeconds * 1_000L,
            minOf(refreshSeconds * 1_000L, profile.sessionRefreshAfterMs),
        )
        val now = nowMs()
        if (effectiveTtlMs <= 0L || now > Long.MAX_VALUE - effectiveTtlMs) {
            return CampusAuthDriverResult.Rejected("OIDC_TOKEN_EXPIRED")
        }
        val expiresAt = now + effectiveTtlMs
        if (expiresAt <= now) return CampusAuthDriverResult.Rejected("OIDC_TOKEN_EXPIRED")
        return CampusAuthDriverResult.Ready(
            CampusAuthMaterialized.OidcBearer(
                headerName = "Authorization",
                headerValue = "Bearer ${converted.accessToken}",
                expiresAtEpochMs = expiresAt,
            ),
        )
    }

    private fun isAllowedAuthTarget(
        service: CampusServiceDescriptor,
        profile: CampusCasAuthProfile,
        url: SessionUrl,
    ): Boolean {
        if (url.scheme != "https" || url.port != 443) return false
        if (url.host in service.hosts) {
            return profile.allowedServicePaths.any { pathAllowed(url.path, it) }
        }
        if (url.host == "ids.chd.edu.cn" && pathAllowed(url.path, "/authserver/")) return true
        if (url.host == "identity.chd.edu.cn" && pathAllowed(url.path, "/auth/realms/chd/")) return true
        return false
    }

    private fun navigationAllowed(service: CampusServiceDescriptor, url: SessionUrl): Boolean {
        if (url.scheme != "https") return false
        return CampusServiceCatalog.navigationRulesFor(service).any { rule ->
            url.host == rule.host && url.scheme in rule.schemes && url.port == rule.port &&
                if (rule.exact) url.path == rule.pathPrefix else pathAllowed(url.path, rule.pathPrefix)
        }
    }

    private fun pathAllowed(path: String, prefix: String): Boolean {
        if (prefix == "/") return true
        val trimmed = prefix.trimEnd('/')
        return path == trimmed || path.startsWith("$trimmed/")
    }
}
