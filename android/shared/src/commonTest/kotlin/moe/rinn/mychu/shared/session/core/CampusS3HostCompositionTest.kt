package moe.rinn.mychu.shared.session.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import moe.rinn.mychu.shared.campus.authority.CampusAcademicRoute
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityCode
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityOwner
import moe.rinn.mychu.shared.campus.authority.CampusLegacyNamespaceState
import moe.rinn.mychu.shared.campus.authority.CampusPrivacyState
import moe.rinn.mychu.shared.campus.authority.FakeCredentialVault
import moe.rinn.mychu.shared.campus.authority.FakeOwnerSwitchPort
import moe.rinn.mychu.shared.campus.authority.FakePrivacyPort
import moe.rinn.mychu.shared.campus.authority.InMemoryAuthorityLeaseStore
import moe.rinn.mychu.shared.campus.authority.InMemoryJournalStore
import moe.rinn.mychu.shared.campus.authority.MemoryScopedStorePort
import moe.rinn.mychu.shared.campus.authority.SequentialCampusIds
import moe.rinn.mychu.shared.campus.authority.SyntheticUserDataStore
import moe.rinn.mychu.shared.campus.authority.TEST_ACCOUNT
import moe.rinn.mychu.shared.campus.authority.TEST_CONSENT_HASH
import moe.rinn.mychu.shared.campus.authority.TEST_CONSENT_VERSION
import moe.rinn.mychu.shared.campus.authority.TEST_EPOCH
import moe.rinn.mychu.shared.campus.authority.TEST_ROOT_SECRET
import moe.rinn.mychu.shared.campus.s3.CampusAuthDriver
import moe.rinn.mychu.shared.campus.s3.CampusAuthDriverResult
import moe.rinn.mychu.shared.campus.s3.CampusAuthFixture
import moe.rinn.mychu.shared.campus.s3.CampusAuthHop
import moe.rinn.mychu.shared.campus.s3.CampusAuthMaterializeRequest
import moe.rinn.mychu.shared.campus.s3.CampusAuthProfiles
import moe.rinn.mychu.shared.campus.s3.CampusComposedBindingResult
import moe.rinn.mychu.shared.campus.s3.CampusCourseProfileDto
import moe.rinn.mychu.shared.campus.s3.CampusDartConsumptionResult
import moe.rinn.mychu.shared.campus.s3.CampusDartTypedRequest
import moe.rinn.mychu.shared.campus.s3.CampusGraduateExamsDto
import moe.rinn.mychu.shared.campus.s3.CampusGraduateScheduleDto
import moe.rinn.mychu.shared.campus.s3.CampusIsolatedHostComposition
import moe.rinn.mychu.shared.campus.s3.CampusIsolatedHostConfig
import moe.rinn.mychu.shared.campus.s3.CampusMaterializedScopeResult
import moe.rinn.mychu.shared.campus.s3.CampusOfflineAuthFixturePort
import moe.rinn.mychu.shared.campus.s3.CampusOidcToken
import moe.rinn.mychu.shared.campus.s3.CampusPortalUserDto
import moe.rinn.mychu.shared.campus.s3.CampusRoomisSchedulesDto
import moe.rinn.mychu.shared.campus.s3.CampusServiceAvailability
import moe.rinn.mychu.shared.campus.s3.CampusServiceCatalog
import moe.rinn.mychu.shared.campus.s3.CampusServiceId
import moe.rinn.mychu.shared.campus.s3.CampusServices
import moe.rinn.mychu.shared.campus.s3.CampusTypedHostResult
import moe.rinn.mychu.shared.campus.s3.CampusWebViewCookieSeed
import moe.rinn.mychu.shared.campus.s3.CampusWebViewLeaseRequest
import moe.rinn.mychu.shared.campus.s3.CampusWebViewLeaseResult
import moe.rinn.mychu.shared.campus.s3.CampusWebViewNavigationDecision
import moe.rinn.mychu.shared.campus.s3.CampusWebViewSeedLoad
import moe.rinn.mychu.shared.campus.s3.CampusWebViewSeedPort

class CampusS3HostCompositionTest {
    private fun ok(body: String, headers: List<SessionHttpHeader> = emptyList()): SessionTransportOutcome =
        SessionTransportOutcome.Response(SessionHttpResponse(200, headers, body.encodeToByteArray()))

    private fun status(code: Int, body: String = ""): SessionTransportOutcome =
        SessionTransportOutcome.Response(SessionHttpResponse(code, emptyList(), body.encodeToByteArray()))

    private class SyncTransport(
        var handler: suspend (SessionHttpRequest) -> SessionTransportOutcome,
    ) : SessionHttpTransport {
        private val mutex = Mutex()
        private val recorded = mutableListOf<SessionHttpRequest>()

        override suspend fun execute(request: SessionHttpRequest): SessionTransportOutcome {
            mutex.withLock { recorded += request }
            return handler(request)
        }

        suspend fun snapshot(): List<SessionHttpRequest> = mutex.withLock { recorded.toList() }
    }

    private class HostPortsHarness(
        var clockMs: Long = 1_000_000L,
        val journalStore: InMemoryJournalStore = InMemoryJournalStore(),
        val vault: FakeCredentialVault = FakeCredentialVault(),
        val leaseStore: InMemoryAuthorityLeaseStore = InMemoryAuthorityLeaseStore(),
        val userData: SyntheticUserDataStore = SyntheticUserDataStore(),
        val scopedPort: MemoryScopedStorePort = MemoryScopedStorePort(),
    ) {
        val switchPort = FakeOwnerSwitchPort(vault)
        val privacyPort = FakePrivacyPort(userData)
        val ids = SequentialCampusIds("s3b2")
        val settleCalls = mutableListOf<Long>()
        var onSettle: (suspend (Long) -> Unit)? = null
        val settleMutex = Mutex()
        var transportHandler: suspend (SessionHttpRequest) -> SessionTransportOutcome = {
            SessionTransportOutcome.Response(
                SessionHttpResponse(503, emptyList(), "unconfigured".encodeToByteArray()),
            )
        }
        val transport = SyncTransport { req -> transportHandler(req) }
        var fixtureHandler: suspend (CampusAuthMaterializeRequest) -> CampusAuthFixture? = { null }
        val fixtureCalls = mutableListOf<CampusAuthMaterializeRequest>()
        val fixtureMutex = Mutex()
        val fixturePort = CampusOfflineAuthFixturePort { req ->
            fixtureMutex.withLock { fixtureCalls += req }
            fixtureHandler(req)
        }
        var responseSetCookieParser: (SessionHttpResponse) -> List<SessionSetCookieEvent> = { emptyList() }
        var beforeAuthCommitForTest: (suspend () -> Unit)? = null
        var webViewSeedPort: CampusWebViewSeedPort = object : CampusWebViewSeedPort {
            override suspend fun loadRootIdentitySeed(
                guard: SessionScopeGuard,
                allowedDomains: Set<String>,
            ): CampusWebViewSeedLoad = CampusWebViewSeedLoad.Loaded(
                listOf(CampusWebViewCookieSeed("CASTGC", "root-castgc", "ids.chd.edu.cn", "/", true, true)),
            )
        }

        fun newComposition(): CampusIsolatedHostComposition = CampusIsolatedHostComposition(
            CampusIsolatedHostConfig(
                journalStore = journalStore,
                vault = vault,
                legacyProbe = { CampusLegacyNamespaceState.FRESH },
                switchPort = switchPort,
                privacyPort = privacyPort,
                scopedPort = scopedPort,
                leasePort = leaseStore,
                ids = ids,
                nowMs = { clockMs },
                transport = transport,
                fixturePort = fixturePort,
                webViewSeedPort = webViewSeedPort,
                responseSetCookieParser = { resp -> responseSetCookieParser(resp) },
                postExchangeSettle = { ms ->
                    settleMutex.withLock { settleCalls += ms }
                    onSettle?.invoke(ms)
                },
                beforeAuthCommitForTest = beforeAuthCommitForTest,
            ),
        )

        suspend fun openAdmittedKmp(
            accountKey: String = TEST_ACCOUNT,
            identityEpoch: String = TEST_EPOCH,
        ): CampusIsolatedHostComposition {
            userData.seed(accountKey)
            val comp = newComposition()
            assertEquals(CampusAuthorityCode.OK, comp.open().code)
            assertEquals(CampusAuthorityCode.OK, comp.grantConsent(TEST_CONSENT_VERSION, TEST_CONSENT_HASH).code)
            assertTrue(comp.switchOwner(CampusAuthorityOwner.KMP).ok)
            assertTrue(comp.installAccount(accountKey, identityEpoch, TEST_ROOT_SECRET).ok)
            return comp
        }

        suspend fun recordedFixtures(): List<CampusAuthMaterializeRequest> =
            fixtureMutex.withLock { fixtureCalls.toList() }

        suspend fun recordedSettles(): List<Long> = settleMutex.withLock { settleCalls.toList() }
    }

    private fun casFixture(
        serviceId: CampusServiceId,
        terminalPath: String,
        cookieName: String,
        cookieValue: String,
        scopeKey: String = "/",
        startUrlOverride: SessionUrl? = null,
        cookiePath: String = if (scopeKey == "/") "/" else scopeKey,
    ): CampusAuthFixture.Cas {
        val desc = CampusServiceCatalog.descriptor(serviceId)!!
        val profile = CampusAuthProfiles.cas(desc)!!
        val start = startUrlOverride ?: profile.startUrl
        val idsHop = sessionTestUrl("https://ids.chd.edu.cn/authserver/login")
        val terminal = sessionTestUrl("https://${desc.hosts.first()}$terminalPath")
        return CampusAuthFixture.Cas(
            startUrl = start,
            hops = listOf(CampusAuthHop(start, idsHop), CampusAuthHop(idsHop, terminal)),
            terminalUrl = terminal,
            terminalCookies = listOf(
                SessionSetCookieEvent(
                    identity = SessionCookieIdentity(desc.hosts.first(), true, cookiePath, cookieName),
                    value = cookieValue,
                    secure = true,
                ),
            ),
        )
    }

    private fun roomisOidcFixture(
        identityToken: String = "id-token-1",
        convertedToken: String = "svc-token-1",
        state: String = "state-1",
        returnedState: String = state,
        code: String = "auth-code-1",
        expiresInSeconds: Long = 3_600L,
        conversionUrl: SessionUrl? = null,
        clientId: String? = null,
    ): CampusAuthFixture.Oidc {
        val desc = CampusServiceCatalog.descriptor(CampusServices.roomisSchedule)!!
        val profile = CampusAuthProfiles.oidc(desc)!!
        return CampusAuthFixture.Oidc(
            authorizationUrl = profile.authorizationUrl,
            callbackUrl = profile.callbackUrl,
            returnedState = returnedState,
            expectedState = state,
            authorizationCode = code,
            tokenUrl = profile.tokenUrl,
            conversionUrl = conversionUrl ?: profile.conversionUrl,
            clientId = clientId ?: profile.clientId,
            token = CampusOidcToken(identityToken, "Bearer", expiresInSeconds),
            convertedToken = CampusOidcToken(convertedToken, "Bearer", expiresInSeconds),
        )
    }

    private fun headerValue(request: SessionHttpRequest, name: String): String? =
        request.headers.firstOrNull { it.name.equals(name, ignoreCase = true) }?.value

    // ------------------------------------------------------------------
    // 1. Single isolated host composition & real task drain
    // ------------------------------------------------------------------

    @Test
    fun singleCompositionDrainsDelayedRequestAndReleasesLeaseOnlyAfterDrain() = runBlocking {
        val harness = HostPortsHarness()
        val comp = harness.openAdmittedKmp()
        harness.fixtureHandler = { req ->
            casFixture(req.serviceId, "/api/profile", "sessionid", "sid-1")
        }
        val binding = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("engine-drain", CampusServices.courseOnline),
        ).binding

        // Scoped store works through the single composition boundary.
        assertEquals(CampusAuthorityCode.OK, comp.scopedPut(binding, "k1", "v1").code)
        assertEquals("v1", comp.scopedGet(binding, "k1").value)

        val entered = CompletableDeferred<Unit>()
        val cleanupGate = CompletableDeferred<Unit>()
        harness.transportHandler = {
            try {
                entered.complete(Unit)
                delay(60_000L)
                ok("{\"name\":\"late\"}")
            } finally {
                withContext(NonCancellable) { cleanupGate.await() }
            }
        }
        val reqJob = async(Dispatchers.Default) {
            comp.executeRead(binding, "course-online.profile")
        }
        withTimeout(3_000L) { entered.await() }
        assertEquals(1, comp.governorSnapshotForTest(binding).businessActive)

        val detachResult = comp.detachEngine("engine-drain", drainTimeoutMs = 100L)
        assertFalse(detachResult.drained)
        val reqOutcome = withTimeout(3_000L) { reqJob.await() }
        assertIs<CampusTypedHostResult.Failed>(reqOutcome)
        assertEquals(SessionRequestFailureReason.GUARD_NOT_CURRENT, reqOutcome.reason)
        assertEquals(1, comp.governorSnapshotForTest(binding).businessActive)

        val reopenTooEarly = comp.openStandaloneBinding("engine-too-early", CampusServices.courseOnline)
        assertIs<CampusComposedBindingResult.Rejected>(reopenTooEarly)
        assertEquals("AUTH_FLIGHT_DRAIN_PENDING", reopenTooEarly.code)

        cleanupGate.complete(Unit)
        assertTrue(withTimeout(3_000L) { comp.awaitDrained(timeoutMs = 2_000L) })
        assertEquals(0, comp.governorSnapshotForTest(binding).businessActive)

        // Now close with another delayed request to prove OS lease stays held until drained.
        val binding2 = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("engine-close-drain", CampusServices.courseOnline),
        ).binding
        val entered2 = CompletableDeferred<Unit>()
        val cleanupGate2 = CompletableDeferred<Unit>()
        harness.transportHandler = {
            try {
                entered2.complete(Unit)
                delay(60_000L)
                ok("{\"name\":\"late2\"}")
            } finally {
                withContext(NonCancellable) { cleanupGate2.await() }
            }
        }
        val reqJob2 = async(Dispatchers.Default) {
            comp.executeRead(binding2, "course-online.profile")
        }
        withTimeout(3_000L) { entered2.await() }
        assertFalse(comp.close(drainTimeoutMs = 100L))
        // S1 exclusive lease must NOT have been released while old task is still draining.
        val rival = harness.newComposition()
        assertEquals(CampusAuthorityCode.AUTHORITY_LEASE_HELD, rival.open().code)

        cleanupGate2.complete(Unit)
        withTimeout(3_000L) { reqJob2.await() }
        assertTrue(withTimeout(3_000L) { comp.close(drainTimeoutMs = 2_000L) })
        // After real drain and close, lease is released and a successor can open.
        val successor = harness.newComposition()
        assertEquals(CampusAuthorityCode.OK, successor.open().code)
        assertTrue(successor.close())
    }

    // ------------------------------------------------------------------
    // 2. Unified lifecycle linearization and state cleanup
    // ------------------------------------------------------------------

    @Test
    fun lifecycleTransitionsLinearizeAndClearStaleCredentialsAndBindings() = runBlocking {
        val harness = HostPortsHarness()
        val comp = harness.openAdmittedKmp(accountKey = "acct-a", identityEpoch = "epoch-a")
        harness.fixtureHandler = { req ->
            when (req.serviceId) {
                CampusServices.courseOnline -> casFixture(req.serviceId, "/api/profile", "sessionid", "sid-a")
                CampusServices.roomisSchedule -> roomisOidcFixture(convertedToken = "tok-a")
                else -> null
            }
        }
        harness.transportHandler = { req ->
            when (req.serviceId) {
                "course-online" -> ok("{\"name\":\"user-a\"}")
                "roomis-schedule" -> ok("[]")
                else -> status(404)
            }
        }
        val courseA = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-course-a", CampusServices.courseOnline),
        ).binding
        val roomisA = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-roomis-a", CampusServices.roomisSchedule),
        ).binding
        val hallA = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-hall-a", CampusServices.serviceHall),
        ).binding
        val webA = assertIs<CampusWebViewLeaseResult.Granted>(
            comp.acquireWebViewLease(
                hallA,
                CampusWebViewLeaseRequest(CampusServices.serviceHall, hallA.engineBindingId, 60_000L),
            ),
        )
        assertIs<CampusTypedHostResult.Success<CampusCourseProfileDto>>(
            comp.executeRead(courseA, "course-online.profile"),
        )
        assertIs<CampusTypedHostResult.Success<CampusRoomisSchedulesDto>>(
            comp.executeRead(roomisA, "roomis-schedule.self"),
        )
        assertEquals(CampusAuthorityCode.OK, comp.scopedPut(courseA, "cache-key", "cache-a").code)
        assertEquals(1, comp.tokenCountForTest())
        assertEquals(1, comp.webViewLeaseCountForTest())

        // Account switch clears old cookies, tokens, WebView leases, bindings, and scoped cache.
        harness.userData.seed("acct-b")
        assertTrue(comp.installAccount("acct-b", "epoch-b", "root-b").ok)
        assertEquals(0, comp.tokenCountForTest())
        assertEquals(0, comp.activeBindingCountForTest())
        assertEquals(0, comp.webViewLeaseCountForTest())
        assertNull(comp.cookieHeaderForTest(courseA, sessionTestUrl("https://course-online.chd.edu.cn/api/profile")))
        assertEquals(CampusAuthorityCode.STALE_FENCE, comp.scopedGet(courseA, "cache-key").code)
        assertIs<CampusTypedHostResult.Failed>(comp.executeRead(courseA, "course-online.profile"))
        assertEquals(
            CampusWebViewNavigationDecision.LEASE_INACTIVE,
            comp.navigateWebView(webA.grant.handle, sessionTestUrl("https://service.chd.edu.cn/")),
        )

        // Root refresh revokes bindings/tokens while advancing accountRevision.
        val roomisB = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-roomis-b", CampusServices.roomisSchedule),
        ).binding
        assertIs<CampusTypedHostResult.Success<CampusRoomisSchedulesDto>>(
            comp.executeRead(roomisB, "roomis-schedule.self"),
        )
        assertEquals(1, comp.tokenCountForTest())
        assertTrue(comp.applyRootRefresh(roomisB.guard.accountRevision, "root-b-rev2").ok)
        assertEquals(0, comp.tokenCountForTest())
        assertEquals(0, comp.activeBindingCountForTest())
        assertEquals(2L, comp.snapshot().accountRevision)

        // advanceCacheGeneration & setAcademicRoute invalidate old bindings.
        val bindingCache = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-cache", CampusServices.courseOnline),
        ).binding
        assertTrue(comp.advanceCacheGeneration().ok)
        assertEquals(0, comp.activeBindingCountForTest())
        assertIs<CampusTypedHostResult.Failed>(comp.executeRead(bindingCache, "course-online.profile"))

        val bindingRoute = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-route", CampusServices.graduateAcademicAffairs),
        ).binding
        assertTrue(
            comp.requestAcademicRoute(
                CampusAcademicRoute.T1_READ_ONLY,
                protocolVerified = true,
                identityVerified = true,
            ).ok,
        )
        assertEquals(0, comp.activeBindingCountForTest())
        assertIs<CampusTypedHostResult.Failed>(comp.executeRead(bindingRoute, "graduate-academic.schedule"))

        // Privacy withdrawal cancels in-flight read as PRIVACY_BLOCKED and clears runtime tokens/cookies
        // while retaining persistent vault root credentials and account record (local gate only).
        val bindingPriv = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-priv", CampusServices.courseOnline),
        ).binding
        val inFlightEntered = CompletableDeferred<Unit>()
        harness.transportHandler = {
            inFlightEntered.complete(Unit)
            delay(60_000L)
            ok("{\"name\":\"must-not-return\"}")
        }
        val inFlight = async(Dispatchers.Default) {
            comp.executeRead(bindingPriv, "course-online.profile")
        }
        withTimeout(3_000L) { inFlightEntered.await() }
        val beforePrivSends = harness.transport.snapshot().size
        assertTrue(comp.beginPrivacyWithdrawal().ok)
        val cancelledOutcome = withTimeout(3_000L) { inFlight.await() }
        assertIs<CampusTypedHostResult.Failed>(cancelledOutcome)
        assertEquals(SessionRequestFailureReason.PRIVACY_BLOCKED, cancelledOutcome.reason)
        assertEquals(0, comp.tokenCountForTest())
        assertEquals(1, harness.vault.records.size)
        assertEquals("acct-b", comp.snapshot().accountKey)
        assertEquals(CampusPrivacyState.RE_CONSENT_REQUIRED, comp.snapshot().privacyState)
        assertIs<CampusTypedHostResult.Failed>(comp.executeRead(bindingPriv, "course-online.profile"))
        assertEquals(beforePrivSends, harness.transport.snapshot().size)

        // Re-consent + switchOwner(DART) withdraws KMP admission.
        assertEquals(CampusAuthorityCode.OK, comp.grantConsent(TEST_CONSENT_VERSION, TEST_CONSENT_HASH).code)
        assertTrue(comp.installAccount("acct-c", "epoch-c", "root-c").ok)
        val bindingDart = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-dart", CampusServices.courseOnline),
        ).binding
        assertTrue(comp.switchOwner(CampusAuthorityOwner.DART).ok)
        assertEquals(CampusAuthorityOwner.DART, comp.snapshot().owner)
        assertEquals(0, comp.activeBindingCountForTest())
        assertIs<CampusTypedHostResult.Failed>(comp.executeRead(bindingDart, "course-online.profile"))
        assertTrue(comp.close())
    }

    // ------------------------------------------------------------------
    // 3. course-online CAS Cookie + x-session-id & bounded recovery
    // ------------------------------------------------------------------

    @Test
    fun courseOnlineMaterializesCookiesDerivedHeaderAndBoundedRecovery() = runBlocking {
        val harness = HostPortsHarness()
        val comp = harness.openAdmittedKmp()
        var seq = 0
        var provideRecovery = true
        var always401 = false
        harness.fixtureHandler = { req ->
            when (req.reason.name) {
                "INITIAL" -> casFixture(req.serviceId, "/api/profile", "session_id", "fb-v1")
                "RECOVERY" -> {
                    if (!provideRecovery) null
                    else {
                        seq += 1
                        casFixture(req.serviceId, "/api/profile", "sessionid", "v${seq + 1}")
                    }
                }
                else -> null
            }
        }
        var call = 0
        harness.transportHandler = { req ->
            call += 1
            when {
                always401 -> status(401, "expired")
                call == 1 -> status(401, "expired")
                call == 3 -> ok("<html><form id=\"loginform\">请登录</form></html>")
                else -> ok("{\"name\":\"student\",\"token\":\"leak-me\"}")
            }
        }
        val binding = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-course", CampusServices.courseOnline),
        ).binding

        // 1) Initial uses fallback session_id -> 401 -> bounded recovery -> sessionid=v2.
        val first = comp.executeRead(binding, "course-online.profile")
        assertIs<CampusTypedHostResult.Success<CampusCourseProfileDto>>(first)
        assertEquals(2, first.attempts)
        assertEquals("student", first.value.displayName)
        assertFalse(first.value.toString().contains("leak-me"))
        val reqs1 = harness.transport.snapshot()
        assertEquals("session_id=fb-v1", headerValue(reqs1[0], "Cookie"))
        assertEquals("fb-v1", headerValue(reqs1[0], "x-session-id"))
        assertEquals("sessionid=v2", headerValue(reqs1[1], "Cookie"))
        assertEquals("v2", headerValue(reqs1[1], "x-session-id"))

        // 2) Login HTML (HTTP 200) triggers bounded recovery -> v3.
        val second = comp.executeRead(binding, "course-online.profile")
        assertIs<CampusTypedHostResult.Success<CampusCourseProfileDto>>(second)
        assertEquals(2, second.attempts)
        assertEquals("sessionid=v3", headerValue(harness.transport.snapshot()[3], "Cookie"))

        // 3) No recovery fixture -> stops at attempts=1 (zero blind stale retry).
        provideRecovery = false
        always401 = true
        val beforeNoFixture = harness.transport.snapshot().size
        val noRecovery = comp.executeRead(binding, "course-online.profile")
        assertIs<CampusTypedHostResult.Failed>(noRecovery)
        assertEquals(SessionRequestFailureReason.AUTHENTICATION_REQUIRED, noRecovery.reason)
        assertEquals(1, noRecovery.attempts)
        assertEquals(beforeNoFixture + 1, harness.transport.snapshot().size)

        // 4) Recovery succeeds but server keeps returning 401 -> strictly bounded at attempts=2.
        provideRecovery = true
        val beforeAlways401 = harness.transport.snapshot().size
        val bounded = comp.executeRead(binding, "course-online.profile")
        assertIs<CampusTypedHostResult.Failed>(bounded)
        assertEquals(SessionRequestFailureReason.AUTHENTICATION_REQUIRED, bounded.reason)
        assertEquals(2, bounded.attempts)
        assertEquals(beforeAlways401 + 2, harness.transport.snapshot().size)

        // 5) POST fixture-only and unregistered writes send nothing.
        val beforeBlocked = harness.transport.snapshot().size
        assertIs<CampusTypedHostResult.Unavailable>(comp.executeRead(binding, "course-online.my-courses"))
        val writeRes = comp.executeWrite(binding, "course-online.my-courses")
        assertIs<CampusTypedHostResult.InvalidOperation>(writeRes)
        assertEquals("UNREGISTERED_WRITE", writeRes.reason)
        assertEquals(beforeBlocked, harness.transport.snapshot().size)
        assertTrue(comp.close())
    }

    @Test
    fun courseOnlineConcurrentRecoveryCoalescesUnderBusinessSlotPressure() = runBlocking {
        val harness = HostPortsHarness()
        val comp = harness.openAdmittedKmp()
        var recoveryFixtures = 0
        val recoveryEntered = CompletableDeferred<Unit>()
        val recoveryGate = CompletableDeferred<Unit>()
        harness.fixtureHandler = { req ->
            if (req.reason.name == "INITIAL") {
                casFixture(req.serviceId, "/api/profile", "sessionid", "v1")
            } else {
                recoveryFixtures += 1
                recoveryEntered.complete(Unit)
                recoveryGate.await()
                casFixture(req.serviceId, "/api/profile", "sessionid", "v2")
            }
        }
        harness.transportHandler = { req ->
            val cookie = headerValue(req, "Cookie")
            if (cookie == "sessionid=v2") ok("{\"name\":\"recovered\"}") else status(401, "expired")
        }
        val b1 = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-sat-1", CampusServices.courseOnline),
        ).binding
        val b2 = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-sat-2", CampusServices.courseOnline),
        ).binding
        val b3 = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-sat-3", CampusServices.courseOnline),
        ).binding
        val b4 = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-sat-4", CampusServices.courseOnline),
        ).binding

        val r1 = async(Dispatchers.Default) { comp.executeRead(b1, "course-online.profile") }
        val r2 = async(Dispatchers.Default) { comp.executeRead(b2, "course-online.profile") }
        val r3 = async(Dispatchers.Default) { comp.executeRead(b3, "course-online.profile") }
        val r4 = async(Dispatchers.Default) { comp.executeRead(b4, "course-online.profile") }
        withTimeout(5_000L) { recoveryEntered.await() }
        delay(80L)
        recoveryGate.complete(Unit)
        val results = withTimeout(5_000L) { listOf(r1, r2, r3, r4).awaitAll() }
        for (res in results) {
            assertIs<CampusTypedHostResult.Success<CampusCourseProfileDto>>(res)
            assertEquals("recovered", res.value.displayName)
        }
        assertEquals(1, recoveryFixtures)
        assertTrue(comp.close())
    }

    // ------------------------------------------------------------------
    // 4. information-portal path scope isolation (/ vs /qljfwapp/)
    // ------------------------------------------------------------------

    @Test
    fun informationPortalIsolatesRootAndQljfwappScopesAndTombstonesOnlyInvalidatedScope() = runBlocking {
        val harness = HostPortsHarness()
        val comp = harness.openAdmittedKmp()
        assertEquals(CampusAuthorityCode.OK, comp.registerEngine("e-portal").code)

        // Reject unapproved scope key.
        assertIs<CampusComposedBindingResult.Rejected>(
            comp.openBinding("e-portal", CampusServices.informationPortal, "/evil"),
        )
        val rootBinding = assertIs<CampusComposedBindingResult.Bound>(
            comp.openBinding("e-portal", CampusServices.informationPortal, "/"),
        ).binding
        val appBinding = assertIs<CampusComposedBindingResult.Bound>(
            comp.openBinding("e-portal", CampusServices.informationPortal, "/qljfwapp/"),
        ).binding

        harness.fixtureHandler = { req ->
            if (req.scopeKey == "/qljfwapp/") {
                casFixture(
                    serviceId = CampusServices.informationPortal,
                    terminalPath = "/qljfwapp/index.html",
                    cookieName = "qlj_sid",
                    cookieValue = "qlj-1",
                    scopeKey = "/qljfwapp/",
                    startUrlOverride = sessionTestUrl("https://portal.chd.edu.cn/qljfwapp/index.html"),
                    cookiePath = "/qljfwapp/",
                )
            } else {
                casFixture(
                    serviceId = CampusServices.informationPortal,
                    terminalPath = "/getLoginUser",
                    cookieName = "portal_sid",
                    cookieValue = "root-1",
                    scopeKey = "/",
                )
            }
        }
        harness.transportHandler = { ok("{\"name\":\"portal-user\"}") }

        // Exact-exchange materialization for /qljfwapp/ rejects mismatched start URL.
        val badExact = CampusAuthDriver().drive(
            CampusServiceCatalog.descriptor(CampusServices.informationPortal)!!,
            casFixture(
                CampusServices.informationPortal,
                "/qljfwapp/index.html",
                "qlj_sid",
                "qlj-1",
                scopeKey = "/qljfwapp/",
                startUrlOverride = sessionTestUrl("https://portal.chd.edu.cn/login"),
                cookiePath = "/qljfwapp/",
            ),
            scopeKey = "/qljfwapp/",
        )
        assertIs<CampusAuthDriverResult.Rejected>(badExact)

        // Materialize /qljfwapp/ scope & read / scope.
        assertIs<CampusMaterializedScopeResult.Ready>(
            comp.materializeScope(appBinding, sessionTestUrl("https://portal.chd.edu.cn/qljfwapp/index.html")),
        )
        assertIs<CampusTypedHostResult.Success<CampusPortalUserDto>>(
            comp.executeRead(rootBinding, "information-portal.current-user"),
        )
        assertEquals(
            "portal_sid=root-1",
            comp.cookieHeaderForTest(rootBinding, sessionTestUrl("https://portal.chd.edu.cn/getLoginUser")),
        )
        assertEquals(
            "qlj_sid=qlj-1",
            comp.cookieHeaderForTest(appBinding, sessionTestUrl("https://portal.chd.edu.cn/qljfwapp/index.html")),
        )
        // Root binding never sees /qljfwapp/ cookies.
        assertEquals(
            "portal_sid=root-1",
            comp.cookieHeaderForTest(rootBinding, sessionTestUrl("https://portal.chd.edu.cn/qljfwapp/index.html")),
        )
        // Wrong scope binding rejected before network.
        val beforeMismatch = harness.transport.snapshot().size
        val mismatch = comp.executeRead(appBinding, "information-portal.current-user")
        assertIs<CampusTypedHostResult.InvalidOperation>(mismatch)
        assertEquals("scope_mismatch", mismatch.reason)
        assertEquals(beforeMismatch, harness.transport.snapshot().size)

        // Invalidating /qljfwapp/ tombstones its cookie while keeping / cookie and binding usable.
        assertTrue(comp.invalidateService(CampusServices.informationPortal, "/qljfwapp/").ok)
        assertNull(
            comp.cookieHeaderForTest(appBinding, sessionTestUrl("https://portal.chd.edu.cn/qljfwapp/index.html")),
        )
        assertEquals(
            "portal_sid=root-1",
            comp.cookieHeaderForTest(rootBinding, sessionTestUrl("https://portal.chd.edu.cn/getLoginUser")),
        )
        assertIs<CampusTypedHostResult.Success<CampusPortalUserDto>>(
            comp.executeRead(rootBinding, "information-portal.current-user"),
        )
        assertTrue(comp.close())
    }

    // ------------------------------------------------------------------
    // 5. roomis-schedule OIDC conversion, 30m refresh & provider isolation
    // ------------------------------------------------------------------

    @Test
    fun roomisScheduleEnforcesOidcConversionRefreshAndProviderIsolation() = runBlocking {
        val desc = CampusServiceCatalog.descriptor(CampusServices.roomisSchedule)!!
        val driver = CampusAuthDriver(nowMs = { 10_000L })
        assertIs<CampusAuthDriverResult.Rejected>(
            driver.drive(desc, roomisOidcFixture(conversionUrl = sessionTestUrl("https://evil.chd.edu.cn/identity/tokens"))),
        )
        assertIs<CampusAuthDriverResult.Rejected>(
            driver.drive(desc, roomisOidcFixture(identityToken = "same", convertedToken = "same")),
        )
        assertIs<CampusAuthDriverResult.Rejected>(
            driver.drive(desc, roomisOidcFixture(returnedState = "wrong")),
        )
        assertIs<CampusAuthDriverResult.Rejected>(
            driver.drive(desc, roomisOidcFixture(clientId = "wrong-client")),
        )
        assertIs<CampusAuthDriverResult.Rejected>(
            driver.drive(desc, roomisOidcFixture(code = "")),
        )
        assertIs<CampusAuthDriverResult.Rejected>(
            driver.drive(desc, roomisOidcFixture(expiresInSeconds = 0L)),
        )

        val harness = HostPortsHarness(clockMs = 1_000_000L)
        val comp = harness.openAdmittedKmp()
        var version = 0
        harness.fixtureHandler = {
            version += 1
            roomisOidcFixture(identityToken = "id-$version", convertedToken = "converted-$version")
        }
        var should401 = false
        harness.transportHandler = {
            if (should401) {
                should401 = false
                status(401, "expired")
            } else {
                ok("[{\"id\":1}]")
            }
        }
        val binding = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-roomis", CampusServices.roomisSchedule, ttlMs = 2L * 60L * 60L * 1_000L),
        ).binding

        // Initial read uses converted Bearer token and zero Cookie header.
        val first = comp.executeRead(binding, "roomis-schedule.self")
        assertIs<CampusTypedHostResult.Success<CampusRoomisSchedulesDto>>(first)
        assertEquals(1, first.value.scheduleCount)
        val req1 = harness.transport.snapshot()[0]
        assertEquals("Bearer converted-1", headerValue(req1, "Authorization"))
        assertNull(headerValue(req1, "Cookie"))

        // Advance clock past 30m refresh threshold -> proactively re-materializes token #2.
        harness.clockMs += 31L * 60L * 1_000L
        val refreshed = comp.executeRead(binding, "roomis-schedule.self")
        assertIs<CampusTypedHostResult.Success<CampusRoomisSchedulesDto>>(refreshed)
        assertEquals("Bearer converted-2", headerValue(harness.transport.snapshot()[1], "Authorization"))

        // 401 triggers bounded recovery -> token #3.
        should401 = true
        val recovered = comp.executeRead(binding, "roomis-schedule.self")
        assertIs<CampusTypedHostResult.Success<CampusRoomisSchedulesDto>>(recovered)
        assertEquals(2, recovered.attempts)
        assertEquals("Bearer converted-3", headerValue(harness.transport.snapshot()[3], "Authorization"))

        // Non-campus provider guard is rejected with zero network sends.
        val beforeForeign = harness.transport.snapshot().size
        val foreignGuard = sessionTestGuard(
            providerId = sessionTestProvider("chaoxing"),
            serviceId = "roomis-schedule",
            scopeKey = "/",
        )
        val foreignResult = comp.injectNonCampusGuardTest(foreignGuard, "roomis-schedule.self")
        assertIs<CampusTypedHostResult.InvalidOperation>(foreignResult)
        assertEquals("provider_mismatch", foreignResult.reason)
        assertEquals(beforeForeign, harness.transport.snapshot().size)
        assertTrue(comp.close())
    }

    // ------------------------------------------------------------------
    // 6. graduate-academic-affairs /py scope, serial, Connection: close & 1.2s settle
    // ------------------------------------------------------------------

    @Test
    fun graduateAcademicAffairsEnforcesPyScopeSerialCloseAndSettle() = runBlocking {
        val harness = HostPortsHarness()
        val comp = harness.openAdmittedKmp()
        assertIs<CampusComposedBindingResult.Rejected>(
            comp.openStandaloneBinding("e-grad-bad", CampusServices.graduateAcademicAffairs, "/"),
        )
        var gradSeq = 0
        harness.fixtureHandler = { req ->
            if (req.serviceId == CampusServices.graduateAcademicAffairs) {
                gradSeq += 1
                casFixture(req.serviceId, "/py/page/student/grkcb.htm", "JSESSIONID", "grad-$gradSeq", "/py")
            } else {
                casFixture(req.serviceId, "/api/profile", "sessionid", "course-1")
            }
        }
        val gradBinding = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-grad", CampusServices.graduateAcademicAffairs),
        ).binding
        val courseBinding = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-course-parallel", CampusServices.courseOnline),
        ).binding

        val counterMutex = Mutex()
        var gradActive = 0
        var gradMaxConcurrent = 0
        val gradFirstEntered = CompletableDeferred<Unit>()
        val gradRelease = CompletableDeferred<Unit>()
        var gradRequests = 0
        var return401Once = false
        harness.transportHandler = { req ->
            if (req.serviceId == "graduate-academic-affairs") {
                val count = counterMutex.withLock {
                    gradRequests += 1
                    gradActive += 1
                    if (gradActive > gradMaxConcurrent) gradMaxConcurrent = gradActive
                    gradRequests
                }
                try {
                    if (count == 1) {
                        gradFirstEntered.complete(Unit)
                        gradRelease.await()
                    }
                    if (return401Once && count >= 3) {
                        return401Once = false
                        status(401, "expired")
                    } else if (req.url.path.endsWith("grksap.htm")) {
                        ok("{\"term\":\"2026-1\",\"exams\":[]}")
                    } else {
                        ok("{\"term\":\"2026-1\",\"courses\":[]}")
                    }
                } finally {
                    counterMutex.withLock { gradActive -= 1 }
                }
            } else {
                ok("{\"name\":\"parallel-ok\"}")
            }
        }

        val g1 = async(Dispatchers.Default) { comp.executeRead(gradBinding, "graduate-academic.schedule") }
        val g2 = async(Dispatchers.Default) { comp.executeRead(gradBinding, "graduate-academic.exams") }
        withTimeout(3_000L) { gradFirstEntered.await() }
        // Course-online read must proceed while graduate serial lock is held.
        assertIs<CampusTypedHostResult.Success<CampusCourseProfileDto>>(
            withTimeout(3_000L) { comp.executeRead(courseBinding, "course-online.profile") },
        )
        gradRelease.complete(Unit)
        assertIs<CampusTypedHostResult.Success<CampusGraduateScheduleDto>>(g1.await())
        assertIs<CampusTypedHostResult.Success<CampusGraduateExamsDto>>(g2.await())
        assertEquals(1, gradMaxConcurrent)
        assertEquals(1, gradSeq)
        val initialSettles = harness.recordedSettles()
        assertTrue(initialSettles.isNotEmpty() && initialSettles.all { it == 1_200L })
        val gradReqs = harness.transport.snapshot().filter { it.serviceId == "graduate-academic-affairs" }
        assertTrue(gradReqs.all { headerValue(it, "Connection") == "close" })
        assertTrue(gradReqs.all { headerValue(it, "Cookie") == "JSESSIONID=grad-1" })

        // 401 recovery settles again (1_200L) and rebuilds with Connection: close.
        return401Once = true
        val recovered = comp.executeRead(gradBinding, "graduate-academic.schedule")
        assertIs<CampusTypedHostResult.Success<CampusGraduateScheduleDto>>(recovered)
        assertEquals(2, recovered.attempts)
        assertEquals(2, gradSeq)
        assertEquals(initialSettles.size + 1, harness.recordedSettles().size)
        assertEquals(1_200L, harness.recordedSettles().last())
        val latestGradReq = harness.transport.snapshot().last { it.serviceId == "graduate-academic-affairs" }
        assertEquals("close", headerValue(latestGradReq, "Connection"))
        assertEquals("JSESSIONID=grad-2", headerValue(latestGradReq, "Cookie"))

        // Revocation during 1.2s settle fails closed with zero send.
        val beforeSettleRevoke = harness.transport.snapshot().size
        val settleEntered = CompletableDeferred<Unit>()
        val settleGate = CompletableDeferred<Unit>()
        harness.onSettle = {
            settleEntered.complete(Unit)
            settleGate.await()
        }
        val gradBinding2 = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-grad-settle-cancel", CampusServices.graduateAcademicAffairs),
        ).binding
        assertTrue(comp.invalidateService(CampusServices.graduateAcademicAffairs, "/py").ok)
        val gradBinding3 = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-grad-settle-cancel-2", CampusServices.graduateAcademicAffairs),
        ).binding
        val pendingSettle = async(Dispatchers.Default) {
            comp.executeRead(gradBinding3, "graduate-academic.schedule")
        }
        withTimeout(3_000L) { settleEntered.await() }
        comp.revokeBinding(gradBinding3, drainTimeoutMs = 100L)
        settleGate.complete(Unit)
        val settleFailed = withTimeout(3_000L) { pendingSettle.await() }
        assertIs<CampusTypedHostResult.Failed>(settleFailed)
        assertEquals(SessionRequestFailureReason.GUARD_NOT_CURRENT, settleFailed.reason)
        assertEquals(beforeSettleRevoke, harness.transport.snapshot().size)
        assertNotNull(gradBinding2)
        assertTrue(comp.close())
    }

    // ------------------------------------------------------------------
    // 7. Service matrix, default-off Dart adapter & admission guardrails
    // ------------------------------------------------------------------

    @Test
    fun serviceMatrixAndDefaultOffDartAdapterPreserveAdmissionBounds() = runBlocking {
        val matrix = CampusServiceCatalog.availabilityMatrix()
        assertEquals(18, matrix.size)
        assertEquals(4, matrix.count { it.availability == CampusServiceAvailability.OFFLINE_TYPED_IMPLEMENTED })
        assertEquals(3, matrix.count { it.availability == CampusServiceAvailability.OFFLINE_WEBVIEW_IMPLEMENTED })
        assertEquals(1, matrix.count { it.availability == CampusServiceAvailability.HOST_ROOT_IDENTITY_ONLY })
        assertEquals(10, matrix.count { it.availability == CampusServiceAvailability.UNAVAILABLE })
        val allOps = CampusServiceCatalog.all.flatMap { it.operations }
        assertEquals(6, allOps.count { !it.fixtureOnly })
        assertEquals(2, allOps.count { it.fixtureOnly })
        val targets = CampusServiceCatalog.networkTargets()
        assertTrue(targets.all { it.scheme == "https" && !it.host.endsWith("chaoxing.com") })

        val harness = HostPortsHarness()
        val comp = harness.openAdmittedKmp()
        harness.fixtureHandler = { req -> casFixture(req.serviceId, "/api/profile", "sessionid", "sid-d") }
        harness.transportHandler = { ok("{\"name\":\"dart-safe\",\"token\":\"hidden\"}") }
        val binding = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-dart-check", CampusServices.courseOnline),
        ).binding

        val defaultOff = comp.createDartAdapter(bindingProvider = { binding })
        assertIs<CampusDartConsumptionResult.Disabled>(
            defaultOff.execute(CampusDartTypedRequest("course-online.profile")),
        )
        assertEquals(0, harness.transport.snapshot().size)
        assertEquals(0, harness.recordedFixtures().size)

        val enabled = comp.createDartAdapter(enabled = true, bindingProvider = { binding })
        val okRes = enabled.execute(CampusDartTypedRequest("course-online.profile"))
        assertIs<CampusDartConsumptionResult.Success>(okRes)
        assertFalse(okRes.toString().contains("hidden"))
        assertIs<CampusDartConsumptionResult.Unavailable>(
            enabled.execute(CampusDartTypedRequest("campus-app.home-apps")),
        )
        assertIs<CampusDartConsumptionResult.Invalid>(
            enabled.execute(CampusDartTypedRequest("course-online.profile", mapOf("url" to "https://evil"))),
        )
        assertTrue(comp.close())
    }

    // ------------------------------------------------------------------
    // 8. S3-B2-P1-01: Per-request immutable recovery version context
    // ------------------------------------------------------------------

    @Test
    fun sameBindingConcurrentReadsIsolateRecoveryVersionAndReuseCompletedRecovery() = runBlocking {
        val harness = HostPortsHarness()
        val comp = harness.openAdmittedKmp()
        var versionSeq = 1
        val recoveryMutex = Mutex()
        var recoveryFixtures = 0
        val secondRecoveryEntered = CompletableDeferred<Unit>()
        val secondRecoveryGate = CompletableDeferred<Unit>()
        var blockSecondRecovery = false

        harness.fixtureHandler = { req ->
            if (req.reason.name == "INITIAL") {
                casFixture(req.serviceId, "/api/profile", "sessionid", "v1")
            } else {
                val ver = recoveryMutex.withLock {
                    recoveryFixtures += 1
                    versionSeq += 1
                    versionSeq
                }
                if (blockSecondRecovery) {
                    secondRecoveryEntered.complete(Unit)
                    secondRecoveryGate.await()
                }
                casFixture(req.serviceId, "/api/profile", "sessionid", "v$ver")
            }
        }

        val reqAEntered = CompletableDeferred<Unit>()
        val reqARelease = CompletableDeferred<Unit>()
        val reqAStartedCount = Mutex()
        var aSent = false
        var forceV2Expired = false

        harness.transportHandler = { req ->
            val cookie = headerValue(req, "Cookie")
            val shouldHoldA = reqAStartedCount.withLock {
                if (!aSent && cookie == "sessionid=v1") {
                    aSent = true
                    true
                } else {
                    false
                }
            }
            if (shouldHoldA) {
                reqAEntered.complete(Unit)
                reqARelease.await()
                status(401, "late-401-on-v1")
            } else if (forceV2Expired && cookie == "sessionid=v2") {
                status(401, "v2-expired")
            } else if (cookie == "sessionid=v1") {
                status(401, "v1-expired")
            } else {
                ok("{\"name\":\"ok-$cookie\"}")
            }
        }

        val binding = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-same-binding", CampusServices.courseOnline),
        ).binding

        // A sends v1 and suspends inside transport.
        val jobA = async(Dispatchers.Default) { comp.executeRead(binding, "course-online.profile") }
        withTimeout(3_000L) { reqAEntered.await() }

        // B on the SAME binding sends v1, gets 401, recovers to v2, and succeeds.
        val resB = withTimeout(3_000L) { comp.executeRead(binding, "course-online.profile") }
        assertIs<CampusTypedHostResult.Success<CampusCourseProfileDto>>(resB)
        assertEquals("ok-sessionid=v2", resB.value.displayName)
        assertEquals(1, recoveryFixtures)

        // C on the SAME binding sends v2 and succeeds (would overwrite shared lastAttempt1Version).
        val resC = withTimeout(3_000L) { comp.executeRead(binding, "course-online.profile") }
        assertIs<CampusTypedHostResult.Success<CampusCourseProfileDto>>(resC)
        assertEquals("ok-sessionid=v2", resC.value.displayName)

        // Now release A's late 401 on v1 -> must reuse v2 without launching a second recovery.
        reqARelease.complete(Unit)
        val resA = withTimeout(3_000L) { jobA.await() }
        assertIs<CampusTypedHostResult.Success<CampusCourseProfileDto>>(resA)
        assertEquals(2, resA.attempts)
        assertEquals("ok-sessionid=v2", resA.value.displayName)
        assertEquals(1, recoveryFixtures)

        // Two concurrent reads on SAME binding both hit 401 on v2 -> coalesce into one recovery (v3).
        forceV2Expired = true
        blockSecondRecovery = true
        val r1 = async(Dispatchers.Default) { comp.executeRead(binding, "course-online.profile") }
        val r2 = async(Dispatchers.Default) { comp.executeRead(binding, "course-online.profile") }
        withTimeout(3_000L) { secondRecoveryEntered.await() }
        delay(60L)
        secondRecoveryGate.complete(Unit)
        val out1 = withTimeout(3_000L) { r1.await() }
        val out2 = withTimeout(3_000L) { r2.await() }
        assertIs<CampusTypedHostResult.Success<CampusCourseProfileDto>>(out1)
        assertIs<CampusTypedHostResult.Success<CampusCourseProfileDto>>(out2)
        assertEquals("ok-sessionid=v3", out1.value.displayName)
        assertEquals("ok-sessionid=v3", out2.value.displayName)
        assertEquals(2, out1.attempts)
        assertEquals(2, out2.attempts)
        assertEquals(2, recoveryFixtures)
        assertTrue(comp.close())
    }

    // ------------------------------------------------------------------
    // 9. S3-B2-P1-02: Shared materialization commit independent of creator lease
    // ------------------------------------------------------------------

    @Test
    fun sharedAuthMaterializationSurvivesCreatorRevokeAndDrainsOnLastWaiter() = runBlocking {
        val harness = HostPortsHarness()
        val comp = harness.openAdmittedKmp()
        var fixtureExecutions = 0
        val fixtureEntered = CompletableDeferred<Unit>()
        val fixtureGate = CompletableDeferred<Unit>()
        var blockCleanup = false
        val cleanupEntered = CompletableDeferred<Unit>()
        val cleanupGate = CompletableDeferred<Unit>()

        harness.fixtureHandler = { req ->
            try {
                fixtureExecutions += 1
                fixtureEntered.complete(Unit)
                fixtureGate.await()
                casFixture(req.serviceId, "/api/profile", "sessionid", "shared-v$fixtureExecutions")
            } finally {
                if (blockCleanup) {
                    cleanupEntered.complete(Unit)
                    withContext(NonCancellable) { cleanupGate.await() }
                }
            }
        }
        harness.transportHandler = { req ->
            ok("{\"name\":\"${headerValue(req, "Cookie")}\"}")
        }

        val creatorA = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-creator-a", CampusServices.courseOnline),
        ).binding
        val joinerB = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-joiner-b", CampusServices.courseOnline),
        ).binding

        val jobA = async(Dispatchers.Default) { comp.executeRead(creatorA, "course-online.profile") }
        withTimeout(3_000L) { fixtureEntered.await() }
        val jobB = async(Dispatchers.Default) { comp.executeRead(joinerB, "course-online.profile") }
        delay(60L)

        // Revoke/detach creator A while shared fixture is blocked.
        val detachA = comp.detachEngine("e-creator-a")
        assertTrue(detachA.code == CampusAuthorityCode.OK)
        val resA = withTimeout(3_000L) { jobA.await() }
        assertIs<CampusTypedHostResult.Failed>(resA)
        assertEquals(SessionRequestFailureReason.GUARD_NOT_CURRENT, resA.reason)

        // Release fixture -> joiner B still commits via S1 completion + its live fence.
        fixtureGate.complete(Unit)
        val resB = withTimeout(3_000L) { jobB.await() }
        assertIs<CampusTypedHostResult.Success<CampusCourseProfileDto>>(resB)
        assertEquals("sessionid=shared-v1", resB.value.displayName)
        assertEquals(1, fixtureExecutions)
        assertEquals(1, harness.transport.snapshot().size)

        // Reset service scope, then revoke BOTH waiters during delayed NonCancellable cleanup.
        assertTrue(comp.invalidateService(CampusServices.courseOnline, "/").ok)
        val versionBeforeCancel = comp.materialVersionForTest(CampusServices.courseOnline, "/")
        blockCleanup = true
        val fixtureEntered2 = CompletableDeferred<Unit>()
        val fixtureGate2 = CompletableDeferred<Unit>()
        harness.fixtureHandler = { req ->
            try {
                fixtureExecutions += 1
                fixtureEntered2.complete(Unit)
                fixtureGate2.await()
                casFixture(req.serviceId, "/api/profile", "sessionid", "must-not-commit")
            } finally {
                cleanupEntered.complete(Unit)
                withContext(NonCancellable) { cleanupGate.await() }
            }
        }
        val creatorC = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-creator-c", CampusServices.courseOnline),
        ).binding
        val joinerD = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-joiner-d", CampusServices.courseOnline),
        ).binding
        val jobC = async(Dispatchers.Default) { comp.executeRead(creatorC, "course-online.profile") }
        withTimeout(3_000L) { fixtureEntered2.await() }
        val jobD = async(Dispatchers.Default) { comp.executeRead(joinerD, "course-online.profile") }
        delay(60L)
        comp.detachEngine("e-creator-c", drainTimeoutMs = 100L)
        val detachD = comp.detachEngine("e-joiner-d", drainTimeoutMs = 100L)
        assertFalse(detachD.drained)
        withTimeout(3_000L) { cleanupEntered.await() }
        assertEquals(1, comp.governorSnapshotForTest(joinerD).authActive)
        val tooEarly = comp.openStandaloneBinding("e-too-early-b2", CampusServices.courseOnline)
        assertIs<CampusComposedBindingResult.Rejected>(tooEarly)
        assertEquals("AUTH_FLIGHT_DRAIN_PENDING", tooEarly.code)

        fixtureGate2.complete(Unit)
        cleanupGate.complete(Unit)
        assertTrue(withTimeout(3_000L) { comp.awaitDrained(timeoutMs = 2_000L) })
        assertEquals(0, comp.governorSnapshotForTest(joinerD).authActive)
        assertIs<CampusTypedHostResult.Failed>(withTimeout(3_000L) { jobC.await() })
        assertIs<CampusTypedHostResult.Failed>(withTimeout(3_000L) { jobD.await() })
        assertEquals(versionBeforeCancel, comp.materialVersionForTest(CampusServices.courseOnline, "/"))
        assertTrue(comp.close())
    }

    // ------------------------------------------------------------------
    // 10. S3-B2-P1-03: Version-scoped shared settle gate for graduate
    // ------------------------------------------------------------------

    @Test
    fun graduateSettleGateBlocksConcurrentSameVersionRequestsAndAllowsOtherServices() = runBlocking {
        val harness = HostPortsHarness()
        val comp = harness.openAdmittedKmp()
        var gradSeq = 0
        harness.fixtureHandler = { req ->
            if (req.serviceId == CampusServices.graduateAcademicAffairs) {
                gradSeq += 1
                casFixture(req.serviceId, "/py/page/student/grkcb.htm", "JSESSIONID", "g-$gradSeq", "/py")
            } else {
                casFixture(req.serviceId, "/api/profile", "sessionid", "c-1")
            }
        }
        val settleEntered = CompletableDeferred<Unit>()
        val settleGate = CompletableDeferred<Unit>()
        harness.onSettle = {
            settleEntered.complete(Unit)
            settleGate.await()
        }
        harness.transportHandler = { req ->
            when (req.serviceId) {
                "graduate-academic-affairs" -> ok("{\"term\":\"2026-1\",\"courses\":[]}")
                else -> ok("{\"name\":\"course-ok\"}")
            }
        }

        val gradA = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-grad-a", CampusServices.graduateAcademicAffairs),
        ).binding
        val gradB = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-grad-b", CampusServices.graduateAcademicAffairs),
        ).binding
        val course = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-course-unblocked", CampusServices.courseOnline),
        ).binding

        val jobA = async(Dispatchers.Default) { comp.executeRead(gradA, "graduate-academic.schedule") }
        withTimeout(3_000L) { settleEntered.await() }
        assertTrue(comp.isSettleActiveForTest(CampusServices.graduateAcademicAffairs, "/py"))

        // Concurrent request on another binding AND same binding must wait behind settle gate.
        val jobB = async(Dispatchers.Default) { comp.executeRead(gradB, "graduate-academic.schedule") }
        val jobA2 = async(Dispatchers.Default) { comp.executeRead(gradA, "graduate-academic.schedule") }
        delay(80L)
        assertEquals(0, harness.transport.snapshot().count { it.serviceId == "graduate-academic-affairs" })
        assertEquals(listOf(1_200L), harness.recordedSettles())

        // Other services are NOT blocked by graduate's settle gate.
        val courseRes = withTimeout(3_000L) { comp.executeRead(course, "course-online.profile") }
        assertIs<CampusTypedHostResult.Success<CampusCourseProfileDto>>(courseRes)

        // Revoking gradA cancels only gradA; gradB still proceeds once settle gate opens.
        comp.revokeBinding(gradA)
        val resA = withTimeout(3_000L) { jobA.await() }
        val resA2 = withTimeout(3_000L) { jobA2.await() }
        assertIs<CampusTypedHostResult.Failed>(resA)
        assertIs<CampusTypedHostResult.Failed>(resA2)
        assertEquals(0, harness.transport.snapshot().count { it.serviceId == "graduate-academic-affairs" })

        settleGate.complete(Unit)
        val resB = withTimeout(3_000L) { jobB.await() }
        assertIs<CampusTypedHostResult.Success<CampusGraduateScheduleDto>>(resB)
        val gradReqs = harness.transport.snapshot().filter { it.serviceId == "graduate-academic-affairs" }
        assertEquals(1, gradReqs.size)
        assertEquals("close", headerValue(gradReqs[0], "Connection"))
        assertEquals(1, gradSeq)

        // Invalidation during settle gate fails all waiters with zero stale sends.
        val settleEntered2 = CompletableDeferred<Unit>()
        val settleGate2 = CompletableDeferred<Unit>()
        harness.onSettle = {
            settleEntered2.complete(Unit)
            settleGate2.await()
        }
        assertTrue(comp.invalidateService(CampusServices.graduateAcademicAffairs, "/py").ok)
        val beforeInvSends = harness.transport.snapshot().count { it.serviceId == "graduate-academic-affairs" }
        val gradC = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-grad-c", CampusServices.graduateAcademicAffairs),
        ).binding
        val jobC = async(Dispatchers.Default) { comp.executeRead(gradC, "graduate-academic.schedule") }
        withTimeout(3_000L) { settleEntered2.await() }
        assertTrue(comp.invalidateService(CampusServices.graduateAcademicAffairs, "/py").ok)
        settleGate2.complete(Unit)
        val resC = withTimeout(3_000L) { jobC.await() }
        assertIs<CampusTypedHostResult.Failed>(resC)
        assertEquals(SessionRequestFailureReason.GUARD_NOT_CURRENT, resC.reason)
        assertEquals(beforeInvSends, harness.transport.snapshot().count { it.serviceId == "graduate-academic-affairs" })
        assertTrue(comp.close())
    }

    // ------------------------------------------------------------------
    // 11. S3-B2-P1-04: True-jar-state cookie cleanup index
    // ------------------------------------------------------------------

    @Test
    fun cookieIndexReflectsTrueJarAcrossOutOfOrderDeleteAndRejectedCookies() = runBlocking {
        val harness = HostPortsHarness()
        val dynIdentity = SessionCookieIdentity("portal.chd.edu.cn", true, "/", "dyn_k")
        val portalIdentity = SessionCookieIdentity("portal.chd.edu.cn", true, "/", "portal_sid")
        val evilIdentity = SessionCookieIdentity("portal.chd.edu.cn", true, "/", "evil_k")
        val rootIdentity = SessionCookieIdentity("ids.chd.edu.cn", true, "/", "CASTGC")

        harness.responseSetCookieParser = { resp ->
            when (resp.body.decodeToString()) {
                "{\"name\":\"set-fresh\"}" -> listOf(
                    SessionSetCookieEvent(dynIdentity, "fresh", secure = true),
                )
                "{\"name\":\"old-delete\"}" -> listOf(
                    SessionSetCookieEvent(dynIdentity, "", maxAgeSeconds = 0L, delete = true),
                )
                "{\"name\":\"reject-root-and-delete\"}" -> listOf(
                    SessionSetCookieEvent(evilIdentity, "bad", secure = true),
                    SessionSetCookieEvent(dynIdentity, "", maxAgeSeconds = 0L, delete = true),
                    SessionSetCookieEvent(rootIdentity, "spoof", secure = true),
                )
                else -> emptyList()
            }
        }
        harness.fixtureHandler = { req ->
            if (req.scopeKey == "/qljfwapp/") {
                casFixture(
                    CampusServices.informationPortal,
                    "/qljfwapp/index.html",
                    "qlj_sid",
                    "qlj-1",
                    scopeKey = "/qljfwapp/",
                    startUrlOverride = sessionTestUrl("https://portal.chd.edu.cn/qljfwapp/index.html"),
                    cookiePath = "/qljfwapp/",
                )
            } else {
                casFixture(CampusServices.informationPortal, "/getLoginUser", "portal_sid", "root-1", "/")
            }
        }

        val comp = harness.openAdmittedKmp()
        assertEquals(CampusAuthorityCode.OK, comp.registerEngine("e-portal-idx").code)
        val rootBinding = assertIs<CampusComposedBindingResult.Bound>(
            comp.openBinding("e-portal-idx", CampusServices.informationPortal, "/"),
        ).binding
        val appBinding = assertIs<CampusComposedBindingResult.Bound>(
            comp.openBinding("e-portal-idx", CampusServices.informationPortal, "/qljfwapp/"),
        ).binding
        assertIs<CampusMaterializedScopeResult.Ready>(
            comp.materializeScope(appBinding, sessionTestUrl("https://portal.chd.edu.cn/qljfwapp/index.html")),
        )

        val olderEntered = CompletableDeferred<Unit>()
        val olderRelease = CompletableDeferred<Unit>()
        var mode = 0
        harness.transportHandler = {
            when (mode) {
                1 -> {
                    mode = 2
                    olderEntered.complete(Unit)
                    olderRelease.await()
                    ok("{\"name\":\"old-delete\"}")
                }
                2 -> ok("{\"name\":\"set-fresh\"}")
                else -> ok("{\"name\":\"reject-root-and-delete\"}")
            }
        }

        // Prime initial portal_sid so both requests reuse it and obtain ordered tickets.
        mode = 2
        assertIs<CampusTypedHostResult.Success<CampusPortalUserDto>>(
            comp.executeRead(rootBinding, "information-portal.current-user"),
        )

        // Req 1 gets older dispatch ticket and blocks in transport.
        mode = 1
        val olderReq = async(Dispatchers.Default) {
            comp.executeRead(rootBinding, "information-portal.current-user")
        }
        withTimeout(3_000L) { olderEntered.await() }

        // Req 2 gets newer dispatch ticket and commits dyn_k=fresh first.
        val newerRes = withTimeout(3_000L) {
            comp.executeRead(rootBinding, "information-portal.current-user")
        }
        assertIs<CampusTypedHostResult.Success<CampusPortalUserDto>>(newerRes)
        assertTrue(comp.hasCookieRecordForScopeTest(rootBinding.guard, dynIdentity))

        // Req 1 returns older delete for dyn_k -> jar keeps fresh, index must keep dyn_k.
        olderRelease.complete(Unit)
        val olderRes = withTimeout(3_000L) { olderReq.await() }
        assertIs<CampusTypedHostResult.Success<CampusPortalUserDto>>(olderRes)
        assertTrue(comp.hasCookieRecordForScopeTest(rootBinding.guard, dynIdentity))
        assertTrue(
            comp.cookieHeaderForTest(rootBinding, sessionTestUrl("https://portal.chd.edu.cn/getLoginUser"))
                ?.contains("dyn_k=fresh") == true,
        )

        // Rejected response (root domain cookie + evil_k + delete dyn_k) must not mutate index.
        mode = 3
        val rejected = comp.executeRead(rootBinding, "information-portal.current-user")
        assertIs<CampusTypedHostResult.Failed>(rejected)
        assertEquals(SessionRequestFailureReason.COOKIE_COMMIT_REJECTED, rejected.reason)
        assertTrue(comp.hasCookieRecordForScopeTest(rootBinding.guard, dynIdentity))
        assertFalse(comp.hasCookieRecordForScopeTest(rootBinding.guard, evilIdentity))

        // Invalidate / scope -> both portal_sid and dyn_k are truly tombstoned from jar; /qljfwapp/ stays intact.
        assertTrue(comp.invalidateService(CampusServices.informationPortal, "/").ok)
        assertFalse(comp.hasCookieRecordForScopeTest(rootBinding.guard, portalIdentity))
        assertFalse(comp.hasCookieRecordForScopeTest(rootBinding.guard, dynIdentity))
        assertNull(comp.cookieHeaderForTest(rootBinding, sessionTestUrl("https://portal.chd.edu.cn/getLoginUser")))
        assertEquals(
            "qlj_sid=qlj-1",
            comp.cookieHeaderForTest(appBinding, sessionTestUrl("https://portal.chd.edu.cn/qljfwapp/index.html")),
        )
        assertTrue(comp.close())
    }

    // ------------------------------------------------------------------
    // 12. S3-B2-P1-02-R2: Staged payload owned by physical flight
    // ------------------------------------------------------------------

    @Test
    fun stagedMaterialOwnedByPhysicalFlightSurvivesCreatorCancelBeforeCommit() = runBlocking {
        val harness = HostPortsHarness()
        val commitEntered = CompletableDeferred<Unit>()
        val commitGate = CompletableDeferred<Unit>()
        harness.beforeAuthCommitForTest = {
            commitEntered.complete(Unit)
            commitGate.await()
        }
        val comp = harness.openAdmittedKmp()
        var fixtureExecutions = 0
        val fixtureEntered = CompletableDeferred<Unit>()
        harness.fixtureHandler = { req ->
            fixtureExecutions += 1
            fixtureEntered.complete(Unit)
            casFixture(req.serviceId, "/api/profile", "sessionid", "staged-v$fixtureExecutions")
        }
        harness.transportHandler = { req ->
            ok("{\"name\":\"${headerValue(req, "Cookie")}\"}")
        }

        val creatorA = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-stage-creator", CampusServices.courseOnline),
        ).binding
        val joinerB = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-stage-joiner", CampusServices.courseOnline),
        ).binding

        val jobA = async(Dispatchers.Default) { comp.executeRead(creatorA, "course-online.profile") }
        withTimeout(3_000L) { fixtureEntered.await() }
        val jobB = async(Dispatchers.Default) { comp.executeRead(joinerB, "course-online.profile") }
        // Wait until execute() has returned and staged payload inside runPhysical,
        // before entering host.linearize commit.
        withTimeout(3_000L) { commitEntered.await() }
        delay(50L)

        // Revoke creator A and wait for creator coroutine (and its finally) to exit completely.
        assertEquals(CampusAuthorityCode.OK, comp.detachEngine("e-stage-creator").code)
        val resA = withTimeout(3_000L) { jobA.await() }
        assertIs<CampusTypedHostResult.Failed>(resA)
        assertEquals(SessionRequestFailureReason.GUARD_NOT_CURRENT, resA.reason)

        // Release physical commit -> joiner B still commits staged material once and succeeds.
        commitGate.complete(Unit)
        val resB = withTimeout(3_000L) { jobB.await() }
        assertIs<CampusTypedHostResult.Success<CampusCourseProfileDto>>(resB)
        assertEquals("sessionid=staged-v1", resB.value.displayName)
        assertEquals(1, fixtureExecutions)
        assertEquals(1, harness.transport.snapshot().size)
        assertEquals(0, comp.governorSnapshotForTest(joinerB).authActive)
        assertTrue(comp.close())
    }

    // ------------------------------------------------------------------
    // 13. S3-B2-P1-04-R2: Cleanup index survives cookie-preserving transitions
    // ------------------------------------------------------------------

    @Test
    fun cookieCleanupIndexSurvivesCookiePreservingTransitionsAndIsolatesScopes() = runBlocking {
        val harness = HostPortsHarness()
        val dynIdentity = SessionCookieIdentity("portal.chd.edu.cn", true, "/", "dyn_k")
        val portalIdentity = SessionCookieIdentity("portal.chd.edu.cn", true, "/", "portal_sid")

        harness.responseSetCookieParser = { resp ->
            when (resp.body.decodeToString()) {
                "{\"name\":\"dyn-1\"}" -> listOf(SessionSetCookieEvent(dynIdentity, "fresh-1", secure = true))
                "{\"name\":\"dyn-2\"}" -> listOf(SessionSetCookieEvent(dynIdentity, "fresh-2", secure = true))
                else -> emptyList()
            }
        }
        var portalSeq = 0
        harness.fixtureHandler = { req ->
            if (req.scopeKey == "/qljfwapp/") {
                casFixture(
                    CampusServices.informationPortal,
                    "/qljfwapp/index.html",
                    "qlj_sid",
                    "qlj-1",
                    scopeKey = "/qljfwapp/",
                    startUrlOverride = sessionTestUrl("https://portal.chd.edu.cn/qljfwapp/index.html"),
                    cookiePath = "/qljfwapp/",
                )
            } else {
                portalSeq += 1
                casFixture(CampusServices.informationPortal, "/getLoginUser", "portal_sid", "root-$portalSeq", "/")
            }
        }
        var responseBody = "{\"name\":\"dyn-1\"}"
        harness.transportHandler = { ok(responseBody) }

        val comp = harness.openAdmittedKmp()
        assertEquals(CampusAuthorityCode.OK, comp.registerEngine("e-portal-r2").code)
        val root1 = assertIs<CampusComposedBindingResult.Bound>(
            comp.openBinding("e-portal-r2", CampusServices.informationPortal, "/"),
        ).binding
        val app1 = assertIs<CampusComposedBindingResult.Bound>(
            comp.openBinding("e-portal-r2", CampusServices.informationPortal, "/qljfwapp/"),
        ).binding
        assertIs<CampusMaterializedScopeResult.Ready>(
            comp.materializeScope(app1, sessionTestUrl("https://portal.chd.edu.cn/qljfwapp/index.html")),
        )
        assertIs<CampusTypedHostResult.Success<CampusPortalUserDto>>(
            comp.executeRead(root1, "information-portal.current-user"),
        )
        assertTrue(comp.hasCookieRecordForScopeTest(root1.guard, portalIdentity))
        assertTrue(comp.hasCookieRecordForScopeTest(root1.guard, dynIdentity))

        // 1) Root refresh preserves cookies in jar while revoking bindings.
        assertTrue(comp.applyRootRefresh(root1.guard.accountRevision, "root-rev-2").ok)
        assertEquals(0, comp.activeBindingCountForTest())
        assertTrue(comp.hasCookieRecordForScopeTest(root1.guard, portalIdentity))
        assertTrue(comp.hasCookieRecordForScopeTest(root1.guard, dynIdentity))

        // Invalidate / with NO active binding -> jar cookies for / must be tombstoned; /qljfwapp/ preserved.
        assertTrue(comp.invalidateService(CampusServices.informationPortal, "/").ok)
        assertFalse(comp.hasCookieRecordForScopeTest(root1.guard, portalIdentity))
        assertFalse(comp.hasCookieRecordForScopeTest(root1.guard, dynIdentity))
        assertNull(comp.cookieHeaderForScopeTest(root1.guard, sessionTestUrl("https://portal.chd.edu.cn/getLoginUser")))
        assertEquals(
            "qlj_sid=qlj-1",
            comp.cookieHeaderForScopeTest(app1.guard, sessionTestUrl("https://portal.chd.edu.cn/qljfwapp/index.html")),
        )

        // 2) Re-materialize / after refresh, then advanceCacheGeneration -> invalidate / with no binding.
        responseBody = "{\"name\":\"dyn-2\"}"
        val root2 = assertIs<CampusComposedBindingResult.Bound>(
            comp.openStandaloneBinding("e-portal-r2-b", CampusServices.informationPortal, "/"),
        ).binding
        assertIs<CampusTypedHostResult.Success<CampusPortalUserDto>>(
            comp.executeRead(root2, "information-portal.current-user"),
        )
        assertTrue(comp.hasCookieRecordForScopeTest(root2.guard, portalIdentity))
        assertTrue(comp.hasCookieRecordForScopeTest(root2.guard, dynIdentity))

        assertTrue(comp.advanceCacheGeneration().ok)
        assertEquals(0, comp.activeBindingCountForTest())
        assertTrue(comp.invalidateService(CampusServices.informationPortal, "/").ok)
        assertFalse(comp.hasCookieRecordForScopeTest(root2.guard, portalIdentity))
        assertFalse(comp.hasCookieRecordForScopeTest(root2.guard, dynIdentity))
        assertNull(comp.cookieHeaderForScopeTest(root2.guard, sessionTestUrl("https://portal.chd.edu.cn/getLoginUser")))
        assertEquals(
            "qlj_sid=qlj-1",
            comp.cookieHeaderForScopeTest(app1.guard, sessionTestUrl("https://portal.chd.edu.cn/qljfwapp/index.html")),
        )
        assertTrue(comp.close())
    }
}
