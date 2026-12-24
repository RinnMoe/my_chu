package moe.rinn.mychu.shared.campus.s4

import java.io.File
import java.nio.file.Files
import java.security.SecureRandom
import java.util.concurrent.atomic.AtomicInteger
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeout
import moe.rinn.mychu.shared.campus.authority.AndroidCampusAuthorityJournalStore
import moe.rinn.mychu.shared.campus.authority.AndroidCampusCredentialVault
import moe.rinn.mychu.shared.campus.authority.AndroidCampusAuthorityLeaseStore
import moe.rinn.mychu.shared.campus.authority.CampusAcademicRoute
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityCode
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityJournalStore
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityPhase
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityOwner
import moe.rinn.mychu.shared.campus.authority.CampusLegacyNamespaceState
import moe.rinn.mychu.shared.campus.authority.CampusPendingTransactionKind
import moe.rinn.mychu.shared.campus.authority.CampusPrivacyState
import moe.rinn.mychu.shared.campus.authority.CampusSessionAuthority
import moe.rinn.mychu.shared.campus.authority.CampusVaultCipher
import moe.rinn.mychu.shared.campus.authority.FakeOwnerSwitchPort
import moe.rinn.mychu.shared.campus.authority.FakePrivacyPort
import moe.rinn.mychu.shared.campus.authority.MemoryScopedStorePort
import moe.rinn.mychu.shared.campus.authority.SequentialCampusIds
import moe.rinn.mychu.shared.campus.authority.SyntheticUserDataStore
import moe.rinn.mychu.shared.campus.authority.TEST_CONSENT_HASH
import moe.rinn.mychu.shared.campus.authority.TEST_CONSENT_VERSION
import moe.rinn.mychu.shared.campus.s3.AndroidCampusVaultAdapter
import moe.rinn.mychu.shared.campus.s3.AndroidCampusWebViewPlatform
import moe.rinn.mychu.shared.campus.s3.CampusAuthFixture
import moe.rinn.mychu.shared.campus.s3.CampusAuthHop
import moe.rinn.mychu.shared.campus.s3.CampusAuthMaterializeReason
import moe.rinn.mychu.shared.campus.s3.CampusAuthMaterializeRequest
import moe.rinn.mychu.shared.campus.s3.CampusAuthProfiles
import moe.rinn.mychu.shared.campus.s3.CampusComposedBinding
import moe.rinn.mychu.shared.campus.s3.CampusComposedBindingResult
import moe.rinn.mychu.shared.campus.s3.CampusHostReadPayloadKind
import moe.rinn.mychu.shared.campus.s3.CampusHostStatusCode
import moe.rinn.mychu.shared.campus.s3.CampusHostWebViewService
import moe.rinn.mychu.shared.campus.s3.CampusIsolatedHostComposition
import moe.rinn.mychu.shared.campus.s3.CampusIsolatedPlatformBridge
import moe.rinn.mychu.shared.campus.s3.CampusPortalUserDto
import moe.rinn.mychu.shared.campus.s3.CampusServiceAvailability
import moe.rinn.mychu.shared.campus.s3.CampusServiceCatalog
import moe.rinn.mychu.shared.campus.s3.CampusServiceId
import moe.rinn.mychu.shared.campus.s3.CampusServices
import moe.rinn.mychu.shared.campus.s3.CampusSessionHostGate
import moe.rinn.mychu.shared.campus.s3.CampusSessionTypedHostPort
import moe.rinn.mychu.shared.campus.s3.CampusTypedHostResult
import moe.rinn.mychu.shared.campus.s3.CampusWebViewCookieSeed
import moe.rinn.mychu.shared.campus.s3.CampusWebViewIsolationStatus
import moe.rinn.mychu.shared.campus.s3.CampusWebViewLeaseRequest
import moe.rinn.mychu.shared.campus.s3.CampusWebViewPlatformStatus
import moe.rinn.mychu.shared.campus.s3.CampusWebViewRuntimeDriver
import moe.rinn.mychu.shared.campus.s3.CampusWebViewSeedLoad
import moe.rinn.mychu.shared.campus.s3.DisabledCampusSessionTypedHostPort
import moe.rinn.mychu.shared.campus.s3.encodeCampusRootCookieSeedJson
import moe.rinn.mychu.shared.campus.transport.campusNetworkPolicy
import moe.rinn.mychu.shared.campus.transport.CampusSessionProvider
import moe.rinn.mychu.shared.session.core.SessionAuthFlightRegistry
import moe.rinn.mychu.shared.session.core.SessionAuthFlightResult
import moe.rinn.mychu.shared.session.core.SessionConcurrencyGovernor
import moe.rinn.mychu.shared.session.core.SessionCookieIdentity
import moe.rinn.mychu.shared.session.core.SessionCookieJar
import moe.rinn.mychu.shared.session.core.SessionCookieCommitResult
import moe.rinn.mychu.shared.session.core.SessionHttpHeader
import moe.rinn.mychu.shared.session.core.SessionHttpMethod
import moe.rinn.mychu.shared.session.core.SessionHttpRequest
import moe.rinn.mychu.shared.session.core.SessionHttpResponse
import moe.rinn.mychu.shared.session.core.SessionHttpTransport
import moe.rinn.mychu.shared.session.core.SessionNetworkDecision
import moe.rinn.mychu.shared.session.core.SessionNetworkException
import moe.rinn.mychu.shared.session.core.SessionNetworkPolicy
import moe.rinn.mychu.shared.session.core.SessionNetworkRejectReason
import moe.rinn.mychu.shared.session.core.SessionNetworkTarget
import moe.rinn.mychu.shared.session.core.SessionOperationContract
import moe.rinn.mychu.shared.session.core.SessionOperationEffect
import moe.rinn.mychu.shared.session.core.SessionProviderId
import moe.rinn.mychu.shared.session.core.SessionReadClassification
import moe.rinn.mychu.shared.session.core.SessionReadOperation
import moe.rinn.mychu.shared.session.core.SessionReadOutcome
import moe.rinn.mychu.shared.session.core.SessionReconciliationLedger
import moe.rinn.mychu.shared.session.core.SessionRequestEngine
import moe.rinn.mychu.shared.session.core.SessionRequestFailureReason
import moe.rinn.mychu.shared.session.core.SessionScopeGuard
import moe.rinn.mychu.shared.session.core.SessionSetCookieEvent
import moe.rinn.mychu.shared.session.core.SessionTransportOutcome
import moe.rinn.mychu.shared.session.core.SessionUrl
import moe.rinn.mychu.shared.session.core.SessionWriteClassification
import moe.rinn.mychu.shared.session.core.SessionWriteOperation
import moe.rinn.mychu.shared.session.core.SessionWriteOutcome
import moe.rinn.mychu.shared.session.core.SessionGlobalPrivacyGate
import moe.rinn.mychu.shared.session.core.AtomicGuardAuthority
import moe.rinn.mychu.shared.session.core.sessionTestGuard
import moe.rinn.mychu.shared.session.core.sessionTestTarget

/** Host-JVM AES-GCM cipher with a distinct random key per instance. */
private class S4SyntheticCipher : CampusVaultCipher {
    private val random = SecureRandom()
    private val key = SecretKeySpec(ByteArray(32).also { random.nextBytes(it) }, "AES")

    override fun encrypt(plaintext: ByteArray): ByteArray {
        val iv = ByteArray(12)
        random.nextBytes(iv)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(128, iv))
        return iv + cipher.doFinal(plaintext)
    }

    override fun decrypt(ciphertext: ByteArray): ByteArray {
        require(ciphertext.size > 12)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, ciphertext.copyOfRange(0, 12)))
        return cipher.doFinal(ciphertext.copyOfRange(12, ciphertext.size))
    }
}

private class S4RecordingTransport(
    var handler: suspend (SessionHttpRequest, Int) -> SessionTransportOutcome,
) : SessionHttpTransport {
    private val mutex = Mutex()
    private val recorded = mutableListOf<SessionHttpRequest>()

    override suspend fun execute(request: SessionHttpRequest): SessionTransportOutcome {
        val index = mutex.withLock {
            recorded += request
            recorded.size
        }
        return handler(request, index)
    }

    suspend fun snapshot(): List<SessionHttpRequest> = mutex.withLock { recorded.toList() }
}

private class S4FakeWebViewDriver(
    override val namespace: String,
    override val isolationStatus: CampusWebViewIsolationStatus = CampusWebViewIsolationStatus.ISOLATED_VERIFIED,
) : CampusWebViewRuntimeDriver {
    var failClearStorage = false
    var throwOnClearStorage = false
    var cancelOnClearStorage = false

    val created = mutableListOf<String>()
    val seeded = mutableListOf<List<CampusWebViewCookieSeed>>()
    val namespaces = mutableListOf<String>()
    val destroyed = mutableListOf<String>()
    val clearedStorage = mutableListOf<String>()

    override suspend fun createInstance(instanceId: String, namespace: String): Boolean {
        created += instanceId
        namespaces += namespace
        return true
    }

    override suspend fun seedCookiesAndVerify(instanceId: String, cookies: List<CampusWebViewCookieSeed>): Boolean {
        seeded += cookies
        return true
    }

    override suspend fun loadReviewedEntry(
        instanceId: String,
        entryUrl: SessionUrl,
        navigationGeneration: Long,
    ): Boolean = true

    override suspend fun applyFixedScript(
        instanceId: String,
        scriptId: moe.rinn.mychu.shared.campus.s3.CampusFixedScriptId,
        targetUrl: SessionUrl,
        navigationGeneration: Long,
    ): Boolean = true

    override suspend fun stopLoading(instanceId: String): Boolean = true

    override suspend fun destroyInstance(instanceId: String): Boolean {
        destroyed += instanceId
        return true
    }

    override suspend fun clearIsolatedCookiesAndVerify(instanceId: String, namespace: String): Boolean = true

    override suspend fun clearIsolatedStorageAndVerify(instanceId: String, namespace: String): Boolean {
        clearedStorage += instanceId
        if (cancelOnClearStorage) throw kotlinx.coroutines.CancellationException("synthetic driver cancel")
        if (throwOnClearStorage) throw IllegalStateException("synthetic driver storage failure")
        return !failClearStorage
    }
}

class CampusS4SecurityAcceptanceTest {
    private val syncOk = moe.rinn.mychu.shared.campus.authority.CampusDirectorySync { true }

    private fun createAdapter(
        base: File,
        cipher: CampusVaultCipher,
        providerId: SessionProviderId = CampusSessionProvider.id,
    ): AndroidCampusVaultAdapter = AndroidCampusVaultAdapter.createWithTestCipher(
        baseDirectory = base,
        cipher = cipher,
        providerId = providerId,
        directorySync = syncOk,
    )

    private fun freshBase(label: String): File =
        Files.createTempDirectory("rin33-s4-$label-").toFile()

    private fun url(raw: String): SessionUrl = assertNotNull(SessionUrl.parse(raw))

    private fun rootSeed(value: String) = listOf(
        CampusWebViewCookieSeed("CASTGC", value, "ids.chd.edu.cn", "/", true, true),
    )

    private fun headerValue(request: SessionHttpRequest, name: String): String? =
        request.headers.firstOrNull { it.name.equals(name, ignoreCase = true) }?.value

    private fun casFixture(
        serviceId: CampusServiceId,
        terminalPath: String,
        cookieName: String,
        cookieValue: String,
        cookiePath: String = "/",
    ): CampusAuthFixture.Cas {
        val desc = assertNotNull(CampusServiceCatalog.descriptor(serviceId))
        val profile = assertNotNull(CampusAuthProfiles.cas(desc))
        val start = profile.startUrl
        val idsHop = url("https://ids.chd.edu.cn/authserver/login")
        val terminal = url("https://${desc.hosts.first()}$terminalPath")
        return CampusAuthFixture.Cas(
            startUrl = start,
            hops = listOf(CampusAuthHop(start, idsHop), CampusAuthHop(idsHop, terminal)),
            terminalUrl = terminal,
            terminalCookies = listOf(
                SessionSetCookieEvent(
                    SessionCookieIdentity(desc.hosts.first(), true, cookiePath, cookieName),
                    cookieValue,
                    secure = true,
                ),
            ),
        )
    }

    private class HostBundle(
        val adapter: AndroidCampusVaultAdapter,
        val comp: CampusIsolatedHostComposition,
        val driver: S4FakeWebViewDriver,
        val controller: moe.rinn.mychu.shared.campus.s3.CampusWebViewPlatformController,
        val bridge: CampusIsolatedPlatformBridge,
        val transport: S4RecordingTransport,
        val userData: SyntheticUserDataStore,
    ) {
        suspend fun closeClean() {
            comp.close()
        }
    }

    private suspend fun openAdmitted(
        adapter: AndroidCampusVaultAdapter,
        transport: S4RecordingTransport,
        userData: SyntheticUserDataStore = SyntheticUserDataStore(),
        fixturePort: moe.rinn.mychu.shared.campus.s3.CampusOfflineAuthFixturePort =
            moe.rinn.mychu.shared.campus.s3.UnavailableCampusOfflineAuthFixturePort,
        idPrefix: String = "s4",
        namespace: String = "campus-kmp-s4-v1",
        nowMs: () -> Long = { 1_000_000L },
    ): HostBundle {
        val comp = adapter.buildComposition(
            legacyProbe = { CampusLegacyNamespaceState.FRESH },
            switchPort = FakeOwnerSwitchPort(),
            privacyPort = FakePrivacyPort(userData),
            scopedPort = MemoryScopedStorePort(),
            ids = SequentialCampusIds(idPrefix),
            nowMs = nowMs,
            transport = transport,
            fixturePort = fixturePort,
        )
        assertEquals(CampusAuthorityCode.OK, comp.open().code)
        if (comp.snapshot().privacyState == CampusPrivacyState.RE_CONSENT_REQUIRED) {
            assertEquals(CampusAuthorityCode.OK, comp.grantConsent(TEST_CONSENT_VERSION, TEST_CONSENT_HASH).code)
        }
        if (comp.snapshot().owner != CampusAuthorityOwner.KMP) {
            assertTrue(comp.switchOwner(CampusAuthorityOwner.KMP).ok)
        }
        val driver = S4FakeWebViewDriver(namespace)
        val controller = AndroidCampusWebViewPlatform.createWithDriverForTest(comp, driver)
        val bridge = CampusIsolatedPlatformBridge(comp, controller, isEnabled = true)
        return HostBundle(adapter, comp, driver, controller, bridge, transport, userData)
    }

    private suspend fun bind(
        comp: CampusIsolatedHostComposition,
        engineId: String,
        service: CampusServiceId,
    ): CampusComposedBinding = assertIs<CampusComposedBindingResult.Bound>(
        comp.openStandaloneBinding(engineId, service, ttlMs = 2L * 60L * 60L * 1_000L),
    ).binding

    private fun vaultFiles(adapter: AndroidCampusVaultAdapter): List<File> =
        File(adapter.vaultDirectory, "records").listFiles().orEmpty().filter { it.isFile }

    // ------------------------------------------------------------------
    // 1. AC-01/03/04/05/09/10/11: full-chain isolated integration
    // ------------------------------------------------------------------

    @Test
    fun fullChainIsolatedIntegrationAuthRecoveryWriteBoundaryAndRevocation() = runBlocking {
        val base = freshBase("fullchain")
        try {
            val cipher = S4SyntheticCipher()
            val adapter = createAdapter(base, cipher)
            val account1 = "synthetic:rin33:s4-acct-a"
            val account2 = "synthetic:rin33:s4-acct-b"
            val userData = SyntheticUserDataStore()
            val fixtureRequests = mutableListOf<String>()
            val fixturePort = moe.rinn.mychu.shared.campus.s3.CampusOfflineAuthFixturePort { req ->
                fixtureRequests += req.reason.name
                when (req.serviceId) {
                    CampusServices.courseOnline -> casFixture(
                        CampusServices.courseOnline,
                        "/api/profile",
                        "sessionid",
                        if (req.reason == CampusAuthMaterializeReason.RECOVERY) "recovered-sid-2" else "initial-fb-1",
                    )
                    CampusServices.informationPortal -> casFixture(
                        CampusServices.informationPortal,
                        "/getLoginUser",
                        "portal_sid",
                        "portal-sid-1",
                    )
                    else -> null
                }
            }
            val transport = S4RecordingTransport { req, index ->
                when (req.url.host) {
                    "course-online.chd.edu.cn" -> {
                        val cookie = headerValue(req, "Cookie")
                        if (cookie == null || !cookie.contains("sessionid=recovered-sid-2")) {
                            SessionTransportOutcome.Response(
                                SessionHttpResponse(401, emptyList(), "expired".encodeToByteArray()),
                            )
                        } else {
                            SessionTransportOutcome.Response(
                                SessionHttpResponse(
                                    200,
                                    listOf(SessionHttpHeader("Set-Cookie", "sessionid=rotated-9; Path=/; Secure")),
                                    "{\"name\":\"student-ok\",\"token\":\"body-secret\"}".encodeToByteArray(),
                                ),
                            )
                        }
                    }
                    "portal.chd.edu.cn" -> SessionTransportOutcome.Response(
                        SessionHttpResponse(200, emptyList(), "{\"name\":\"portal-user\"}".encodeToByteArray()),
                    )
                    else -> SessionTransportOutcome.Response(
                        SessionHttpResponse(200, emptyList(), "[]".encodeToByteArray()),
                    )
                }
            }
            val comp = adapter.buildComposition(
                legacyProbe = { CampusLegacyNamespaceState.FRESH },
                switchPort = FakeOwnerSwitchPort(),
                privacyPort = FakePrivacyPort(userData),
                scopedPort = MemoryScopedStorePort(),
                ids = SequentialCampusIds("s4a"),
                nowMs = { 1_000_000L },
                transport = transport,
                fixturePort = fixturePort,
            )
            assertEquals(CampusAuthorityCode.OK, comp.open().code)
            assertEquals(CampusAuthorityCode.OK, comp.grantConsent(TEST_CONSENT_VERSION, TEST_CONSENT_HASH).code)
            assertTrue(comp.switchOwner(CampusAuthorityOwner.KMP).ok)
            userData.seed(account1)
            assertTrue(adapter.installSyntheticAccount(comp, account1, "ep-a-1", rootSeed("root-tgc-a1")).ok)

            // Vault ciphertext at rest leaks neither root cookie nor accountKey.
            val files1 = vaultFiles(adapter)
            assertEquals(1, files1.size)
            val rawVault1 = files1.single().readBytes().decodeToString()
            assertFalse(rawVault1.contains("root-tgc-a1"))
            assertFalse(rawVault1.contains(account1))

            val driver = S4FakeWebViewDriver("campus-kmp-s4-full-v1")
            val controller = AndroidCampusWebViewPlatform.createWithDriverForTest(comp, driver)
            val bridge: CampusSessionTypedHostPort = CampusIsolatedPlatformBridge(comp, controller, isEnabled = true)
            try {
                // Approved typed read over bridge with real 401 -> S2 recovery -> second send succeeds.
                val courseBinding = bind(comp, "eng-course-1", CampusServices.courseOnline)
                val read1 = bridge.executeTypedRead(
                    courseBinding.engineBindingId,
                    courseBinding.hostLeaseId,
                    "course-online.profile",
                )
                assertEquals(CampusHostStatusCode.OK, read1.status)
                assertEquals(CampusHostReadPayloadKind.COURSE_PROFILE, read1.payloadKind)
                assertEquals("student-ok", read1.displayName)
                assertFalse(read1.toString().contains("body-secret"))
                val courseSent = transport.snapshot().filter { it.url.host == "course-online.chd.edu.cn" }
                assertEquals(2, courseSent.size)
                assertEquals("sessionid=initial-fb-1", headerValue(courseSent[0], "Cookie"))
                assertTrue(headerValue(courseSent[1], "Cookie").orEmpty().contains("sessionid=recovered-sid-2"))
                // Cookie ticket persisted into jar; root cookie domain is never overwritten by service Set-Cookie.
                val courseCookieHeader = comp.cookieHeaderForTest(courseBinding, url("https://course-online.chd.edu.cn/api/profile"))
                assertTrue(courseCookieHeader.orEmpty().contains("sessionid=recovered-sid-2"))
                assertTrue(
                    comp.hasCookieRecordForScopeTest(
                        courseBinding.guard,
                        SessionCookieIdentity("course-online.chd.edu.cn", true, "/", "sessionid"),
                    ),
                )
                assertTrue("RECOVERY" in fixtureRequests)

                // WebView lease via bridge seeded from vault root cookie.
                val hallBinding = bind(comp, "eng-hall-1", CampusServices.serviceHall)
                val wv = bridge.acquireWebViewLease(
                    hallBinding.engineBindingId,
                    hallBinding.hostLeaseId,
                    CampusHostWebViewService.SERVICE_HALL,
                )
                assertEquals(CampusHostStatusCode.OK, wv.status)
                assertNotNull(wv.leaseHandle)
                assertEquals(1, controller.activeSessionCountForTest())
                assertTrue(driver.seeded.single().any { it.value == "root-tgc-a1" })

                // Unapproved writes rejected with zero network sends.
                val sendsBeforeWrite = transport.snapshot().size
                val writeUnapproved = comp.executeWrite(courseBinding, "course-online.my-courses")
                assertIs<CampusTypedHostResult.InvalidOperation>(writeUnapproved)
                assertEquals("UNREGISTERED_WRITE", writeUnapproved.reason)
                val fixturePost = bridge.executeTypedRead(
                    courseBinding.engineBindingId,
                    courseBinding.hostLeaseId,
                    "course-online.my-courses",
                )
                assertEquals(CampusHostStatusCode.UNAVAILABLE, fixturePost.status)
                assertEquals(sendsBeforeWrite, transport.snapshot().size)

                // Non-idempotent write dispatched-then-exception -> Unknown, sent once, never replayed.
                val writeTransport = S4RecordingTransport { _, _ ->
                    throw java.io.IOException("connection lost after dispatch")
                }
                val writeLedger = SessionReconciliationLedger(CampusSessionProvider.id)
                val writeGuard = sessionTestGuard(CampusSessionProvider.id, serviceId = "course-online", scopeKey = "/")
                val writeUrl = url("https://course-online.chd.edu.cn/api/submit")
                val writeContract = SessionOperationContract(
                    key = writeGuard.operationKey,
                    effect = SessionOperationEffect.NON_IDEMPOTENT_WRITE,
                    method = SessionHttpMethod.POST,
                    target = writeUrl,
                )
                val writeEngine = SessionRequestEngine(
                    providerId = CampusSessionProvider.id,
                    dispatchAuthority = AtomicGuardAuthority(writeGuard),
                    networkPolicy = SessionNetworkPolicy(
                        CampusSessionProvider.id,
                        listOf(
                            SessionNetworkTarget(
                                providerId = CampusSessionProvider.id,
                                serviceId = "course-online",
                                scheme = "https",
                                host = "course-online.chd.edu.cn",
                                port = 443,
                                pathPrefix = "/api/submit",
                                allowedMethods = setOf(SessionHttpMethod.POST),
                            ),
                        ),
                    ),
                    cookieJar = SessionCookieJar(CampusSessionProvider.id),
                    governor = SessionConcurrencyGovernor(),
                    transport = writeTransport,
                    reconciliationLedger = writeLedger,
                )
                val writeOutcome = writeEngine.executeWrite(
                    operation = SessionWriteOperation(writeContract, "course-submit"),
                    materialize = {
                        moe.rinn.mychu.shared.session.core.SessionWriteAttempt(
                            guard = writeGuard,
                            request = SessionHttpRequest(
                                providerId = writeGuard.providerId,
                                serviceId = "course-online",
                                scopeKey = "/",
                                method = SessionHttpMethod.POST,
                                url = writeUrl,
                            ),
                        )
                    },
                    classifyResponse = { SessionWriteClassification.Unknown },
                )
                assertIs<SessionWriteOutcome.Unknown>(writeOutcome)
                assertEquals(1, writeTransport.snapshot().size)
                assertEquals(1, writeLedger.visibleFor(writeGuard).size)

                // Root refresh: old fence/binding/WebView lease immediately invalidated.
                val rev = assertNotNull(comp.snapshot().accountRevision)
                assertTrue(adapter.refreshSyntheticRoot(comp, rev, rootSeed("root-tgc-a2")).ok)
                assertEquals(0, controller.activeSessionCountForTest())
                assertEquals(0, comp.webViewLeaseCountForTest())
                val staleRead = comp.executeRead(courseBinding, "course-online.profile")
                assertIs<CampusTypedHostResult.Failed>(staleRead)
                assertEquals(SessionRequestFailureReason.GUARD_NOT_CURRENT, staleRead.reason)
                assertIs<CampusWebViewSeedLoad.Unavailable>(adapter.loadRootSeedForTest(courseBinding.guard))

                // Account switch: old account secrets unaddressable, vault keeps only new record.
                val bindingBeforeSwitch = bind(comp, "eng-hall-pre", CampusServices.serviceHall)
                assertTrue(adapter.installSyntheticAccount(comp, account2, "ep-b-1", rootSeed("root-tgc-b1")).ok)
                assertTrue(driver.clearedStorage.isNotEmpty())
                assertEquals(1, vaultFiles(adapter).size)
                val rawAfterSwitch = vaultFiles(adapter).single().readBytes().decodeToString()
                assertFalse(rawAfterSwitch.contains("root-tgc-a2"))
                assertFalse(rawAfterSwitch.contains("root-tgc-b1"))
                assertIs<CampusWebViewSeedLoad.Unavailable>(
                    adapter.loadRootSeedForTest(bindingBeforeSwitch.guard),
                )

                // Restart on same directory: only acct2 root survives, old guard cannot read.
                assertTrue(comp.close())
                val adapter2 = createAdapter(base, cipher)
                val restartTransport = S4RecordingTransport { _, _ -> error("no network allowed on restart") }
                val restart = openAdmitted(adapter2, restartTransport, SyntheticUserDataStore(), idPrefix = "s4b")
                try {
                    assertEquals(account2, restart.comp.snapshot().accountKey)
                    val hall2 = bind(restart.comp, "eng-hall-restart", CampusServices.serviceHall)
                    val loaded = adapter2.loadRootSeedForTest(hall2.guard)
                    assertIs<CampusWebViewSeedLoad.Loaded>(loaded)
                    assertEquals("root-tgc-b1", loaded.cookies.single().value)
                    assertIs<CampusWebViewSeedLoad.Unavailable>(
                        adapter2.loadRootSeedForTest(bindingBeforeSwitch.guard),
                    )
                    assertEquals(0, restartTransport.snapshot().size)
                } finally {
                    restart.closeClean()
                }
            } finally {
                comp.close()
            }
        } finally {
            base.deleteRecursively()
        }
    }

    // ------------------------------------------------------------------
    // 2. AC-06: privacy withdrawal fail-closed & re-consent recovery
    // ------------------------------------------------------------------

    @Test
    fun privacyWithdrawalFailClosedAndRecovery() = runBlocking {
        val base = freshBase("privacy")
        try {
            val cipher = S4SyntheticCipher()
            val adapter = createAdapter(base, cipher)
            val account = "synthetic:rin33:s4-priv"
            val userData = SyntheticUserDataStore()
            val transport = S4RecordingTransport { req, _ ->
                SessionTransportOutcome.Response(
                    SessionHttpResponse(200, emptyList(), "{\"name\":\"reconsented-user\"}".encodeToByteArray()),
                )
            }
            val infoFixture = moe.rinn.mychu.shared.campus.s3.CampusOfflineAuthFixturePort {
                casFixture(CampusServices.informationPortal, "/getLoginUser", "portal_sid", "reconsent-portal-sid")
            }
            val h1 = openAdmitted(
                adapter,
                transport,
                userData,
                fixturePort = infoFixture,
                idPrefix = "p1",
                namespace = "campus-kmp-s4-p1",
            )
            userData.seed(account)
            assertTrue(adapter.installSyntheticAccount(h1.comp, account, "ep-p1", rootSeed("priv-root-secret")).ok)
            val hallBound = bind(h1.comp, "eng-p1b", CampusServices.serviceHall)
            val infoBound = bind(h1.comp, "eng-p1-info", CampusServices.informationPortal)
            val wv = h1.bridge.acquireWebViewLease(
                hallBound.engineBindingId,
                hallBound.hostLeaseId,
                CampusHostWebViewService.SERVICE_HALL,
            )
            assertEquals(CampusHostStatusCode.OK, wv.status)
            assertTrue(vaultFiles(adapter).isNotEmpty())
            val vaultBefore = vaultFiles(adapter).associate { it.name to it.readBytes() }
            val beforeSnap = h1.comp.snapshot()
            assertFalse(beforeSnap.requiresRelogin)

            // P1-2: even when the external WebView driver throws during storage cleanup,
            // privacy withdrawal revokes active sessions locally without setting cleanupFailed.
            h1.driver.throwOnClearStorage = true

            // Local privacy gate: withdrawal revokes in-memory bindings, WebView sessions and leases immediately,
            // without deleting vault records, account record, profile/cache, or setting requiresRelogin.
            val withdrawn = h1.comp.beginPrivacyWithdrawal()
            assertTrue(withdrawn.ok)
            assertEquals(CampusPrivacyState.RE_CONSENT_REQUIRED, h1.comp.snapshot().privacyState)
            assertEquals(beforeSnap.privacyEpoch + 1L, h1.comp.snapshot().privacyEpoch)
            assertTrue(h1.comp.snapshot().admissionBlocked)
            assertEquals(CampusAuthorityCode.PRIVACY_NOT_GRANTED, h1.comp.snapshot().blockedReason)
            assertEquals(account, h1.comp.snapshot().accountKey)
            assertEquals("ep-p1", h1.comp.snapshot().identityEpoch)
            assertFalse(h1.comp.snapshot().requiresRelogin)
            assertTrue(userData.profiles.containsKey(account))
            assertTrue(userData.rebuildableCaches.containsKey(account))
            assertEquals(0, h1.controller.activeSessionCountForTest())
            assertEquals(0, h1.comp.webViewLeaseCountForTest())
            assertEquals(0, h1.comp.activeBindingCountForTest())
            assertEquals(vaultBefore.size, vaultFiles(adapter).size)
            for ((name, bytes) in vaultBefore) {
                assertTrue(File(adapter.vaultDirectory, "records/$name").readBytes().contentEquals(bytes))
            }

            // All protected operations while withdrawn fail closed with zero network sends.
            val sendsAtWithdraw = transport.snapshot().size
            val readWhileWithdrawn = h1.bridge.executeTypedRead(
                infoBound.engineBindingId,
                infoBound.hostLeaseId,
                "information-portal.current-user",
            )
            assertTrue(readWhileWithdrawn.status != CampusHostStatusCode.OK)
            assertTrue(readWhileWithdrawn.status == CampusHostStatusCode.LEASE_REJECTED || readWhileWithdrawn.status == CampusHostStatusCode.PRIVACY_BLOCKED)
            val wvWhileWithdrawn = h1.bridge.acquireWebViewLease(
                hallBound.engineBindingId,
                hallBound.hostLeaseId,
                CampusHostWebViewService.SERVICE_HALL,
            )
            assertTrue(wvWhileWithdrawn.status != CampusHostStatusCode.OK)
            assertFalse(
                adapter.installSyntheticAccount(h1.comp, "synthetic:rin33:other", "ep-other", rootSeed("evil")).ok,
            )
            assertFalse(h1.comp.switchOwner(CampusAuthorityOwner.DART).ok)
            assertIs<CampusComposedBindingResult.Rejected>(
                h1.comp.openStandaloneBinding("eng-p1-denied", CampusServices.serviceHall),
            )
            assertEquals(sendsAtWithdraw, transport.snapshot().size)
            assertEquals(vaultBefore.size, vaultFiles(adapter).size)
            for ((name, bytes) in vaultBefore) {
                assertTrue(File(adapter.vaultDirectory, "records/$name").readBytes().contentEquals(bytes))
            }

            // Re-consent restores GRANTED immediately, without forced relogin, and without cleanupFailed lockout.
            h1.driver.throwOnClearStorage = false
            assertEquals(CampusAuthorityCode.OK, h1.comp.grantConsent("synthetic-privacy-v2", "hash-v2").code)
            assertFalse(h1.controller.isCleanupFailedForTest())
            val reconsented = h1.comp.snapshot()
            assertEquals(CampusPrivacyState.GRANTED, reconsented.privacyState)
            assertFalse(reconsented.requiresRelogin)
            assertEquals(account, reconsented.accountKey)
            assertEquals("ep-p1", reconsented.identityEpoch)
            assertFalse(reconsented.admissionBlocked)

            val freshInfo = h1.comp.openStandaloneBinding("eng-p1-reconsent-info", CampusServices.informationPortal)
            assertIs<CampusComposedBindingResult.Bound>(freshInfo)
            val readAfterReconsent = h1.bridge.executeTypedRead(
                freshInfo.binding.engineBindingId,
                freshInfo.binding.hostLeaseId,
                "information-portal.current-user",
            )
            assertEquals(CampusHostStatusCode.OK, readAfterReconsent.status)

            val freshHall = bind(h1.comp, "eng-p1-reconsent", CampusServices.serviceHall)
            val loadedSeed = adapter.loadRootSeedForTest(freshHall.guard)
            assertIs<CampusWebViewSeedLoad.Loaded>(loadedSeed)
            assertEquals("priv-root-secret", loadedSeed.cookies.single().value)
            val wvAfter = h1.bridge.acquireWebViewLease(
                freshHall.engineBindingId,
                freshHall.hostLeaseId,
                CampusHostWebViewService.SERVICE_HALL,
            )
            assertEquals(CampusHostStatusCode.OK, wvAfter.status)
            assertEquals(1, vaultFiles(adapter).size)
            assertTrue(h1.comp.close())

            // Restart after re-consent: GRANTED, account and root seed survive without re-installing account.
            val adapter2 = createAdapter(base, cipher)
            val transport2 = S4RecordingTransport { _, _ -> error("network forbidden on restart seed check") }
            val comp2 = adapter2.buildComposition(
                legacyProbe = { CampusLegacyNamespaceState.FRESH },
                switchPort = FakeOwnerSwitchPort(),
                privacyPort = FakePrivacyPort(SyntheticUserDataStore()),
                scopedPort = MemoryScopedStorePort(),
                ids = SequentialCampusIds("p-restart"),
            )
            assertEquals(CampusAuthorityCode.OK, comp2.open().code)
            try {
                assertEquals(CampusPrivacyState.GRANTED, comp2.snapshot().privacyState)
                assertEquals(account, comp2.snapshot().accountKey)
                assertFalse(comp2.snapshot().requiresRelogin)
                val freshHall2 = bind(comp2, "eng-p-restart", CampusServices.serviceHall)
                val seed2 = adapter2.loadRootSeedForTest(freshHall2.guard)
                assertIs<CampusWebViewSeedLoad.Loaded>(seed2)
                assertEquals("priv-root-secret", seed2.cookies.single().value)
                assertTrue(transport2.snapshot().isEmpty())
            } finally {
                comp2.close()
            }
        } finally {
            base.deleteRecursively()
        }
    }

    // ------------------------------------------------------------------
    // 2b. P0-1 / P0-2 / P1-1: concurrent install + withdrawal atomicity and
    // closing / legacy-unproven withdrawal guards
    // ------------------------------------------------------------------

    @Test
    fun concurrentInstallPrivacyWithdrawalAtomicityAndWithdrawalGuards() = runBlocking {
        // (a) Concurrent installAccount(B) paused right after deleteAllExcept, then privacy withdrawal:
        // the pending ACCOUNT_INSTALL intent is retained and later finalized so journal and vault never tear.
        val base = freshBase("install-withdraw")
        try {
            val cipher = S4SyntheticCipher()
            val adapter = createAdapter(base, cipher)
            val transport = S4RecordingTransport { _, _ -> okProfile("unused") }
            val userData = SyntheticUserDataStore()
            val comp = adapter.buildComposition(
                legacyProbe = { CampusLegacyNamespaceState.FRESH },
                switchPort = FakeOwnerSwitchPort(),
                privacyPort = FakePrivacyPort(userData),
                scopedPort = MemoryScopedStorePort(),
                ids = SequentialCampusIds("p0race"),
                nowMs = { 1_000_000L },
                transport = transport,
            )
            assertEquals(CampusAuthorityCode.OK, comp.open().code)
            assertEquals(CampusAuthorityCode.OK, comp.grantConsent(TEST_CONSENT_VERSION, TEST_CONSENT_HASH).code)
            assertTrue(comp.switchOwner(CampusAuthorityOwner.KMP).ok)
            val accountA = "synthetic:rin33:s4-race-a"
            val accountB = "synthetic:rin33:s4-race-b"
            assertTrue(adapter.installSyntheticAccount(comp, accountA, "ep-race-a", rootSeed("root-a")).ok)
            assertTrue(comp.close())

            val vaultDir = File(adapter.vaultDirectory, "records")
            val rawVault = AndroidCampusCredentialVault(adapter.vaultDirectory, cipher, directorySync = syncOk)
            val deleteEntered = CompletableDeferred<Unit>()
            val allowReturnFromDelete = CompletableDeferred<Unit>()
            val hookVault = object : moe.rinn.mychu.shared.campus.authority.CampusCredentialVault {
                override suspend fun put(record: moe.rinn.mychu.shared.campus.authority.CampusVaultRecord) =
                    rawVault.put(record)
                override suspend fun get(key: moe.rinn.mychu.shared.campus.authority.CampusVaultKey) =
                    rawVault.get(key)
                override suspend fun confirmDurable(
                    key: moe.rinn.mychu.shared.campus.authority.CampusVaultKey,
                    expectedPayloadDigest: String,
                ) = rawVault.confirmDurable(key, expectedPayloadDigest)
                override suspend fun delete(key: moe.rinn.mychu.shared.campus.authority.CampusVaultKey) =
                    rawVault.delete(key)
                override suspend fun deleteAll() = rawVault.deleteAll()
                override suspend fun deleteAllExcept(
                    keep: Set<moe.rinn.mychu.shared.campus.authority.CampusVaultKey>,
                ): moe.rinn.mychu.shared.campus.authority.CampusVaultDeleteAllResult {
                    val result = rawVault.deleteAllExcept(keep)
                    deleteEntered.complete(Unit)
                    allowReturnFromDelete.await()
                    return result
                }
            }
            val journalStore = AndroidCampusAuthorityJournalStore(adapter.journalDirectory, directorySync = syncOk)
            val authority = CampusSessionAuthority(
                journalStore = journalStore,
                vault = hookVault,
                legacyProbe = { CampusLegacyNamespaceState.FRESH },
                switchPort = FakeOwnerSwitchPort(),
                privacyPort = FakePrivacyPort(userData),
                scopedPort = MemoryScopedStorePort(),
                leasePort = AndroidCampusAuthorityLeaseStore(adapter.leaseDirectory),
                ids = SequentialCampusIds("p0auth"),
                nowMs = { 1_000_000L },
            )
            assertEquals(CampusAuthorityCode.OK, authority.open().code)
            try {
                val accountBKey = moe.rinn.mychu.shared.campus.authority.campusRootVaultKey(
                    CampusAuthorityOwner.KMP,
                    authority.snapshot().ownerGeneration,
                    accountB,
                    "ep-race-b",
                )
                val recordB = moe.rinn.mychu.shared.campus.authority.CampusVaultRecord(
                    accountBKey,
                    moe.rinn.mychu.shared.campus.s3.encodeCampusRootCookieSeedJson(rootSeed("root-b-secret")),
                )
                val installDeferred = async(Dispatchers.Default) {
                    authority.installAccount(accountB, "ep-race-b", recordB)
                }
                withTimeout(5_000L) { deleteEntered.await() }
                // Old account A's root was already deleted by deleteAllExcept; journal still points to A + pending B.
                val mid = authority.snapshot()
                assertEquals(accountA, mid.accountKey)
                assertEquals(CampusPendingTransactionKind.ACCOUNT_INSTALL, mid.pendingTransactionKind)
                assertEquals(CampusAuthorityCode.OK, authority.beginPrivacyWithdrawal().code)
                assertEquals(CampusPrivacyState.RE_CONSENT_REQUIRED, authority.snapshot().privacyState)
                assertEquals(CampusPendingTransactionKind.ACCOUNT_INSTALL, authority.snapshot().pendingTransactionKind)
                allowReturnFromDelete.complete(Unit)
                val installResult = withTimeout(5_000L) { installDeferred.await() }
                assertEquals(CampusAuthorityCode.OK, installResult.code)

                val afterInstall = authority.snapshot()
                assertEquals(accountB, afterInstall.accountKey)
                assertEquals("ep-race-b", afterInstall.identityEpoch)
                assertNull(afterInstall.pendingTransactionKind)
                assertEquals(CampusAuthorityPhase.ACTIVE, afterInstall.phase)
                assertEquals(CampusPrivacyState.RE_CONSENT_REQUIRED, afterInstall.privacyState)
                assertTrue(afterInstall.admissionBlocked)
                assertEquals(CampusAuthorityCode.PRIVACY_NOT_GRANTED, authority.captureFence("unified-identity").code)
                assertEquals(CampusAuthorityCode.PRIVACY_NOT_GRANTED, authority.createLease("service-hall", "/", null).code)
                val persisted = AndroidCampusAuthorityJournalStore(adapter.journalDirectory).read()
                assertIs<moe.rinn.mychu.shared.campus.authority.CampusAuthorityJournalRead.Present>(persisted)
                assertEquals(accountB, persisted.journal.account?.accountKey)
                assertNull(persisted.journal.pendingTransaction)
                assertEquals(setOf(accountBKey), vaultDir.listFiles().orEmpty().let { files ->
                    assertTrue(files.size == 1)
                    setOf(accountBKey)
                })

                assertEquals(CampusAuthorityCode.OK, authority.grantConsent(TEST_CONSENT_VERSION, TEST_CONSENT_HASH).code)
                assertEquals(CampusPrivacyState.GRANTED, authority.snapshot().privacyState)
                assertFalse(authority.snapshot().admissionBlocked)
                val journalFinal = AndroidCampusAuthorityJournalStore(adapter.journalDirectory).read()
                assertIs<moe.rinn.mychu.shared.campus.authority.CampusAuthorityJournalRead.Present>(journalFinal)
                val publishedKey = moe.rinn.mychu.shared.campus.authority.campusRootVaultKey(
                    journalFinal.journal.owner,
                    journalFinal.journal.ownerGeneration,
                    checkNotNull(journalFinal.journal.account).accountKey,
                    checkNotNull(journalFinal.journal.account).identityEpoch,
                )
                val loadedAfter = rawVault.get(publishedKey)
                assertIs<moe.rinn.mychu.shared.campus.authority.CampusVaultReadResult.Found>(loadedAfter)
                assertEquals(recordB.payloadDigest(), loadedAfter.record.payloadDigest())
                assertTrue(authority.isLeaseActive(authority.createLease("service-hall", "/", null).lease!!.leaseId))
            } finally {
                allowReturnFromDelete.complete(Unit)
                authority.close()
                comp.close()
            }

            // (b1) closing=true -> beginPrivacyWithdrawal deterministically returns AUTHORITY_CLOSING:
            // keep close() waiting on recoveryGate while a root refresh is paused inside vault.put.
            val closeBase3 = freshBase("closing-slow")
            val releasePut = CompletableDeferred<Unit>()
            try {
                val adapterS = createAdapter(closeBase3, S4SyntheticCipher())
                val storeS = AndroidCampusAuthorityJournalStore(adapterS.journalDirectory, directorySync = syncOk)
                val vaultS = AndroidCampusCredentialVault(adapterS.vaultDirectory, cipher, directorySync = syncOk)
                val entered = CompletableDeferred<Unit>()
                var pauseWrites = false
                val writerVault = object : moe.rinn.mychu.shared.campus.authority.CampusCredentialVault by vaultS {
                    override suspend fun put(record: moe.rinn.mychu.shared.campus.authority.CampusVaultRecord): moe.rinn.mychu.shared.campus.authority.CampusVaultWriteResult {
                        if (pauseWrites) {
                            entered.complete(Unit)
                            releasePut.await()
                        }
                        return vaultS.put(record)
                    }
                }
                val authW = CampusSessionAuthority(
                    journalStore = storeS,
                    vault = writerVault,
                    legacyProbe = { CampusLegacyNamespaceState.FRESH },
                    switchPort = FakeOwnerSwitchPort(),
                    privacyPort = FakePrivacyPort(SyntheticUserDataStore()),
                    scopedPort = MemoryScopedStorePort(),
                    leasePort = AndroidCampusAuthorityLeaseStore(adapterS.leaseDirectory),
                    ids = SequentialCampusIds("pclose5"),
                )
                assertEquals(CampusAuthorityCode.OK, authW.open().code)
                assertEquals(CampusAuthorityCode.OK, authW.grantConsent(TEST_CONSENT_VERSION, TEST_CONSENT_HASH).code)
                assertTrue(authW.switchOwner(CampusAuthorityOwner.KMP).ok)
                val seedAKey = moe.rinn.mychu.shared.campus.authority.campusRootVaultKey(
                    CampusAuthorityOwner.KMP,
                    authW.snapshot().ownerGeneration,
                    accountA,
                    "ep-slow-a",
                )
                assertTrue(
                    authW.installAccount(
                        accountA,
                        "ep-slow-a",
                        moe.rinn.mychu.shared.campus.authority.CampusVaultRecord(
                            seedAKey,
                            encodeCampusRootCookieSeedJson(rootSeed("slow-a")),
                        ),
                    ).ok,
                )
                pauseWrites = true
                val revW = checkNotNull(authW.snapshot().accountRevision)
                val refreshJob = async(Dispatchers.Default) {
                    val key = moe.rinn.mychu.shared.campus.authority.campusRootVaultKey(
                        CampusAuthorityOwner.KMP,
                        authW.snapshot().ownerGeneration,
                        accountA,
                        "ep-slow-a",
                    )
                    authW.applyRootRefresh(
                        revW,
                        moe.rinn.mychu.shared.campus.authority.CampusVaultRecord(
                            key,
                            encodeCampusRootCookieSeedJson(rootSeed("slow-b")),
                        ),
                    )
                }
                withTimeout(5_000L) { entered.await() }
                val closeJob = async(Dispatchers.Default) { authW.close() }
                val deadline = System.currentTimeMillis() + 5_000L
                while (authW.snapshot().blockedReason != CampusAuthorityCode.AUTHORITY_CLOSING &&
                    System.currentTimeMillis() < deadline
                ) {
                    kotlinx.coroutines.delay(10)
                }
                assertEquals(CampusAuthorityCode.AUTHORITY_CLOSING, authW.snapshot().blockedReason)
                assertEquals(CampusAuthorityCode.AUTHORITY_CLOSING, authW.beginPrivacyWithdrawal().code)
                releasePut.complete(Unit)
                refreshJob.await()
                closeJob.await()
            } finally {
                releasePut.complete(Unit)
                closeBase3.deleteRecursively()
            }

            // (b2) LEGACY_NAMESPACE_UNPROVEN -> beginPrivacyWithdrawal preserves blockedReason
            // both on the idempotent path and on the committing path (GRANTED privacy state).
            for ((index, legacyPrivacyGranted) in listOf(false, true).withIndex()) {
                val legacyBase = freshBase("legacy-unproven-$index")
                try {
                    val legacyAdapter = createAdapter(legacyBase, cipher)
                    val legacyAuth = CampusSessionAuthority(
                        journalStore = AndroidCampusAuthorityJournalStore(legacyAdapter.journalDirectory, directorySync = syncOk),
                        vault = AndroidCampusCredentialVault(legacyAdapter.vaultDirectory, cipher, directorySync = syncOk),
                        legacyProbe = { CampusLegacyNamespaceState.MIXED },
                        switchPort = FakeOwnerSwitchPort(),
                        privacyPort = FakePrivacyPort(SyntheticUserDataStore()),
                        scopedPort = MemoryScopedStorePort(),
                        leasePort = AndroidCampusAuthorityLeaseStore(legacyAdapter.leaseDirectory),
                        ids = SequentialCampusIds("plegacy$index"),
                    )
                    val openedLegacy = legacyAuth.open()
                    assertEquals(CampusAuthorityCode.LEGACY_NAMESPACE_UNPROVEN, openedLegacy.code)
                    assertEquals(CampusAuthorityCode.LEGACY_NAMESPACE_UNPROVEN, openedLegacy.snapshot.blockedReason)
                    try {
                        if (legacyPrivacyGranted) {
                            val journalStore = AndroidCampusAuthorityJournalStore(legacyAdapter.journalDirectory, directorySync = syncOk)
                            val current = (journalStore.read() as moe.rinn.mychu.shared.campus.authority.CampusAuthorityJournalRead.Present).journal
                            assertTrue(
                                journalStore.compareAndSwap(
                                    current.journalSeq,
                                    current.copy(
                                        journalSeq = current.journalSeq + 1L,
                                        phase = CampusAuthorityPhase.BLOCKED,
                                        privacy = current.privacy.copy(
                                            state = CampusPrivacyState.GRANTED,
                                            consentVersion = "legacy-test",
                                            consentHash = "legacy-hash",
                                            cleanup = null,
                                        ),
                                    ),
                                ) == moe.rinn.mychu.shared.campus.authority.CampusAuthorityJournalWrite.APPLIED,
                            )
                            legacyAuth.close()
                            val reopened = CampusSessionAuthority(
                                journalStore = journalStore,
                                vault = AndroidCampusCredentialVault(legacyAdapter.vaultDirectory, cipher, directorySync = syncOk),
                                legacyProbe = { CampusLegacyNamespaceState.MIXED },
                                switchPort = FakeOwnerSwitchPort(),
                                privacyPort = FakePrivacyPort(SyntheticUserDataStore()),
                                scopedPort = MemoryScopedStorePort(),
                                leasePort = AndroidCampusAuthorityLeaseStore(legacyAdapter.leaseDirectory),
                                ids = SequentialCampusIds("plegacy-r$index"),
                            )
                            assertEquals(CampusAuthorityCode.LEGACY_NAMESPACE_UNPROVEN, reopened.open().code)
                            try {
                                assertEquals(CampusAuthorityCode.OK, reopened.beginPrivacyWithdrawal().code)
                                assertEquals(CampusAuthorityCode.LEGACY_NAMESPACE_UNPROVEN, reopened.snapshot().blockedReason)
                                assertTrue(reopened.snapshot().admissionBlocked)
                                assertEquals(CampusAuthorityCode.LEGACY_NAMESPACE_UNPROVEN, reopened.captureFence("svc").code)
                            } finally {
                                reopened.close()
                            }
                            continue
                        }
                        assertEquals(CampusAuthorityCode.OK, legacyAuth.beginPrivacyWithdrawal().code)
                        assertEquals(CampusAuthorityCode.LEGACY_NAMESPACE_UNPROVEN, legacyAuth.snapshot().blockedReason)
                        assertTrue(legacyAuth.snapshot().admissionBlocked)
                        assertEquals(CampusAuthorityCode.LEGACY_NAMESPACE_UNPROVEN, legacyAuth.captureFence("svc").code)
                    } finally {
                        legacyAuth.close()
                    }
                } finally {
                    legacyBase.deleteRecursively()
                }
            }
        } finally {
            base.deleteRecursively()
        }
    }

    // ------------------------------------------------------------------
    // 3. Cross-provider isolation & RIN-104 contract stability
    // ------------------------------------------------------------------

    @Test
    fun crossProviderIsolationAndRin104ContractStability() = runBlocking {
        val providerA = SessionProviderId.trustedHostBinding("campus")
        val providerB = SessionProviderId.trustedHostBinding("synthetic-provider-b")
        val base = freshBase("cross-provider")
        try {
            // Chaoxing namespace collision is rejected outright by the isolated adapter.
            assertFailsWith<IllegalArgumentException> {
                AndroidCampusVaultAdapter.createWithTestCipher(base, S4SyntheticCipher(), SessionProviderId("chaoxing"))
            }
            assertFailsWith<IllegalArgumentException> {
                AndroidCampusVaultAdapter.createWithTestCipher(
                    base,
                    S4SyntheticCipher(),
                    SessionProviderId("synthetic-chaoxing"),
                )
            }

            // Side-by-side vault adapters on one base directory: disjoint journal/vault/lease namespaces.
            val adapterA = createAdapter(base, S4SyntheticCipher(), providerA)
            val adapterB = createAdapter(base, S4SyntheticCipher(), providerB)
            assertTrue(adapterA.namespaceDirectory.canonicalFile != adapterB.namespaceDirectory.canonicalFile)
            assertTrue(adapterA.journalDirectory.canonicalFile != adapterB.journalDirectory.canonicalFile)
            assertTrue(adapterA.vaultDirectory.canonicalFile != adapterB.vaultDirectory.canonicalFile)
            assertTrue(adapterA.leaseDirectory.canonicalFile != adapterB.leaseDirectory.canonicalFile)

            val sharedAccount = "synthetic:rin33:shared-account"
            val tA = S4RecordingTransport { _, _ -> okProfile("user-A") }
            val tB = S4RecordingTransport { _, _ -> okProfile("user-B") }
            val fixA = moe.rinn.mychu.shared.campus.s3.CampusOfflineAuthFixturePort { req ->
                casFixture(CampusServices.informationPortal, "/getLoginUser", "portal_sid", "cookie-A")
            }
            val fixB = moe.rinn.mychu.shared.campus.s3.CampusOfflineAuthFixturePort { req ->
                casFixture(CampusServices.informationPortal, "/getLoginUser", "portal_sid", "cookie-B")
            }
            val hA = openAdmitted(adapterA, tA, SyntheticUserDataStore(), fixturePort = fixA, idPrefix = "pa", namespace = "campus-kmp-ns-a")
            val hB = openAdmitted(adapterB, tB, SyntheticUserDataStore(), fixturePort = fixB, idPrefix = "pb", namespace = "campus-kmp-ns-b")
            try {
                hA.userData.seed(sharedAccount)
                hB.userData.seed(sharedAccount)
                assertTrue(adapterA.installSyntheticAccount(hA.comp, sharedAccount, "ep-shared", rootSeed("root-A")).ok)
                assertTrue(adapterB.installSyntheticAccount(hB.comp, sharedAccount, "ep-shared", rootSeed("root-B")).ok)
                assertEquals(sharedAccount, hA.comp.snapshot().accountKey)
                assertEquals(sharedAccount, hB.comp.snapshot().accountKey)
                assertTrue(adapterA.journalDirectory.walkTopDown().any { it.isFile })
                assertTrue(adapterB.journalDirectory.walkTopDown().any { it.isFile })

                // Distinct authority journals on disk, isolated by namespace directory.
                val jA = AndroidCampusAuthorityJournalStore(adapterA.journalDirectory).read()
                val jB = AndroidCampusAuthorityJournalStore(adapterB.journalDirectory).read()
                assertTrue(jA is moe.rinn.mychu.shared.campus.authority.CampusAuthorityJournalRead.Present)
                assertTrue(jB is moe.rinn.mychu.shared.campus.authority.CampusAuthorityJournalRead.Present)

                val bindA = bind(hA.comp, "eng-shared", CampusServices.informationPortal)
                val bindB = bind(hB.comp, "eng-shared", CampusServices.informationPortal)
                assertEquals(bindA.guard.accountKey, bindB.guard.accountKey)
                assertEquals(bindA.guard.serviceId, bindB.guard.serviceId)
                assertTrue(bindA.hostLeaseId != bindB.hostLeaseId)

                // WebView namespaces for two separate controllers on campus provider cannot be opened at once
                // only within one controller namespace; two distinct controllers with distinct namespaces both open.
                val openA = hA.controller.openSession(bindA, CampusWebViewLeaseRequest(CampusServices.serviceHall, bindA.engineBindingId))
                assertFalse(openA.ok)
                val hallA = bind(hA.comp, "eng-wv-a", CampusServices.serviceHall)
                val wvA = hA.controller.openSession(hallA, CampusWebViewLeaseRequest(CampusServices.serviceHall, hallA.engineBindingId))
                assertTrue(wvA.ok)
                assertEquals("campus-kmp-ns-a", hA.driver.namespaces.single())

                // S3 composition runtime is compiled against CampusSessionProvider.id ("campus");
                // a second provider adapter's seed port refuses that guard (no cross-provider root leak).
                val hallB = bind(hB.comp, "eng-wv-b", CampusServices.serviceHall)
                val seedB = adapterB.loadRootSeedForTest(hallB.guard)
                assertIs<CampusWebViewSeedLoad.Unavailable>(seedB)
                assertEquals("ROOT_SEED_GUARD_MISMATCH", seedB.code)
                val wvBBlocked = hB.controller.openSession(
                    hallB,
                    CampusWebViewLeaseRequest(CampusServices.serviceHall, hallB.engineBindingId),
                )
                assertFalse(wvBBlocked.ok)
                val sendsBeforeForeign = tB.snapshot().size
                val foreignInA = hA.comp.injectNonCampusGuardTest(
                    hallB.guard.copy(providerId = providerB),
                    "information-portal.current-user",
                )
                assertIs<CampusTypedHostResult.InvalidOperation>(foreignInA)
                assertEquals("provider_mismatch", foreignInA.reason)
                assertEquals(sendsBeforeForeign, tB.snapshot().size)

                // Single-provider account switch on A revokes A's WebView lease/fences; B stays active and healthy.
                assertTrue(adapterA.installSyntheticAccount(hA.comp, sharedAccount, "ep-shared-a2", rootSeed("root-A2")).ok)
                val staleA = hA.comp.executeRead(bindA, "information-portal.current-user")
                assertIs<CampusTypedHostResult.Failed>(staleA)
                assertEquals(0, hA.controller.activeSessionCountForTest())
                val stillOkB = hB.comp.executeRead(bindB, "information-portal.current-user")
                assertIs<CampusTypedHostResult.Success<CampusPortalUserDto>>(stillOkB)
                assertEquals("user-B", stillOkB.value.displayName)
                assertTrue(vaultFiles(adapterB).isNotEmpty())
                assertEquals(sharedAccount, hB.comp.snapshot().accountKey)

                // Provider-bound cookie jars / tickets / auth flights / global privacy gate.
                val jarA = SessionCookieJar(providerA, CampusSessionProvider.rootCookieDomains)
                val jarB = SessionCookieJar(providerB, CampusSessionProvider.rootCookieDomains)
                val gA = bindA.guard
                val gB = gA.copy(providerId = providerB)
                val reqA = SessionHttpRequest(gA.providerId, "information-portal", "/", SessionHttpMethod.GET, url("https://portal.chd.edu.cn/getLoginUser"))
                val reqB = reqA.copy(providerId = providerB)
                val ticketA = jarA.issueDispatchTicket(gA, reqA)
                val ticketB = jarB.issueDispatchTicket(gB, reqB)
                val evA = listOf(SessionSetCookieEvent(SessionCookieIdentity("portal.chd.edu.cn", true, "/", "sid"), "val-A", secure = true))
                val evB = listOf(SessionSetCookieEvent(SessionCookieIdentity("portal.chd.edu.cn", true, "/", "sid"), "val-B", secure = true))
                assertIs<SessionCookieCommitResult.Applied>(jarA.commit(ticketA, gA, evA, 10L))
                assertIs<SessionCookieCommitResult.Applied>(jarB.commit(ticketB, gB, evB, 10L))
                assertEquals("sid=val-A", jarA.cookieHeaderFor(gA, reqA, 10L))
                assertEquals("sid=val-B", jarB.cookieHeaderFor(gB, reqB, 10L))
                assertNull(jarA.cookieHeaderFor(gB, reqA, 10L))
                assertNull(jarB.cookieHeaderFor(gA, reqB, 10L))

                // Auth-flight registries keyed by provider never coalesce across providers.
                val flightRegA = SessionAuthFlightRegistry(providerA, AtomicGuardAuthority(gA), SessionConcurrencyGovernor())
                val flightRegB = SessionAuthFlightRegistry(providerB, AtomicGuardAuthority(gB), SessionConcurrencyGovernor())
                val enteredA = CompletableDeferred<Unit>()
                val gateA = CompletableDeferred<Unit>()
                val flightA = async(Dispatchers.Default) {
                    flightRegA.join(gA, "exchange", "p1") {
                        enteredA.complete(Unit)
                        gateA.await()
                        "token-A"
                    }
                }
                withTimeout(5_000L) { enteredA.await() }
                val flightB = withTimeout(5_000L) {
                    flightRegB.join(gB, "exchange", "p2") { "token-B" }
                }
                assertEquals("token-B", flightB.value)
                assertFalse(flightA.isCompleted)
                gateA.complete(Unit)
                assertEquals("token-A", withTimeout(5_000L) { flightA.await() }.value)

                // Global privacy gate blocks both providers simultaneously without merging state.
                val globalGate = SessionGlobalPrivacyGate()
                val engineA = SessionRequestEngine(
                    providerId = providerA,
                    dispatchAuthority = AtomicGuardAuthority(gA, globalGate),
                    networkPolicy = SessionNetworkPolicy(
                        providerA,
                        listOf(sessionTestTarget(providerA, serviceId = "information-portal", host = "portal.chd.edu.cn", pathPrefix = "/")),
                    ),
                    cookieJar = jarA,
                    governor = SessionConcurrencyGovernor(),
                    transport = tA,
                    reconciliationLedger = SessionReconciliationLedger(providerA),
                )
                val engineB = SessionRequestEngine(
                    providerId = providerB,
                    dispatchAuthority = AtomicGuardAuthority(gB, globalGate),
                    networkPolicy = SessionNetworkPolicy(
                        providerB,
                        listOf(sessionTestTarget(providerB, serviceId = "information-portal", host = "portal.chd.edu.cn", pathPrefix = "/")),
                    ),
                    cookieJar = jarB,
                    governor = SessionConcurrencyGovernor(),
                    transport = tB,
                    reconciliationLedger = SessionReconciliationLedger(providerB),
                )
                globalGate.block()
                val readBlockedA = engineA.executeRead(
                    SessionReadOperation(
                        SessionOperationContract(gA.operationKey, SessionOperationEffect.READ_ONLY, SessionHttpMethod.GET, reqA.url),
                    ),
                    { _, _ -> moe.rinn.mychu.shared.session.core.SessionReadAttempt(gA, reqA) },
                )
                val readBlockedB = engineB.executeRead(
                    SessionReadOperation(
                        SessionOperationContract(gB.operationKey, SessionOperationEffect.READ_ONLY, SessionHttpMethod.GET, reqB.url),
                    ),
                    { _, _ -> moe.rinn.mychu.shared.session.core.SessionReadAttempt(gB, reqB) },
                )
                assertEquals(SessionRequestFailureReason.PRIVACY_BLOCKED, (readBlockedA as SessionReadOutcome.Failed).reason)
                assertEquals(SessionRequestFailureReason.PRIVACY_BLOCKED, (readBlockedB as SessionReadOutcome.Failed).reason)
            } finally {
                hA.closeClean()
                hB.closeClean()
            }

            // RIN-104 contract surface stability: public typed host port, gate version, default-off disabled port.
            assertEquals(1L, CampusSessionHostGate.PROTOCOL_VERSION)
            val disabled = DisabledCampusSessionTypedHostPort
            assertFalse(disabled.isEnabled)
            assertEquals(18, disabled.availabilitySummary().totalServices)
            assertEquals(4, disabled.availabilitySummary().typedServiceCount)
            assertEquals(3, disabled.availabilitySummary().webViewServiceCount)
            assertEquals(1, disabled.availabilitySummary().rootOnlyServiceCount)
            assertEquals(10, disabled.availabilitySummary().unavailableServiceCount)
            val disabledRead = disabled.executeTypedRead("eng", "lease", "information-portal.current-user")
            assertEquals(CampusHostStatusCode.DISABLED, disabledRead.status)
            assertEquals("CAMPUS_SESSION_DISABLED", disabledRead.code)
            assertTrue(CampusSessionTypedHostPort::class.java.isInterface)
            assertTrue(CampusWebViewCookieSeed("CASTGC", "super-secret", "ids.chd.edu.cn", "/", true, true).toString().contains("<redacted>"))
        } finally {
            base.deleteRecursively()
        }
    }

    private fun okProfile(name: String): SessionTransportOutcome = SessionTransportOutcome.Response(
        SessionHttpResponse(200, emptyList(), "{\"name\":\"$name\"}".encodeToByteArray()),
    )

    // ------------------------------------------------------------------
    // 4. 18-service T2 hard gate, zero exceptions & RIN-40 offline contract
    // ------------------------------------------------------------------

    @Test
    fun serviceCatalogT2HardGateZeroExceptionsAndRin40OfflineContract() = runBlocking {
        val expectedIds = setOf(
            "unified-identity", "information-portal", "course-online", "tronclass-mobile",
            "classroom-recording", "sports-portal", "experiment-course-selection", "academic-affairs",
            "graduate-academic-affairs", "campus-app", "room-reservation", "roomis-schedule",
            "library-opac", "quality-assurance", "mobile-campus", "commuter-bus",
            "network-self-service", "service-hall",
        )
        assertEquals(18, CampusServices.all.size)
        assertEquals(expectedIds, CampusServices.all.map { it.value }.toSet())
        assertEquals(18, CampusServiceCatalog.all.size)
        assertEquals(expectedIds, CampusServiceCatalog.all.map { it.id.value }.toSet())

        val matrix = CampusServiceCatalog.availabilityMatrix()
        assertEquals(4, matrix.count { it.availability == CampusServiceAvailability.OFFLINE_TYPED_IMPLEMENTED })
        assertEquals(3, matrix.count { it.availability == CampusServiceAvailability.OFFLINE_WEBVIEW_IMPLEMENTED })
        assertEquals(1, matrix.count { it.availability == CampusServiceAvailability.HOST_ROOT_IDENTITY_ONLY })
        assertEquals(10, matrix.count { it.availability == CampusServiceAvailability.UNAVAILABLE })
        assertEquals(
            setOf("information-portal", "course-online", "graduate-academic-affairs", "roomis-schedule"),
            matrix.filter { it.availability == CampusServiceAvailability.OFFLINE_TYPED_IMPLEMENTED }.map { it.serviceId.value }.toSet(),
        )
        assertEquals(
            setOf("tronclass-mobile", "sports-portal", "service-hall"),
            matrix.filter { it.availability == CampusServiceAvailability.OFFLINE_WEBVIEW_IMPLEMENTED }.map { it.serviceId.value }.toSet(),
        )
        assertEquals(
            setOf("unified-identity"),
            matrix.filter { it.availability == CampusServiceAvailability.HOST_ROOT_IDENTITY_ONLY }.map { it.serviceId.value }.toSet(),
        )

        // Default compatibility manifest is empty: policy without targets rejects everything; even with
        // reviewed HTTPS targets, plaintext HTTP and TLS exceptions are rejected.
        val defaultPolicy = campusNetworkPolicy()
        assertTrue(defaultPolicy.evaluate(url("https://portal.chd.edu.cn/getLoginUser"), SessionHttpMethod.GET, "information-portal") is SessionNetworkDecision.Rejected)
        assertEquals(
            SessionNetworkRejectReason.HTTPS_REQUIRED,
            (defaultPolicy.evaluate(url("http://bkjw.chd.edu.cn/"), SessionHttpMethod.GET, "academic-affairs") as SessionNetworkDecision.Rejected).reason,
        )
        assertTrue(CampusServiceCatalog.networkTargets().all { it.scheme == "https" })
        assertTrue(CampusServiceCatalog.networkTargets().none { it.serviceId in setOf("academic-affairs", "experiment-course-selection", "library-opac") })
        assertTrue(CampusServiceCatalog.networkTargets().none { it.pathPrefix == "/api/my-courses" })
        assertFailsWith<IllegalArgumentException> {
            SessionNetworkException("tls-bad", CampusSessionProvider.id, "x", "https", "ids.chd.edu.cn", 443, "/", true, 99_999L)
        }
        // Unapproved HTTP exception still fails closed even when exact plaintext target is listed.
        val httpTarget = SessionNetworkTarget(
            CampusSessionProvider.id, "academic-affairs", "http", "bkjw.chd.edu.cn", 80, "/",
            setOf(SessionHttpMethod.GET),
        )
        val unapprovedPolicy = SessionNetworkPolicy(
            providerId = CampusSessionProvider.id,
            targets = listOf(httpTarget),
            exceptions = listOf(
                SessionNetworkException("unapproved", CampusSessionProvider.id, "academic-affairs", "http", "bkjw.chd.edu.cn", 80, "/", false, 99_999L),
            ),
            nowMs = { 1_000L },
        )
        assertEquals(
            SessionNetworkRejectReason.EXCEPTION_NOT_APPROVED,
            (unapprovedPolicy.evaluate(url("http://bkjw.chd.edu.cn/"), SessionHttpMethod.GET, "academic-affairs") as SessionNetworkDecision.Rejected).reason,
        )
        assertEquals(
            SessionNetworkRejectReason.HTTPS_REQUIRED,
            (campusNetworkPolicy(listOf(httpTarget)).evaluate(url("http://bkjw.chd.edu.cn/"), SessionHttpMethod.GET, "academic-affairs") as SessionNetworkDecision.Rejected).reason,
        )

        val base = freshBase("catalog")
        try {
            val adapter = createAdapter(base, S4SyntheticCipher())
            val transport = S4RecordingTransport { _, _ -> error("fail-closed gate must never send network") }
            val h = openAdmitted(adapter, transport, idPrefix = "cat", namespace = "campus-kmp-s4-cat")
            try {
                assertTrue(adapter.installSyntheticAccount(h.comp, "synthetic:rin33:cat", "ep-cat", rootSeed("root-cat")).ok)
                val bindInfo = bind(h.comp, "eng-cat-info", CampusServices.informationPortal)
                val bindHall = bind(h.comp, "eng-cat-hall", CampusServices.serviceHall)
                assertEquals(CampusHostStatusCode.UNAVAILABLE, h.bridge.executeTypedRead(bindHall.engineBindingId, bindHall.hostLeaseId, "campus-app.home-apps").status)
                assertEquals(CampusHostStatusCode.UNAVAILABLE, h.bridge.executeTypedRead(bindHall.engineBindingId, bindHall.hostLeaseId, "course-online.my-courses").status)
                val crossBinding = h.comp.executeRead(bindHall, "information-portal.current-user")
                assertIs<CampusTypedHostResult.InvalidOperation>(crossBinding)
                assertEquals("scope_mismatch", crossBinding.reason)
                assertEquals(0, transport.snapshot().size)

                // Plaintext services & fixture-only / unregistered operations never send.
                for ((service, rawHttp) in listOf(
                    CampusServices.academicAffairs to "http://bkjw.chd.edu.cn/",
                    CampusServices.experimentCourseSelection to "http://chdsyxk.chd.edu.cn:8088/apk/App/Customer/index/index.html",
                    CampusServices.libraryOpac to "http://opac.chd.edu.cn/",
                )) {
                    assertEquals(CampusServiceAvailability.UNAVAILABLE, CampusServiceCatalog.descriptor(service)?.availability)
                    val b = bind(h.comp, "eng-${service.value}", service)
                    val res = h.comp.executeRead(b, "nonexistent.operation")
                    assertIs<CampusTypedHostResult.InvalidOperation>(res)
                    assertTrue(
                        defaultPolicy.evaluate(url(rawHttp), SessionHttpMethod.GET, service.value) is SessionNetworkDecision.Rejected,
                    )
                }

                // RIN-40 offline contract: default route OFFLINE; unverified protocol/identity rejected by name.
                assertEquals(CampusAcademicRoute.OFFLINE, h.comp.snapshot().academicRoute)
                val routeGenBefore = h.comp.snapshot().routeGeneration
                val beforeSends = transport.snapshot().size
                assertEquals(
                    CampusAuthorityCode.PROTOCOL_UNVERIFIED,
                    h.comp.requestAcademicRoute(CampusAcademicRoute.T2_KMP_HOST).code,
                )
                assertEquals(
                    CampusAuthorityCode.PROTOCOL_UNVERIFIED,
                    h.comp.requestAcademicRoute(CampusAcademicRoute.T1_READ_ONLY, protocolVerified = false, identityVerified = true).code,
                )
                assertEquals(
                    CampusAuthorityCode.IDENTITY_UNVERIFIED,
                    h.comp.requestAcademicRoute(CampusAcademicRoute.T1_READ_ONLY, protocolVerified = true, identityVerified = false).code,
                )
                assertEquals(CampusAcademicRoute.OFFLINE, h.comp.snapshot().academicRoute)
                assertEquals(routeGenBefore, h.comp.snapshot().routeGeneration)
                assertEquals(beforeSends, transport.snapshot().size)

                // Verified protocol + independently verified identity may switch route, monotonically fencing old guards.
                assertTrue(h.comp.requestAcademicRoute(CampusAcademicRoute.T1_READ_ONLY, protocolVerified = true, identityVerified = true).ok)
                assertEquals(CampusAcademicRoute.T1_READ_ONLY, h.comp.snapshot().academicRoute)
                assertTrue(h.comp.snapshot().routeGeneration > routeGenBefore)
                assertIs<CampusTypedHostResult.Failed>(h.comp.executeRead(bindInfo, "information-portal.current-user"))
                assertTrue(h.comp.requestAcademicRoute(CampusAcademicRoute.OFFLINE).ok)
                assertEquals(CampusAcademicRoute.OFFLINE, h.comp.snapshot().academicRoute)
            } finally {
                h.closeClean()
            }
        } finally {
            base.deleteRecursively()
        }
    }

    // ------------------------------------------------------------------
    // 5. Cross-platform purity & default-off gate static checks (AC-15)
    // ------------------------------------------------------------------

    @Test
    fun commonMainPurityAndDefaultOffGateStaticCheck() {
        val start = File(System.getProperty("user.dir")).canonicalFile
        var dir: File? = start
        var repoRoot: File? = null
        while (dir != null) {
            if (File(dir, "android/shared/src/commonMain").isDirectory && File(dir, "lib/capabilities/campus_session_kmp").isDirectory) {
                repoRoot = dir
                break
            }
            dir = dir.parentFile
        }
        val root = assertNotNull(repoRoot, "could not locate repository root from $start")

        val scanRoots = listOf(
            File(root, "android/shared/src/commonMain/kotlin/moe/rinn/mychu/shared/campus"),
            File(root, "android/shared/src/commonMain/kotlin/moe/rinn/mychu/shared/session/core"),
        )
        val files = scanRoots.flatMap { base ->
            assertTrue(base.isDirectory, "missing scan root ${base.absolutePath}")
            base.walkTopDown().filter { it.isFile && it.extension == "kt" }.toList()
        }
        assertTrue(files.size >= 30, "expected campus+session core files, got ${files.size}")
        val forbiddenPrefixes = listOf("import android.", "import androidx.", "import io.flutter.", "import java.io.File")
        for (file in files) {
            val text = file.readText(Charsets.UTF_8)
            for (line in text.lineSequence()) {
                val trimmed = line.trimStart()
                for (forbidden in forbiddenPrefixes) {
                    assertFalse(
                        trimmed.startsWith(forbidden),
                        "forbidden import '$forbidden' found in ${file.relativeTo(root)}: $line",
                    )
                }
            }
            assertFalse(text.contains("java.io.File"), "java.io.File reference found in ${file.relativeTo(root)}")
        }

        assertFalse(CampusSessionHostGate.DEFAULT_ENABLED)
        assertFalse(CampusSessionHostGate.isRegistrationAllowed(enabled = false, buildType = "debug"))
        assertFalse(CampusSessionHostGate.isRegistrationAllowed(enabled = true, buildType = "release"))
        assertFalse(CampusSessionHostGate.isRegistrationAllowed(enabled = false, buildType = "release"))
        assertTrue(CampusSessionHostGate.isRegistrationAllowed(enabled = true, buildType = "debug"))

        val clientDart = File(root, "lib/capabilities/campus_session_kmp/campus_session_kmp_client.dart").readText(Charsets.UTF_8)
        assertTrue(Regex("""const\s+bool\s+kEnableKmpCampusSession\s*=\s*false\s*;""").containsMatchIn(clientDart))
        for (rel in listOf(
            "android/app/src/main/kotlin/moe/rinn/mychu/MainActivity.kt",
            "android/app/src/main/kotlin/moe/rinn/mychu/AppContainer.kt",
            "android/shared/src/commonMain/kotlin/moe/rinn/mychu/shared/SharedAppContainer.kt",
        )) {
            val text = File(root, rel).readText(Charsets.UTF_8)
            assertFalse(text.contains("CampusSessionTypedRegistration"), "$rel must not wire CampusSessionTypedRegistration")
            assertFalse(text.contains("CampusIsolatedHostComposition"), "$rel must not wire CampusIsolatedHostComposition")
        }
    }
}
