package moe.rinn.mychu.shared.chaoxing.authority

import kotlinx.coroutines.runBlocking
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import moe.rinn.mychu.shared.campus.authority.CampusAcademicRoute
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityCode
import moe.rinn.mychu.shared.campus.authority.CampusCleanupKind
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityOwner
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityPhase
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityJournalCodec
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityJournalDecodeResult
import moe.rinn.mychu.shared.campus.authority.CampusLegacyNamespaceState
import moe.rinn.mychu.shared.campus.authority.CampusPrivacyState
import moe.rinn.mychu.shared.campus.authority.FakeCredentialVault
import moe.rinn.mychu.shared.campus.authority.FakeOwnerSwitchPort
import moe.rinn.mychu.shared.campus.authority.InMemoryAuthorityLeaseStore
import moe.rinn.mychu.shared.campus.authority.InMemoryJournalStore
import moe.rinn.mychu.shared.campus.authority.MemoryScopedStorePort
import moe.rinn.mychu.shared.campus.authority.SequentialCampusIds
import moe.rinn.mychu.shared.campus.authority.campusRootVaultKey
import moe.rinn.mychu.shared.session.core.SessionAdmissionDecision
import moe.rinn.mychu.shared.session.core.SessionDispatchReservation
import moe.rinn.mychu.shared.session.core.SessionGlobalPrivacyGate
import moe.rinn.mychu.shared.session.core.SessionHttpMethod
import moe.rinn.mychu.shared.session.core.SessionHttpRequest
import moe.rinn.mychu.shared.session.core.SessionOperationContract
import moe.rinn.mychu.shared.session.core.SessionOperationEffect
import moe.rinn.mychu.shared.session.core.SessionProviderId
import moe.rinn.mychu.shared.session.core.SessionRequestFailureReason
import moe.rinn.mychu.shared.session.core.SessionScopeGuard
import moe.rinn.mychu.shared.session.core.SessionSettlementOutcome
import moe.rinn.mychu.shared.session.core.SessionUrl
import moe.rinn.mychu.shared.session.host.SessionAuthorityDispatchBridge

private fun cxCookie(
    value: String,
    domain: String = ".chaoxing.com",
    name: String = "cx_token",
    sameSite: String? = "Lax",
) = ChaoxingStoredCookie(
    name = name,
    value = value,
    domain = domain,
    hostOnly = false,
    path = "/",
    expiresAtEpochMs = 1_800_000_000_000L,
    secure = true,
    httpOnly = true,
    sameSite = sameSite,
)

class ChaoxingAuthorityLifecycleTest {
    private class Fixture(
        probeState: CampusLegacyNamespaceState = CampusLegacyNamespaceState.FRESH,
    ) {
        val store = InMemoryJournalStore()
        val vault = FakeCredentialVault()
        val scoped = MemoryScopedStorePort()
        val lease = InMemoryAuthorityLeaseStore()
        val switchPort = FakeOwnerSwitchPort(vault)
        var probe = probeState
        val service = ChaoxingAuthorityService(
            journalStore = store,
            vault = vault,
            legacyProbe = { probe },
            switchPort = switchPort,
            scopedPort = scoped,
            leasePort = lease,
            ids = SequentialCampusIds("cx-test"),
            nowMs = { 1_700_000_000_000L },
        )

        suspend fun openAndAdmit(uid: String = "123456", epoch: String = "cx-epoch-1") {
            assertEquals(CampusAuthorityCode.OK, service.open().code)
            assertEquals(CampusAuthorityCode.OK, service.grantConsent("cx-privacy-v1", "hash-1").code)
            assertEquals(CampusAuthorityCode.OK, service.switchOwner(CampusAuthorityOwner.KMP).code)
            assertEquals(
                CampusAuthorityCode.OK,
                service.installVerifiedAccount(uid, epoch, listOf(cxCookie("value-1"))).code,
            )
        }
    }

    private fun cookie(
        value: String,
        domain: String = ".chaoxing.com",
        name: String = "cx_token",
        sameSite: String? = "Lax",
    ) = ChaoxingStoredCookie(
        name = name,
        value = value,
        domain = domain,
        hostOnly = false,
        path = "/",
        expiresAtEpochMs = 1_800_000_000_000L,
        secure = true,
        httpOnly = true,
        sameSite = sameSite,
    )

    private fun contract(guard: SessionScopeGuard, host: String = "passport.chaoxing.com"):
        Pair<SessionOperationContract, SessionHttpRequest> {
            val url = SessionUrl.parse("https://$host/api/check")!!
            val contract = SessionOperationContract(
                key = guard.operationKey,
                effect = SessionOperationEffect.READ_ONLY,
                method = SessionHttpMethod.GET,
                target = url,
            )
            val request = SessionHttpRequest(
                providerId = guard.providerId,
                serviceId = guard.serviceId,
                scopeKey = guard.scopeKey,
                method = SessionHttpMethod.GET,
                url = url,
            )
            return contract to request
        }

    @Test
    fun sessionProviderValidationAndScopeGuardFactory() {
        assertEquals("chaoxing", ChaoxingSessionProvider.id.value)
        assertEquals("chaoxing-root", ChaoxingSessionProvider.rootServiceId)
        assertEquals("chaoxing", ChaoxingSessionProvider.namespaceTag)
        assertEquals("account.chaoxing", ChaoxingSessionProvider.dartAccountProviderId)
        assertEquals("chaoxing-uid:0", ChaoxingSessionProvider.accountKeyForVerifiedUid("0"))
        assertEquals(
            "chaoxing-uid:12345678901234567890123456789012",
            ChaoxingSessionProvider.accountKeyForVerifiedUid("12345678901234567890123456789012"),
        )
        for (bad in listOf("", " 123", "12 ", "12a", "张三", "١٢٣", "+123", "1".repeat(33))) {
            assertFailsWith<IllegalArgumentException>(bad) {
                ChaoxingSessionProvider.accountKeyForVerifiedUid(bad)
            }
        }
    }

    @Test
    fun rootCookieCodecStrictValidationAndRedaction() {
        val valid = listOf(cookie("secret-cx-cookie-value", domain = "Passport.Chaoxing.COM"))
        val encoded = ChaoxingRootCookieCodec.encode(valid)
        val decoded = assertIs<ChaoxingRootCookieCodec.DecodeResult.Valid>(ChaoxingRootCookieCodec.decode(encoded))
        assertEquals(1, decoded.cookies.size)
        assertEquals("passport.chaoxing.com", decoded.cookies.single().domain)
        assertEquals("secret-cx-cookie-value", decoded.cookies.single().value)

        // toString never leaks cookie value
        val cookie = valid.single()
        assertFalse(cookie.toString().contains("secret-cx-cookie-value"))
        assertTrue(cookie.toString().contains("value=<redacted>"))

        // Domain rejection: chd.edu.cn, lookalike suffixes, external domains
        for (domain in listOf("chd.edu.cn", "ids.chd.edu.cn", "notchaoxing.com", "evilchaoxing.com", "chaoxing.com.evil.cn", "")) {
            assertFailsWith<IllegalArgumentException>(domain) { ChaoxingRootCookieCodec.encode(listOf(cookie("v", domain))) }
            val raw = ChaoxingRootCookieCodec.encode(listOf(cookie("v", "chaoxing.com"))).replace("chaoxing.com", domain)
            assertIs<ChaoxingRootCookieCodec.DecodeResult.Invalid>(ChaoxingRootCookieCodec.decode(raw))
        }

        // Cookie value / name / path / sameSite bounds
        assertFailsWith<IllegalArgumentException> { ChaoxingRootCookieCodec.encode(listOf(cookie(""))) }
        assertFailsWith<IllegalArgumentException> { ChaoxingRootCookieCodec.encode(listOf(cookie("a\r\nb"))) }
        assertFailsWith<IllegalArgumentException> { ChaoxingRootCookieCodec.encode(listOf(cookie("v", name = "bad name"))) }
        assertFailsWith<IllegalArgumentException> { ChaoxingRootCookieCodec.encode(listOf(cookie("v", name = "bad;name"))) }
        assertFailsWith<IllegalArgumentException> { ChaoxingRootCookieCodec.encode(listOf(cookie("v", name = "bad\u0001name"))) }
        assertFailsWith<IllegalArgumentException> { ChaoxingRootCookieCodec.encode(listOf(cookie("v", sameSite = "lax"))) }
        assertFailsWith<IllegalArgumentException> {
            ChaoxingRootCookieCodec.encode(listOf(cookie("v").copy(path = "api")))
        }
        assertFailsWith<IllegalArgumentException> {
            ChaoxingRootCookieCodec.encode(List(ChaoxingRootCookieCodec.MAX_COOKIES + 1) { cookie("v$it") })
        }

        // Schema / malformed decode returns Invalid (never throws)
        assertIs<ChaoxingRootCookieCodec.DecodeResult.Invalid>(ChaoxingRootCookieCodec.decode("not json"))
        assertIs<ChaoxingRootCookieCodec.DecodeResult.Invalid>(
            ChaoxingRootCookieCodec.decode("""{"schemaVersion":2,"cookies":[]}"""),
        )
    }

    @Test
    fun vaultKeyNamespaceTagBackwardCompatibility() {
        val owner = CampusAuthorityOwner.KMP
        val campusKey = campusRootVaultKey(owner, 1L, "acct", "ep")
        assertEquals(campusKey.canonicalKey("campus"), campusKey.canonicalKey())
        assertTrue(campusKey.canonicalKey().startsWith("19:campus-vault-key-v1|"))
        val cxKey = campusRootVaultKey(owner, 1L, "chaoxing-uid:123", "ep", "chaoxing-root")
        assertTrue(cxKey.canonicalKey("chaoxing").startsWith("21:chaoxing-vault-key-v1|"))
        assertNotEquals(cxKey.canonicalKey("chaoxing"), campusKey.canonicalKey())
        assertFailsWith<IllegalArgumentException> { cxKey.canonicalKey("Bad Tag!") }
    }

    @Test
    fun legacyNamespaceProbeFailClosedAndNoImport() = runBlocking {
        val cases = listOf(
            ChaoxingLegacyStorageObservation.ABSENT to CampusLegacyNamespaceState.FRESH,
            ChaoxingLegacyStorageObservation.PRESENT to CampusLegacyNamespaceState.LEGACY_DART_ONLY,
            ChaoxingLegacyStorageObservation.CORRUPT to CampusLegacyNamespaceState.UNKNOWN,
            ChaoxingLegacyStorageObservation.UNVERIFIED to CampusLegacyNamespaceState.UNKNOWN,
        )
        for ((observation, expected) in cases) {
            val probe = ChaoxingLegacyNamespaceProbe { observation }
            assertEquals(expected, probe.observe())

            val store = InMemoryJournalStore()
            val vault = FakeCredentialVault()
            val service = ChaoxingAuthorityService(
                journalStore = store,
                vault = vault,
                legacyProbe = probe,
                switchPort = FakeOwnerSwitchPort(vault),
                leasePort = InMemoryAuthorityLeaseStore(),
            )
            val opened = service.open()
            if (expected == CampusLegacyNamespaceState.FRESH || expected == CampusLegacyNamespaceState.LEGACY_DART_ONLY) {
                assertEquals(CampusAuthorityCode.OK, opened.code)
                assertEquals(CampusAuthorityOwner.DART, opened.snapshot.owner)
                // PRESENT (legacy Dart) still never imports credentials into KMP vault.
                assertTrue(vault.records.isEmpty())
            } else {
                assertEquals(CampusAuthorityCode.LEGACY_NAMESPACE_UNPROVEN, opened.code)
                assertTrue(opened.snapshot.admissionBlocked)
                assertTrue(vault.records.isEmpty())
            }
            service.close()
        }

        // Default unverified probe fails closed.
        val defaultProbe = ChaoxingLegacyNamespaceProbe()
        assertEquals(CampusLegacyNamespaceState.UNKNOWN, defaultProbe.observe())
    }

    @Test
    fun authorityLifecycleEpochCasSignOutAndPrivacyWithdrawal() = runBlocking {
        val f = Fixture()
        try {
            f.openAndAdmit(uid = "12345", epoch = "epoch-A")
            var snap = f.service.snapshot()
            assertEquals("chaoxing-uid:12345", snap.accountKey)
            assertEquals(1L, snap.accountRevision)
            assertEquals(CampusAcademicRoute.OFFLINE, snap.academicRoute)
            assertEquals(CampusPrivacyState.GRANTED, snap.privacyState)
            assertFalse(snap.requiresRelogin)

            // Root refresh CAS success and conflict
            assertEquals(
                CampusAuthorityCode.ACCOUNT_REVISION_CONFLICT,
                f.service.applyRootRefresh(99L, listOf(cookie("v2"))).code,
            )
            assertEquals(CampusAuthorityCode.OK, f.service.applyRootRefresh(1L, listOf(cookie("v2"))).code)
            assertEquals(2L, f.service.snapshot().accountRevision)

            // Root key uses chaoxing-root, journal decode with expectedRootServiceId
            val rootKey = campusRootVaultKey(
                CampusAuthorityOwner.KMP, snap.ownerGeneration, "chaoxing-uid:12345", "epoch-A", "chaoxing-root",
            )
            assertTrue(rootKey in f.vault.records)
            val storedJournal = f.store.current!!
            assertTrue(
                CampusAuthorityJournalCodec.validate(storedJournal, "chaoxing-root") == null,
            )
            val wrongExpected = CampusAuthorityJournalCodec.validate(storedJournal, "unified-identity")
            assertEquals(null, wrongExpected) // no pending transaction right now
            assertEquals(CampusAuthorityCode.OK, f.service.applyRootRefresh(2L, listOf(cookie("v2-pending"))).code)

            // Identity epoch cannot be reused even after account switch or sign-out
            assertEquals(
                CampusAuthorityCode.IDENTITY_EPOCH_REUSED,
                f.service.installVerifiedAccount("67890", "epoch-A", listOf(cookie("v3"))).code,
            )

            // Switch to a different account replaces vault cleanly
            assertEquals(
                CampusAuthorityCode.OK,
                f.service.installVerifiedAccount("67890", "epoch-B", listOf(cookie("v-other"))).code,
            )
            assertEquals("chaoxing-uid:67890", f.service.snapshot().accountKey)
            assertEquals(1, f.vault.records.size)

            // beginPrivacyWithdrawal: local gate only, keeps vault and account, re-consent keeps login
            val beforeWithdrawal = f.service.snapshot()
            assertEquals(CampusAuthorityCode.OK, f.service.beginPrivacyWithdrawal().code)
            val withdrawn = f.service.snapshot()
            assertEquals(CampusPrivacyState.RE_CONSENT_REQUIRED, withdrawn.privacyState)
            assertEquals("chaoxing-uid:67890", withdrawn.accountKey)
            assertFalse(withdrawn.requiresRelogin)
            assertEquals(1, f.vault.records.size)
            assertTrue(f.service.snapshot().admissionBlocked)
            assertEquals(
                CampusAuthorityCode.OK,
                f.service.grantConsent("cx-privacy-v1", "hash-2").code,
            )
            assertEquals("chaoxing-uid:67890", f.service.snapshot().accountKey)
            assertFalse(f.service.snapshot().requiresRelogin)
            assertTrue(beforeWithdrawal.privacyEpoch < f.service.snapshot().privacyEpoch)

            // Re-capture after withdrawal
            val fenceCap = f.service.captureFence("course", "/", null, null)
            assertTrue(fenceCap.ok)

            // Single provider signOutAccount: clears account + vault, sets requiresRelogin, privacy unchanged
            assertEquals(CampusAuthorityCode.OK, f.service.signOutAccount().code)
            val signedOut = f.service.snapshot()
            assertEquals(null, signedOut.accountKey)
            assertTrue(signedOut.requiresRelogin)
            assertEquals(CampusPrivacyState.GRANTED, signedOut.privacyState)
            assertEquals(CampusAuthorityPhase.ACTIVE, signedOut.phase)
            assertTrue(f.vault.records.isEmpty())
            assertEquals(CampusAuthorityCode.NO_ACTIVE_ACCOUNT, fenceCap.code.let { f.service.captureFence("course", "/").code })

            // Failed vault deletion on signOutAccount fails closed (account stays cleared)
            assertEquals(
                CampusAuthorityCode.OK,
                f.service.installVerifiedAccount("55555", "epoch-C", listOf(cookie("v5"))).code,
            )
            assertEquals(1, f.vault.records.size)
            f.vault.failDeleteAll = 1
            val failedSignOut = f.service.signOutAccount()
            assertFalse(failedSignOut.ok)
            val afterFail = f.service.snapshot()
            assertTrue(afterFail.admissionBlocked)
            assertEquals(null, afterFail.accountKey)
            assertTrue(f.service.snapshot().academicRoute == CampusAcademicRoute.OFFLINE)
        } finally {
            f.service.close()
        }
    }

    @Test
    fun rootCookieCodecRfcHostLabelAndUnknownKeyHardening() {
        fun encodeInvalid(c: ChaoxingStoredCookie) {
            assertFailsWith<IllegalArgumentException>(c.domain) {
                ChaoxingRootCookieCodec.encode(listOf(c))
            }
        }

        encodeInvalid(cxCookie("v", domain = "..chaoxing.com"))
        encodeInvalid(cxCookie("v", domain = ".foo..chaoxing.com"))
        encodeInvalid(cxCookie("v", domain = "-bad.chaoxing.com"))
        encodeInvalid(cxCookie("v", domain = "bad-.chaoxing.com"))
        encodeInvalid(cxCookie("v", domain = "a:443.chaoxing.com"))
        encodeInvalid(cxCookie("v", domain = "user@.chaoxing.com"))
        encodeInvalid(cxCookie("v", domain = "a?.chaoxing.com"))
        encodeInvalid(cxCookie("v", domain = "中.chaoxing.com"))
        encodeInvalid(cxCookie("v", domain = "a".repeat(64) + ".chaoxing.com"))
        encodeInvalid(cxCookie("v", domain = ".chaoxing.com").copy(hostOnly = true))
        assertEquals(true, ChaoxingRootCookieCodec.decode(
            ChaoxingRootCookieCodec.encode(listOf(cxCookie("v", domain = ".chaoxing.com").copy(hostOnly = false)))
        ) is ChaoxingRootCookieCodec.DecodeResult.Valid)

        // RFC 6265 cookie name token chars
        for (badName in listOf("a=b", "a,b", "a\"b", "a;b", "a\tb", "名")) {
            encodeInvalid(cxCookie("v", name = badName))
        }
        assertIs<ChaoxingRootCookieCodec.DecodeResult.Valid>(
            ChaoxingRootCookieCodec.decode(ChaoxingRootCookieCodec.encode(listOf(cxCookie("v", name = "cx_token-1.~")))),
        )

        // Value rejects control chars, DEL, semicolon
        for (badVal in listOf("a;b", "a\u0000b", "a\u007Fb", "a\u001Fb")) {
            encodeInvalid(cxCookie(badVal))
        }

        // SameSite=None requires secure=true
        encodeInvalid(cxCookie("v", sameSite = "None").copy(secure = false))
        assertEquals(true, ChaoxingRootCookieCodec.decode(
            ChaoxingRootCookieCodec.encode(listOf(cxCookie("v", sameSite = "None").copy(secure = true)))
        ) is ChaoxingRootCookieCodec.DecodeResult.Valid)

        // Unknown JSON keys rejected at top level and per-entry
        val baseEncoded = ChaoxingRootCookieCodec.encode(listOf(cxCookie("v")))
        val topExtra = baseEncoded.removeSuffix("}") + ",\"extra\":1}"
        val topResult = ChaoxingRootCookieCodec.decode(topExtra)
        assertEquals("UNKNOWN_JSON_KEY", (topResult as ChaoxingRootCookieCodec.DecodeResult.Invalid).code)
        val itemExtra = baseEncoded.replace("\"sameSite\"", "\"unknownK\":1,\"sameSite\"")
        val itemResult = ChaoxingRootCookieCodec.decode(itemExtra)
        assertEquals("UNKNOWN_JSON_KEY", (itemResult as ChaoxingRootCookieCodec.DecodeResult.Invalid).code)
    }

    @Test
    fun signOutWalFailureRetriesInProcessWithoutBrickAndRecoversActive() = runBlocking {
        val f = Fixture()
        try {
            f.openAndAdmit(uid = "314159", epoch = "so-epoch-1")
            assertTrue(f.vault.records.isNotEmpty())

            // Fail deleteAll -> BLOCKED + cleanup.kind == ACCOUNT_SIGN_OUT, never fatalBlock bricked
            f.vault.failDeleteAll = 1
            val failed = f.service.signOutAccount()
            assertEquals(CampusAuthorityCode.VAULT_FAILED, failed.code)
            val blocked = f.service.snapshot()
            assertEquals(CampusAuthorityPhase.BLOCKED, blocked.phase)
            assertEquals(null, blocked.accountKey)
            assertTrue(blocked.requiresRelogin)
            assertEquals(CampusCleanupKind.ACCOUNT_SIGN_OUT, f.store.current!!.cleanup!!.kind)

            // In-process recover() retries cleanup and converges to ACTIVE
            assertEquals(CampusAuthorityCode.OK, f.service.recover().code)
            val recovered = f.service.snapshot()
            assertEquals(CampusAuthorityPhase.ACTIVE, recovered.phase)
            assertEquals(null, f.store.current!!.cleanup)
            assertEquals(null, recovered.accountKey)
            assertTrue(recovered.requiresRelogin)
            assertTrue(f.vault.records.isEmpty())
            assertEquals(CampusPrivacyState.GRANTED, recovered.privacyState)
            serviceCloseHelper(f.service)
        } finally {
            // already closed
        }

        // Restart scenario: deleteAll failing across first process close, then restart open() auto-retries
        val f2 = Fixture()
        f2.openAndAdmit(uid = "271828", epoch = "so-epoch-2")
        // Simulate crash right after WAL BLOCKED commit without running deleteAll:
        // inject failure + simulate process crash on first attempt via failDeleteAll=1 and drop instance.
        f2.vault.failDeleteAll = 1
        assertEquals(CampusAuthorityCode.VAULT_FAILED, f2.service.signOutAccount().code)
        f2.service.close()

        // New service instance on the same journalStore + vault (restart), clean vault failure flag
        f2.vault.failDeleteAll = 0
        val restarted2 = ChaoxingAuthorityService(
            journalStore = f2.store,
            vault = f2.vault,
            legacyProbe = { CampusLegacyNamespaceState.FRESH },
            switchPort = FakeOwnerSwitchPort(f2.vault),
            leasePort = f2.lease,
            ids = SequentialCampusIds("restart-so-2"),
        )
        val openResult = restarted2.open()
        assertEquals(CampusAuthorityCode.OK, openResult.code)
        assertEquals(CampusAuthorityPhase.ACTIVE, openResult.snapshot.phase)
        assertEquals(null, restarted2.snapshot().accountKey)
        assertTrue(f2.vault.records.isEmpty())
        restarted2.close()
    }

    private fun serviceCloseHelper(s: ChaoxingAuthorityService) {
        runBlocking { s.close() }
    }

    @Test
    fun signOutWalCrashBeforeDeleteAllRecoversOnRestartOpen() = runBlocking {
        val f = Fixture()
        f.openAndAdmit(uid = "161803", epoch = "crash-epoch")
        assertTrue(f.vault.records.isNotEmpty())

        // WAL persisted (BLOCKED + ACCOUNT_SIGN_OUT), then process crashes before deleteAll.
        f.vault.failDeleteAll = 1
        assertEquals(CampusAuthorityCode.VAULT_FAILED, f.service.signOutAccount().code)
        // Simulate OS process death (releases lease lock without clean close, keeps records & journal)
        f.lease.simulateProcessDeath()

        f.vault.failDeleteAll = 0
        val restarted = ChaoxingAuthorityService(
            journalStore = f.store,
            vault = f.vault,
            legacyProbe = { CampusLegacyNamespaceState.FRESH },
            switchPort = FakeOwnerSwitchPort(f.vault),
            leasePort = f.lease,
            ids = SequentialCampusIds("crash-restart"),
        )
        val opened = restarted.open()
        assertEquals(CampusAuthorityCode.OK, opened.code)
        assertEquals(CampusAuthorityPhase.ACTIVE, opened.snapshot.phase)
        assertEquals(null, opened.snapshot.accountKey)
        assertEquals(null, f.store.current!!.cleanup)
        assertTrue(f.vault.records.isEmpty(), "restart open() must delete residual ciphertext")
        restarted.close()
    }

    @Test
    fun signOutOnFailedOwnerSwitchNeverTouchesSwitchJournal() = runBlocking {
        val f = Fixture()
        try {
            assertEquals(CampusAuthorityCode.OK, f.service.open().code)
            assertEquals(CampusAuthorityCode.OK, f.service.grantConsent("v1", "h1").code)
            f.switchPort.failWebState = true
            val switchResult = f.service.switchOwner(CampusAuthorityOwner.KMP)
            assertTrue(switchResult.code != CampusAuthorityCode.OK)
            assertEquals(CampusAuthorityPhase.BLOCKED, f.service.snapshot().phase)
            val cleanupBefore = f.store.current!!.cleanup
            assertEquals(CampusCleanupKind.OWNER_SWITCH, cleanupBefore!!.kind)
            val seqBefore = f.store.current!!.journalSeq

            val signOutResult = f.service.signOutAccount()
            assertEquals(CampusAuthorityCode.BLOCKED, signOutResult.code)
            assertEquals(seqBefore, f.store.current!!.journalSeq)
            assertEquals(cleanupBefore, f.store.current!!.cleanup)
            assertEquals(CampusCleanupKind.OWNER_SWITCH, f.store.current!!.cleanup!!.kind)
        } finally {
            f.service.close()
        }
    }

    @Test
    fun scopedStoreNamespaceIsolationAndJournalExpectedRootValidation() {
        // Non-campus rootServiceId in pendingTransaction passes with expectedRootServiceId and fails with default.
        val baseKey = campusRootVaultKey(
            CampusAuthorityOwner.KMP, 1L, "chaoxing-uid:1", "ep1", ChaoxingSessionProvider.rootServiceId,
        )
        val base = moe.rinn.mychu.shared.campus.authority.CampusAuthorityJournal(
            owner = CampusAuthorityOwner.KMP,
            phase = CampusAuthorityPhase.BLOCKED,
            account = null,
            pendingTransaction = moe.rinn.mychu.shared.campus.authority.CampusPendingTransaction(
                kind = moe.rinn.mychu.shared.campus.authority.CampusPendingTransactionKind.ACCOUNT_INSTALL,
                id = "txn-1",
                startedAtEpochMs = 100L,
                owner = CampusAuthorityOwner.KMP,
                ownerGeneration = 1L,
                expectedAccountKey = null,
                expectedIdentityEpoch = null,
                expectedAccountRevision = null,
                targetAccountKey = "chaoxing-uid:1",
                targetIdentityEpoch = "ep1",
                targetAccountRevision = 1L,
                rootRecordKey = baseKey,
                rootRecordDigest = "abc",
            ),
            usedIdentityEpochs = listOf("ep1"),
        )
        assertEquals(
            "PENDING_TRANSACTION_ROOT_INVALID",
            CampusAuthorityJournalCodec.validate(base),
        )
        assertEquals(null, CampusAuthorityJournalCodec.validate(base, "chaoxing-root"))
        val encoded = CampusAuthorityJournalCodec.encode(base)
        assertIs<CampusAuthorityJournalDecodeResult.Invalid>(CampusAuthorityJournalCodec.decode(encoded))
        assertIs<CampusAuthorityJournalDecodeResult.Valid>(
            CampusAuthorityJournalCodec.decode(encoded, "chaoxing-root"),
        )
    }

    @Test
    fun dispatchBridgeRejectsCrossProviderAndHonorsGlobalPrivacyGate() = runBlocking {
        val f = Fixture()
        try {
            f.openAndAdmit(uid = "777")
            assertEquals(CampusAuthorityCode.OK, f.service.registerEngine("engine-1").code)
            val captured = f.service.captureFence("course", "/", "engine-1", null)
            assertTrue(captured.ok)
            val cxSessionGuard = ChaoxingScopeGuardFactory.fromFence(captured.fence!!)
            assertEquals(ChaoxingSessionProvider.id, cxSessionGuard.providerId)

            val globalGate = SessionGlobalPrivacyGate()
            val bridge = SessionAuthorityDispatchBridge(
                providerId = ChaoxingSessionProvider.id,
                authorityPort = f.service,
                globalPrivacyGate = globalGate,
            )
            assertFalse(bridge.isBlocked())

            // Cross-provider guard is rejected on admit and withCurrentAllowed
            val campusGuard = cxSessionGuard.copy(providerId = SessionProviderId.trustedHostBinding("campus"))
            val (campusContract, campusReq) = contract(campusGuard)
            val crossDecision = bridge.admitDispatch(campusGuard, campusContract, campusReq) { SessionDispatchReservation() }
            assertIs<SessionAdmissionDecision.Rejected>(crossDecision)
            assertEquals(SessionRequestFailureReason.OPERATION_SCOPE_MISMATCH, crossDecision.reason)
            assertEquals(null, bridge.withCurrentAllowed(campusGuard) { "x" })

            // Correct provider guard is admitted and settled
            val (cxContract, cxReq) = contract(cxSessionGuard)
            val admitted = bridge.admitDispatch(cxSessionGuard, cxContract, cxReq) { SessionDispatchReservation() }
            val admittedOk = assertIs<SessionAdmissionDecision.Admitted>(admitted)
            assertIs<SessionSettlementOutcome.Applied<String>>(
                bridge.settleDispatch(admittedOk.admission) { "settled" },
            )

            // Global privacy gate blocks admission and settlement
            val admitted2 = assertIs<SessionAdmissionDecision.Admitted>(
                bridge.admitDispatch(cxSessionGuard, cxContract, cxReq) { SessionDispatchReservation() },
            )
            globalGate.block()
            assertTrue(bridge.isBlocked())
            assertEquals(
                SessionAdmissionDecision.Rejected(SessionRequestFailureReason.PRIVACY_BLOCKED),
                bridge.admitDispatch(cxSessionGuard, cxContract, cxReq) { SessionDispatchReservation() },
            )
            assertEquals(
                SessionSettlementOutcome.PrivacyBlocked,
                bridge.settleDispatch(admitted2.admission) { "late" },
            )
            assertEquals(0, bridge.activeAdmissionCountForTest())
        } finally {
            f.service.close()
        }
    }
}
