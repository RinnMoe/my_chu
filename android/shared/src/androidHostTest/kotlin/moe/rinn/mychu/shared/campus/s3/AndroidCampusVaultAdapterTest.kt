package moe.rinn.mychu.shared.campus.s3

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
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.runBlocking
import moe.rinn.mychu.shared.campus.authority.AndroidKeyStoreCampusVaultCipher
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityCode
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityOwner
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityPhase
import moe.rinn.mychu.shared.campus.authority.CampusPendingTransactionKind
import moe.rinn.mychu.shared.campus.authority.CampusPrivacyState
import moe.rinn.mychu.shared.campus.authority.CampusDirectorySync
import moe.rinn.mychu.shared.campus.authority.CampusLegacyNamespaceState
import moe.rinn.mychu.shared.campus.authority.CampusVaultCipher
import moe.rinn.mychu.shared.campus.authority.FakeOwnerSwitchPort
import moe.rinn.mychu.shared.campus.authority.FakePrivacyPort
import moe.rinn.mychu.shared.campus.authority.MemoryScopedStorePort
import moe.rinn.mychu.shared.campus.authority.SequentialCampusIds
import moe.rinn.mychu.shared.campus.authority.SyntheticUserDataStore
import moe.rinn.mychu.shared.campus.authority.TEST_CONSENT_HASH
import moe.rinn.mychu.shared.campus.authority.TEST_CONSENT_VERSION
import moe.rinn.mychu.shared.campus.transport.CampusSessionProvider
import moe.rinn.mychu.shared.session.core.SessionProviderId

/**
 * Host-JVM test-only AES-GCM cipher verifying S3 Vault adapter wiring without
 * claiming real Android Keystore/KeyMint hardware verification.
 */
private class S3TestOnlyAesGcmCipher : CampusVaultCipher {
    var failEncrypt = false
    var failDecrypt = false
    private val random = SecureRandom()
    private val key = SecretKeySpec(ByteArray(32) { (it * 13 + 5).toByte() }, "AES")

    override fun encrypt(plaintext: ByteArray): ByteArray {
        if (failEncrypt) throw IllegalStateException("synthetic encrypt error")
        val iv = ByteArray(12)
        random.nextBytes(iv)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(128, iv))
        return iv + cipher.doFinal(plaintext)
    }

    override fun decrypt(ciphertext: ByteArray): ByteArray {
        if (failDecrypt) throw IllegalStateException("synthetic decrypt error")
        require(ciphertext.size > 12) { "ciphertext too short" }
        val iv = ciphertext.copyOfRange(0, 12)
        val body = ciphertext.copyOfRange(12, ciphertext.size)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, iv))
        return cipher.doFinal(body)
    }
}

class AndroidCampusVaultAdapterTest {
    private fun freshBase(): File = Files.createTempDirectory("rin33-s3-vault-").toFile()

    private fun rootSeed(value: String, domain: String = "ids.chd.edu.cn") = listOf(
        CampusWebViewCookieSeed(
            name = "CASTGC",
            value = value,
            domain = domain,
            path = "/",
            hostOnly = true,
            secure = true,
        ),
    )

    private fun createAdapter(
        base: File,
        cipher: CampusVaultCipher = S3TestOnlyAesGcmCipher(),
        sync: CampusDirectorySync = CampusDirectorySync { true },
    ) = AndroidCampusVaultAdapter.createWithTestCipher(
        baseDirectory = base,
        cipher = cipher,
        providerId = CampusSessionProvider.id,
        directorySync = sync,
    )

    private suspend fun openComposition(
        adapter: AndroidCampusVaultAdapter,
        userData: SyntheticUserDataStore = SyntheticUserDataStore(),
    ): CampusIsolatedHostComposition {
        val composition = adapter.buildComposition(
            legacyProbe = { CampusLegacyNamespaceState.FRESH },
            switchPort = FakeOwnerSwitchPort(),
            privacyPort = FakePrivacyPort(userData),
            scopedPort = MemoryScopedStorePort(),
            ids = SequentialCampusIds(),
            nowMs = { 1_000_000L },
        )
        assertEquals(CampusAuthorityCode.OK, composition.open().code)
        return composition
    }

    @Test
    fun p1_03_directBypassAliasAndSymlinkEscapeAndStaleRevisionSeedAreBlocked(): Unit = runBlocking {
        // Independent Keystore alias check (no Keystore runtime required on JVM)
        val isolatedAlias = AndroidCampusVaultAdapter.resolveIsolatedKeystoreAlias(CampusSessionProvider.id)
        assertTrue(isolatedAlias.startsWith(AndroidCampusVaultAdapter.ISOLATED_KEYSTORE_ALIAS_PREFIX))
        assertFalse(isolatedAlias == AndroidKeyStoreCampusVaultCipher.DEFAULT_ALIAS)
        assertFailsWith<IllegalArgumentException> {
            AndroidCampusVaultAdapter.resolveIsolatedKeystoreAlias(
                CampusSessionProvider.id,
                aliasOverride = AndroidKeyStoreCampusVaultCipher.DEFAULT_ALIAS,
            )
        }
        assertFailsWith<IllegalArgumentException> {
            AndroidCampusVaultAdapter.resolveIsolatedKeystoreAlias(
                CampusSessionProvider.id,
                aliasOverride = "mychu.campus.credential.vault.s3.isolated.chaoxing",
            )
        }

        // Canonical path & symlink check helper
        val base = freshBase()
        try {
            val expectedParent = File(base.canonicalFile, "campus-kmp-isolated-v1")
            val child = File(expectedParent, "chd-campus")
            assertFailsWith<IllegalArgumentException> {
                validateCanonicalChild(expectedParent, child, child, isSymbolicLink = true)
            }
            assertFailsWith<IllegalArgumentException> {
                validateCanonicalChild(expectedParent, child, File(base.canonicalFile, "other"), isSymbolicLink = false)
            }

            // Direct composition bypasses of convenience wrappers are rejected
            val cipher = S3TestOnlyAesGcmCipher()
            val adapter = createAdapter(base, cipher)
            val comp = openComposition(adapter)
            try {
                assertEquals(CampusAuthorityCode.OK, comp.grantConsent(TEST_CONSENT_VERSION, TEST_CONSENT_HASH).code)
                assertTrue(comp.switchOwner(CampusAuthorityOwner.KMP).ok)

                val bypassedInstall = comp.installAccount(
                    accountKey = "real:prod:student-bypass",
                    identityEpoch = "ep-bypass",
                    rootSecret = encodeCampusRootCookieSeedJson(rootSeed("v1")),
                )
                assertEquals(CampusAuthorityCode.INVALID_ARGUMENT, bypassedInstall.code)
                assertEquals(
                    0,
                    File(adapter.vaultDirectory, "records").listFiles().orEmpty().size,
                )

                val badSecretInstall = comp.installAccount(
                    accountKey = "synthetic:rin33:bad-secret",
                    identityEpoch = "ep-bad",
                    rootSecret = "plain-not-cookie-json",
                )
                assertEquals(CampusAuthorityCode.INVALID_ARGUMENT, badSecretInstall.code)

                // Valid synthetic install -> refresh -> stale-revision seed read blocked
                assertTrue(
                    adapter.installSyntheticAccount(
                        comp,
                        accountKey = "synthetic:rin33:acct-rev",
                        identityEpoch = "ep-rev-1",
                        rootCookies = rootSeed("seed-rev-1"),
                    ).ok,
                )
                val oldBinding = (comp.openStandaloneBinding(
                    "eng-rev-1",
                    CampusServices.serviceHall,
                    ttlMs = 2L * 60L * 60L * 1_000L,
                ) as CampusComposedBindingResult.Bound).binding
                val rev = assertNotNull(comp.snapshot().accountRevision)

                // Unbound seed port fails closed
                val unbound = adapter.createUnboundSeedPortForTest().loadRootIdentitySeed(
                    oldBinding.guard,
                    CampusSessionProvider.rootCookieDomains,
                )
                assertIs<CampusWebViewSeedLoad.Unavailable>(unbound)

                // Direct refresh with malformed secret rejected
                assertEquals(
                    CampusAuthorityCode.INVALID_ARGUMENT,
                    comp.applyRootRefresh(rev, "not-valid-cookie-json").code,
                )

                // Valid refresh bumps revision; old guard can NO LONGER read new root
                assertTrue(adapter.refreshSyntheticRoot(comp, rev, rootSeed("seed-rev-2")).ok)
                val staleSeed = adapter.loadRootSeedForTest(oldBinding.guard)
                assertIs<CampusWebViewSeedLoad.Unavailable>(staleSeed)
                assertEquals("ROOT_SEED_GUARD_STALE", staleSeed.code)

                // Fresh guard reads seed-rev-2
                val newBinding = (comp.openStandaloneBinding(
                    "eng-rev-2",
                    CampusServices.serviceHall,
                    ttlMs = 2L * 60L * 60L * 1_000L,
                ) as CampusComposedBindingResult.Bound).binding
                val freshSeed = adapter.loadRootSeedForTest(newBinding.guard)
                assertIs<CampusWebViewSeedLoad.Loaded>(freshSeed)
                assertEquals("seed-rev-2", freshSeed.cookies.single().value)
            } finally {
                comp.close()
            }
        } finally {
            base.deleteRecursively()
        }
    }

    @Test
    fun syntheticPrefixAndNamespaceIsolationAreEnforced(): Unit = runBlocking {
        val base = freshBase()
        try {
            val cipher = S3TestOnlyAesGcmCipher()
            assertFailsWith<IllegalArgumentException> {
                AndroidCampusVaultAdapter.createWithTestCipher(base, cipher, SessionProviderId("../escape"))
            }
            assertFailsWith<IllegalArgumentException> {
                AndroidCampusVaultAdapter.createWithTestCipher(base, cipher, SessionProviderId("chaoxing-shared"))
            }
            val adapter = createAdapter(base, cipher)
            assertTrue(adapter.journalDirectory.path.startsWith(adapter.namespaceDirectory.path))
            assertTrue(adapter.vaultDirectory.path.startsWith(adapter.namespaceDirectory.path))
            assertTrue(adapter.leaseDirectory.path.startsWith(adapter.namespaceDirectory.path))

            val composition = openComposition(adapter)
            try {
                assertEquals(
                    CampusAuthorityCode.OK,
                    composition.grantConsent(TEST_CONSENT_VERSION, TEST_CONSENT_HASH).code,
                )
                assertFailsWith<IllegalArgumentException> {
                    adapter.installSyntheticAccount(
                        composition,
                        accountKey = "real:prod:student-1",
                        identityEpoch = "ep-1",
                        rootCookies = rootSeed("synthetic-only"),
                    )
                }
            } finally {
                composition.close()
            }
        } finally {
            base.deleteRecursively()
        }
    }

    @Test
    fun ciphertextAtRestSurvivesRestartAndSeedPortReadsOnlyCurrentGuard(): Unit = runBlocking {
        val base = freshBase()
        try {
            val cipher = S3TestOnlyAesGcmCipher()
            val adapter1 = createAdapter(base, cipher)
            val comp1 = openComposition(adapter1)
            assertEquals(CampusAuthorityCode.OK, comp1.grantConsent(TEST_CONSENT_VERSION, TEST_CONSENT_HASH).code)
            assertTrue(comp1.switchOwner(CampusAuthorityOwner.KMP).ok)
            assertTrue(
                adapter1.installSyntheticAccount(
                    comp1,
                    accountKey = "synthetic:rin33:acct-1",
                    identityEpoch = "ep-1",
                    rootCookies = rootSeed("secret-tgc-v1"),
                ).ok,
            )
            // Verify ciphertext at rest contains neither secret nor account key
            val records = File(adapter1.vaultDirectory, "records").listFiles().orEmpty().filter { it.isFile }
            assertEquals(1, records.size)
            val raw = records.single().readBytes().decodeToString()
            assertFalse(raw.contains("secret-tgc-v1"))
            assertFalse(raw.contains("synthetic:rin33:acct-1"))
            comp1.close()

            // Recreate fresh adapter & composition on same directory
            val adapter2 = createAdapter(base, cipher)
            val comp2 = openComposition(adapter2)
            try {
                val binding = (comp2.openStandaloneBinding(
                    "eng-restart",
                    CampusServices.serviceHall,
                    ttlMs = 2L * 60L * 60L * 1_000L,
                ) as CampusComposedBindingResult.Bound).binding
                val loaded = adapter2.loadRootSeedForTest(
                    binding.guard,
                    CampusSessionProvider.rootCookieDomains,
                )
                assertIs<CampusWebViewSeedLoad.Loaded>(loaded)
                assertEquals("secret-tgc-v1", loaded.cookies.single().value)

                // Account switch replaces root and deletes prior record
                assertTrue(
                    adapter2.installSyntheticAccount(
                        comp2,
                        accountKey = "synthetic:rin33:acct-2",
                        identityEpoch = "ep-2",
                        rootCookies = rootSeed("secret-tgc-v2"),
                    ).ok,
                )
                val staleRead = adapter2.loadRootSeedForTest(
                    binding.guard,
                    CampusSessionProvider.rootCookieDomains,
                )
                assertIs<CampusWebViewSeedLoad.Unavailable>(staleRead)
                val remainingFiles = File(adapter2.vaultDirectory, "records").listFiles().orEmpty().filter { it.isFile }
                assertEquals(1, remainingFiles.size)
            } finally {
                comp2.close()
            }
        } finally {
            base.deleteRecursively()
        }
    }

    @Test
    fun encryptFailureBlocksRefreshUntilRecoveryAndPrivacyWithdrawalClearsVault(): Unit = runBlocking {
        val base = freshBase()
        try {
            val cipher = S3TestOnlyAesGcmCipher()
            var syncAllowed = true
            val adapter = createAdapter(
                base,
                cipher,
                sync = CampusDirectorySync { dir ->
                    if (dir.path.contains("${File.separator}vault")) syncAllowed else true
                },
            )
            val comp = openComposition(adapter)
            try {
                assertEquals(CampusAuthorityCode.OK, comp.grantConsent(TEST_CONSENT_VERSION, TEST_CONSENT_HASH).code)
                assertTrue(comp.switchOwner(CampusAuthorityOwner.KMP).ok)
                assertTrue(
                    adapter.installSyntheticAccount(
                        comp,
                        accountKey = "synthetic:rin33:acct-fail",
                        identityEpoch = "ep-1",
                        rootCookies = rootSeed("seed-v1"),
                    ).ok,
                )
                val rev = assertNotNull(comp.snapshot().accountRevision)
                val initialBinding = (comp.openStandaloneBinding(
                    "eng-initial",
                    CampusServices.serviceHall,
                    ttlMs = 2L * 60L * 60L * 1_000L,
                ) as CampusComposedBindingResult.Bound).binding

                // (b) Encrypt failure on account install blocks admission, then recovers preserving acct-fail
                cipher.failEncrypt = true
                val installFailed = adapter.installSyntheticAccount(
                    comp,
                    accountKey = "synthetic:rin33:acct-switch-fail",
                    identityEpoch = "ep-2",
                    rootCookies = rootSeed("seed-v2"),
                )
                assertFalse(installFailed.ok)
                assertTrue(comp.snapshot().admissionBlocked)

                cipher.failEncrypt = false
                assertTrue(comp.recover().ok)
                assertFalse(comp.snapshot().admissionBlocked)
                // Old binding from before the failed install transaction is now stale
                assertIs<CampusWebViewSeedLoad.Unavailable>(
                    adapter.loadRootSeedForTest(
                        initialBinding.guard,
                        CampusSessionProvider.rootCookieDomains,
                    ),
                )
                val afterInstallRecoverBinding = (comp.openStandaloneBinding(
                    "eng-after-install-recover",
                    CampusServices.serviceHall,
                    ttlMs = 2L * 60L * 60L * 1_000L,
                ) as CampusComposedBindingResult.Bound).binding
                val preserved = adapter.loadRootSeedForTest(
                    afterInstallRecoverBinding.guard,
                    CampusSessionProvider.rootCookieDomains,
                )
                assertIs<CampusWebViewSeedLoad.Loaded>(preserved)
                assertEquals("seed-v1", preserved.cookies.single().value)

                // (c) Directory sync failure on root refresh blocks admission until durable confirmation succeeds
                syncAllowed = false
                val syncFailed = adapter.refreshSyntheticRoot(comp, rev, rootSeed("seed-v2"))
                assertFalse(syncFailed.ok)
                assertTrue(comp.snapshot().admissionBlocked)

                syncAllowed = true
                assertTrue(comp.recover().ok)
                assertFalse(comp.snapshot().admissionBlocked)
                assertEquals(rev + 1L, comp.snapshot().accountRevision)
                val freshAfterRefresh = (comp.openStandaloneBinding(
                    "eng-after-refresh",
                    CampusServices.serviceHall,
                    ttlMs = 2L * 60L * 60L * 1_000L,
                ) as CampusComposedBindingResult.Bound).binding
                val refreshed = adapter.loadRootSeedForTest(
                    freshAfterRefresh.guard,
                    CampusSessionProvider.rootCookieDomains,
                )
                assertIs<CampusWebViewSeedLoad.Loaded>(refreshed)
                assertEquals("seed-v2", refreshed.cookies.single().value)

                // (d) Local privacy withdrawal revokes stale guard access immediately and retains
                // account records; a failed root refresh stays pending and privacy-gated.
                assertTrue(comp.beginPrivacyWithdrawal().drained)
                val afterPrivacy = adapter.loadRootSeedForTest(
                    freshAfterRefresh.guard,
                    CampusSessionProvider.rootCookieDomains,
                )
                assertIs<CampusWebViewSeedLoad.Unavailable>(afterPrivacy)
                assertEquals("synthetic:rin33:acct-fail", comp.snapshot().accountKey)
                assertEquals(CampusAuthorityCode.OK, comp.grantConsent(TEST_CONSENT_VERSION, TEST_CONSENT_HASH).code)

                // P0-1 regression: encrypt failure puts a ROOT_REFRESH into BLOCKED with a durable
                // pendingTransaction. Privacy withdrawal must NOT clear pendingTransaction (which
                // previously persisted BLOCKED + pendingTransaction=null -> LEGACY_NAMESPACE_UNPROVEN).
                cipher.failEncrypt = true
                val refreshFailed = adapter.refreshSyntheticRoot(comp, rev + 1L, rootSeed("seed-v3"))
                assertFalse(refreshFailed.ok)
                assertEquals(CampusAuthorityPhase.BLOCKED, comp.snapshot().phase)
                assertEquals(CampusPendingTransactionKind.ROOT_REFRESH, comp.snapshot().pendingTransactionKind)

                assertEquals(CampusAuthorityCode.OK, comp.beginPrivacyWithdrawal().code)
                val withdrawnPending = comp.snapshot()
                assertEquals(CampusPrivacyState.RE_CONSENT_REQUIRED, withdrawnPending.privacyState)
                assertEquals(CampusAuthorityPhase.BLOCKED, withdrawnPending.phase)
                assertEquals(CampusPendingTransactionKind.ROOT_REFRESH, withdrawnPending.pendingTransactionKind)
                assertEquals("synthetic:rin33:acct-fail", withdrawnPending.accountKey)
            } finally {
                cipher.failEncrypt = false
                comp.close()
            }

            // Restart with encryption restored: pending ROOT_REFRESH intent is preserved (not
            // misclassified as LEGACY_NAMESPACE_UNPROVEN) and privacy stays RE_CONSENT_REQUIRED.
            // The failed root put left the old root in vault, so ambiguous ROOT_REFRESH stays
            // BLOCKED with its pending transaction intact until explicit recovery.
            val adapterRestart = createAdapter(base, cipher)
            val reopened = adapterRestart.buildComposition(
                legacyProbe = { CampusLegacyNamespaceState.FRESH },
                switchPort = FakeOwnerSwitchPort(),
                privacyPort = FakePrivacyPort(SyntheticUserDataStore()),
                scopedPort = MemoryScopedStorePort(),
                ids = SequentialCampusIds("restart"),
                nowMs = { 1_000_000L },
            )
            try {
                val openRes = reopened.open()
                assertNotEquals(CampusAuthorityCode.LEGACY_NAMESPACE_UNPROVEN, openRes.code)
                assertNotEquals(CampusAuthorityCode.LEGACY_NAMESPACE_UNPROVEN, openRes.snapshot.blockedReason)
                val snap = reopened.snapshot()
                assertEquals(CampusPrivacyState.RE_CONSENT_REQUIRED, snap.privacyState)
                assertEquals(CampusAuthorityPhase.BLOCKED, snap.phase)
                assertEquals(CampusPendingTransactionKind.ROOT_REFRESH, snap.pendingTransactionKind)
                assertEquals("synthetic:rin33:acct-fail", snap.accountKey)
            } finally {
                assertTrue(reopened.close())
            }

            // Full P0-1 restart-to-ACTIVE chain: an unconfirmed ACCOUNT_INSTALL rolled back after
            // withdrawal + restart recovers to ACTIVE while keeping RE_CONSENT_REQUIRED until grantConsent.
            val base2 = freshBase()
            try {
                val cipher2 = S3TestOnlyAesGcmCipher()
                val adapter2 = createAdapter(base2, cipher2)
                val compA = openComposition(adapter2)
                assertEquals(CampusAuthorityCode.OK, compA.grantConsent(TEST_CONSENT_VERSION, TEST_CONSENT_HASH).code)
                assertTrue(compA.switchOwner(CampusAuthorityOwner.KMP).ok)
                assertTrue(
                    adapter2.installSyntheticAccount(
                        compA,
                        accountKey = "synthetic:rin33:acct-p0",
                        identityEpoch = "ep-p0-1",
                        rootCookies = rootSeed("p0-root-1"),
                    ).ok,
                )
                cipher2.failEncrypt = true
                val installBlocked = adapter2.installSyntheticAccount(
                    compA,
                    accountKey = "synthetic:rin33:acct-p0-b",
                    identityEpoch = "ep-p0-2",
                    rootCookies = rootSeed("p0-root-2"),
                )
                assertFalse(installBlocked.ok)
                assertEquals(CampusAuthorityPhase.BLOCKED, compA.snapshot().phase)
                assertEquals(CampusAuthorityCode.OK, compA.beginPrivacyWithdrawal().code)
                assertEquals(CampusPendingTransactionKind.ACCOUNT_INSTALL, compA.snapshot().pendingTransactionKind)
                cipher2.failEncrypt = false
                assertTrue(compA.close())

                val compB = openComposition(createAdapter(base2, cipher2))
                try {
                    assertEquals(CampusAuthorityCode.OK, compB.recover().code)
                    val recovered = compB.snapshot()
                    assertEquals(CampusAuthorityPhase.ACTIVE, recovered.phase)
                    assertNull(recovered.pendingTransactionKind)
                    assertEquals(CampusPrivacyState.RE_CONSENT_REQUIRED, recovered.privacyState)
                    assertEquals("synthetic:rin33:acct-p0", recovered.accountKey)
                    assertEquals(CampusAuthorityCode.PRIVACY_NOT_GRANTED, recovered.blockedReason)
                    assertFalse(recovered.requiresRelogin)
                    assertEquals(CampusAuthorityCode.OK, compB.grantConsent(TEST_CONSENT_VERSION, TEST_CONSENT_HASH).code)
                    assertEquals(CampusPrivacyState.GRANTED, compB.snapshot().privacyState)
                    assertFalse(compB.snapshot().admissionBlocked)
                } finally {
                    assertTrue(compB.close())
                }
            } finally {
                base2.deleteRecursively()
            }
        } finally {
            base.deleteRecursively()
        }
    }

    @Test
    fun tamperedCiphertextAndOutOfScopeCookieSeedsFailClosed(): Unit = runBlocking {
        assertNull(
            decodeCampusRootCookieSeedJson(
                encodeCampusRootCookieSeedJson(
                    listOf(
                        CampusWebViewCookieSeed("CASTGC", "v", "evil.example.com", "/", true, true),
                    ),
                ),
                CampusSessionProvider.rootCookieDomains,
            ),
        )
        assertNull(
            decodeCampusRootCookieSeedJson(
                encodeCampusRootCookieSeedJson(
                    listOf(
                        CampusWebViewCookieSeed("CASTGC", "v", "ids.chd.edu.cn", "/auth", true, true),
                    ),
                ),
                CampusSessionProvider.rootCookieDomains,
            ),
        )
        assertNull(
            decodeCampusRootCookieSeedJson(
                encodeCampusRootCookieSeedJson(
                    listOf(
                        CampusWebViewCookieSeed("CASTGC", "v", "ids.chd.edu.cn", "/", false, true),
                    ),
                ),
                CampusSessionProvider.rootCookieDomains,
            ),
        )

        val base = freshBase()
        try {
            val cipher = S3TestOnlyAesGcmCipher()
            val adapter = createAdapter(base, cipher)
            val comp = openComposition(adapter)
            try {
                assertEquals(CampusAuthorityCode.OK, comp.grantConsent(TEST_CONSENT_VERSION, TEST_CONSENT_HASH).code)
                assertTrue(comp.switchOwner(CampusAuthorityOwner.KMP).ok)
                assertTrue(
                    adapter.installSyntheticAccount(
                        comp,
                        accountKey = "synthetic:rin33:acct-tamper",
                        identityEpoch = "ep-1",
                        rootCookies = rootSeed("secret-tamper"),
                    ).ok,
                )
                val binding = (comp.openStandaloneBinding(
                    "eng-tamper",
                    CampusServices.serviceHall,
                    ttlMs = 2L * 60L * 60L * 1_000L,
                ) as CampusComposedBindingResult.Bound).binding
                val file = File(adapter.vaultDirectory, "records").listFiles().orEmpty().single { it.isFile }
                val bytes = file.readBytes()
                bytes[bytes.size - 1] = (bytes[bytes.size - 1].toInt() xor 0x22).toByte()
                file.writeBytes(bytes)
                val tampered = adapter.loadRootSeedForTest(
                    binding.guard,
                    CampusSessionProvider.rootCookieDomains,
                )
                assertIs<CampusWebViewSeedLoad.Unavailable>(tampered)
            } finally {
                comp.close()
            }
        } finally {
            base.deleteRecursively()
        }
    }
}
