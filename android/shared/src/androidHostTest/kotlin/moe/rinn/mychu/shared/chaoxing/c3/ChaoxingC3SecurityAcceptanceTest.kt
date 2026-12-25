package moe.rinn.mychu.shared.chaoxing.c3

import java.io.File
import java.nio.file.Files
import java.security.MessageDigest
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
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import moe.rinn.mychu.shared.campus.authority.AndroidCampusAuthorityJournalStore
import moe.rinn.mychu.shared.campus.authority.AndroidCampusAuthorityLeaseStore
import moe.rinn.mychu.shared.campus.authority.AndroidCampusCredentialVault
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityCode
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityOwner
import moe.rinn.mychu.shared.campus.authority.CampusLegacyNamespaceState
import moe.rinn.mychu.shared.campus.authority.CampusPrivacyState
import moe.rinn.mychu.shared.campus.authority.CampusVaultCipher
import moe.rinn.mychu.shared.campus.authority.FakeOwnerSwitchPort
import moe.rinn.mychu.shared.campus.authority.MemoryScopedStorePort
import moe.rinn.mychu.shared.campus.authority.SequentialCampusIds
import moe.rinn.mychu.shared.campus.s3.AndroidCampusVaultAdapter
import moe.rinn.mychu.shared.campus.s3.CampusComposedBindingResult
import moe.rinn.mychu.shared.campus.s3.CampusIsolatedHostComposition
import moe.rinn.mychu.shared.campus.s3.CampusIsolatedHostConfig
import moe.rinn.mychu.shared.campus.s3.CampusServiceId
import moe.rinn.mychu.shared.campus.s3.CampusServices
import moe.rinn.mychu.shared.campus.s3.CampusTypedHostResult
import moe.rinn.mychu.shared.campus.s3.CampusWebViewCookieSeed
import moe.rinn.mychu.shared.campus.s3.CampusWebViewLeaseRequest
import moe.rinn.mychu.shared.campus.s3.CampusWebViewLeaseResult
import moe.rinn.mychu.shared.campus.s3.CampusWebViewSeedLoad
import moe.rinn.mychu.shared.campus.s3.encodeCampusRootCookieSeedJson
import moe.rinn.mychu.shared.campus.transport.CampusSessionProvider
import moe.rinn.mychu.shared.chaoxing.auth.ChaoxingLoginCandidate
import moe.rinn.mychu.shared.chaoxing.auth.ChaoxingSessionVerifier
import moe.rinn.mychu.shared.chaoxing.auth.ChaoxingVerifyResult
import moe.rinn.mychu.shared.chaoxing.authority.AndroidChaoxingVaultAdapter
import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingLegacyNamespaceProbe
import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingLegacyStorageObservation
import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingRootCookieLoadResult
import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingSessionProvider
import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingStoredCookie
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingBridgeStatus
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingBridgeWebViewPage
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingHostFailureCode
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingIsolatedHostComposition
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingIsolatedHostConfig
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingIsolatedPlatformBridge
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingSessionHostGate
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingTypedReadResult
import moe.rinn.mychu.shared.chaoxing.transport.ChaoxingServiceCatalog
import moe.rinn.mychu.shared.chaoxing.transport.ChaoxingServiceId
import moe.rinn.mychu.shared.chaoxing.webview.AndroidChaoxingWebViewPlatform
import moe.rinn.mychu.shared.chaoxing.webview.ChaoxingWebViewAcquireResult
import moe.rinn.mychu.shared.chaoxing.webview.ChaoxingWebViewIsolationStatus
import moe.rinn.mychu.shared.chaoxing.webview.ChaoxingWebViewPageId
import moe.rinn.mychu.shared.chaoxing.webview.validateChaoxingWebViewNamespace
import moe.rinn.mychu.shared.session.core.SessionGlobalPrivacyCoordinator
import moe.rinn.mychu.shared.session.core.SessionGlobalPrivacyGate
import moe.rinn.mychu.shared.session.core.SessionHttpHeader
import moe.rinn.mychu.shared.session.core.SessionHttpMethod
import moe.rinn.mychu.shared.session.core.SessionHttpRequest
import moe.rinn.mychu.shared.session.core.SessionHttpResponse
import moe.rinn.mychu.shared.session.core.SessionHttpTransport
import moe.rinn.mychu.shared.session.core.SessionPrivacyParticipant
import moe.rinn.mychu.shared.session.core.SessionRequestFailureReason
import moe.rinn.mychu.shared.session.core.SessionTransportOutcome

private class C3TestAesGcmCipher(
    seed: Byte,
) : CampusVaultCipher {
    private val key = SecretKeySpec(ByteArray(32) { (it * 17 + seed).toByte() }, "AES")
    private val random = SecureRandom()

    override fun encrypt(plaintext: ByteArray): ByteArray {
        val iv = ByteArray(12).also { random.nextBytes(it) }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(128, iv))
        return iv + cipher.doFinal(plaintext)
    }

    override fun decrypt(ciphertext: ByteArray): ByteArray {
        val iv = ciphertext.copyOfRange(0, 12)
        val body = ciphertext.copyOfRange(12, ciphertext.size)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, iv))
        return cipher.doFinal(body)
    }
}

private class C3SyntheticTransport(
    private val handler: (SessionHttpRequest) -> SessionHttpResponse,
) : SessionHttpTransport {
    val calls = AtomicInteger(0)

    override suspend fun execute(request: SessionHttpRequest): SessionTransportOutcome {
        calls.incrementAndGet()
        return SessionTransportOutcome.Response(handler(request))
    }
}

class ChaoxingC3SecurityAcceptanceTest {
    private val sameUid = "20230001"
    private val fixedNow = 1_760_000_000_000L

    private fun freshBase(): File = Files.createTempDirectory("rin104-c3-").toFile()

    private fun repoRoot(): File {
        var cur: File? = File("").canonicalFile
        while (cur != null) {
            if (File(cur, "pigeon/chaoxing_session.dart").isFile) return cur
            cur = cur.parentFile
        }
        error("could not locate repository root from ${File("").canonicalPath}")
    }

    private fun sha256Map(dir: File): Map<String, String> {
        if (!dir.exists()) return emptyMap()
        return dir.walkTopDown()
            .filter { it.isFile }
            .sortedBy { it.relativeTo(dir).path }
            .associate { file ->
                val digest = MessageDigest.getInstance("SHA-256").digest(file.readBytes())
                file.relativeTo(dir).path to digest.joinToString("") { "%02x".format(it) }
            }
    }

    private fun chaoxingCookies(uid: String = sameUid, token: String = "cx-tok-1") = listOf(
        ChaoxingStoredCookie(
            name = "_uid",
            value = uid,
            domain = "chaoxing.com",
            hostOnly = false,
            path = "/",
            expiresAtEpochMs = fixedNow + 86_400_000L,
            secure = true,
            httpOnly = true,
            sameSite = "Lax",
        ),
        ChaoxingStoredCookie(
            name = "vc3",
            value = token,
            domain = "chaoxing.com",
            hostOnly = false,
            path = "/",
            expiresAtEpochMs = fixedNow + 86_400_000L,
            secure = true,
            httpOnly = true,
            sameSite = "Lax",
        ),
    )

    private fun campusCookies(value: String = "campus-tok-1") = listOf(
        CampusWebViewCookieSeed(
            name = "CASTGC",
            value = value,
            domain = "ids.chd.edu.cn",
            path = "/",
            hostOnly = true,
            secure = true,
        ),
    )

    private fun chaoxingCoursesTransport() = C3SyntheticTransport { req ->
        val body = when {
            req.url.host == "mooc1-api.chaoxing.com" ->
                """{"result":1,"channelList":[{"key":101,"content":{"course":{"data":[{"id":1,"name":"Math","teacherfactor":"T"}]},"roletype":1,"name":"ClassA","id":202}}]}"""
            req.url.host == "passport2.chaoxing.com" -> "<html></html>"
            else -> "{}"
        }
        SessionHttpResponse(
            statusCode = 200,
            headers = listOf(SessionHttpHeader("Content-Type", "application/json; charset=UTF-8")),
            body = body.encodeToByteArray(),
        )
    }

    private fun campusPortalTransport() = C3SyntheticTransport {
        SessionHttpResponse(
            statusCode = 200,
            headers = listOf(SessionHttpHeader("Content-Type", "application/json; charset=UTF-8")),
            body = """{"attributes":{"userName":"Campus Student"}}""".encodeToByteArray(),
        )
    }

    private fun createFreshChaoxingProbe() = ChaoxingLegacyNamespaceProbe {
        ChaoxingLegacyStorageObservation.ABSENT
    }

    private suspend fun setupRealDualProviders(
        base: File,
        globalGate: SessionGlobalPrivacyGate? = null,
    ): DualFixture {
        val campusTransport = campusPortalTransport()
        val chaoxingTransport = chaoxingCoursesTransport()

        val campusAdapter = AndroidCampusVaultAdapter.createWithTestCipher(
            baseDirectory = base,
            cipher = C3TestAesGcmCipher(seed = 11),
            directorySync = { true },
        )
        val chaoxingAdapter = AndroidChaoxingVaultAdapter.createWithTestCipher(
            baseDirectory = base,
            cipher = C3TestAesGcmCipher(seed = 29),
            directorySync = { true },
        )

        val campusComp = if (globalGate == null) {
            campusAdapter.buildComposition(
                legacyProbe = { CampusLegacyNamespaceState.FRESH },
                switchPort = FakeOwnerSwitchPort(),
                scopedPort = MemoryScopedStorePort(),
                ids = SequentialCampusIds("cmp-"),
                nowMs = { fixedNow },
                transport = campusTransport,
            )
        } else {
            val journalDir = campusAdapter.journalDirectory
            val vaultDir = campusAdapter.vaultDirectory
            val leaseDir = campusAdapter.leaseDirectory
            CampusIsolatedHostComposition(
                CampusIsolatedHostConfig(
                    journalStore = AndroidCampusAuthorityJournalStore(
                        isolatedDirectory = journalDir,
                        directorySync = { true },
                    ),
                    vault = AndroidCampusCredentialVault(
                        isolatedDirectory = vaultDir,
                        cipher = C3TestAesGcmCipher(seed = 11),
                        directorySync = { true },
                    ),
                    legacyProbe = { CampusLegacyNamespaceState.FRESH },
                    switchPort = FakeOwnerSwitchPort(),
                    scopedPort = MemoryScopedStorePort(),
                    leasePort = AndroidCampusAuthorityLeaseStore(leaseDir),
                    ids = SequentialCampusIds("cmp-"),
                    nowMs = { fixedNow },
                    transport = campusTransport,
                    globalPrivacyGate = globalGate,
                ),
            )
        }

        val cxJournalStore = AndroidCampusAuthorityJournalStore(
            isolatedDirectory = chaoxingAdapter.journalDirectory,
            directorySync = { true },
            expectedRootServiceId = ChaoxingSessionProvider.rootServiceId,
        )
        val cxVault = AndroidCampusCredentialVault(
            isolatedDirectory = chaoxingAdapter.vaultDirectory,
            cipher = C3TestAesGcmCipher(seed = 29),
            directorySync = { true },
            namespaceTag = ChaoxingSessionProvider.namespaceTag,
        )
        val cxLeaseStore = AndroidCampusAuthorityLeaseStore(chaoxingAdapter.leaseDirectory)
        val chaoxingComp = ChaoxingIsolatedHostComposition(
            ChaoxingIsolatedHostConfig(
                journalStore = cxJournalStore,
                vault = cxVault,
                transport = chaoxingTransport,
                legacyProbe = createFreshChaoxingProbe(),
                switchPort = FakeOwnerSwitchPort(),
                scopedPort = MemoryScopedStorePort(),
                leasePort = cxLeaseStore,
                ids = SequentialCampusIds("cx-"),
                nowMs = { fixedNow },
                globalPrivacyGate = globalGate,
            ),
        )

        assertEquals(CampusAuthorityCode.OK, campusComp.open().code)
        assertEquals(CampusAuthorityCode.OK, campusComp.grantConsent("v1", "h1").code)
        assertEquals(CampusAuthorityCode.OK, campusComp.switchOwner(CampusAuthorityOwner.KMP).code)
        assertEquals(
            CampusAuthorityCode.OK,
            campusComp.installAccount(
                accountKey = "${AndroidCampusVaultAdapter.SYNTHETIC_ACCOUNT_PREFIX}$sameUid",
                identityEpoch = "cmp-epoch-1",
                rootSecret = encodeCampusRootCookieSeedJson(campusCookies()),
            ).code,
        )

        assertEquals(CampusAuthorityCode.OK, chaoxingComp.open())
        assertEquals(CampusAuthorityCode.OK, chaoxingComp.grantConsent("v1", "h1").code)
        assertEquals(CampusAuthorityCode.OK, chaoxingComp.switchOwner(CampusAuthorityOwner.KMP).code)
        val verified = chaoxingComp.verifyAndInstallCandidate(ChaoxingLoginCandidate(chaoxingCookies()))
        assertIs<ChaoxingVerifyResult.Installed>(verified)

        return DualFixture(
            campusAdapter = campusAdapter,
            chaoxingAdapter = chaoxingAdapter,
            campusComp = campusComp,
            chaoxingComp = chaoxingComp,
            campusTransport = campusTransport,
            chaoxingTransport = chaoxingTransport,
        )
    }

    private data class DualFixture(
        val campusAdapter: AndroidCampusVaultAdapter,
        val chaoxingAdapter: AndroidChaoxingVaultAdapter,
        val campusComp: CampusIsolatedHostComposition,
        val chaoxingComp: ChaoxingIsolatedHostComposition,
        val campusTransport: C3SyntheticTransport,
        val chaoxingTransport: C3SyntheticTransport,
    )

    @Test
    fun cxAc01To03_dualRealProvidersSameBaseSameUidAreStrictlyIsolated(): Unit = runBlocking {
        val base = freshBase()
        val f = setupRealDualProviders(base)
        try {
            // Distinct sibling roots, vault/journal/lease paths, aliases, and provider IDs.
            assertNotEquals(CampusSessionProvider.id, ChaoxingSessionProvider.id)
            assertFalse(f.chaoxingAdapter.namespaceDirectory.path.contains(f.campusAdapter.namespaceDirectory.path))
            assertFalse(f.campusAdapter.namespaceDirectory.path.contains(f.chaoxingAdapter.namespaceDirectory.path))
            assertNotEquals(
                AndroidCampusVaultAdapter.resolveIsolatedKeystoreAlias(CampusSessionProvider.id),
                AndroidChaoxingVaultAdapter.resolveIsolatedKeystoreAlias(ChaoxingSessionProvider.id),
            )
            assertTrue(f.campusAdapter.vaultDirectory.exists())
            assertTrue(f.chaoxingAdapter.vaultDirectory.exists())

            // Both providers hold active accounts with the exact same numeric UID.
            assertEquals("synthetic:rin33:$sameUid", f.campusComp.snapshot().accountKey)
            assertEquals("chaoxing-uid:$sameUid", f.chaoxingComp.snapshot().accountKey)

            // Cross-provider guard checks reject with 0 extra network sends.
            val cxGuard = f.chaoxingComp.captureGuard(ChaoxingServiceId.COURSES)
            assertNotNull(cxGuard)
            val beforeCampusCalls = f.campusTransport.calls.get()
            val beforeCxCalls = f.chaoxingTransport.calls.get()

            assertIs<CampusWebViewSeedLoad.Unavailable>(
                f.campusAdapter.createUnboundSeedPortForTest().loadRootIdentitySeed(
                    cxGuard,
                    CampusSessionProvider.rootCookieDomains,
                ),
            )
            val cxService = f.chaoxingAdapter.buildAuthorityService(legacyProbe = createFreshChaoxingProbe())
            val campusBinding = assertIs<CampusComposedBindingResult.Bound>(
                f.campusComp.openStandaloneBinding("cmp-eng", CampusServices.informationPortal),
            ).binding
            val crossLoad = f.chaoxingAdapter.loadRootCookiesForGuard(cxService, campusBinding.guard)
            assertIs<ChaoxingRootCookieLoadResult.Unavailable>(crossLoad)
            assertEquals("ROOT_COOKIE_GUARD_PROVIDER_MISMATCH", crossLoad.code)

            assertEquals(beforeCampusCalls, f.campusTransport.calls.get())
            assertEquals(beforeCxCalls, f.chaoxingTransport.calls.get())
        } finally {
            f.chaoxingComp.close()
            f.campusComp.close()
        }
    }

    @Test
    fun cxAc04To06_bidirectionalSignOutAndAccountSwitchDoNotAffectPeerProvider(): Unit = runBlocking {
        val base = freshBase()
        val f = setupRealDualProviders(base)
        try {
            // 1. Chaoxing sign-out clears Chaoxing vault; Campus vault SHA-256 & account are untouched.
            val campusVaultBefore = sha256Map(f.campusAdapter.vaultDirectory)
            val campusSnapBefore = f.campusComp.snapshot()
            assertTrue(campusVaultBefore.isNotEmpty())

            assertEquals(CampusAuthorityCode.OK, f.chaoxingComp.signOutAccount().code)
            assertEquals(null, f.chaoxingComp.snapshot().accountKey)
            assertTrue(f.chaoxingComp.snapshot().requiresRelogin)

            assertEquals(campusVaultBefore, sha256Map(f.campusAdapter.vaultDirectory))
            assertEquals(campusSnapBefore.accountKey, f.campusComp.snapshot().accountKey)
            assertEquals(campusSnapBefore.requiresRelogin, f.campusComp.snapshot().requiresRelogin)

            // Re-login Chaoxing with fresh UID so we can test the reverse direction.
            val reVerified = f.chaoxingComp.verifyAndInstallCandidate(
                ChaoxingLoginCandidate(chaoxingCookies(uid = sameUid, token = "cx-tok-2")),
            )
            assertIs<ChaoxingVerifyResult.Installed>(reVerified)

            // 2. Campus switches account; Chaoxing vault SHA-256, account & read remain untouched.
            val cxVaultBefore = sha256Map(f.chaoxingAdapter.vaultDirectory)
            val cxSnapBefore = f.chaoxingComp.snapshot()
            assertTrue(cxVaultBefore.isNotEmpty())

            assertEquals(
                CampusAuthorityCode.OK,
                f.campusComp.installAccount(
                    accountKey = "${AndroidCampusVaultAdapter.SYNTHETIC_ACCOUNT_PREFIX}20249999",
                    identityEpoch = "cmp-epoch-2",
                    rootSecret = encodeCampusRootCookieSeedJson(campusCookies("campus-tok-2")),
                ).code,
            )
            assertEquals("synthetic:rin33:20249999", f.campusComp.snapshot().accountKey)

            assertEquals(cxVaultBefore, sha256Map(f.chaoxingAdapter.vaultDirectory))
            assertEquals(cxSnapBefore.accountKey, f.chaoxingComp.snapshot().accountKey)
            assertEquals(cxSnapBefore.requiresRelogin, f.chaoxingComp.snapshot().requiresRelogin)
            assertIs<ChaoxingTypedReadResult.Courses>(f.chaoxingComp.courses())
        } finally {
            f.chaoxingComp.close()
            f.campusComp.close()
        }
    }

    @Test
    fun cxAc07To09_globalPrivacyCoordinatorWithdrawGrantAndUpgradePreserveCredentials(): Unit = runBlocking {
        val base = freshBase()
        val globalGate = SessionGlobalPrivacyGate()
        val f = setupRealDualProviders(base, globalGate = globalGate)
        try {
            val campusBinding = assertIs<CampusComposedBindingResult.Bound>(
                f.campusComp.openStandaloneBinding("cmp-priv-eng", CampusServices.informationPortal),
            ).binding
            val lease = assertIs<ChaoxingWebViewAcquireResult.Granted>(
                f.chaoxingComp.webViewLeaseBroker.acquire(ChaoxingWebViewPageId.COURSE_DETAIL),
            ).handle
            assertTrue(f.chaoxingComp.webViewLeaseBroker.isActive(lease))

            // Both providers initially read OK.
            assertIs<ChaoxingTypedReadResult.Courses>(f.chaoxingComp.courses())
            val campusSnapBefore = f.campusComp.snapshot()
            val cxSnapBefore = f.chaoxingComp.snapshot()
            val campusVaultBefore = sha256Map(f.campusAdapter.vaultDirectory)
            val cxVaultBefore = sha256Map(f.chaoxingAdapter.vaultDirectory)

            val coordinator = SessionGlobalPrivacyCoordinator(
                gate = globalGate,
                participants = listOf(
                    object : SessionPrivacyParticipant {
                        override val providerId = CampusSessionProvider.id
                        override suspend fun onGlobalPrivacyWithdrawn() {
                            f.campusComp.beginPrivacyWithdrawal()
                        }
                        override suspend fun onGlobalPrivacyGranted(version: String, hash: String): Boolean {
                            val res = if (f.campusComp.snapshot().privacyState == CampusPrivacyState.GRANTED) {
                                f.campusComp.upgradeConsent(version, hash)
                            } else {
                                f.campusComp.grantConsent(version, hash)
                            }
                            return res.code == CampusAuthorityCode.OK
                        }
                    },
                    object : SessionPrivacyParticipant {
                        override val providerId = ChaoxingSessionProvider.id
                        override suspend fun onGlobalPrivacyWithdrawn() {
                            f.chaoxingComp.beginPrivacyWithdrawal()
                        }
                        override suspend fun onGlobalPrivacyGranted(version: String, hash: String): Boolean {
                            val res = if (f.chaoxingComp.snapshot().privacyState == CampusPrivacyState.GRANTED) {
                                f.chaoxingComp.upgradeConsent(version, hash)
                            } else {
                                f.chaoxingComp.grantConsent(version, hash)
                            }
                            return res.code == CampusAuthorityCode.OK
                        }
                    },
                ),
            )

            // 1. Withdraw: global gate blocks both, WebView revoked, vault bytes & account untouched.
            coordinator.withdraw()
            assertTrue(globalGate.isBlocked())
            assertFalse(f.chaoxingComp.webViewLeaseBroker.isActive(lease))
            assertEquals(CampusPrivacyState.RE_CONSENT_REQUIRED, f.campusComp.snapshot().privacyState)
            assertEquals(CampusPrivacyState.RE_CONSENT_REQUIRED, f.chaoxingComp.snapshot().privacyState)
            assertEquals(campusVaultBefore, sha256Map(f.campusAdapter.vaultDirectory))
            assertEquals(cxVaultBefore, sha256Map(f.chaoxingAdapter.vaultDirectory))
            assertEquals(campusSnapBefore.accountKey, f.campusComp.snapshot().accountKey)
            assertEquals(cxSnapBefore.accountKey, f.chaoxingComp.snapshot().accountKey)
            assertEquals(campusSnapBefore.requiresRelogin, f.campusComp.snapshot().requiresRelogin)
            assertEquals(cxSnapBefore.requiresRelogin, f.chaoxingComp.snapshot().requiresRelogin)

            val cxBlocked = assertIs<ChaoxingTypedReadResult.Failed>(f.chaoxingComp.courses())
            assertEquals(ChaoxingHostFailureCode.PRIVACY_BLOCKED, cxBlocked.code)
            val cmpBlocked = assertIs<CampusTypedHostResult.Failed>(
                f.campusComp.executeRead(campusBinding, "information-portal.current-user"),
            )
            assertEquals(SessionRequestFailureReason.PRIVACY_BLOCKED, cmpBlocked.reason)

            // 2. Re-grant: both providers recover without re-login.
            assertTrue(coordinator.grant("v1", "h1"))
            assertFalse(globalGate.isBlocked())
            assertEquals(CampusPrivacyState.GRANTED, f.campusComp.snapshot().privacyState)
            assertEquals(CampusPrivacyState.GRANTED, f.chaoxingComp.snapshot().privacyState)
            assertFalse(f.campusComp.snapshot().requiresRelogin)
            assertFalse(f.chaoxingComp.snapshot().requiresRelogin)
            assertIs<ChaoxingTypedReadResult.Courses>(f.chaoxingComp.courses())

            // 3. GRANTED-state consent version upgrade updates version/hash/epoch without logout.
            val cmpEpochBefore = f.campusComp.snapshot().privacyEpoch
            val cxEpochBefore = f.chaoxingComp.snapshot().privacyEpoch
            assertTrue(coordinator.grant("v2", "h2"))
            val cmpJournal = assertIs<moe.rinn.mychu.shared.campus.authority.CampusAuthorityJournalRead.Present>(
                AndroidCampusAuthorityJournalStore(f.campusAdapter.journalDirectory).read(),
            ).journal
            val cxJournal = assertIs<moe.rinn.mychu.shared.campus.authority.CampusAuthorityJournalRead.Present>(
                AndroidCampusAuthorityJournalStore(
                    isolatedDirectory = f.chaoxingAdapter.journalDirectory,
                    expectedRootServiceId = ChaoxingSessionProvider.rootServiceId,
                ).read(),
            ).journal
            assertEquals("v2", cmpJournal.privacy.consentVersion)
            assertEquals("h2", cmpJournal.privacy.consentHash)
            assertEquals(cmpEpochBefore + 1L, f.campusComp.snapshot().privacyEpoch)
            assertEquals("v2", cxJournal.privacy.consentVersion)
            assertEquals("h2", cxJournal.privacy.consentHash)
            assertEquals(cxEpochBefore + 1L, f.chaoxingComp.snapshot().privacyEpoch)
            assertEquals(campusSnapBefore.accountKey, f.campusComp.snapshot().accountKey)
            assertEquals(cxSnapBefore.accountKey, f.chaoxingComp.snapshot().accountKey)
            assertFalse(f.campusComp.snapshot().requiresRelogin)
            assertFalse(f.chaoxingComp.snapshot().requiresRelogin)
            assertIs<ChaoxingTypedReadResult.Courses>(f.chaoxingComp.courses())

            // 4. Original grantConsent contract in GRANTED state with a different version stays INVALID_STATE.
            assertEquals(CampusAuthorityCode.INVALID_STATE, f.campusComp.grantConsent("v3", "h3").code)
            assertEquals(CampusAuthorityCode.INVALID_STATE, f.chaoxingComp.grantConsent("v3", "h3").code)
        } finally {
            f.chaoxingComp.close()
            f.campusComp.close()
        }
    }

    @Test
    fun cxAc10To12_failClosedWebViewZeroWriteRin113PurityAndDefaultOffGates(): Unit = runBlocking {
        // CX-AC-10: AndroidChaoxingWebViewPlatform default fail-closed & namespace validation.
        val platform = AndroidChaoxingWebViewPlatform()
        assertEquals(ChaoxingWebViewIsolationStatus.UNVERIFIED_SHARED_GLOBAL_STORE, platform.isolationStatus)
        assertFalse(platform.createInstance("inst-1"))
        assertFalse(platform.clearIsolatedCookiesAndVerify("inst-1"))
        assertFalse(platform.clearIsolatedStorageAndVerify("inst-1"))
        assertFalse(platform.destroyInstance("inst-1"))
        for (bad in listOf("", " ", "default", "GLOBAL", "a..b", "a/b", "a\\b", "campus-v1", "MyCampus")) {
            assertFailsWith<IllegalArgumentException>("expected rejection for namespace '$bad'") {
                validateChaoxingWebViewNamespace(bad)
            }
        }
        assertEquals("chaoxing-kmp-isolated-v1", validateChaoxingWebViewNamespace("chaoxing-kmp-isolated-v1"))

        // CX-AC-11: executeWrite is always rejected with 0 network sends.
        val base = freshBase()
        val f = setupRealDualProviders(base)
        try {
            val before = f.chaoxingTransport.calls.get()
            val bridge = ChaoxingIsolatedPlatformBridge(f.chaoxingComp, enabled = true, buildType = "debug")
            assertEquals(ChaoxingHostFailureCode.WRITE_FORBIDDEN_USE_WEBVIEW, bridge.executeWrite())
            assertEquals(before, f.chaoxingTransport.calls.get())
        } finally {
            f.chaoxingComp.close()
            f.campusComp.close()
        }

        // CX-AC-12: RIN-113 static purity, commonMain purity, and default-off registration gates.
        val root = repoRoot()
        val catchThrowableRegex = Regex("""catch\s*\([^)]*Throwable""")
        val scanRoots = listOf(
            File(root, "android/shared/src/commonMain/kotlin/moe/rinn/mychu/shared/chaoxing"),
            File(root, "android/shared/src/androidMain/kotlin/moe/rinn/mychu/shared/chaoxing"),
            File(root, "android/shared/src/commonMain/kotlin/moe/rinn/mychu/shared/session/host"),
            File(root, "android/app/src/main/kotlin/moe/rinn/mychu/typed/chaoxing/ChaoxingSessionTypedAdapter.kt"),
        )
        for (target in scanRoots) {
            val files = if (target.isFile) listOf(target) else target.walkTopDown().filter { it.isFile && it.extension == "kt" }.toList()
            assertTrue(files.isNotEmpty(), "expected kt files under $target")
            for (file in files) {
                val text = file.readText()
                assertFalse(
                    catchThrowableRegex.containsMatchIn(text),
                    "RIN-113 violation: catch Throwable found in ${file.relativeTo(root).path}",
                )
            }
        }

        val commonMainChaoxing = File(root, "android/shared/src/commonMain/kotlin/moe/rinn/mychu/shared/chaoxing")
        val forbiddenPlatformPatterns = listOf("import android.", "import androidx.", "import java.", "import javax.", "@Jvm", "import io.flutter.")
        for (file in commonMainChaoxing.walkTopDown().filter { it.isFile && it.extension == "kt" }) {
            val text = file.readText()
            for (pattern in forbiddenPlatformPatterns) {
                assertFalse(text.contains(pattern), "platform reference '$pattern' in commonMain file ${file.name}")
            }
        }

        assertFalse(ChaoxingSessionHostGate.DEFAULT_ENABLED)
        val dartClient = File(root, "lib/capabilities/chaoxing_session_kmp/chaoxing_session_kmp_client.dart")
        assertTrue(dartClient.readText().contains("const bool kEnableKmpChaoxingSession = false;"))

        for (rel in listOf(
            "android/app/src/main/kotlin/moe/rinn/mychu/MainActivity.kt",
            "android/app/src/main/kotlin/moe/rinn/mychu/AppContainer.kt",
            "android/shared/src/commonMain/kotlin/moe/rinn/mychu/shared/SharedAppContainer.kt",
            "lib/main.dart",
        )) {
            val text = File(root, rel).readText()
            assertFalse(text.contains("ChaoxingSessionHostApi"), "unexpected wiring in $rel")
            assertFalse(text.contains("ChaoxingSessionTypedAdapter"), "unexpected wiring in $rel")
            assertFalse(text.contains("chaoxing_session_kmp_client"), "unexpected wiring in $rel")
        }
    }

    @Test
    fun p1_1_coordinatorRollbackOnPartialGrantAndBestEffortWithdraw(): Unit = runBlocking {
        val gate = SessionGlobalPrivacyGate()
        var p1State = CampusPrivacyState.RE_CONSENT_REQUIRED
        var p2WithdrawCalls = 0
        var failSecondGrant = false
        var cancelSecondGrant = false

        val p1 = object : SessionPrivacyParticipant {
            override val providerId = CampusSessionProvider.id
            override suspend fun onGlobalPrivacyWithdrawn() {
                p1State = CampusPrivacyState.RE_CONSENT_REQUIRED
                throw IllegalStateException("simulated p1 withdraw failure")
            }
            override suspend fun onGlobalPrivacyGranted(version: String, hash: String): Boolean {
                p1State = CampusPrivacyState.GRANTED
                return true
            }
        }
        val p2 = object : SessionPrivacyParticipant {
            override val providerId = ChaoxingSessionProvider.id
            override suspend fun onGlobalPrivacyWithdrawn() {
                p2WithdrawCalls += 1
            }
            override suspend fun onGlobalPrivacyGranted(version: String, hash: String): Boolean {
                if (cancelSecondGrant) throw CancellationException("cancelled second grant")
                return !failSecondGrant
            }
        }
        val coordinator = SessionGlobalPrivacyCoordinator(gate, listOf(p1, p2))

        // 1. withdraw() notifies p2 even when p1 throws.
        assertFailsWith<IllegalStateException> { coordinator.withdraw() }
        assertTrue(gate.isBlocked())
        assertEquals(1, p2WithdrawCalls)

        // 2. grant() returning false on p2 rolls back p1 and keeps gate blocked.
        failSecondGrant = true
        assertFalse(coordinator.grant("v1", "h1"))
        assertTrue(gate.isBlocked())
        assertEquals(CampusPrivacyState.RE_CONSENT_REQUIRED, p1State)

        // 3. grant() throwing CancellationException on p2 rolls back p1, keeps gate blocked, rethrows.
        failSecondGrant = false
        cancelSecondGrant = true
        assertFailsWith<CancellationException> { coordinator.grant("v1", "h1") }
        assertTrue(gate.isBlocked())
        assertEquals(CampusPrivacyState.RE_CONSENT_REQUIRED, p1State)
    }

    @Test
    fun p1_2_globalPrivacyGateAloneBlocksRootMaterializerAndWebViewLeases(): Unit = runBlocking {
        val base = freshBase()
        val globalGate = SessionGlobalPrivacyGate()
        val f = setupRealDualProviders(base, globalGate = globalGate)
        try {
            val campusBinding = assertIs<CampusComposedBindingResult.Bound>(
                f.campusComp.openStandaloneBinding("cmp-p12-eng", CampusServices.informationPortal),
            ).binding
            val cxGuard = f.chaoxingComp.captureGuard(ChaoxingServiceId.COURSES)
            assertNotNull(cxGuard)

            // Block ONLY the global privacy gate (do NOT call beginPrivacyWithdrawal).
            globalGate.block()

            // 1. Chaoxing root materializer must NOT inject Cookie header when global gate is blocked.
            val req = SessionHttpRequest(
                providerId = ChaoxingSessionProvider.id,
                serviceId = ChaoxingServiceId.COURSES.value,
                scopeKey = "/",
                method = SessionHttpMethod.GET,
                url = ChaoxingServiceCatalog.coursesUrl(sameUid),
            )
            val materialized = f.chaoxingComp.materializer.materialize(cxGuard, req, fixedNow)
            assertFalse(materialized.headers.any { it.name.equals("Cookie", ignoreCase = true) })

            // 2. Chaoxing WebView lease via broker and platform bridge must return PRIVACY_BLOCKED.
            val brokerRes = assertIs<ChaoxingWebViewAcquireResult.Rejected>(
                f.chaoxingComp.webViewLeaseBroker.acquire(ChaoxingWebViewPageId.COURSE_DETAIL),
            )
            assertEquals("PRIVACY_BLOCKED", brokerRes.code)

            val bridge = ChaoxingIsolatedPlatformBridge(f.chaoxingComp, enabled = true, buildType = "debug")
            val bridgeLease = bridge.acquireWebViewLease("cx-p12-eng", ChaoxingBridgeWebViewPage.COURSE_DETAIL)
            assertEquals(ChaoxingBridgeStatus.PRIVACY_BLOCKED, bridgeLease.status)

            // 3. Campus WebView lease must return PRIVACY_BLOCKED.
            val campusLease = assertIs<CampusWebViewLeaseResult.Rejected>(
                f.campusComp.acquireWebViewLease(
                    campusBinding,
                    CampusWebViewLeaseRequest(
                        engineBindingId = "cmp-p12-eng",
                        serviceId = CampusServices.serviceHall,
                    ),
                ),
            )
            assertEquals("PRIVACY_BLOCKED", campusLease.code)
        } finally {
            f.chaoxingComp.close()
            f.campusComp.close()
        }
    }

    @Test
    fun p1_3_verifierDisplayNameFetchPropagatesCancellation(): Unit = runBlocking {
        val base = freshBase()
        val adapter = AndroidChaoxingVaultAdapter.createWithTestCipher(
            baseDirectory = base,
            cipher = C3TestAesGcmCipher(seed = 41),
            directorySync = { true },
        )
        val service = adapter.buildAuthorityService(
            legacyProbe = createFreshChaoxingProbe(),
            switchPort = FakeOwnerSwitchPort(),
            ids = SequentialCampusIds("cx-p13-"),
            nowMs = { fixedNow },
        )
        assertEquals(CampusAuthorityCode.OK, service.open().code)
        assertEquals(CampusAuthorityCode.OK, service.grantConsent("v1", "h1").code)
        assertEquals(CampusAuthorityCode.OK, service.switchOwner(CampusAuthorityOwner.KMP).code)

        val profileEntered = CompletableDeferred<Unit>()
        val profileGate = CompletableDeferred<Unit>()
        val transport = object : SessionHttpTransport {
            override suspend fun execute(request: SessionHttpRequest): SessionTransportOutcome {
                return if (request.url.host == "mooc1-api.chaoxing.com") {
                    SessionTransportOutcome.Response(
                        SessionHttpResponse(
                            statusCode = 200,
                            headers = listOf(SessionHttpHeader("Content-Type", "application/json")),
                            body = """{"result":1,"channelList":[]}""".encodeToByteArray(),
                        ),
                    )
                } else {
                    profileEntered.complete(Unit)
                    profileGate.await()
                    SessionTransportOutcome.Response(
                        SessionHttpResponse(statusCode = 200, headers = emptyList(), body = ByteArray(0)),
                    )
                }
            }
        }
        val verifier = ChaoxingSessionVerifier(
            authority = service,
            transport = transport,
            nowMs = { fixedNow },
        )
        var cancellationPropagated = false
        val job = launch {
            try {
                verifier.verifyAndInstall(ChaoxingLoginCandidate(chaoxingCookies()))
            } catch (e: CancellationException) {
                cancellationPropagated = true
                throw e
            }
        }
        profileEntered.await()
        job.cancel()
        job.join()
        assertTrue(cancellationPropagated, "CancellationException must propagate from fetchDisplayNameBestEffort")
        service.close()
    }
}
