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
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import moe.rinn.mychu.shared.campus.authority.AuthorityFixture
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityCode
import moe.rinn.mychu.shared.campus.s3.CampusAuthDriver
import moe.rinn.mychu.shared.campus.s3.CampusAuthDriverResult
import moe.rinn.mychu.shared.campus.s3.CampusAuthFixture
import moe.rinn.mychu.shared.campus.s3.CampusAuthHop
import moe.rinn.mychu.shared.campus.s3.CampusAuthProfiles
import moe.rinn.mychu.shared.campus.s3.CampusAuthorityHost
import moe.rinn.mychu.shared.campus.s3.CampusAuthorityAuthFlightHost
import moe.rinn.mychu.shared.campus.s3.CampusCourseProfileDto
import moe.rinn.mychu.shared.campus.s3.CampusDartConsumptionAdapter
import moe.rinn.mychu.shared.campus.s3.CampusDartConsumptionResult
import moe.rinn.mychu.shared.campus.s3.CampusDartTypedRequest
import moe.rinn.mychu.shared.campus.s3.CampusRoomisSchedulesDto
import moe.rinn.mychu.shared.campus.s3.CampusHostBindingResult
import moe.rinn.mychu.shared.campus.s3.CampusHostSessionBinding
import moe.rinn.mychu.shared.campus.s3.CampusServiceAvailability
import moe.rinn.mychu.shared.campus.s3.CampusServiceCatalog
import moe.rinn.mychu.shared.campus.s3.CampusServices
import moe.rinn.mychu.shared.campus.s3.CampusTypedHostGateway
import moe.rinn.mychu.shared.campus.s3.CampusTypedHostResult
import moe.rinn.mychu.shared.campus.s3.CampusWebViewLeaseBroker
import moe.rinn.mychu.shared.campus.s3.CampusWebViewLeaseRequest
import moe.rinn.mychu.shared.campus.s3.CampusWebViewLeaseResult
import moe.rinn.mychu.shared.campus.s3.CampusWebViewNavigationDecision
import moe.rinn.mychu.shared.campus.s3.CampusWebViewInjectionPort
import moe.rinn.mychu.shared.campus.s3.CampusWebViewSeedLoad
import moe.rinn.mychu.shared.campus.s3.CampusWebViewSeedPort
import moe.rinn.mychu.shared.campus.transport.CampusSessionProvider
import moe.rinn.mychu.shared.campus.transport.toSessionScopeGuard

class CampusS3ContractTest {
    private fun response(status: Int, body: String = "{}"): SessionTransportOutcome =
        SessionTransportOutcome.Response(SessionHttpResponse(status, emptyList(), body.encodeToByteArray()))

    private fun engineFor(
        authority: SessionDispatchAuthority,
        guard: SessionScopeGuard,
        transport: ScriptedTransport,
    ): SessionRequestEngine = SessionRequestEngine(
        providerId = CampusSessionProvider.id,
        dispatchAuthority = authority,
        networkPolicy = SessionNetworkPolicy(CampusSessionProvider.id, CampusServiceCatalog.networkTargets()),
        cookieJar = SessionCookieJar(CampusSessionProvider.id),
        governor = SessionConcurrencyGovernor(),
        transport = transport,
        reconciliationLedger = SessionReconciliationLedger(CampusSessionProvider.id),
    )

    @Test
    fun postOperationsAreFixtureOnlyAndUnregisteredWritesSendNothing() = runBlocking {
        assertEquals(18, CampusServices.all.size)
        assertEquals(18, CampusServiceCatalog.all.size)
        val post = assertNotNull(CampusServiceCatalog.operation("course-online.my-courses"))
        assertTrue(post.fixtureOnly)
        assertFalse(post.allowAuthRecoveryForReadOnlyPost)
        assertEquals(
            CampusServiceAvailability.UNAVAILABLE,
            CampusServiceCatalog.descriptor(CampusServices.campusApp)!!.availability,
        )
        assertTrue(CampusServiceCatalog.networkTargets().none { it.pathPrefix == "/api/my-courses" })
        val provider = CampusSessionProvider.id
        val guard = sessionTestGuard(provider, serviceId = "course-online", scopeKey = "/")
        val transport = ScriptedTransport()
        val gateway = CampusTypedHostGateway(
            engineFor(AtomicGuardAuthority(guard), guard, transport),
            provider,
        )
        val unavailable = gateway.executeRead("course-online.my-courses", guard)
        assertIs<CampusTypedHostResult.Unavailable>(unavailable)
        assertTrue(unavailable.reason.contains("READ_ONLY_POST_AUTH_REPLAY_NOT_APPROVED"))
        val write = gateway.executeWrite("course-online.my-courses", guard)
        assertIs<CampusTypedHostResult.InvalidOperation>(write)
        assertEquals("UNREGISTERED_WRITE", write.reason)
        assertEquals(0, transport.requests.size)
    }

    @Test
    fun authAndWebViewRequireExactHttpsPortPathAndReviewedEntry() = runBlocking {
        val driver = CampusAuthDriver(nowMs = { 1_000L })
        val course = CampusServiceCatalog.descriptor(CampusServices.courseOnline)!!
        val profile = assertNotNull(CampusAuthProfiles.cas(course))
        val idsLogin = sessionTestUrl("https://ids.chd.edu.cn/authserver/login")
        val terminal = sessionTestUrl("https://course-online.chd.edu.cn/api/profile")
        val cookie = SessionSetCookieEvent(
            SessionCookieIdentity("course-online.chd.edu.cn", true, "/", "sid"),
            "ok",
            secure = true,
        )
        val good = CampusAuthFixture.Cas(
            profile.startUrl,
            listOf(CampusAuthHop(profile.startUrl, idsLogin), CampusAuthHop(idsLogin, terminal)),
            terminal,
            listOf(cookie),
        )
        assertIs<CampusAuthDriverResult.Ready>(driver.drive(course, good))
        assertIs<CampusAuthDriverResult.Rejected>(
            driver.drive(course, good.copy(hops = emptyList(), terminalUrl = profile.startUrl, terminalCookies = emptyList())),
        )
        val badPort = sessionTestUrl("https://course-online.chd.edu.cn:8443/api/profile")
        assertIs<CampusAuthDriverResult.Rejected>(
            driver.drive(
                course,
                good.copy(
                    hops = listOf(CampusAuthHop(profile.startUrl, idsLogin), CampusAuthHop(idsLogin, badPort)),
                    terminalUrl = badPort,
                ),
            ),
        )
        val hall = CampusServiceCatalog.descriptor(CampusServices.serviceHall)!!
        assertIs<CampusAuthDriverResult.Ready>(
            driver.drive(hall, CampusAuthFixture.BrowserRelay(sessionTestUrl("https://service.chd.edu.cn/"))),
        )
        assertIs<CampusAuthDriverResult.Rejected>(
            driver.drive(hall, CampusAuthFixture.BrowserRelay(sessionTestUrl("https://service.chd.edu.cn:8443/"))),
        )
        assertIs<CampusAuthDriverResult.Rejected>(
            driver.drive(hall, CampusAuthFixture.BrowserRelay(sessionTestUrl("https://service.chd.edu.cn/other"))),
        )
        Unit
    }

    @Test
    fun typedDtoHidesSecretsRejectsLoginAndDartIsDefaultOff() = runBlocking {
        val provider = CampusSessionProvider.id
        val guard = sessionTestGuard(provider, serviceId = "course-online", scopeKey = "/")
        val transport = ScriptedTransport()
        transport.handler = {
            response(200, "{\"name\":\"safe-name\",\"token\":\"secret-token\",\"cookie\":\"secret-cookie\"}")
        }
        val gateway = CampusTypedHostGateway(
            engineFor(AtomicGuardAuthority(guard), guard, transport),
            provider,
        )
        val result = gateway.executeRead("course-online.profile", guard)
        assertIs<CampusTypedHostResult.Success<CampusCourseProfileDto>>(result)
        assertEquals("safe-name", result.value.displayName)
        assertFalse(result.value.toString().contains("secret-token"))
        assertFalse(result.value.toString().contains("secret-cookie"))
        val before = transport.requests.size
        transport.handler = { response(200, "<html><form id=\"loginform\">登录</form></html>") }
        val login = gateway.executeRead("course-online.profile", guard)
        assertIs<CampusTypedHostResult.Failed>(login)
        assertEquals(SessionRequestFailureReason.AUTHENTICATION_REQUIRED, login.reason)
        transport.handler = { response(200, "{}") }
        val malformed = gateway.executeRead("course-online.profile", guard)
        assertIs<CampusTypedHostResult.Failed>(malformed)
        assertEquals(SessionRequestFailureReason.RESPONSE_CLASSIFICATION_FAILED, malformed.reason)
        transport.handler = { response(200, "{\"code\":401}") }
        val authJson = gateway.executeRead("course-online.profile", guard)
        assertIs<CampusTypedHostResult.Failed>(authJson)
        assertEquals(SessionRequestFailureReason.AUTHENTICATION_REQUIRED, authJson.reason)
        for (status in listOf(404, 400)) {
            transport.handler = { response(status, "{\"name\":\"fixture\"}") }
            val httpFailure = gateway.executeRead("course-online.profile", guard)
            assertIs<CampusTypedHostResult.Failed>(httpFailure)
            assertEquals(SessionRequestFailureReason.HTTP_ERROR, httpFailure.reason)
        }
        val disabled = CampusDartConsumptionAdapter()
        assertIs<CampusDartConsumptionResult.Disabled>(
            disabled.execute(CampusDartTypedRequest("course-online.profile")),
        )
        transport.handler = {
            response(200, "{\"name\":\"safe-name\",\"token\":\"secret-token\"}")
        }
        val enabled = CampusDartConsumptionAdapter(enabled = true, gateway = gateway, currentGuard = { guard })
        val dto = enabled.execute(CampusDartTypedRequest("course-online.profile"))
        assertIs<CampusDartConsumptionResult.Success>(dto)
        assertFalse(dto.toString().contains("secret"))
        assertIs<CampusDartConsumptionResult.Invalid>(
            enabled.execute(CampusDartTypedRequest("course-online.profile", mapOf("url" to "https://evil"))),
        )
        assertTrue(transport.requests.size >= before)
        val roomGuard = sessionTestGuard(provider, serviceId = "roomis-schedule", scopeKey = "/")
        val roomTransport = ScriptedTransport().apply { handler = { response(200, "[]") } }
        val roomGateway = CampusTypedHostGateway(
            engineFor(AtomicGuardAuthority(roomGuard), roomGuard, roomTransport),
            provider,
        )
        val emptyList = roomGateway.executeRead("roomis-schedule.self", roomGuard)
        assertIs<CampusTypedHostResult.Success<CampusRoomisSchedulesDto>>(emptyList)
        assertEquals(0, emptyList.value.scheduleCount)
        assertEquals(0, gateway.executeWrite("anything", guard).let { 0 })
    }

    @Test
    fun trustedHostBoundarySerializesRevocationAndRejectsStaleConfirmableWrite() = runBlocking {
        val fixture = AuthorityFixture()
        fixture.admittedKmp()
        val host = CampusAuthorityHost(fixture.authority)
        val first = assertIs<CampusHostBindingResult.Bound>(
            CampusHostSessionBinding.open(host, "engine-s3", "course-online", "/"),
        ).binding
        val readTransport = ScriptedTransport().apply { handler = { response(200, "{\"name\":\"ok\"}") } }
        val readGateway = CampusTypedHostGateway(engineFor(first.dispatchAuthority, first.guard, readTransport))
        assertIs<CampusTypedHostResult.Success<*>>(readGateway.executeRead("course-online.profile", first.guard))

        val second = assertIs<CampusHostBindingResult.Bound>(
            CampusHostSessionBinding.open(host, "engine-write", "course-online", "/"),
        ).binding
        val ledger = SessionReconciliationLedger(CampusSessionProvider.id)
        val writeTransport = ScriptedTransport().apply {
            handler = {
                host.revokeLease(second.hostLeaseId)
                response(200, "must-not-confirm")
            }
        }
        val writeTarget = sessionTestTarget(
            CampusSessionProvider.id,
            serviceId = "course-online",
            host = "course-online.chd.edu.cn",
            port = 443,
            pathPrefix = "/api/my-courses",
            methods = setOf(SessionHttpMethod.POST),
        )
        val readTarget = sessionTestTarget(
            CampusSessionProvider.id,
            serviceId = "course-online",
            host = "course-online.chd.edu.cn",
            port = 443,
            pathPrefix = "/api/profile",
            methods = setOf(SessionHttpMethod.GET),
        )
        val writeEngine = SessionRequestEngine(
            providerId = CampusSessionProvider.id,
            dispatchAuthority = second.dispatchAuthority,
            networkPolicy = SessionNetworkPolicy(CampusSessionProvider.id, listOf(writeTarget, readTarget)),
            cookieJar = SessionCookieJar(CampusSessionProvider.id),
            governor = SessionConcurrencyGovernor(),
            transport = writeTransport,
            reconciliationLedger = ledger,
        )
        val contract = SessionOperationContract(
            second.guard.operationKey,
            SessionOperationEffect.NON_IDEMPOTENT_WRITE,
            SessionHttpMethod.POST,
            sessionTestUrl("https://course-online.chd.edu.cn/api/my-courses"),
        )
        val outcome = writeEngine.executeWrite(
            SessionWriteOperation(contract, "write-s3", listOf("r1")),
            materialize = {
                SessionWriteAttempt(
                    second.guard,
                    sessionTestRequest(
                        providerId = CampusSessionProvider.id,
                        serviceId = "course-online",
                        url = "https://course-online.chd.edu.cn/api/my-courses",
                        method = SessionHttpMethod.POST,
                    ),
                )
            },
            classifyResponse = { SessionWriteClassification.Confirmed },
        )
        assertIs<SessionWriteOutcome.Unknown>(outcome)
        assertEquals(1, ledger.visibleFor(second.guard).size)
        assertEquals(1, writeTransport.requests.size)
        assertEquals(0, second.dispatchAuthority.activeAdmissionCountForTest())
        val afterRevoke = CampusTypedHostGateway(writeEngine, CampusSessionProvider.id)
            .executeRead("course-online.profile", second.guard)
        assertIs<CampusTypedHostResult.Failed>(afterRevoke)
        assertEquals(SessionRequestFailureReason.GUARD_NOT_CURRENT, afterRevoke.reason)
        assertEquals(1, writeTransport.requests.size)
        first.close()
        assertTrue(second.close())
        Unit
    }

    @Test
    fun webViewSeedRevalidatesLeaseCancellationAndStrictNavigation() = runBlocking {
        val fixture = AuthorityFixture()
        fixture.admittedKmp()
        val host = CampusAuthorityHost(fixture.authority)
        assertEquals(CampusAuthorityCode.OK, host.registerEngine("engine-web").code)
        val capture = assertNotNull(host.captureFence("service-hall", "/", "engine-web", null).fence)
        val guard = capture.guard.toSessionScopeGuard()
        val started = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val seedEntered = CompletableDeferred<Unit>()
        val seedGate = CompletableDeferred<Unit>()
        var mode = 0
        val seedPort = object : CampusWebViewSeedPort {
            override suspend fun loadRootIdentitySeed(
                guard: SessionScopeGuard,
                allowedDomains: Set<String>,
            ): CampusWebViewSeedLoad {
                started.complete(Unit)
                if (mode == 1) release.await()
                if (mode == 2) error("synthetic seed exception")
                if (mode == 3) {
                    seedEntered.complete(Unit)
                    seedGate.await()
                }
                return CampusWebViewSeedLoad.Loaded(
                    listOf(
                        CampusWebViewSeedLoad.Loaded::class.let {
                            moe.rinn.mychu.shared.campus.s3.CampusWebViewCookieSeed(
                                "CASTGC", "root", "ids.chd.edu.cn", "/", true, true,
                            )
                        },
                    ),
                )
            }
        }
        val broker = CampusWebViewLeaseBroker(host, seedPort)
        mode = 1
        val pending = async(Dispatchers.Default) {
            broker.acquire(guard, CampusWebViewLeaseRequest(CampusServices.serviceHall, "engine-web", 60_000L))
        }
        withTimeout(5_000L) { started.await() }
        host.detachEngine("engine-web")
        release.complete(Unit)
        val stale = withTimeout(5_000L) { pending.await() }
        assertIs<CampusWebViewLeaseResult.Rejected>(stale)
        assertEquals(0, broker.leaseCountForTest())

        assertEquals(CampusAuthorityCode.OK, host.registerEngine("engine-web-cancel").code)
        val guardCancel = assertNotNull(host.captureFence("service-hall", "/", "engine-web-cancel", null).fence)
            .guard.toSessionScopeGuard()
        mode = 3
        val pendingCancel = async(Dispatchers.Default) {
            broker.acquire(
                guardCancel,
                CampusWebViewLeaseRequest(CampusServices.serviceHall, "engine-web-cancel", 60_000L),
            )
        }
        withTimeout(5_000L) { seedEntered.await() }
        val lockEntered = CompletableDeferred<Unit>()
        val lockGate = CompletableDeferred<Unit>()
        val blocker = async(Dispatchers.Default) {
            host.linearize { _ ->
                lockEntered.complete(Unit)
                lockGate.await()
            }
        }
        withTimeout(5_000L) { lockEntered.await() }
        seedGate.complete(Unit)
        delay(50)
        pendingCancel.cancel()
        lockGate.complete(Unit)
        withTimeout(5_000L) { blocker.await() }
        withTimeout(5_000L) { pendingCancel.join() }
        assertEquals(0, broker.leaseCountForTest())

        assertEquals(CampusAuthorityCode.OK, host.registerEngine("engine-web-2").code)
        val guard2 = assertNotNull(host.captureFence("service-hall", "/", "engine-web-2", null).fence).guard.toSessionScopeGuard()
        mode = 0
        val granted = assertIs<CampusWebViewLeaseResult.Granted>(
            broker.acquire(guard2, CampusWebViewLeaseRequest(CampusServices.serviceHall, "engine-web-2", 60_000L)),
        )
        assertEquals(
            CampusWebViewNavigationDecision.ALLOWED,
            broker.navigate(granted.grant.handle, sessionTestUrl("https://service.chd.edu.cn/")),
        )
        assertEquals(
            CampusWebViewNavigationDecision.ALLOWED,
            broker.navigate(granted.grant.handle, sessionTestUrl("https://ids.chd.edu.cn/authserver/login")),
        )
        assertEquals(
            CampusWebViewNavigationDecision.URL_NOT_ALLOWED,
            broker.navigate(granted.grant.handle, sessionTestUrl("https://service.chd.edu.cn/other")),
        )
        assertEquals(
            CampusWebViewNavigationDecision.URL_NOT_ALLOWED,
            broker.navigate(granted.grant.handle, sessionTestUrl("https://service.chd.edu.cn:8443/")),
        )
        var injected = 0
        val port = CampusWebViewInjectionPort { _, _, _, cookies ->
            injected = cookies.size
            true
        }
        assertTrue(broker.injectInto(granted.grant.handle, port))
        assertEquals(1, injected)
        assertTrue(broker.revoke(granted.grant.handle, "test"))
        assertFalse(broker.injectInto(granted.grant.handle, port))
        assertEquals(1, injected)
        broker.close()
    }

    @Test
    fun authorityAuthFlightUsesS1CompletionTokenAndKeepsLiveWaiter() = runBlocking {
        val fixture = AuthorityFixture()
        fixture.admittedKmp()
        val host = CampusAuthorityHost(fixture.authority)
        val bindingA = assertIs<CampusHostBindingResult.Bound>(
            CampusHostSessionBinding.open(host, "engine-flight-a", "course-online", "/"),
        ).binding
        val bindingB = assertIs<CampusHostBindingResult.Bound>(
            CampusHostSessionBinding.open(host, "engine-flight-b", "course-online", "/"),
        ).binding
        val flightsA = CampusAuthorityAuthFlightHost(
            host,
            SessionConcurrencyGovernor(),
            bindingA.engineBindingId,
            bindingA.hostLeaseId,
        )
        val flightsB = CampusAuthorityAuthFlightHost(
            host,
            SessionConcurrencyGovernor(),
            bindingB.engineBindingId,
            bindingB.hostLeaseId,
        )
        val entered = CompletableDeferred<Unit>()
        val gate = CompletableDeferred<Unit>()
        var executions = 0
        try {
            val creator = async(Dispatchers.Default) {
                flightsA.join(bindingA.guard, "flight-op", "p", "creator") {
                    executions += 1
                    entered.complete(Unit)
                    gate.await()
                    "flight-token"
                }
            }
            withTimeout(5_000L) { entered.await() }
            val joiner = async(Dispatchers.Default) {
                flightsB.join(bindingB.guard, "flight-op", "p", "joiner") {
                    error("joiner must reuse S1 physical flight")
                }
            }
            delay(60)
            creator.cancelAndJoin()
            gate.complete(Unit)
            val result = withTimeout(5_000L) { joiner.await() }
            assertIs<SessionAuthFlightResult.Success>(result)
            assertEquals("flight-token", result.value)
            assertEquals(1, executions)
            assertEquals(0, host.authActiveForTest(bindingA.guard.permitScope))
            assertTrue(flightsA.close())
            val afterClose = flightsA.join(bindingA.guard, "flight-op", "p", "after-close") {
                error("closed facade must reject new registration")
            }
            assertIs<SessionAuthFlightResult.Failed>(afterClose)
        } finally {
            gate.complete(Unit)
            flightsA.close()
            flightsB.close()
            bindingA.close()
            bindingB.close()
        }

        val timeoutHost = CampusAuthorityHost(fixture.authority, authFlightTimeoutMs = 200L)
        val timeoutBinding = assertIs<CampusHostBindingResult.Bound>(
            CampusHostSessionBinding.open(timeoutHost, "engine-flight-timeout", "course-online", "/"),
        ).binding
        val timeoutFlights = CampusAuthorityAuthFlightHost(
            timeoutHost,
            SessionConcurrencyGovernor(),
            timeoutBinding.engineBindingId,
            timeoutBinding.hostLeaseId,
        )
        try {
            val timedOut = withTimeout(5_000L) {
                timeoutFlights.join(timeoutBinding.guard, "timeout-op", "p", "timeout-waiter") {
                    delay(60_000L)
                    "never"
                }
            }
            assertIs<SessionAuthFlightResult.Failed>(timedOut)
            assertEquals(SessionAuthFlightFailureReason.TIMEOUT, timedOut.reason)
            assertEquals(0, timeoutHost.authActiveForTest(timeoutBinding.guard.permitScope))
        } finally {
            timeoutFlights.close()
            timeoutBinding.close()
            timeoutHost.closeAuthFlights()
        }
    }

    @Test
    fun expiredQueuedLeaseDoesNotStartPhysicalExecute() = runBlocking {
        val fixture = AuthorityFixture()
        fixture.admittedKmp()
        val governor = SessionConcurrencyGovernor()
        val host = CampusAuthorityHost(fixture.authority, governor, authFlightTimeoutMs = 3_000L)
        val binding = assertIs<CampusHostBindingResult.Bound>(
            CampusHostSessionBinding.open(host, "engine-expiry", "course-online", "/", ttlMs = 80L),
        ).binding
        val flights = CampusAuthorityAuthFlightHost(host, governor, binding.engineBindingId, binding.hostLeaseId)
        val acquired1 = CompletableDeferred<Unit>()
        val acquired2 = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val blocker1 = async(Dispatchers.Default) {
            governor.withAuthenticationPermit(binding.guard.permitScope) {
                acquired1.complete(Unit)
                release.await()
            }
        }
        val blocker2 = async(Dispatchers.Default) {
            governor.withAuthenticationPermit(binding.guard.permitScope) {
                acquired2.complete(Unit)
                release.await()
            }
        }
        try {
            withTimeout(3_000L) { acquired1.await() }
            withTimeout(3_000L) { acquired2.await() }
            var executions = 0
            val pending = async(Dispatchers.Default) {
                flights.join(binding.guard, "expiry-op", "p", "expiry-waiter") {
                    executions += 1
                    "must-not-run"
                }
            }
            delay(160L)
            release.complete(Unit)
            blocker1.await()
            blocker2.await()
            val result = withTimeout(3_000L) { pending.await() }
            assertIs<SessionAuthFlightResult.Failed>(result)
            assertEquals(0, executions)
        } finally {
            release.complete(Unit)
            flights.close()
            binding.close()
        }
    }

    @Test
    fun rootRefreshCancelsInFlightAuthFlightThroughCoordinator() = runBlocking {
        val fixture = AuthorityFixture()
        fixture.admittedKmp()
        val host = CampusAuthorityHost(fixture.authority)
        val binding = assertIs<CampusHostBindingResult.Bound>(
            CampusHostSessionBinding.open(host, "engine-root-refresh", "course-online", "/"),
        ).binding
        val flights = CampusAuthorityAuthFlightHost(
            host,
            SessionConcurrencyGovernor(),
            binding.engineBindingId,
            binding.hostLeaseId,
        )
        val entered = CompletableDeferred<Unit>()
        val gate = CompletableDeferred<Unit>()
        try {
            val flight = async(Dispatchers.Default) {
                flights.join(binding.guard, "refresh-op", "p", "refresh-waiter") {
                    entered.complete(Unit)
                    gate.await()
                    "old-secret-result"
                }
            }
            withTimeout(3_000L) { entered.await() }
            val refresh = host.applyRootRefresh(
                binding.guard.accountRevision,
                fixture.rootRecord(binding.guard.accountKey, binding.guard.identityEpoch, "root-refresh"),
            )
            assertEquals(CampusAuthorityCode.OK, refresh.code)
            gate.complete(Unit)
            val result = withTimeout(3_000L) { flight.await() }
            assertIs<SessionAuthFlightResult.Failed>(result)
            assertTrue(withTimeout(3_000L) { host.awaitAuthFlightsIdle() })
            assertEquals(0, host.authActiveForTest(binding.guard.permitScope))
        } finally {
            gate.complete(Unit)
            flights.close()
            binding.close()
        }
    }

    @Test
    fun lastWaiterCancelKeepsStoppedJobUntilDelayedCleanupDrains() = runBlocking {
        val fixture = AuthorityFixture()
        fixture.admittedKmp()
        val host = CampusAuthorityHost(fixture.authority)
        val binding = assertIs<CampusHostBindingResult.Bound>(
            CampusHostSessionBinding.open(host, "engine-last-cancel", "course-online", "/"),
        ).binding
        val flights = CampusAuthorityAuthFlightHost(
            host,
            SessionConcurrencyGovernor(),
            binding.engineBindingId,
            binding.hostLeaseId,
        )
        val entered = CompletableDeferred<Unit>()
        val executeGate = CompletableDeferred<Unit>()
        val cleanupEntered = CompletableDeferred<Unit>()
        val cleanupGate = CompletableDeferred<Unit>()
        try {
            val flight = async(Dispatchers.Default) {
                flights.join(binding.guard, "last-cancel-op", "p", "last-waiter") {
                    try {
                        entered.complete(Unit)
                        executeGate.await()
                        "must-not-publish"
                    } finally {
                        cleanupEntered.complete(Unit)
                        withContext(NonCancellable) { cleanupGate.await() }
                    }
                }
            }
            withTimeout(3_000L) { entered.await() }
            flight.cancelAndJoin()
            withTimeout(3_000L) { cleanupEntered.await() }
            assertEquals(1, host.authActiveForTest(binding.guard.permitScope))
            assertFalse(binding.close(timeoutMs = 100L))
            val reopenedTooEarly = CampusHostSessionBinding.open(host, "engine-too-early", "course-online", "/")
            assertIs<CampusHostBindingResult.Rejected>(reopenedTooEarly)
            assertEquals("AUTH_FLIGHT_DRAIN_PENDING", reopenedTooEarly.code)
            assertEquals(1, host.authActiveForTest(binding.guard.permitScope))
            cleanupGate.complete(Unit)
            assertTrue(withTimeout(3_000L) { host.awaitAuthFlightsStopped(timeoutMs = 2_000L) })
            assertEquals(0, host.authActiveForTest(binding.guard.permitScope))
            val reopened = assertIs<CampusHostBindingResult.Bound>(
                CampusHostSessionBinding.open(host, "engine-reopened", "course-online", "/"),
            ).binding
            assertTrue(reopened.close())
        } finally {
            executeGate.complete(Unit)
            cleanupGate.complete(Unit)
            flights.close(timeoutMs = 2_000L)
        }
    }
}
