package moe.rinn.mychu.shared.chaoxing.authority

import java.io.File
import java.nio.file.Files
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import kotlinx.coroutines.runBlocking
import moe.rinn.mychu.shared.campus.authority.AndroidCampusAuthorityJournalStore
import moe.rinn.mychu.shared.campus.authority.AndroidKeyStoreCampusVaultCipher
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityCode
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityJournalRead
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityOwner
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityPhase
import moe.rinn.mychu.shared.campus.authority.CampusLegacyNamespaceState
import moe.rinn.mychu.shared.campus.authority.CampusPrivacyState
import moe.rinn.mychu.shared.campus.authority.CampusVaultCipher
import moe.rinn.mychu.shared.campus.authority.MemoryScopedStorePort
import moe.rinn.mychu.shared.campus.authority.SequentialCampusIds
import moe.rinn.mychu.shared.campus.s3.AndroidCampusVaultAdapter
import moe.rinn.mychu.shared.campus.s3.CampusComposedBindingResult
import moe.rinn.mychu.shared.campus.s3.CampusIsolatedHostComposition
import moe.rinn.mychu.shared.campus.s3.CampusServices
import moe.rinn.mychu.shared.campus.s3.CampusWebViewCookieSeed
import moe.rinn.mychu.shared.campus.s3.CampusWebViewSeedLoad
import moe.rinn.mychu.shared.campus.transport.CampusSessionProvider
import moe.rinn.mychu.shared.session.core.SessionProviderId

private class ChaoxingTestAesGcmCipher(
    private val seedKey: ByteArray = ByteArray(32) { (it * 13 + 5).toByte() },
) : CampusVaultCipher {
    @Volatile
    var failEncrypt = false
    @Volatile
    var failDecrypt = false
    private val random = SecureRandom()
    private val key = SecretKeySpec(seedKey, "AES")

    override fun encrypt(plaintext: ByteArray): ByteArray {
        if (failEncrypt) throw IllegalStateException("synthetic chaoxing encrypt error")
        val iv = ByteArray(12)
        random.nextBytes(iv)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(128, iv))
        return iv + cipher.doFinal(plaintext)
    }

    override fun decrypt(ciphertext: ByteArray): ByteArray {
        if (failDecrypt) throw IllegalStateException("synthetic chaoxing decrypt error")
        require(ciphertext.size > 12) { "ciphertext too short" }
        val iv = ciphertext.copyOfRange(0, 12)
        val body = ciphertext.copyOfRange(12, ciphertext.size)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, iv))
        return cipher.doFinal(body)
    }
}

class AndroidChaoxingVaultAdapterTest {
    private fun freshBase(): File = Files.createTempDirectory("rin104-cx-vault-").toFile()

    private fun cookies(value: String, domain: String = ".chaoxing.com") = listOf(
        ChaoxingStoredCookie(
            name = "cx_tok",
            value = value,
            domain = domain,
            hostOnly = false,
            path = "/",
            expiresAtEpochMs = 1_800_000_000_000L,
            secure = true,
            httpOnly = true,
            sameSite = "Lax",
        ),
    )

    private fun createAdapter(
        base: File,
        cipher: CampusVaultCipher = ChaoxingTestAesGcmCipher(),
        directorySync: moe.rinn.mychu.shared.campus.authority.CampusDirectorySync =
            moe.rinn.mychu.shared.campus.authority.CampusDirectorySync { true },
    ) = AndroidChaoxingVaultAdapter.createWithTestCipher(
        baseDirectory = base,
        cipher = cipher,
        providerId = ChaoxingSessionProvider.id,
        directorySync = directorySync,
    )

    @Test
    fun isolatedDirectoryAliasHierarchyAndProviderRestriction() {
        assertEquals("chaoxing-kmp-isolated-v1", AndroidChaoxingVaultAdapter.ISOLATED_ROOT_DIR_NAME)
        assertFalse(AndroidChaoxingVaultAdapter.ISOLATED_ROOT_DIR_NAME.contains("campus"))
        val alias = AndroidChaoxingVaultAdapter.resolveIsolatedKeystoreAlias(ChaoxingSessionProvider.id)
        assertTrue(alias.startsWith("mychu.chaoxing.credential.vault.kmp.v1."))
        assertFalse(alias == AndroidKeyStoreCampusVaultCipher.DEFAULT_ALIAS)
        assertFalse(alias.startsWith("mychu.campus."))

        val base = freshBase()
        try {
            assertFailsWith<IllegalArgumentException> {
                AndroidChaoxingVaultAdapter.resolveIsolatedKeystoreAlias(
                    ChaoxingSessionProvider.id,
                    aliasOverride = AndroidKeyStoreCampusVaultCipher.DEFAULT_ALIAS,
                )
            }
            assertFailsWith<IllegalArgumentException> {
                AndroidChaoxingVaultAdapter.resolveIsolatedKeystoreAlias(
                    ChaoxingSessionProvider.id,
                    aliasOverride = "mychu.campus.credential.vault.kmp.v1.chaoxing",
                )
            }
            assertFailsWith<IllegalArgumentException> {
                AndroidChaoxingVaultAdapter.resolveIsolatedKeystoreAlias(
                    SessionProviderId.trustedHostBinding("campus"),
                )
            }
            assertFailsWith<IllegalArgumentException> {
                AndroidChaoxingVaultAdapter.createWithTestCipher(
                    base,
                    ChaoxingTestAesGcmCipher(),
                    SessionProviderId.trustedHostBinding("campus"),
                )
            }

            val adapter = createAdapter(base)
            assertEquals(
                File(base.canonicalFile, "chaoxing-kmp-isolated-v1/chaoxing").path,
                adapter.namespaceDirectory.path,
            )
            assertTrue(adapter.journalDirectory.parentFile == adapter.namespaceDirectory)
            assertTrue(adapter.vaultDirectory.parentFile == adapter.namespaceDirectory)
            assertTrue(adapter.leaseDirectory.parentFile == adapter.namespaceDirectory)

            // Symlink escape / campus nesting rejected
            val campusNested = File(base, "campus-parent")
            assertFailsWith<IllegalArgumentException> {
                AndroidChaoxingVaultAdapter.createWithTestCipher(campusNested, ChaoxingTestAesGcmCipher())
            }
            Files.createDirectories(File(adapter.namespaceDirectory, "vault").toPath().parent)
            assertFailsWith<IllegalArgumentException> {
                validateChaoxingCanonicalChild(adapter.vaultDirectory, File(adapter.vaultDirectory, "x"), adapter.vaultDirectory, true)
            }
        } finally {
            base.deleteRecursively()
        }
    }

    @Test
    fun ciphertextAtRestRestartRecoveryAndCrossGuardRejection() = runBlocking {
        val base = freshBase()
        val cipher = ChaoxingTestAesGcmCipher()
        try {
            val adapter1 = createAdapter(base, cipher)
            val svc1 = adapter1.buildAuthorityService(
                legacyProbe = { CampusLegacyNamespaceState.FRESH },
                switchPort = moe.rinn.mychu.shared.campus.authority.FakeOwnerSwitchPort(),
                ids = SequentialCampusIds("cx1"),
            )
            assertEquals(CampusAuthorityCode.OK, svc1.open().code)
            assertEquals(CampusAuthorityCode.OK, svc1.grantConsent("v1", "h1").code)
            assertEquals(CampusAuthorityCode.OK, svc1.switchOwner(CampusAuthorityOwner.KMP).code)
            assertEquals(CampusAuthorityCode.OK, svc1.installVerifiedAccount("998877", "cx-ep-1", cookies("cx-secret-value-1")).code)
            val lease1 = svc1.createLease("cx-course", "/")
            assertTrue(lease1.code == CampusAuthorityCode.OK)
            val guard1 = ChaoxingScopeGuardFactory.fromFence(lease1.lease!!.fence)

            val loaded1 = adapter1.loadRootCookiesForGuard(svc1, guard1)
            assertEquals("cx-secret-value-1", assertIs<ChaoxingRootCookieLoadResult.Loaded>(loaded1).cookies.single().value)
            svc1.close()

            // Ciphertext files never contain plaintext secret, uid account key, or cookie name
            val files = File(adapter1.vaultDirectory, "records").listFiles().orEmpty().filter { it.isFile }
            assertEquals(1, files.size)
            // P1-2: disk ciphertext filename must hash canonicalKey("chaoxing") ("chaoxing-vault-key-v1" prefix)
            val expectedCxKey = moe.rinn.mychu.shared.campus.authority.campusRootVaultKey(
                owner = CampusAuthorityOwner.KMP,
                ownerGeneration = svc1.snapshot().ownerGeneration,
                accountKey = "chaoxing-uid:998877",
                identityEpoch = "cx-ep-1",
                rootServiceId = ChaoxingSessionProvider.rootServiceId,
            )
            val chaoxingHash = moe.rinn.mychu.shared.storage.sha256Hex(expectedCxKey.canonicalKey("chaoxing"))
            val campusHash = moe.rinn.mychu.shared.storage.sha256Hex(expectedCxKey.canonicalKey("campus"))
            assertEquals("v1-$chaoxingHash.vault", files.single().name)
            assertTrue(files.single().name != "v1-$campusHash.vault")
            for (file in files) {
                val text = file.readBytes().decodeToString()
                assertFalse(text.contains("cx-secret-value-1"))
                assertFalse(text.contains("chaoxing-uid:998877"))
                assertFalse(text.contains("cx_tok"))
            }
            // Journal files also contain no cookie secret
            for (jf in adapter1.journalDirectory.listFiles().orEmpty().filter { it.isFile }) {
                assertFalse(jf.readText().contains("cx-secret-value-1"))
            }

            // Restart: fresh adapter & service, owner KMP persists
            val adapter2 = createAdapter(base, cipher)
            val svc2 = adapter2.buildAuthorityService(
                legacyProbe = { CampusLegacyNamespaceState.FRESH },
                switchPort = moe.rinn.mychu.shared.campus.authority.FakeOwnerSwitchPort(),
                ids = SequentialCampusIds("cx2"),
            )
            assertEquals(CampusAuthorityCode.OK, svc2.open().code)
            assertEquals("chaoxing-uid:998877", svc2.snapshot().accountKey)
            assertEquals(CampusAuthorityOwner.KMP, svc2.snapshot().owner)
            assertEquals(CampusAuthorityCode.OK, svc2.registerEngine("eng-2").code)
            val fence2 = svc2.captureFence("cx-course", "/", "eng-2", null).fence!!
            val guard2 = ChaoxingScopeGuardFactory.fromFence(fence2)
            assertIs<ChaoxingRootCookieLoadResult.Loaded>(adapter2.loadRootCookiesForGuard(svc2, guard2))

            // Foreign provider guard fails closed even if fields otherwise match
            val campusGuard = guard2.copy(providerId = CampusSessionProvider.id)
            assertIs<ChaoxingRootCookieLoadResult.Unavailable>(adapter2.loadRootCookiesForGuard(svc2, campusGuard))

            // Invalid domains cannot enter vault via installVerifiedAccount
            assertEquals(
                CampusAuthorityCode.INVALID_ARGUMENT,
                svc2.installVerifiedAccount("112233", "cx-ep-bad", cookies("evil", "chd.edu.cn")).code,
            )
            svc2.close()
        } finally {
            base.deleteRecursively()
        }
    }

    /**
     * C0 independent review hard constraint #1 regression: both installVerifiedAccount
     * and applyRootRefresh encrypted-write failures must leave a pendingTransaction
     * with rootRecordKey.serviceId == "chaoxing-root" that survives close/restart and
     * `AndroidCampusAuthorityJournalStore.read()` + `recover()` cleanly.
     */
    @Test
    fun pendingTransactionRootServiceIdSurvivesRestartAndRecoversActive() = runBlocking {
        val base = freshBase()
        val cipher = ChaoxingTestAesGcmCipher()
        try {
            // Case A: installVerifiedAccount encryption failure -> restart -> recover to ACTIVE
            run {
                val adapter1 = createAdapter(base, cipher)
                val svc1 = adapter1.buildAuthorityService(
                    legacyProbe = { CampusLegacyNamespaceState.FRESH },
                    switchPort = moe.rinn.mychu.shared.campus.authority.FakeOwnerSwitchPort(),
                    ids = SequentialCampusIds("ia"),
                )
                assertEquals(CampusAuthorityCode.OK, svc1.open().code)
                assertEquals(CampusAuthorityCode.OK, svc1.grantConsent("v1", "h1").code)
                assertEquals(CampusAuthorityCode.OK, svc1.switchOwner(CampusAuthorityOwner.KMP).code)

                cipher.failEncrypt = true
                val failedInstall = svc1.installVerifiedAccount("424242", "ep-install", cookies("pending-install-secret"))
                assertEquals(CampusAuthorityCode.VAULT_FAILED, failedInstall.code)
                val blocked = svc1.snapshot()
                assertEquals(CampusAuthorityPhase.BLOCKED, blocked.phase)
                assertNotNull(blocked.pendingTransactionKind)
                svc1.close()

                // Raw journal store with chaoxing-root must decode, and with default unified-identity must fail!
                val dir = adapter1.journalDirectory
                val cxRead = AndroidCampusAuthorityJournalStore(
                    isolatedDirectory = dir,
                    directorySync = { true },
                    expectedRootServiceId = ChaoxingSessionProvider.rootServiceId,
                ).read()
                val present = assertIs<CampusAuthorityJournalRead.Present>(cxRead)
                assertEquals("chaoxing-root", present.journal.pendingTransaction!!.rootRecordKey!!.id.serviceId)

                val campusRead = AndroidCampusAuthorityJournalStore(
                    isolatedDirectory = dir,
                    directorySync = { true },
                ).read()
                assertIs<moe.rinn.mychu.shared.campus.authority.CampusAuthorityJournalRead.Invalid>(campusRead)

                // Restart with recovered cipher -> open() + recover() reach ACTIVE without PENDING_TRANSACTION_ROOT_INVALID
                cipher.failEncrypt = false
                val adapter2 = createAdapter(base, cipher)
                val svc2 = adapter2.buildAuthorityService(
                    legacyProbe = { CampusLegacyNamespaceState.FRESH },
                    switchPort = moe.rinn.mychu.shared.campus.authority.FakeOwnerSwitchPort(),
                    ids = SequentialCampusIds("ib"),
                )
                val opened = svc2.open()
                assertEquals(CampusAuthorityCode.OK, opened.code)
                assertEquals(CampusAuthorityCode.OK, svc2.recover().code)
                val recovered = svc2.snapshot()
                // Install never wrote a root before failing, so recovery safely rolls back to
                // ACTIVE with no pending transaction (and no active account yet) — crucially NOT
                // blocked by PENDING_TRANSACTION_ROOT_INVALID or JOURNAL_CORRUPT.
                assertEquals(CampusAuthorityPhase.ACTIVE, recovered.phase)
                assertEquals(null, recovered.pendingTransactionKind)
                assertTrue(recovered.blockedReason != CampusAuthorityCode.JOURNAL_CORRUPT)
                assertEquals(CampusAuthorityCode.NO_ACTIVE_ACCOUNT, recovered.blockedReason)
                assertEquals(
                    CampusAuthorityCode.OK,
                    svc2.installVerifiedAccount("424242", "ep-install-2", cookies("post-recover-secret")).code,
                )
                assertEquals("chaoxing-uid:424242", svc2.snapshot().accountKey)
                assertFalse(svc2.snapshot().admissionBlocked)
                svc2.close()
            }

            // Case B: applyRootRefresh visible-but-unconfirmed write (directory sync fails) ->
            // restart with healthy sync -> recover() confirms durable record and commits revision+1 ACTIVE.
            // Note: pure encrypt() failure in ROOT_REFRESH leaves old record missing/diverged and S1
            // deliberately returns ROOT_REFRESH_RECOVERY_AMBIGUOUS (VAULT_VERIFY_FAILED) until verified;
            // directory-sync failure keeps the exact encrypted record visible so recovery finalizes it.
            run {
                val syncHealthy = java.util.concurrent.atomic.AtomicBoolean(false)
                val flakySync = moe.rinn.mychu.shared.campus.authority.CampusDirectorySync { dir ->
                    // Fail only the vault records directory sync (during put), allow journal sync.
                    syncHealthy.get() || dir.name != "records"
                }
                val adapter3 = createAdapter(base, cipher, flakySync)
                val svc3 = adapter3.buildAuthorityService(
                    legacyProbe = { CampusLegacyNamespaceState.FRESH },
                    switchPort = moe.rinn.mychu.shared.campus.authority.FakeOwnerSwitchPort(),
                    ids = SequentialCampusIds("ra"),
                )
                assertEquals(CampusAuthorityCode.OK, svc3.open().code)
                val failedRefresh = svc3.applyRootRefresh(1L, cookies("pending-refresh-secret"))
                assertEquals(CampusAuthorityCode.VAULT_FAILED, failedRefresh.code)
                assertEquals(CampusAuthorityPhase.BLOCKED, svc3.snapshot().phase)
                assertEquals(
                    moe.rinn.mychu.shared.campus.authority.CampusPendingTransactionKind.ROOT_REFRESH,
                    svc3.snapshot().pendingTransactionKind,
                )
                svc3.close()

                // Verify journal store with chaoxing-root reads pending ROOT_REFRESH; default campus fails.
                val dir = adapter3.journalDirectory
                val cxRead = AndroidCampusAuthorityJournalStore(
                    isolatedDirectory = dir,
                    directorySync = { true },
                    expectedRootServiceId = ChaoxingSessionProvider.rootServiceId,
                ).read()
                assertEquals(
                    "chaoxing-root",
                    assertIs<CampusAuthorityJournalRead.Present>(cxRead).journal.pendingTransaction!!.rootRecordKey!!.id.serviceId,
                )

                // Restart with directory sync restored -> open() resolves pending txn via confirmDurable -> ACTIVE rev 2
                syncHealthy.set(true)
                val adapter4 = createAdapter(base, cipher) // default sync = { true }
                val svc4 = adapter4.buildAuthorityService(
                    legacyProbe = { CampusLegacyNamespaceState.FRESH },
                    switchPort = moe.rinn.mychu.shared.campus.authority.FakeOwnerSwitchPort(),
                    ids = SequentialCampusIds("rb"),
                )
                val opened = svc4.open()
                assertEquals(CampusAuthorityCode.OK, opened.code, "restart must not fail with PENDING_TRANSACTION_ROOT_INVALID")
                assertEquals(CampusAuthorityCode.OK, svc4.recover().code)
                val snap = svc4.snapshot()
                assertEquals(CampusAuthorityPhase.ACTIVE, snap.phase)
                assertEquals(2L, snap.accountRevision)
                assertEquals("chaoxing-uid:424242", snap.accountKey)
                assertFalse(snap.admissionBlocked)
                svc4.close()
            }
        } finally {
            base.deleteRecursively()
        }
    }

    @Test
    fun sideBySideSameUidIsolationWithCampusVaultAdapter() = runBlocking {
        val base = freshBase()
        val campusAdapter = AndroidCampusVaultAdapter.createWithTestCipher(
            baseDirectory = base,
            cipher = ChaoxingTestAesGcmCipher(),
            providerId = CampusSessionProvider.id,
            directorySync = { true },
        )
        val cxCipher = ChaoxingTestAesGcmCipher()
        val cxAdapter = createAdapter(base, cxCipher)

        val campusComp: CampusIsolatedHostComposition = campusAdapter.buildComposition(
            legacyProbe = { CampusLegacyNamespaceState.FRESH },
            switchPort = moe.rinn.mychu.shared.campus.authority.FakeOwnerSwitchPort(),
            privacyPort = moe.rinn.mychu.shared.campus.authority.FakePrivacyPort(
                moe.rinn.mychu.shared.campus.authority.SyntheticUserDataStore(),
            ),
            scopedPort = MemoryScopedStorePort(),
            ids = SequentialCampusIds("camp-"),
            nowMs = { 1_700_000_000_000L },
        )
        val cxSvc = cxAdapter.buildAuthorityService(
            legacyProbe = { CampusLegacyNamespaceState.FRESH },
            switchPort = moe.rinn.mychu.shared.campus.authority.FakeOwnerSwitchPort(),
            scopedPort = MemoryScopedStorePort(),
            ids = SequentialCampusIds("cx-"),
            nowMs = { 1_700_000_000_000L },
        )

        try {
            // Both run on the same numeric UID "998899"
            assertEquals(CampusAuthorityCode.OK, campusComp.open().code)
            assertEquals(CampusAuthorityCode.OK, campusComp.grantConsent("camp-v1", "camp-h1").code)
            assertTrue(campusComp.switchOwner(CampusAuthorityOwner.KMP).ok)
            assertTrue(
                campusAdapter.installSyntheticAccount(
                    campusComp,
                    accountKey = "synthetic:rin33:998899",
                    identityEpoch = "camp-ep-same",
                    rootCookies = listOf(
                        CampusWebViewCookieSeed("CASTGC", "campus-secret-castgc", "ids.chd.edu.cn", "/", true, true),
                    ),
                ).ok,
            )
            val campusBinding = (campusComp.openStandaloneBinding(
                "camp-engine",
                CampusServices.serviceHall,
                ttlMs = 60_000L,
            ) as CampusComposedBindingResult.Bound).binding

            assertEquals(CampusAuthorityCode.OK, cxSvc.open().code)
            assertEquals(CampusAuthorityCode.OK, cxSvc.grantConsent("cx-v1", "cx-h1").code)
            assertEquals(CampusAuthorityCode.OK, cxSvc.switchOwner(CampusAuthorityOwner.KMP).code)
            assertEquals(CampusAuthorityCode.OK, cxSvc.installVerifiedAccount("998899", "cx-ep-same", cookies("cx-secret-uid-998899")).code)
            val cxFence = cxSvc.captureFence("cx-course", "/").fence!!
            val cxGuard = ChaoxingScopeGuardFactory.fromFence(cxFence)

            // Directories, journals, leases, and vaults are completely disjoint
            assertTrue(campusAdapter.namespaceDirectory.canonicalFile != cxAdapter.namespaceDirectory.canonicalFile)
            assertTrue(campusAdapter.journalDirectory.canonicalFile != cxAdapter.journalDirectory.canonicalFile)
            assertTrue(campusAdapter.vaultDirectory.canonicalFile != cxAdapter.vaultDirectory.canonicalFile)
            assertTrue(campusAdapter.leaseDirectory.canonicalFile != cxAdapter.leaseDirectory.canonicalFile)
            val campusRootPath = campusAdapter.namespaceDirectory.parentFile!!.canonicalPath
            assertFalse(
                cxAdapter.namespaceDirectory.canonicalPath
                    .startsWith(campusRootPath + File.separator + "campus"),
            )

            // Each side reads its own secret
            assertEquals("cx-secret-uid-998899", assertIs<ChaoxingRootCookieLoadResult.Loaded>(
                cxAdapter.loadRootCookiesForGuard(cxSvc, cxGuard),
            ).cookies.single().value)
            val campusSeed = campusAdapter.loadRootSeedForTest(campusBinding.guard)
            assertIs<CampusWebViewSeedLoad.Loaded>(campusSeed)
            assertEquals("campus-secret-castgc", campusSeed.cookies.single().value)

            // Cross-provider guard can never read the other's root secret
            val crossCx = cxGuard.copy(providerId = CampusSessionProvider.id)
            assertIs<ChaoxingRootCookieLoadResult.Unavailable>(cxAdapter.loadRootCookiesForGuard(cxSvc, crossCx))
            assertIs<CampusWebViewSeedLoad.Unavailable>(
                campusAdapter.loadRootSeedForTest(
                    campusBinding.guard.copy(
                        providerId = ChaoxingSessionProvider.id,
                        accountKey = "synthetic:rin33:998899",
                    ),
                ),
            )

            // Chaoxing signOutAccount clears ONLY chaoxing vault, leaving campus intact
            assertEquals(CampusAuthorityCode.OK, cxSvc.signOutAccount().code)
            assertTrue(File(cxAdapter.vaultDirectory, "records").listFiles().orEmpty().isEmpty())
            assertTrue(File(campusAdapter.vaultDirectory, "records").listFiles().orEmpty().isNotEmpty())
            assertEquals("campus-secret-castgc", assertIs<CampusWebViewSeedLoad.Loaded>(
                campusAdapter.loadRootSeedForTest(campusBinding.guard),
            ).cookies.single().value)

            // Reinstall chaoxing then switch account; campus still intact
            assertEquals(CampusAuthorityCode.OK, cxSvc.installVerifiedAccount("998899", "cx-ep-2", cookies("cx-new-secret")).code)
            assertEquals(CampusAuthorityCode.OK, cxSvc.installVerifiedAccount("555666", "cx-ep-3", cookies("cx-uid-3-secret")).code)
            assertEquals("campus-secret-castgc", assertIs<CampusWebViewSeedLoad.Loaded>(
                campusAdapter.loadRootSeedForTest(campusBinding.guard),
            ).cookies.single().value)

            // Reverse: campus switch/cleanup leaves Chaoxing untouched
            assertTrue(campusComp.switchOwner(CampusAuthorityOwner.DART).ok)
            val cxNow = cxSvc.snapshot()
            assertEquals("chaoxing-uid:555666", cxNow.accountKey)
            val cxFenceAfter = cxSvc.captureFence("cx-course", "/").fence!!
            assertEquals("cx-uid-3-secret", assertIs<ChaoxingRootCookieLoadResult.Loaded>(
                cxAdapter.loadRootCookiesForGuard(cxSvc, ChaoxingScopeGuardFactory.fromFence(cxFenceAfter)),
            ).cookies.single().value)
        } finally {
            cxSvc.close()
            campusComp.close()
            base.deleteRecursively()
        }
    }

    @Test
    fun foreignServiceRejectedAndAndroidSignOutWalFailureRestartRecovery() = runBlocking {
        val base = freshBase()
        try {
            // An unopened/independent service not built by this adapter must be rejected by loadRootCookiesForGuard
            val foreignAdapter = AndroidChaoxingVaultAdapter.createWithTestCipher(
                baseDirectory = File(base, "other-cx-root"),
                cipher = ChaoxingTestAesGcmCipher(),
                providerId = ChaoxingSessionProvider.id,
                directorySync = { true },
            )
            val foreignService = foreignAdapter.buildAuthorityService(
                legacyProbe = { CampusLegacyNamespaceState.FRESH },
                switchPort = moe.rinn.mychu.shared.campus.authority.FakeOwnerSwitchPort(),
            )
            assertEquals(CampusAuthorityCode.OK, foreignService.open().code)

            val adapter1 = createAdapter(base)
            val svc1 = adapter1.buildAuthorityService(
                legacyProbe = { CampusLegacyNamespaceState.FRESH },
                switchPort = moe.rinn.mychu.shared.campus.authority.FakeOwnerSwitchPort(),
            )
            assertEquals(CampusAuthorityCode.OK, svc1.open().code)
            assertEquals(CampusAuthorityCode.OK, svc1.grantConsent("v1", "h1").code)
            assertEquals(CampusAuthorityCode.OK, svc1.switchOwner(CampusAuthorityOwner.KMP).code)
            assertEquals(CampusAuthorityCode.OK, svc1.installVerifiedAccount("7654321", "so-ep-1", cookies("cx-so-secret")).code)
            val fence = svc1.captureFence("cx-course", "/").fence!!
            val guard = ChaoxingScopeGuardFactory.fromFence(fence)

            // Foreign service cannot read this adapter's vault through loadRootCookiesForGuard
            val foreignResult = adapter1.loadRootCookiesForGuard(foreignService, guard)
            assertIs<ChaoxingRootCookieLoadResult.Unavailable>(foreignResult)
            // Bound service reads normally
            assertIs<ChaoxingRootCookieLoadResult.Loaded>(adapter1.loadRootCookiesForGuard(svc1, guard))

            // Simulate WAL failure on Android vault (recordDirectory contains an unexpected subdirectory entry
            // so AndroidCampusCredentialVault.deleteAll() returns verified=false without deleting it)
            val recordsDir = File(adapter1.vaultDirectory, "records")
            val blockerDir = File(recordsDir, "unexpected-dir-blocker")
            assertTrue(blockerDir.mkdirs())
            val failedSignOut = svc1.signOutAccount()
            assertEquals(CampusAuthorityCode.VAULT_FAILED, failedSignOut.code)
            assertEquals(CampusAuthorityPhase.BLOCKED, svc1.snapshot().phase)
            assertEquals("chaoxing", adapter1.namespaceDirectory.name)
            assertTrue(File(recordsDir, "unexpected-dir-blocker").isDirectory)
            // Account must already be null and residual ciphertext records still on disk
            assertEquals(null, svc1.snapshot().accountKey)
            assertTrue(recordsDir.listFiles().orEmpty().filter { it.isFile }.isNotEmpty())
            svc1.close()
            foreignService.close()

            // Remove the blocker and restart: open() auto-retries WAL ACCOUNT_SIGN_OUT and deletes residual ciphertext
            assertTrue(blockerDir.delete())
            val adapter2 = createAdapter(base)
            val svc2 = adapter2.buildAuthorityService(
                legacyProbe = { CampusLegacyNamespaceState.FRESH },
                switchPort = moe.rinn.mychu.shared.campus.authority.FakeOwnerSwitchPort(),
            )
            val opened = svc2.open()
            assertEquals(CampusAuthorityCode.OK, opened.code)
            assertEquals(CampusAuthorityPhase.ACTIVE, opened.snapshot.phase)
            assertEquals(null, opened.snapshot.accountKey)
            assertTrue(recordsDir.listFiles().orEmpty().isEmpty())
            svc2.close()
        } finally {
            base.deleteRecursively()
        }
    }

    @Test
    fun commonMainChaoxingAndSessionHostPurityScan() {
        val start = File(System.getProperty("user.dir")).canonicalFile
        var dir: File? = start
        var repoRoot: File? = null
        while (dir != null) {
            if (File(dir, "android/shared/src/commonMain").isDirectory) {
                repoRoot = dir
                break
            }
            dir = dir.parentFile
        }
        val root = assertNotNull(repoRoot)
        val scanRoots = listOf(
            File(root, "android/shared/src/commonMain/kotlin/moe/rinn/mychu/shared/chaoxing"),
            File(root, "android/shared/src/commonMain/kotlin/moe/rinn/mychu/shared/session/host"),
        )
        val files = scanRoots.flatMap { base ->
            assertTrue(base.isDirectory, "missing scan root ${base.absolutePath}")
            base.walkTopDown().filter { it.isFile && it.extension == "kt" }.toList()
        }
        assertTrue(files.size >= 5)
        val forbiddenPrefixes = listOf(
            "import android.",
            "import androidx.",
            "import java.",
            "import javax.",
            "import io.flutter.",
        )
        for (file in files) {
            for (line in file.readLines(Charsets.UTF_8)) {
                val trimmed = line.trimStart()
                for (forbidden in forbiddenPrefixes) {
                    assertFalse(trimmed.startsWith(forbidden), "forbidden '$forbidden' in ${file.name}: $line")
                }
            }
        }
    }
}
