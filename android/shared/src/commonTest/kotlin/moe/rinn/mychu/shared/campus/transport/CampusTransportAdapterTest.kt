package moe.rinn.mychu.shared.campus.transport

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.runBlocking
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityOwner
import moe.rinn.mychu.shared.campus.authority.CampusOperationFence
import moe.rinn.mychu.shared.campus.authority.CampusScopeGuard
import moe.rinn.mychu.shared.session.core.SessionCookieCommitResult
import moe.rinn.mychu.shared.session.core.SessionCookieIdentity
import moe.rinn.mychu.shared.session.core.SessionCookieJar
import moe.rinn.mychu.shared.session.core.SessionCookieRejectReason
import moe.rinn.mychu.shared.session.core.SessionHttpHeader
import moe.rinn.mychu.shared.session.core.SessionHttpMethod
import moe.rinn.mychu.shared.session.core.SessionHttpRequest
import moe.rinn.mychu.shared.session.core.SessionNetworkDecision
import moe.rinn.mychu.shared.session.core.SessionNetworkPolicy
import moe.rinn.mychu.shared.session.core.SessionNetworkRejectReason
import moe.rinn.mychu.shared.session.core.SessionProviderId
import moe.rinn.mychu.shared.session.core.SessionSetCookieEvent
import moe.rinn.mychu.shared.session.core.SessionUrl
import moe.rinn.mychu.shared.session.core.sessionTestProvider

class CampusTransportAdapterTest {
    private fun campusGuard(
        accountKey: String = "same-account",
        serviceId: String = "same-service",
        scopeKey: String = "/",
    ) = CampusScopeGuard(
        processBootId = "s2-synthetic-boot",
        owner = CampusAuthorityOwner.KMP,
        ownerGeneration = 3L,
        accountKey = accountKey,
        identityEpoch = "identity-epoch",
        accountRevision = 7L,
        serviceId = serviceId,
        scopeKey = scopeKey,
        serviceGeneration = 2L,
        privacyEpoch = 1L,
        routeGeneration = 4L,
        cacheGeneration = 5L,
    )

    @Test
    fun campusGuardMappingPreservesEveryS1FieldAndAddsOnlyProviderId() {
        val guard = campusGuard()
        val mapped = guard.toSessionScopeGuard()
        assertEquals(CampusSessionProvider.id, mapped.providerId)
        assertEquals(guard.processBootId, mapped.processBootId)
        assertEquals(guard.owner.name, mapped.ownerTag)
        assertEquals(guard.ownerGeneration, mapped.ownerGeneration)
        assertEquals(guard.accountKey, mapped.accountKey)
        assertEquals(guard.identityEpoch, mapped.identityEpoch)
        assertEquals(guard.accountRevision, mapped.accountRevision)
        assertEquals(guard.serviceId, mapped.serviceId)
        assertEquals(guard.scopeKey, mapped.scopeKey)
        assertEquals(guard.serviceGeneration, mapped.serviceGeneration)
        assertEquals(guard.privacyEpoch, mapped.privacyEpoch)
        assertEquals(guard.routeGeneration, mapped.routeGeneration)
        assertEquals(guard.cacheGeneration, mapped.cacheGeneration)
        assertEquals(
            mapped,
            CampusOperationFence(guard = guard, engineBindingId = "ignored-binding").toSessionScopeGuard(),
        )
        // Same account/service strings under another trusted provider id are a
        // different scope; provider id is not read from business data.
        val synthetic = sessionTestProvider("synthetic-b")
        val foreign = mapped.copy(providerId = synthetic)
        assertTrue(foreign != mapped)
        assertTrue(foreign.operationKey != mapped.operationKey)
        assertTrue(foreign.identityScope != mapped.identityScope)
    }

    @Test
    fun campusManifestStartsEmptyAndExplicitSyntheticTargetsAreExact() {
        val url = requireNotNull(SessionUrl.parse("https://api.example.test/v1/data"))
        assertEquals(
            SessionNetworkDecision.Rejected(SessionNetworkRejectReason.ORIGIN_REJECTED),
            campusNetworkPolicy().evaluate(url, SessionHttpMethod.GET, "same-service"),
        )
        val targetProvider = CampusSessionProvider.id
        val target = moe.rinn.mychu.shared.session.core.SessionNetworkTarget(
            providerId = targetProvider,
            serviceId = "same-service",
            scheme = "https",
            host = "api.example.test",
            port = 443,
            pathPrefix = "/v1",
            allowedMethods = setOf(SessionHttpMethod.GET),
        )
        assertEquals(
            SessionNetworkDecision.Allowed,
            campusNetworkPolicy(listOf(target)).evaluate(url, SessionHttpMethod.GET, "same-service"),
        )
        assertEquals(
            SessionNetworkDecision.Rejected(SessionNetworkRejectReason.METHOD_REJECTED),
            campusNetworkPolicy(listOf(target)).evaluate(url, SessionHttpMethod.POST, "same-service"),
        )
        // A neutral provider policy can be built for two synthetic providers
        // with identical target strings; neither inherits the other's target.
        val providerA = sessionTestProvider("synthetic-a")
        val providerB = sessionTestProvider("synthetic-b")
        val policyA = SessionNetworkPolicy(providerA, listOf(target.copy(providerId = providerA)))
        assertEquals(SessionNetworkDecision.Allowed, policyA.evaluate(url, SessionHttpMethod.GET, "same-service"))
        val policyB = SessionNetworkPolicy(providerB, emptyList())
        assertEquals(
            SessionNetworkDecision.Rejected(SessionNetworkRejectReason.ORIGIN_REJECTED),
            policyB.evaluate(url, SessionHttpMethod.GET, "same-service"),
        )
        val requestFromB = SessionHttpRequest(
            providerId = providerB,
            serviceId = "same-service",
            scopeKey = "/",
            method = SessionHttpMethod.GET,
            url = url,
        )
        assertEquals(
            SessionNetworkDecision.Rejected(SessionNetworkRejectReason.PROVIDER_MISMATCH),
            policyA.evaluateRequest(requestFromB),
        )
        assertTrue(providerA != providerB)
    }

    @Test
    fun campusRootCookieMutationRequiresRootRefreshAndServiceCookieWorks() = runBlocking {
        val guard = campusGuard().toSessionScopeGuard()
        val jar: SessionCookieJar = campusCookieJar()
        val rootRequest = SessionHttpRequest(
            providerId = CampusSessionProvider.id,
            serviceId = "same-service",
            scopeKey = "/",
            method = SessionHttpMethod.GET,
            url = requireNotNull(SessionUrl.parse("https://ids.chd.edu.cn/")),
        )
        val serviceRequest = SessionHttpRequest(
            providerId = CampusSessionProvider.id,
            serviceId = "same-service",
            scopeKey = "/",
            method = SessionHttpMethod.GET,
            url = requireNotNull(SessionUrl.parse("https://api.example.test/v1/data")),
        )
        val rootTicket = jar.issueDispatchTicket(guard, rootRequest)
        val rootEvent = SessionSetCookieEvent(
            identity = SessionCookieIdentity("ids.chd.edu.cn", hostOnly = true, path = "/", name = "CASTGC"),
            value = "root-secret",
            secure = true,
        )
        assertEquals(
            SessionCookieCommitResult.Rejected(SessionCookieRejectReason.ROOT_COOKIE_REQUIRES_ROOT_REFRESH),
            jar.commit(rootTicket, guard, listOf(rootEvent), nowMs = 100L),
        )
        assertNull(jar.cookieHeaderFor(guard, rootRequest, 100L))

        val serviceTicket = jar.issueDispatchTicket(guard, serviceRequest)
        val serviceEvent = SessionSetCookieEvent(
            identity = SessionCookieIdentity("api.example.test", hostOnly = true, path = "/", name = "sid"),
            value = "service-only",
            secure = true,
        )
        assertTrue(
            jar.commit(serviceTicket, guard, listOf(serviceEvent), nowMs = 100L) is SessionCookieCommitResult.Applied,
        )
        assertEquals(
            "sid=service-only",
            jar.cookieHeaderFor(guard, serviceRequest, 100L),
        )
    }

    @Test
    fun campusMaterializerAppliesOnlyTypedCookieAndDerivedHeaderRules() = runBlocking {
        val guard = campusGuard().toSessionScopeGuard()
        val jar = campusCookieJar()
        val base = SessionHttpRequest(
            providerId = CampusSessionProvider.id,
            serviceId = "same-service",
            scopeKey = "/",
            method = SessionHttpMethod.GET,
            url = requireNotNull(SessionUrl.parse("https://api.example.test/v1/data")),
            headers = listOf(SessionHttpHeader("Accept", "application/json")),
        )
        val ticket = jar.issueDispatchTicket(guard, base)
        val events = listOf(
            SessionSetCookieEvent(
                identity = SessionCookieIdentity("api.example.test", hostOnly = true, path = "/", name = "JSESSIONID"),
                value = "session-cookie",
                secure = true,
            ),
            SessionSetCookieEvent(
                identity = SessionCookieIdentity("api.example.test", hostOnly = true, path = "/", name = "token"),
                value = "derived-token",
                secure = true,
            ),
        )
        assertTrue(jar.commit(ticket, guard, events, nowMs = 100L) is SessionCookieCommitResult.Applied)
        val materializer = CampusAuthMaterializer(jar)
        val result = materializer.materialize(
            guard = guard,
            request = base,
            rules = listOf(
                CampusMaterializationRule.Cookie,
                CampusMaterializationRule.HeaderFromCookie("X-Service-Token", "token"),
            ),
            nowMs = 100L,
        )
        val cookieHeader = result.headers.first { it.name == "Cookie" }.value
        assertTrue(cookieHeader.contains("JSESSIONID=session-cookie"))
        assertTrue(cookieHeader.contains("token=derived-token"))
        assertEquals("derived-token", result.headers.first { it.name == "X-Service-Token" }.value)
        assertTrue(result.headers.none { it.name == "X-Service-Token" && it.value.contains("session-cookie") })

        val callerCookie = base.copy(headers = listOf(SessionHttpHeader("Cookie", "sid=attacker")))
        assertFailsWith<IllegalArgumentException> {
            materializer.materialize(guard, callerCookie, listOf(CampusMaterializationRule.Cookie), 100L)
        }
        assertFailsWith<IllegalArgumentException> {
            materializer.materialize(
                guard,
                base,
                listOf(CampusMaterializationRule.HeaderFromCookie("Origin", "token")),
                100L,
            )
        }
        val foreignJar = SessionCookieJar(SessionProviderId.trustedHostBinding("synthetic-b"))
        assertFailsWith<IllegalArgumentException> { CampusAuthMaterializer(foreignJar) }
        Unit
    }
}
