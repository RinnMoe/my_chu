package moe.rinn.mychu.shared.session.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class SessionNetworkPolicyTest {
    private val provider = sessionTestProvider("synthetic-a")
    private val service = "same-service"
    private val policy = sessionTestPolicy(
        provider,
        listOf(
            sessionTestTarget(
                provider,
                serviceId = service,
                host = "api.example.test",
                port = 443,
                pathPrefix = "/v1",
                methods = setOf(SessionHttpMethod.GET, SessionHttpMethod.HEAD, SessionHttpMethod.POST),
            ),
        ),
    )

    @Test
    fun strictHttpsUrlOriginAndPathBoundariesFailClosed() {
        val base = "https://api.example.test/v1/data?q=1"
        assertEquals(
            SessionNetworkDecision.Allowed,
            policy.evaluate(sessionTestUrl(base), SessionHttpMethod.GET, service),
        )
        assertEquals(
            SessionNetworkDecision.Allowed,
            policy.evaluate(sessionTestUrl("https://api.example.test/v1"), SessionHttpMethod.HEAD, service),
        )
        assertEquals(
            SessionNetworkDecision.Allowed,
            policy.evaluate(sessionTestUrl(base), SessionHttpMethod.POST, service),
        )
        assertEquals(
            SessionNetworkDecision.Rejected(SessionNetworkRejectReason.PATH_REJECTED),
            policy.evaluate(sessionTestUrl("https://api.example.test/v10/data"), SessionHttpMethod.GET, service),
        )
        assertEquals(
            SessionNetworkDecision.Rejected(SessionNetworkRejectReason.ORIGIN_REJECTED),
            policy.evaluate(sessionTestUrl("https://api.example.test.evil/v1/data"), SessionHttpMethod.GET, service),
        )
        assertEquals(
            SessionNetworkDecision.Rejected(SessionNetworkRejectReason.PORT_REJECTED),
            policy.evaluate(sessionTestUrl("https://api.example.test:8443/v1/data"), SessionHttpMethod.GET, service),
        )
        assertEquals(
            SessionNetworkDecision.Rejected(SessionNetworkRejectReason.METHOD_REJECTED),
            policy.evaluate(sessionTestUrl(base), SessionHttpMethod.DELETE, service),
        )
        assertEquals(
            SessionNetworkDecision.Rejected(SessionNetworkRejectReason.HTTPS_REQUIRED),
            policy.evaluate(sessionTestUrl("http://api.example.test/v1/data"), SessionHttpMethod.GET, service),
        )
        assertNull(SessionUrl.parse("https://user:password@api.example.test/v1/data"))
        assertNull(SessionUrl.parse("https://api.example.test/v1/data#fragment"))
        assertNull(SessionUrl.parse("https://api.example.test/v1/../admin"))
        assertNull(SessionUrl.parse("https://api.example.test/v1/%2e%2e/admin"))
        assertNull(SessionUrl.parse("https://api.example.test/v1\\data"))
        assertNull(SessionUrl.parse("https://api.example.test:99999/v1/data"))
        assertNull(SessionUrl.parse("ftp://api.example.test/v1/data"))
    }

    @Test
    fun originHeaderMustMatchAnAllowedOrigin() {
        val withGoodOrigin = SessionHttpRequest(
            providerId = provider,
            serviceId = service,
            scopeKey = "/",
            method = SessionHttpMethod.GET,
            url = sessionTestUrl("https://api.example.test/v1/data"),
            headers = listOf(SessionHttpHeader("Origin", "https://api.example.test")),
        )
        assertEquals(SessionNetworkDecision.Allowed, policy.evaluateRequest(withGoodOrigin))
        val badOrigin = withGoodOrigin.copy(
            headers = listOf(SessionHttpHeader("Origin", "https://evil.example.test")),
        )
        assertEquals(
            SessionNetworkDecision.Rejected(SessionNetworkRejectReason.ORIGIN_HEADER_REJECTED),
            policy.evaluateRequest(badOrigin),
        )
        val otherProvider = sessionTestGuard(sessionTestProvider("synthetic-b"))
        val mismatch = SessionHttpRequest(
            providerId = otherProvider.providerId,
            serviceId = service,
            scopeKey = "/",
            method = SessionHttpMethod.GET,
            url = sessionTestUrl("https://api.example.test/v1/data"),
        )
        assertEquals(
            SessionNetworkDecision.Rejected(SessionNetworkRejectReason.PROVIDER_MISMATCH),
            policy.evaluateRequest(mismatch),
        )
    }

    @Test
    fun httpExceptionsAreExactApprovedAndExpireFailClosed() {
        var now = 0L
        val approved = SessionNetworkException(
            id = "synthetic-http-only",
            providerId = provider,
            serviceId = "legacy-synthetic",
            scheme = "http",
            host = "legacy.example.test",
            port = 80,
            pathPrefix = "/",
            approvedByHost = true,
            expiresAtEpochMs = 1_000L,
        )
        val legacyTarget = SessionNetworkTarget(
            providerId = provider,
            serviceId = "legacy-synthetic",
            scheme = "http",
            host = "legacy.example.test",
            port = 80,
            pathPrefix = "/legacy",
            allowedMethods = setOf(SessionHttpMethod.GET),
        )
        val withException = SessionNetworkPolicy(
            providerId = provider,
            targets = listOf(legacyTarget),
            exceptions = listOf(approved),
            nowMs = { now },
        )
        val url = sessionTestUrl("http://legacy.example.test/legacy/data")
        assertEquals(
            SessionNetworkDecision.Allowed,
            withException.evaluate(url, SessionHttpMethod.GET, "legacy-synthetic"),
        )
        now = 1_000L
        assertEquals(
            SessionNetworkDecision.Rejected(SessionNetworkRejectReason.EXCEPTION_EXPIRED),
            withException.evaluate(url, SessionHttpMethod.GET, "legacy-synthetic"),
        )
        val unapproved = SessionNetworkPolicy(
            providerId = provider,
            targets = listOf(legacyTarget),
            exceptions = listOf(approved.copy(approvedByHost = false)),
            nowMs = { 0L },
        )
        assertEquals(
            SessionNetworkDecision.Rejected(SessionNetworkRejectReason.EXCEPTION_NOT_APPROVED),
            unapproved.evaluate(url, SessionHttpMethod.GET, "legacy-synthetic"),
        )
        now = 0L
        assertEquals(
            SessionNetworkDecision.Rejected(SessionNetworkRejectReason.PATH_REJECTED),
            withException.evaluate(
                sessionTestUrl("http://legacy.example.test/legacy-other/data"),
                SessionHttpMethod.GET,
                "legacy-synthetic",
            ),
        )
        assertFailsWith<IllegalArgumentException> {
            approved.copy(id = "tls-exception", scheme = "https")
        }
        assertEquals(
            SessionNetworkDecision.Rejected(SessionNetworkRejectReason.METHOD_REJECTED),
            withException.evaluate(url, SessionHttpMethod.POST, "legacy-synthetic"),
        )
    }

    @Test
    fun explicitHopsRejectWritesAndOriginsNotInThePolicy() {
        val authTarget = sessionTestTarget(
            provider,
            serviceId = service,
            host = "auth.example.test",
            port = 443,
            pathPrefix = "/",
        )
        val apiTarget = sessionTestTarget(
            provider,
            serviceId = service,
            host = "api.example.test",
            port = 443,
            pathPrefix = "/v1",
        )
        val fromUrl = sessionTestUrl("https://auth.example.test/login")
        val hop = SessionNetworkHop(
            id = "synthetic-auth-hop",
            providerId = provider,
            serviceId = service,
            from = fromUrl.origin,
            fromPathPrefix = "/login",
            to = sessionTestUrl("https://api.example.test/v1/data").origin,
            toPathPrefix = "/v1",
            allowedMethods = setOf(SessionHttpMethod.GET, SessionHttpMethod.HEAD),
        )
        val hopPolicy = SessionNetworkPolicy(
            providerId = provider,
            targets = listOf(apiTarget, authTarget),
            hops = listOf(hop),
        )
        val from = fromUrl.origin
        val to = sessionTestUrl("https://api.example.test/v1/data")
        assertEquals(
            SessionNetworkDecision.Allowed,
            hopPolicy.evaluateExplicitHop(fromUrl, to, SessionHttpMethod.GET, service),
        )
        assertEquals(
            SessionNetworkDecision.Rejected(SessionNetworkRejectReason.REDIRECT_NOT_ALLOWED),
            hopPolicy.evaluateExplicitHop(fromUrl, to, SessionHttpMethod.POST, service),
        )
        assertEquals(
            SessionNetworkDecision.Rejected(SessionNetworkRejectReason.HOP_NOT_ALLOWED),
            hopPolicy.evaluateExplicitHop(
                fromUrl,
                sessionTestUrl("https://evil.example.test/"),
                SessionHttpMethod.GET,
                service,
            ),
        )
        assertFalse(hopPolicy.isOriginAllowed(sessionTestUrl("https://evil.example.test/").origin))
        assertTrue(hopPolicy.isOriginAllowed(from))
    }
}
