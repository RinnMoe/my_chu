package moe.rinn.mychu.shared.session.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.runBlocking

class SessionCookieTicketTest {
    private fun identity(
        name: String = "sid",
        domain: String = "api.example.test",
        path: String = "/",
        hostOnly: Boolean = true,
    ) = SessionCookieIdentity(domain, hostOnly, path, name)

    private fun event(
        value: String = "v1",
        name: String = "sid",
        delete: Boolean = false,
        maxAgeSeconds: Long? = null,
    ) = SessionSetCookieEvent(
        identity = identity(name = name),
        value = value,
        secure = true,
        httpOnly = true,
        maxAgeSeconds = maxAgeSeconds,
        delete = delete,
    )

    @Test
    fun outOfOrderResponsesUseDispatchTicketAndReplayIsRejected() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)
        val jar = SessionCookieJar(provider)
        val request = sessionTestRequest(providerId = provider)
        val t1 = jar.issueDispatchTicket(guard, request)
        val t2 = jar.issueDispatchTicket(guard, request)
        assertTrue(t2.dispatchSeq > t1.dispatchSeq)

        val newer = jar.commit(t2, guard, listOf(event("newer")), nowMs = 100L)
        assertTrue(newer is SessionCookieCommitResult.Applied)
        assertEquals(1, newer.appliedCount)
        // Older response arrives later and cannot overwrite the newer ticket.
        val older = jar.commit(t1, guard, listOf(event("older")), nowMs = 100L)
        assertTrue(older is SessionCookieCommitResult.Applied)
        assertEquals(0, older.appliedCount)
        assertEquals(1, older.ignoredOlderCount)
        assertEquals("sid=newer", jar.cookieHeaderFor(guard, request, 100L))

        // Replaying an already consumed ticket, even with the same guard, is rejected.
        assertEquals(
            SessionCookieCommitResult.Rejected(SessionCookieRejectReason.TICKET_ALREADY_CONSUMED),
            jar.commit(t2, guard, listOf(event("replay")), nowMs = 100L),
        )
        assertEquals("sid=newer", jar.cookieHeaderFor(guard, request, 100L))

        // Duplicate Set-Cookie headers in one response are applied in header order.
        val t3 = jar.issueDispatchTicket(guard, request)
        val duplicate = jar.commit(
            t3,
            guard,
            listOf(event("first"), event("second")),
            nowMs = 100L,
        )
        assertTrue(duplicate is SessionCookieCommitResult.Applied)
        assertEquals(2, duplicate.appliedCount)
        assertEquals("sid=second", jar.cookieHeaderFor(guard, request, 100L))
    }

    @Test
    fun deletionTombstoneBlocksOlderWritesUntilANewerValidWrite() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)
        val jar = SessionCookieJar(provider)
        val request = sessionTestRequest(providerId = provider)
        val beforeDelete = jar.issueDispatchTicket(guard, request)
        val deleteTicket = jar.issueDispatchTicket(guard, request)
        assertEquals(
            1,
            (jar.commit(deleteTicket, guard, listOf(event(delete = true)), nowMs = 100L)
                as SessionCookieCommitResult.Applied).appliedCount,
        )
        assertNull(jar.cookieHeaderFor(guard, request, 100L))
        assertNull(jar.recordFor(guard, identity()))

        // An older in-flight Set-Cookie cannot revive the tombstoned value.
        val staleSet = jar.commit(beforeDelete, guard, listOf(event("revive")), nowMs = 100L)
        assertTrue(staleSet is SessionCookieCommitResult.Applied)
        assertEquals(0, staleSet.appliedCount)
        assertEquals(1, staleSet.ignoredOlderCount)
        assertNull(jar.cookieHeaderFor(guard, request, 100L))

        // A genuinely newer ticket may set a new value after deletion.
        val newer = jar.issueDispatchTicket(guard, request)
        assertTrue(jar.commit(newer, guard, listOf(event("fresh")), nowMs = 100L) is SessionCookieCommitResult.Applied)
        assertEquals("sid=fresh", jar.cookieHeaderFor(guard, request, 100L))

        // Max-Age <= 0 is also a tombstone, not a live empty value.
        val expireNow = jar.issueDispatchTicket(guard, request)
        val deleteByAge = jar.commit(
            expireNow,
            guard,
            listOf(event("gone", maxAgeSeconds = 0L)),
            nowMs = 100L,
        )
        assertTrue(deleteByAge is SessionCookieCommitResult.Applied)
        assertNull(jar.cookieHeaderFor(guard, request, 100L))
    }

    @Test
    fun sameDispatchHopSequenceOrdersExplicitAuthHops() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)
        val jar = SessionCookieJar(provider)
        val request = sessionTestRequest(providerId = provider)
        val hop0 = jar.issueDispatchTicket(guard, request)
        val hop1 = jar.nextHopTicket(hop0, request, nextHopSeq = 1L)
        val hop2 = jar.nextHopTicket(hop1, request, nextHopSeq = 2L)
        assertEquals(hop0.dispatchSeq, hop1.dispatchSeq)
        assertEquals(1L, hop1.hopSeq)
        assertTrue(jar.commit(hop1, guard, listOf(event("hop1")), nowMs = 100L) is SessionCookieCommitResult.Applied)
        val oldHop = jar.commit(hop0, guard, listOf(event("hop0")), nowMs = 100L)
        assertTrue(oldHop is SessionCookieCommitResult.Applied)
        assertEquals(0, oldHop.appliedCount)
        assertEquals(1, oldHop.ignoredOlderCount)
        assertEquals("sid=hop1", jar.cookieHeaderFor(guard, request, 100L))

        assertTrue(jar.commit(hop2, guard, listOf(event("hop2")), nowMs = 100L) is SessionCookieCommitResult.Applied)
        assertEquals("sid=hop2", jar.cookieHeaderFor(guard, request, 100L))
    }

    @Test
    fun ticketsRequireCurrentFullGuardAndProviderAndRootCookiesNeedRootRefresh() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)
        val request = sessionTestRequest(providerId = provider)
        val jar = SessionCookieJar(provider)
        val ticket = jar.issueDispatchTicket(guard, request)
        val newerGuard = guard.copy(accountRevision = guard.accountRevision + 1L)
        assertEquals(
            SessionCookieCommitResult.Rejected(SessionCookieRejectReason.STALE_GUARD),
            jar.commit(ticket, newerGuard, listOf(event("stale")), nowMs = 100L),
        )
        assertNull(jar.cookieHeaderFor(newerGuard, request, 100L))

        val otherProvider = sessionTestProvider("synthetic-b")
        val otherGuard = sessionTestGuard(otherProvider)
        val otherRequest = sessionTestRequest(providerId = otherProvider)
        assertFailsWith<IllegalArgumentException> { jar.issueDispatchTicket(otherGuard, otherRequest) }
        val otherJar = SessionCookieJar(otherProvider)
        val otherTicket = otherJar.issueDispatchTicket(otherGuard, otherRequest)
        assertEquals(
            SessionCookieCommitResult.Rejected(SessionCookieRejectReason.PROVIDER_MISMATCH),
            jar.commit(otherTicket, guard, listOf(event("foreign")), nowMs = 100L),
        )

        val rootGuard = sessionTestGuard(provider, serviceId = "root-service", scopeKey = "/")
        val rootRequest = sessionTestRequest(
            providerId = provider,
            url = "https://ids.chd.edu.cn/",
            serviceId = "root-service",
        )
        val rootJar = SessionCookieJar(provider, setOf("ids.chd.edu.cn"))
        val rootTicket = rootJar.issueDispatchTicket(rootGuard, rootRequest)
        val rootEvent = SessionSetCookieEvent(
            identity = SessionCookieIdentity("ids.chd.edu.cn", hostOnly = true, path = "/", name = "CASTGC"),
            value = "root",
            secure = true,
        )
        assertEquals(
            SessionCookieCommitResult.Rejected(SessionCookieRejectReason.ROOT_COOKIE_REQUIRES_ROOT_REFRESH),
            rootJar.commit(rootTicket, rootGuard, listOf(rootEvent), nowMs = 100L),
        )
        assertNull(rootJar.cookieHeaderFor(rootGuard, rootRequest, 100L))
    }

    @Test
    fun expiryAndServiceScopeAreAppliedPerGuardBucket() = runBlocking {
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider, serviceId = "svc-a")
        val otherServiceGuard = sessionTestGuard(provider, serviceId = "svc-b")
        val request = sessionTestRequest(providerId = provider, serviceId = "svc-a")
        val otherServiceRequest = sessionTestRequest(providerId = provider, serviceId = "svc-b")
        val jar = SessionCookieJar(provider)
        val ticket = jar.issueDispatchTicket(guard, request)
        val expiring = SessionSetCookieEvent(
            identity = identity(domain = "example.test", hostOnly = false, path = "/v1"),
            value = "scoped",
            maxAgeSeconds = 2L,
            secure = true,
        )
        assertTrue(jar.commit(ticket, guard, listOf(expiring), nowMs = 100L) is SessionCookieCommitResult.Applied)
        assertEquals("sid=scoped", jar.cookieHeaderFor(guard, request, 2_099L))
        assertNull(jar.cookieHeaderFor(guard, request, 2_100L))
        assertNull(jar.cookieHeaderFor(otherServiceGuard, otherServiceRequest, 100L))
        val otherScopeRequest = sessionTestRequest(
            providerId = provider,
            url = "https://api.example.test/v2/data",
            serviceId = "svc-a",
        )
        assertNull(jar.cookieHeaderFor(guard, otherScopeRequest, 100L))
    }
}
