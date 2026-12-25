package moe.rinn.mychu.shared.chaoxing.host

import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.runBlocking
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityCode
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityOwner
import moe.rinn.mychu.shared.campus.authority.FakeCredentialVault
import moe.rinn.mychu.shared.campus.authority.FakeOwnerSwitchPort
import moe.rinn.mychu.shared.campus.authority.InMemoryAuthorityLeaseStore
import moe.rinn.mychu.shared.campus.authority.InMemoryJournalStore
import moe.rinn.mychu.shared.campus.authority.MemoryScopedStorePort
import moe.rinn.mychu.shared.campus.authority.SequentialCampusIds
import moe.rinn.mychu.shared.chaoxing.auth.ChaoxingLoginCandidate
import moe.rinn.mychu.shared.chaoxing.auth.ChaoxingRootCookieReader
import moe.rinn.mychu.shared.chaoxing.auth.ChaoxingRootMaterializer
import moe.rinn.mychu.shared.chaoxing.auth.ChaoxingSessionVerifier
import moe.rinn.mychu.shared.chaoxing.auth.ChaoxingVerifyResult
import moe.rinn.mychu.shared.chaoxing.auth.LibrarySeatBootstrapCoordinator
import moe.rinn.mychu.shared.chaoxing.auth.LibrarySeatBootstrapResult
import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingAuthorityService
import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingSessionProvider
import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingStoredCookie
import moe.rinn.mychu.shared.chaoxing.transport.ChaoxingServiceCatalog
import moe.rinn.mychu.shared.chaoxing.transport.ChaoxingServiceId
import moe.rinn.mychu.shared.chaoxing.webview.ChaoxingWebViewAcquireResult
import moe.rinn.mychu.shared.chaoxing.webview.ChaoxingWebViewLeaseBroker
import moe.rinn.mychu.shared.chaoxing.webview.ChaoxingWebViewNavigationDecision
import moe.rinn.mychu.shared.chaoxing.webview.ChaoxingWebViewNavigationPolicy
import moe.rinn.mychu.shared.chaoxing.webview.ChaoxingWebViewPageId
import moe.rinn.mychu.shared.session.core.SessionAdmissionDecision
import moe.rinn.mychu.shared.session.core.SessionAuthFlightRegistry
import moe.rinn.mychu.shared.session.core.SessionConcurrencyGovernor
import moe.rinn.mychu.shared.session.core.SessionCookieIdentity
import moe.rinn.mychu.shared.session.core.SessionCookieJar
import moe.rinn.mychu.shared.session.core.SessionCookieWriteTicket
import moe.rinn.mychu.shared.session.core.SessionDispatchAdmission
import moe.rinn.mychu.shared.session.core.SessionDispatchAuthority
import moe.rinn.mychu.shared.session.core.SessionDispatchReservation
import moe.rinn.mychu.shared.session.core.SessionHttpHeader
import moe.rinn.mychu.shared.session.core.SessionHttpMethod
import moe.rinn.mychu.shared.session.core.SessionHttpRequest
import moe.rinn.mychu.shared.session.core.SessionHttpResponse
import moe.rinn.mychu.shared.session.core.SessionHttpTransport
import moe.rinn.mychu.shared.session.core.SessionProviderId
import moe.rinn.mychu.shared.session.core.SessionScopeGuard
import moe.rinn.mychu.shared.session.core.SessionSettlementOutcome
import moe.rinn.mychu.shared.session.core.SessionTransportOutcome
import moe.rinn.mychu.shared.session.core.SessionUrl

class ChaoxingCompositionAndWebViewTest {
    private fun cookie(
        name: String,
        value: String,
        domain: String = ".chaoxing.com",
        hostOnly: Boolean = false,
        path: String = "/",
    ) = ChaoxingStoredCookie(
        name = name,
        value = value,
        domain = domain,
        hostOnly = hostOnly,
        path = path,
        expiresAtEpochMs = null,
        secure = true,
        httpOnly = true,
        sameSite = "Lax",
    )

    private class RecordingAuthority(
        val fixedGuard: SessionScopeGuard? = null,
        @kotlin.concurrent.Volatile var allowCurrent: Boolean = true,
    ) : SessionDispatchAuthority {
        override val providerId: SessionProviderId = ChaoxingSessionProvider.id
        override suspend fun isBlocked(): Boolean = !allowCurrent
        override suspend fun admitDispatch(
            guard: SessionScopeGuard,
            contract: moe.rinn.mychu.shared.session.core.SessionOperationContract,
            request: SessionHttpRequest,
            reservation: suspend () -> SessionDispatchReservation,
        ): SessionAdmissionDecision = SessionAdmissionDecision.Rejected(
            moe.rinn.mychu.shared.session.core.SessionRequestFailureReason.OPERATION_SCOPE_MISMATCH,
        )

        override suspend fun <T> settleDispatch(
            admission: SessionDispatchAdmission,
            settlement: suspend () -> T,
        ): SessionSettlementOutcome<T> = SessionSettlementOutcome.WaiterNotLive

        override suspend fun abandonDispatch(admission: SessionDispatchAdmission) = Unit
        override suspend fun <T> withCurrentAllowed(guard: SessionScopeGuard, block: suspend () -> T): T? =
            if (allowCurrent && (fixedGuard == null || fixedGuard == guard)) block() else null
    }

    @Test
    fun verifierRequiresResultOnePreservesOriginalOnFailureAndIssuesEpochOnSuccess() = runBlocking {
        val store = InMemoryJournalStore()
        val vault = FakeCredentialVault()
        val service = ChaoxingAuthorityService(
            journalStore = store,
            vault = vault,
            legacyProbe = { moe.rinn.mychu.shared.campus.authority.CampusLegacyNamespaceState.FRESH },
            switchPort = FakeOwnerSwitchPort(vault),
            scopedPort = MemoryScopedStorePort(),
            leasePort = InMemoryAuthorityLeaseStore(),
            ids = SequentialCampusIds("cxv"),
            nowMs = { 1_700_000_000_000L },
        )
        assertEquals(CampusAuthorityCode.OK, service.open().code)
        assertEquals(CampusAuthorityCode.OK, service.grantConsent("cx-v1", "h1").code)
        assertEquals(CampusAuthorityCode.OK, service.switchOwner(CampusAuthorityOwner.KMP).code)
        assertEquals(
            CampusAuthorityCode.OK,
            service.installVerifiedAccount("111111", "epoch-old", listOf(cookie("_uid", "111111"))).code,
        )
        val snapBefore = service.snapshot()
        val vaultBefore = vault.records.values.map { it.secret }.toSet()

        val goodCookies = listOf(cookie("_uid", "222222"), cookie("UID", "222222"))
        // 1. Has _uid but result != 1 -> rejected, original account & vault untouched.
        var mode = "result2"
        val transport = object : SessionHttpTransport {
            val urls = mutableListOf<String>()
            override suspend fun execute(request: SessionHttpRequest): SessionTransportOutcome {
                urls += request.url.toUriString()
                val body = when {
                    request.url.host == "i.chaoxing.com" -> "<p class=\"userName\">张三</p>"
                    mode == "result2" -> "{\"result\":2,\"channelList\":[]}"
                    else -> "{\"result\":1,\"channelList\":[]}"
                }
                return SessionTransportOutcome.Response(SessionHttpResponse(200, emptyList(), body.encodeToByteArray()))
            }
        }
        val verifier = ChaoxingSessionVerifier(service, transport, nowMs = { 1_700_000_000_000L })
        val bad = verifier.verifyAndInstall(ChaoxingLoginCandidate(goodCookies))
        assertIs<ChaoxingVerifyResult.Failed>(bad)
        assertEquals(snapBefore.accountKey, service.snapshot().accountKey)
        assertEquals(snapBefore.identityEpoch, service.snapshot().identityEpoch)
        assertEquals(vaultBefore, vault.records.values.map { it.secret }.toSet())

        // chd.edu.cn candidate rejected outright, never sent.
        val chdCandidate = ChaoxingLoginCandidate(listOf(cookie("_uid", "222222"), cookie("cas", "x", domain = ".chd.edu.cn")))
        assertIs<ChaoxingVerifyResult.Failed>(verifier.verifyAndInstall(chdCandidate))

        // 2. result == 1 -> installs new UID with fresh identityEpoch and chaoxing-uid:<uid>.
        mode = "ok"
        val ok = assertIs<ChaoxingVerifyResult.Installed>(
            verifier.verifyAndInstall(ChaoxingLoginCandidate(goodCookies)),
        )
        assertEquals("222222", ok.verifiedUid)
        assertEquals("chaoxing-uid:222222", ok.accountKey)
        assertNotEquals("epoch-old", ok.identityEpoch)
        assertNotNull(ok.displayName)
        assertEquals("chaoxing-uid:222222", service.snapshot().accountKey)

        // 3. Same UID refresh goes through applyRootRefresh CAS (accountRevision +1, epoch unchanged).
        val refreshed = assertIs<ChaoxingVerifyResult.Refreshed>(
            verifier.verifyAndInstall(ChaoxingLoginCandidate(goodCookies)),
        )
        assertEquals(2L, refreshed.accountRevision)
        assertEquals(ok.identityEpoch, service.snapshot().identityEpoch)
        service.close()
    }

    @Test
    fun rootMaterializerMergesServiceAndRootCookiesAndRejectsExternalHeaders() = runBlocking {
        val jar = SessionCookieJar(ChaoxingSessionProvider.id, rootCookieDomains = emptySet())
        val url = ChaoxingServiceCatalog.noticeDetailUrl("n123")!!
        val guard = SessionScopeGuard(
            providerId = ChaoxingSessionProvider.id,
            processBootId = "boot",
            ownerTag = "KMP",
            ownerGeneration = 1L,
            accountKey = "chaoxing-uid:123456",
            identityEpoch = "e1",
            accountRevision = 1L,
            privacyEpoch = 0L,
            serviceId = ChaoxingServiceId.NOTICES.value,
            scopeKey = "/",
            serviceGeneration = 1L,
            routeGeneration = 0L,
            cacheGeneration = 0L,
        )
        val req = SessionHttpRequest(
            providerId = guard.providerId,
            serviceId = guard.serviceId,
            scopeKey = guard.scopeKey,
            method = SessionHttpMethod.GET,
            url = url,
        )
        val ticket = jar.issueDispatchTicket(guard, req)
        jar.commit(
            ticket,
            guard,
            listOf(
                moe.rinn.mychu.shared.session.core.SessionSetCookieEvent(
                    SessionCookieIdentity("chaoxing.com", false, "/pc/notice", "notice_pref"),
                    "fine",
                ),
                moe.rinn.mychu.shared.session.core.SessionSetCookieEvent(
                    SessionCookieIdentity("notice.chaoxing.com", true, "/", "vc3"),
                    "service-vc3",
                ),
            ),
            nowMs = 1000L,
        )
        val rootReader = ChaoxingRootCookieReader {
            listOf(
                cookie("vc3", "root-vc3"),
                cookie("_uid", "123456"),
                cookie("cas", "campus", domain = ".chd.edu.cn"), // must be filtered by codec
            )
        }
        val materializer = ChaoxingRootMaterializer(jar, rootReader, nowMs = { 1000L })
        val merged = materializer.materialize(guard, req, nowMs = 1000L)
        val cookieHeader = merged.headers.single { it.name == "Cookie" }.value
        assertTrue("notice_pref=fine" in cookieHeader)
        assertTrue("vc3=service-vc3" in cookieHeader)
        assertFalse("vc3=root-vc3" in cookieHeader)
        assertTrue("_uid=123456" in cookieHeader)
        assertFalse("campus" in cookieHeader)
        assertFalse("cas=" in cookieHeader)

        // External Cookie / Authorization headers are forbidden.
        assertFailsWith {
            materializer.materialize(
                guard,
                req.copy(headers = listOf(SessionHttpHeader("Cookie", "evil=1"))),
            )
        }
        assertFailsWith {
            materializer.materialize(
                guard,
                req.copy(headers = listOf(SessionHttpHeader("Authorization", "Bearer x"))),
            )
        }
    }

    @Test
    fun libraryBootstrapSingleFlightWhitelistHopsAndBoundedRetry() = runBlocking {
        val guard = SessionScopeGuard(
            providerId = ChaoxingSessionProvider.id,
            processBootId = "boot",
            ownerTag = "KMP",
            ownerGeneration = 1L,
            accountKey = "chaoxing-uid:123456",
            identityEpoch = "e1",
            accountRevision = 1L,
            privacyEpoch = 0L,
            serviceId = ChaoxingServiceId.LIBRARY_SEAT.value,
            scopeKey = "/",
            serviceGeneration = 1L,
            routeGeneration = 0L,
            cacheGeneration = 0L,
        )
        val jar = SessionCookieJar(ChaoxingSessionProvider.id, rootCookieDomains = emptySet())
        val authority = RecordingAuthority(guard)
        val governor = SessionConcurrencyGovernor()
        val flightRegistry = SessionAuthFlightRegistry(ChaoxingSessionProvider.id, authority, governor)

        var mode = "partial_200"
        var hitCount = 0
        val transport = object : SessionHttpTransport {
            override suspend fun execute(request: SessionHttpRequest): SessionTransportOutcome {
                kotlinx.coroutines.delay(30L)
                hitCount += 1
                when (mode) {
                    "redirect_passport" -> return SessionTransportOutcome.Response(
                        SessionHttpResponse(302, listOf(SessionHttpHeader("Location", "https://passport2.chaoxing.com/login")), byteArrayOf()),
                    )
                    "redirect_loop" -> return SessionTransportOutcome.Response(
                        SessionHttpResponse(
                            302,
                            listOf(SessionHttpHeader("Location", "https://reserve.chaoxing.com/front/apps/seatengine/index?seatId=4306&r=$hitCount")),
                            byteArrayOf(),
                        ),
                    )
                    "auth_fail" -> return SessionTransportOutcome.Response(SessionHttpResponse(401, emptyList(), byteArrayOf()))
                    "partial_200" -> return SessionTransportOutcome.Response(
                        SessionHttpResponse(200, emptyList(), "<html>no cookies</html>".encodeToByteArray()),
                    )
                    else -> return SessionTransportOutcome.Response(
                        SessionHttpResponse(
                            200,
                            listOf(
                                SessionHttpHeader("Set-Cookie", "JSESSIONID=sess1; Path=/"),
                                SessionHttpHeader("Set-Cookie", "oa_uid=123456; Domain=.chaoxing.com; Path=/"),
                                SessionHttpHeader("Set-Cookie", "oa_enc=enc1; Domain=.chaoxing.com; Path=/"),
                            ),
                            byteArrayOf(),
                        ),
                    )
                }
            }
        }
        val materializer = ChaoxingRootMaterializer(jar, ChaoxingRootCookieReader { emptyList() })
        val coordinator = LibrarySeatBootstrapCoordinator(transport, materializer, jar, flightRegistry, authority)

        // 1. Explicit single-flight: 10 concurrent callers -> 1 physical flight (bounded <=3 hops).
        val concurrentResults = coroutineScope {
            (1..10).map { async { coordinator.ensureSession(guard, ChaoxingLibrarySeatKind.SHORT, "123456") } }.map { it.await() }
        }
        assertEquals(1, concurrentResults.distinct().size, "all concurrent joiners must share one flight result")
        assertTrue(concurrentResults.all { it is LibrarySeatBootstrapResult.Failed })
        // Non-3xx HTTP 200 without required cookies now fails after exactly ONE physical send.
        assertEquals(1, hitCount, "non-3xx without session cookies must stop after 1 hop, got $hitCount")

        // 2. Redirect to passport2 -> AuthenticationRequired immediately (1 hop, never followed).
        hitCount = 0
        mode = "redirect_passport"
        val authResult = coordinator.ensureSession(guard, ChaoxingLibrarySeatKind.SHORT, "123456", force = true)
        assertEquals(LibrarySeatBootstrapResult.AuthenticationRequired, authResult)
        assertEquals(1, hitCount)

        // 3. Successful bootstrap commits JSESSIONID/oa_uid/oa_enc into service bucket.
        hitCount = 0
        mode = "ok"
        assertEquals(
            LibrarySeatBootstrapResult.Ready,
            coordinator.ensureSession(guard, ChaoxingLibrarySeatKind.SHORT, "123456", force = true),
        )
        assertTrue(coordinator.hasLibrarySeatSession(guard, ChaoxingLibrarySeatKind.SHORT, "123456"))
        assertFalse(coordinator.hasLibrarySeatSession(guard, ChaoxingLibrarySeatKind.SHORT, "999999"))
        flightRegistry.close()
    }

    @Test
    fun webViewWhitelistOpaqueLeaseAndPrivacyVsSwitchCleanup(): Unit = runBlocking {
        val policy = ChaoxingWebViewNavigationPolicy()
        val login = policy.entryUrlFor(ChaoxingWebViewPageId.LOGIN)
        assertTrue(policy.isAllowed(ChaoxingWebViewPageId.LOGIN, login, isMainFrame = true))
        assertFalse(policy.isAllowed(ChaoxingWebViewPageId.LOGIN, login, isMainFrame = false))
        // Arbitrary https, non-443, external domain, http all rejected.
        for (raw in listOf(
            "https://evil.com/login",
            "https://passport2.chaoxing.com:8443/login",
            "http://passport2.chaoxing.com/login",
            "https://chd.edu.cn/",
            "https://ids.chd.edu.cn/cas/login",
            "https://foo.chaoxing.com/login",
        )) {
            assertFalse(policy.isAllowed(ChaoxingWebViewPageId.LOGIN, SessionUrl.parse(raw)!!, true), raw)
        }
        // Maintainer-approved extra SSO rule allows navigation on explicit host+path.
        val ssoPolicy = ChaoxingWebViewNavigationPolicy(extraApprovedLoginRules = listOf("ids.chd.edu.cn" to "/cas"))
        assertTrue(ssoPolicy.isAllowed(ChaoxingWebViewPageId.LOGIN, SessionUrl.parse("https://ids.chd.edu.cn/cas/login")!!, true))

        // Library page seatId binding.
        assertTrue(policy.isAllowed(ChaoxingWebViewPageId.LIBRARY_SEAT_SHORT, SessionUrl.parse("https://reserve.chaoxing.com/front/apps/seatengine/index?seatId=4306")!!, true))
        assertFalse(policy.isAllowed(ChaoxingWebViewPageId.LIBRARY_SEAT_SHORT, SessionUrl.parse("https://reserve.chaoxing.com/front/apps/seatengine/index?seatId=4314")!!, true))
        assertFalse(policy.isAllowed(ChaoxingWebViewPageId.LIBRARY_SEAT_LONG, SessionUrl.parse("https://reserve.chaoxing.com/front/apps/seatengine/index?seatId=4306")!!, true))

        var cleanupShouldFail = false
        val broker = ChaoxingWebViewLeaseBroker(navigationPolicy = policy, platformCleanup = { cleanupShouldFail.not() })
        val granted = assertIs<ChaoxingWebViewAcquireResult.Granted>(broker.acquire(ChaoxingWebViewPageId.LOGIN))
        assertTrue(granted.handle.token.matches(Regex("^cx-wv-lease-\\d+$")))
        assertEquals(
            ChaoxingWebViewNavigationDecision.ALLOWED,
            broker.checkNavigation(granted.handle, login, true),
        )
        assertEquals(
            ChaoxingWebViewNavigationDecision.REJECTED_URL,
            broker.checkNavigation(granted.handle, SessionUrl.parse("https://evil.com/login")!!, true),
        )

        // PrivacyBlocked revokes active leases without latching cleanupFailed (even if platform cleanup reports failure).
        cleanupShouldFail = true
        broker.onPrivacyBlocked()
        assertFalse(broker.cleanupFailed)
        assertFalse(broker.isActive(granted.handle))
        assertEquals(ChaoxingWebViewNavigationDecision.LEASE_INACTIVE, broker.checkNavigation(granted.handle, login, true))
        broker.onPrivacyRestored()

        // Account switch cleanup failure latches cleanupFailed = true (fail-closed).
        cleanupShouldFail = true
        broker.onAccountOrOwnerInvalidated()
        assertTrue(broker.cleanupFailed)
        assertIs<ChaoxingWebViewAcquireResult.Rejected>(broker.acquire(ChaoxingWebViewPageId.LOGIN))

        // P1-1 regression: privacy withdrawal + restore must NEVER wash away a latched cleanupFailed=true.
        broker.onPrivacyBlocked()
        assertTrue(broker.cleanupFailed)
        broker.onPrivacyRestored()
        assertTrue(broker.cleanupFailed)
        assertIs<ChaoxingWebViewAcquireResult.Rejected>(broker.acquire(ChaoxingWebViewPageId.LOGIN))
        assertEquals(
            ChaoxingWebViewNavigationDecision.LEASE_INACTIVE,
            broker.checkNavigation(granted.handle.token, login, true),
        )

        // P1-2 regression: clean broker navigation is active until privacyBlocked / close.
        cleanupShouldFail = false
        val cleanBroker = ChaoxingWebViewLeaseBroker(navigationPolicy = policy)
        val cleanGrant = assertIs<ChaoxingWebViewAcquireResult.Granted>(cleanBroker.acquire(ChaoxingWebViewPageId.LOGIN))
        assertEquals(ChaoxingWebViewNavigationDecision.ALLOWED, cleanBroker.checkNavigation(cleanGrant.handle, login, true))
        cleanBroker.onPrivacyBlocked()
        assertEquals(ChaoxingWebViewNavigationDecision.LEASE_INACTIVE, cleanBroker.checkNavigation(cleanGrant.handle, login, true))
        cleanBroker.onPrivacyRestored()
        cleanBroker.close()
        assertEquals(ChaoxingWebViewNavigationDecision.LEASE_INACTIVE, cleanBroker.checkNavigation(cleanGrant.handle.token, login, true))
        assertEquals(ChaoxingWebViewNavigationDecision.LEASE_INACTIVE, cleanBroker.checkNavigation("cx-wv-lease-999", login, true))
    }

    @Test
    fun verifierPrivacyGateBlocksBeforeAnyNetworkSendAndMidFlight() = runBlocking {
        val store = InMemoryJournalStore()
        val vault = FakeCredentialVault()
        val service = ChaoxingAuthorityService(
            journalStore = store,
            vault = vault,
            legacyProbe = { moe.rinn.mychu.shared.campus.authority.CampusLegacyNamespaceState.FRESH },
            switchPort = FakeOwnerSwitchPort(vault),
            scopedPort = MemoryScopedStorePort(),
            leasePort = InMemoryAuthorityLeaseStore(),
            ids = SequentialCampusIds("cxpriv"),
            nowMs = { 1_700_000_000_000L },
        )
        assertEquals(CampusAuthorityCode.OK, service.open().code)
        // Initially privacyState is RE_CONSENT_REQUIRED (consent not yet granted).
        assertEquals(moe.rinn.mychu.shared.campus.authority.CampusPrivacyState.RE_CONSENT_REQUIRED, service.snapshot().privacyState)

        val sendCount = AtomicIntegerCompat()
        val transport = object : SessionHttpTransport {
            override suspend fun execute(request: SessionHttpRequest): SessionTransportOutcome {
                sendCount.count += 1
                return SessionTransportOutcome.Response(
                    SessionHttpResponse(200, emptyList(), "{\"result\":1,\"channelList\":[]}".encodeToByteArray()),
                )
            }
        }
        val verifier = ChaoxingSessionVerifier(service, transport)
        val candidate = ChaoxingLoginCandidate(listOf(cookie("_uid", "123456"), cookie("vc3", "v")))
        val result = verifier.verifyAndInstall(candidate)
        assertEquals(ChaoxingVerifyResult.Failed(moe.rinn.mychu.shared.session.core.SessionRequestFailureReason.PRIVACY_BLOCKED), result)
        assertEquals(0, sendCount.count, "privacy RE_CONSENT_REQUIRED must send 0 packets")

        // Also verify globalPrivacyGate blocks immediately with 0 sends.
        val gate = moe.rinn.mychu.shared.session.core.SessionGlobalPrivacyGate()
        gate.block()
        val gatedVerifier = ChaoxingSessionVerifier(service, transport, globalPrivacyGate = gate)
        val gatedResult = gatedVerifier.verifyAndInstall(candidate)
        assertEquals(ChaoxingVerifyResult.Failed(moe.rinn.mychu.shared.session.core.SessionRequestFailureReason.PRIVACY_BLOCKED), gatedResult)
        assertEquals(0, sendCount.count, "global privacy gate block must send 0 packets")
        service.close()
    }

    private class AtomicIntegerCompat {
        @kotlin.concurrent.Volatile
        var count: Int = 0
    }

    @Test
    fun libraryBootstrapStopsOnNonRedirect200AndDropsLateCookiesAfterGuardInvalidation() = runBlocking {
        val guard = SessionScopeGuard(
            providerId = ChaoxingSessionProvider.id,
            processBootId = "boot",
            ownerTag = "KMP",
            ownerGeneration = 1L,
            accountKey = "chaoxing-uid:123456",
            identityEpoch = "e1",
            accountRevision = 1L,
            privacyEpoch = 0L,
            serviceId = ChaoxingServiceId.LIBRARY_SEAT.value,
            scopeKey = "/",
            serviceGeneration = 1L,
            routeGeneration = 0L,
            cacheGeneration = 0L,
        )
        val jar = SessionCookieJar(ChaoxingSessionProvider.id, rootCookieDomains = emptySet())
        val authority = RecordingAuthority(guard)
        val governor = SessionConcurrencyGovernor()
        val flightRegistry = SessionAuthFlightRegistry(ChaoxingSessionProvider.id, authority, governor)
        val materializer = ChaoxingRootMaterializer(jar, ChaoxingRootCookieReader { emptyList() })

        // Case A: first hop HTTP 200 without full JSESSIONID/oa_uid/oa_enc -> stops after 1 send.
        val hits200 = AtomicIntegerCompat()
        val transport200 = object : SessionHttpTransport {
            override suspend fun execute(request: SessionHttpRequest): SessionTransportOutcome {
                hits200.count += 1
                return SessionTransportOutcome.Response(
                    SessionHttpResponse(
                        200,
                        listOf(SessionHttpHeader("Set-Cookie", "JSESSIONID=only-part; Path=/")),
                        "<html>partial</html>".encodeToByteArray(),
                    ),
                )
            }
        }
        val coordinator200 = LibrarySeatBootstrapCoordinator(transport200, materializer, jar, flightRegistry, authority)
        val resultA = coordinator200.ensureSession(guard, ChaoxingLibrarySeatKind.SHORT, "123456", force = true)
        assertTrue(resultA is LibrarySeatBootstrapResult.Failed || resultA is LibrarySeatBootstrapResult.AuthenticationRequired)
        assertEquals(1, hits200.count, "HTTP 200 without full seat session must not be repeated 3 times")

        // Case B: in-flight suspension followed by guard/privacy invalidation -> late Set-Cookie is NEVER committed.
        val jarB = SessionCookieJar(ChaoxingSessionProvider.id, rootCookieDomains = emptySet())
        val materializerB = ChaoxingRootMaterializer(jarB, ChaoxingRootCookieReader { emptyList() })
        val entered = kotlinx.coroutines.CompletableDeferred<Unit>()
        val release = kotlinx.coroutines.CompletableDeferred<Unit>()
        val transportLate = object : SessionHttpTransport {
            override suspend fun execute(request: SessionHttpRequest): SessionTransportOutcome {
                entered.complete(Unit)
                release.await()
                return SessionTransportOutcome.Response(
                    SessionHttpResponse(
                        200,
                        listOf(
                            SessionHttpHeader("Set-Cookie", "JSESSIONID=late-session; Path=/"),
                            SessionHttpHeader("Set-Cookie", "oa_uid=123456; Domain=.chaoxing.com; Path=/"),
                            SessionHttpHeader("Set-Cookie", "oa_enc=late-enc; Domain=.chaoxing.com; Path=/"),
                        ),
                        "late".encodeToByteArray(),
                    ),
                )
            }
        }
        val coordinatorB = LibrarySeatBootstrapCoordinator(transportLate, materializerB, jarB, flightRegistry, authority)
        val deferred = async { coordinatorB.ensureSession(guard, ChaoxingLibrarySeatKind.SHORT, "123456", force = true) }
        entered.await()
        // Revoke guard/privacy while the physical request is suspended in transport.
        authority.allowCurrent = false
        release.complete(Unit)
        val lateResult = deferred.await()
        assertTrue(lateResult is LibrarySeatBootstrapResult.Failed)
        val targetUrl = ChaoxingServiceCatalog.librarySeatSummaryUrl(ChaoxingLibrarySeatKind.SHORT)
        val probeReq = SessionHttpRequest(ChaoxingSessionProvider.id, guard.serviceId, "/", SessionHttpMethod.GET, targetUrl)
        assertEquals(null, jarB.cookieValueFor(guard, probeReq, "JSESSIONID", 0L))
        assertEquals(null, jarB.cookieValueFor(guard, probeReq, "oa_uid", 0L))
        assertEquals(null, jarB.cookieValueFor(guard, probeReq, "oa_enc", 0L))
        assertEquals(0, jarB.activeIssuedTicketCountForTest())
        flightRegistry.close()
    }

    @Test
    fun compositionExecutesSixTypedReadsAndRejectsWritesWithZeroSends() = runBlocking {
        assertFalse(ChaoxingSessionHostGate.DEFAULT_ENABLED)
        assertEquals(1L, ChaoxingSessionHostGate.PROTOCOL_VERSION)
        assertFalse(ChaoxingSessionHostGate.isRegistrationAllowed(enabled = false, buildType = "debug"))
        assertFalse(ChaoxingSessionHostGate.isRegistrationAllowed(enabled = true, buildType = "release"))
        assertTrue(ChaoxingSessionHostGate.isRegistrationAllowed(enabled = true, buildType = "debug"))
        val disabled = DisabledChaoxingTypedHostPort.courses()
        assertEquals(ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.HOST_DISABLED), disabled)

        val vault = FakeCredentialVault()
        var sentRequests = 0
        val transport = object : SessionHttpTransport {
            override suspend fun execute(request: SessionHttpRequest): SessionTransportOutcome {
                sentRequests += 1
                assertEquals(SessionHttpRequest::class, request::class)
                // Verify materialized Cookie header comes from root materializer, not caller.
                val hasCookie = request.headers.any { it.name == "Cookie" }
                val response = when {
                    request.url.path == "/mycourse/backclazzdata" -> {
                        assertTrue(hasCookie)
                        "{\"result\":1,\"channelList\":[]}"
                    }
                    request.url.path == "/mooc-ans/work/stu-work" -> "<html><body>暂无作业</body></html>"
                    request.url.path == "/exam-ans/exam/phone/examcode" -> "<html><body>暂无考试</body></html>"
                    request.url.path == "/pc/notice/getNoticeList" -> {
                        assertTrue(request.method == SessionHttpMethod.POST)
                        "{\"notices\":{\"list\":[]}}"
                    }
                    request.url.path.startsWith("/pc/notice/") && request.url.path.endsWith("/getNoticeDetail") ->
                        "{\"status\":true,\"msg\":{\"content\":\"<p>正文</p>\"}}"
                    request.url.host == "reserve.chaoxing.com" && request.url.path.startsWith("/front/") ->
                        null // signal bootstrap redirect
                    request.url.path.startsWith("/data/apps/seatengine") -> {
                        """{"success":true,"data":{"seatConfig":{"id":4306,"appType":0},"curReserves":[]}}"""
                    }
                    else -> "{\"result\":0}"
                }
                if (response == null) {
                    return SessionTransportOutcome.Response(
                        SessionHttpResponse(
                            302,
                            listOf(SessionHttpHeader("Location", "https://reserve.chaoxing.com/data/apps/seatengine/index?seatId=4306")),
                            byteArrayOf(),
                        ),
                    )
                }
                val extraHeaders = if (request.url.host == "reserve.chaoxing.com" && request.url.path.startsWith("/front/")) {
                    emptyList()
                } else if (request.url.host == "reserve.chaoxing.com") {
                    listOf(
                        SessionHttpHeader("Set-Cookie", "JSESSIONID=s2; Path=/"),
                        SessionHttpHeader("Set-Cookie", "oa_uid=123456; Domain=.chaoxing.com; Path=/"),
                        SessionHttpHeader("Set-Cookie", "oa_enc=e2; Domain=.chaoxing.com; Path=/"),
                    )
                } else {
                    emptyList()
                }
                return SessionTransportOutcome.Response(SessionHttpResponse(200, extraHeaders, response.encodeToByteArray()))
            }
        }

        // Make front bootstrap directly set session cookies in one response so bootstrap succeeds at hop 0.
        val seededTransport = object : SessionHttpTransport {
            override suspend fun execute(request: SessionHttpRequest): SessionTransportOutcome {
                if (request.url.path.startsWith("/front/apps/seatengine")) {
                    sentRequests += 1
                    return SessionTransportOutcome.Response(
                        SessionHttpResponse(
                            200,
                            listOf(
                                SessionHttpHeader("Set-Cookie", "JSESSIONID=s2; Path=/"),
                                SessionHttpHeader("Set-Cookie", "oa_uid=123456; Domain=.chaoxing.com; Path=/"),
                                SessionHttpHeader("Set-Cookie", "oa_enc=e2; Domain=.chaoxing.com; Path=/"),
                            ),
                            "<html>seat</html>".encodeToByteArray(),
                        ),
                    )
                }
                return transport.execute(request)
            }
        }

        val composition = ChaoxingIsolatedHostComposition(
            ChaoxingIsolatedHostConfig(
                journalStore = InMemoryJournalStore(),
                vault = vault,
                transport = seededTransport,
                legacyProbe = { moe.rinn.mychu.shared.campus.authority.CampusLegacyNamespaceState.FRESH },
                switchPort = FakeOwnerSwitchPort(vault),
                scopedPort = MemoryScopedStorePort(),
                leasePort = InMemoryAuthorityLeaseStore(),
                ids = SequentialCampusIds("cxcomp"),
                nowMs = { 1_700_000_000_000L },
            ),
        )
        assertEquals(CampusAuthorityCode.OK, composition.open())
        assertEquals(CampusAuthorityCode.OK, composition.grantConsent("cx-v1", "h").code)
        assertEquals(CampusAuthorityCode.OK, composition.switchOwner(CampusAuthorityOwner.KMP).code)

        // Install verified account through composition verifier (courses result==1).
        val installed = composition.verifyAndInstallCandidate(
            ChaoxingLoginCandidate(listOf(cookie("_uid", "123456"), cookie("vc3", "vc3-root"))),
        )
        assertIs<ChaoxingVerifyResult.Installed>(installed)

        val courses = composition.courses()
        assertTrue(courses is ChaoxingTypedReadResult.Courses, "courses failed: $courses, snapshot=${composition.snapshot()}")
        assertIs<ChaoxingTypedReadResult.Assignments>(composition.assignments())
        assertIs<ChaoxingTypedReadResult.Exams>(composition.exams())
        assertIs<ChaoxingTypedReadResult.NoticesPage>(composition.noticesPage(null))
        assertIs<ChaoxingTypedReadResult.Failed>(composition.noticesPage("x".repeat(257))).let {
            assertEquals(ChaoxingHostFailureCode.INVALID_ARGUMENT, it.code)
        }
        assertIs<ChaoxingTypedReadResult.NoticeDetail>(composition.noticeDetail("notice_1"))
        assertIs<ChaoxingTypedReadResult.Failed>(composition.noticeDetail("../bad"))

        val seat = composition.librarySeatSummary(ChaoxingLibrarySeatKind.SHORT)
        assertIs<ChaoxingTypedReadResult.LibrarySeatSummary>(seat)
        assertEquals(ChaoxingLibrarySeatKind.SHORT, seat.summary.kind)

        val sentBeforeWrites = sentRequests
        assertEquals(ChaoxingHostFailureCode.WRITE_FORBIDDEN_USE_WEBVIEW, composition.executeWrite())
        assertEquals(
            ChaoxingHostFailureCode.WRITE_FORBIDDEN_USE_WEBVIEW,
            composition.executeWrite(moe.rinn.mychu.shared.chaoxing.transport.ChaoxingOperationId.NOTICES_PAGE)
                .let { (it as ChaoxingTypedReadResult.Failed).code },
        )
        assertEquals(sentBeforeWrites, sentRequests, "executeWrite must send zero network requests")
        composition.close()
    }

    private suspend fun assertFailsWith(block: suspend () -> Unit) {
        var thrown = false
        try {
            block()
        } catch (_: IllegalArgumentException) {
            thrown = true
        }
        assertTrue(thrown, "expected IllegalArgumentException")
    }
}
