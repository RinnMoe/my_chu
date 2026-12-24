package moe.rinn.mychu.shared.campus.s3

import java.io.File
import java.nio.file.Files
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.put
import moe.rinn.mychu.shared.campus.authority.AndroidCampusAuthorityJournalStore
import moe.rinn.mychu.shared.campus.authority.AndroidCampusAuthorityLeaseStore
import moe.rinn.mychu.shared.campus.authority.AndroidCampusCredentialVault
import moe.rinn.mychu.shared.campus.authority.AndroidKeyStoreCampusVaultCipher
import moe.rinn.mychu.shared.campus.authority.CAMPUS_ROOT_SCOPE_KEY
import moe.rinn.mychu.shared.campus.authority.CAMPUS_ROOT_SERVICE_ID
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityFileIo
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityIdSource
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityOwner
import moe.rinn.mychu.shared.campus.authority.CampusAuthoritySwitchPort
import moe.rinn.mychu.shared.campus.authority.CampusCredentialVault
import moe.rinn.mychu.shared.campus.authority.CampusDirectorySync
import moe.rinn.mychu.shared.campus.authority.CampusLegacyNamespaceProbe
import moe.rinn.mychu.shared.campus.authority.CampusPrivacyCleanupPort
import moe.rinn.mychu.shared.campus.authority.CampusScopedStorePort
import moe.rinn.mychu.shared.campus.authority.CampusVaultCipher
import moe.rinn.mychu.shared.campus.authority.CampusVaultDeleteAllResult
import moe.rinn.mychu.shared.campus.authority.CampusVaultDeleteResult
import moe.rinn.mychu.shared.campus.authority.CampusVaultDurabilityResult
import moe.rinn.mychu.shared.campus.authority.CampusVaultKey
import moe.rinn.mychu.shared.campus.authority.CampusVaultReadResult
import moe.rinn.mychu.shared.campus.authority.CampusVaultRecord
import moe.rinn.mychu.shared.campus.authority.CampusVaultRecordKind
import moe.rinn.mychu.shared.campus.authority.CampusVaultWriteResult
import moe.rinn.mychu.shared.campus.authority.UnavailableCampusScopedStorePort
import moe.rinn.mychu.shared.campus.authority.UnverifiedCampusAuthoritySwitchPort
import moe.rinn.mychu.shared.campus.authority.UnverifiedCampusLegacyNamespaceProbe
import moe.rinn.mychu.shared.campus.authority.UnverifiedCampusPrivacyCleanupPort
import moe.rinn.mychu.shared.campus.authority.campusRootVaultKey
import moe.rinn.mychu.shared.campus.transport.CampusSessionProvider
import moe.rinn.mychu.shared.session.core.SessionHttpTransport
import moe.rinn.mychu.shared.session.core.SessionProviderId
import moe.rinn.mychu.shared.session.core.SessionScopeGuard
import moe.rinn.mychu.shared.session.core.sessionNowEpochMs

/**
 * Vault boundary enforcing synthetic-account-only isolation and strict root
 * cookie payload format regardless of whether callers use convenience wrappers
 * or call the underlying composition/store directly.
 */
private class SyntheticGuardedCampusCredentialVault(
    private val delegate: CampusCredentialVault,
) : CampusCredentialVault {
    override suspend fun put(record: CampusVaultRecord): CampusVaultWriteResult {
        if (!record.key.binding.accountKey.startsWith(AndroidCampusVaultAdapter.SYNTHETIC_ACCOUNT_PREFIX)) {
            return CampusVaultWriteResult.Failed("VAULT_SYNTHETIC_POLICY_REJECTED")
        }
        if (record.key.id.kind == CampusVaultRecordKind.ROOT_COOKIE) {
            if (record.key.id.serviceId != CAMPUS_ROOT_SERVICE_ID ||
                record.key.id.scopeKey != CAMPUS_ROOT_SCOPE_KEY ||
                decodeCampusRootCookieSeedJson(record.secret, CampusSessionProvider.rootCookieDomains) == null
            ) {
                return CampusVaultWriteResult.Failed("VAULT_SYNTHETIC_POLICY_REJECTED")
            }
        }
        return delegate.put(record)
    }

    override suspend fun get(key: CampusVaultKey): CampusVaultReadResult {
        if (!key.binding.accountKey.startsWith(AndroidCampusVaultAdapter.SYNTHETIC_ACCOUNT_PREFIX)) {
            return CampusVaultReadResult.Failed("VAULT_SYNTHETIC_POLICY_REJECTED")
        }
        return delegate.get(key)
    }

    override suspend fun confirmDurable(
        key: CampusVaultKey,
        expectedPayloadDigest: String,
    ): CampusVaultDurabilityResult {
        if (!key.binding.accountKey.startsWith(AndroidCampusVaultAdapter.SYNTHETIC_ACCOUNT_PREFIX)) {
            return CampusVaultDurabilityResult.Failed("VAULT_SYNTHETIC_POLICY_REJECTED")
        }
        return delegate.confirmDurable(key, expectedPayloadDigest)
    }

    override suspend fun delete(key: CampusVaultKey): CampusVaultDeleteResult = delegate.delete(key)

    override suspend fun deleteAll(): CampusVaultDeleteAllResult = delegate.deleteAll()

    override suspend fun deleteAllExcept(keep: Set<CampusVaultKey>): CampusVaultDeleteAllResult =
        delegate.deleteAllExcept(keep)
}

/**
 * Isolated root-cookie seed loader reading ONLY the current guard-bound
 * `ROOT_COOKIE` entry from [CampusCredentialVault]. Fails closed by default
 * until [bindCurrentGuardVerifier] is wired to a trusted host composition, and
 * verifies guard currency (including `accountRevision`) both BEFORE and AFTER
 * reading from the vault.
 */
internal class CampusVaultWebViewSeedPort(
    private val vault: CampusCredentialVault,
    private val providerId: SessionProviderId = CampusSessionProvider.id,
) : CampusWebViewSeedPort {
    private var currentGuardVerifier: suspend (SessionScopeGuard) -> Boolean = { false }

    internal fun bindCurrentGuardVerifier(verifier: suspend (SessionScopeGuard) -> Boolean) {
        currentGuardVerifier = verifier
    }

    override suspend fun loadRootIdentitySeed(
        guard: SessionScopeGuard,
        allowedDomains: Set<String>,
    ): CampusWebViewSeedLoad {
        if (guard.providerId != providerId ||
            guard.ownerTag != CampusAuthorityOwner.KMP.name ||
            !guard.accountKey.startsWith(AndroidCampusVaultAdapter.SYNTHETIC_ACCOUNT_PREFIX)
        ) {
            return CampusWebViewSeedLoad.Unavailable("ROOT_SEED_GUARD_MISMATCH")
        }
        if (!currentGuardVerifier(guard)) {
            return CampusWebViewSeedLoad.Unavailable("ROOT_SEED_GUARD_STALE")
        }
        val key = campusRootVaultKey(
            owner = CampusAuthorityOwner.KMP,
            ownerGeneration = guard.ownerGeneration,
            accountKey = guard.accountKey,
            identityEpoch = guard.identityEpoch,
        )
        val decoded = when (val read = vault.get(key)) {
            CampusVaultReadResult.Missing -> return CampusWebViewSeedLoad.Unavailable("ROOT_SEED_MISSING")
            is CampusVaultReadResult.Failed -> return CampusWebViewSeedLoad.Unavailable("ROOT_SEED_VAULT_FAILED")
            is CampusVaultReadResult.Found ->
                decodeCampusRootCookieSeedJson(read.record.secret, allowedDomains)
                    ?: return CampusWebViewSeedLoad.Unavailable("ROOT_SEED_INVALID")
        }
        if (!currentGuardVerifier(guard)) {
            return CampusWebViewSeedLoad.Unavailable("ROOT_SEED_GUARD_STALE")
        }
        return CampusWebViewSeedLoad.Loaded(decoded)
    }
}

internal fun encodeCampusRootCookieSeedJson(cookies: List<CampusWebViewCookieSeed>): String =
    buildJsonArray {
        for (cookie in cookies) {
            add(
                buildJsonObject {
                    put("name", cookie.name)
                    put("value", cookie.value)
                    put("domain", cookie.domain)
                    put("path", cookie.path)
                    put("hostOnly", cookie.hostOnly)
                    put("secure", cookie.secure)
                },
            )
        }
    }.toString()

internal fun decodeCampusRootCookieSeedJson(
    raw: String,
    allowedDomains: Set<String>,
): List<CampusWebViewCookieSeed>? {
    val normalizedAllowed = allowedDomains.map { it.lowercase() }.toSet()
    val element = try {
        Json.parseToJsonElement(raw)
    } catch (_: Throwable) {
        return null
    }
    val array = element as? JsonArray ?: return null
    if (array.isEmpty()) return null
    val result = mutableListOf<CampusWebViewCookieSeed>()
    for (entry in array) {
        val obj = entry as? JsonObject ?: return null
        val name = obj.strictString("name") ?: return null
        val value = obj.strictString("value") ?: return null
        val domain = obj.strictString("domain")?.lowercase() ?: return null
        val path = obj.strictString("path") ?: return null
        val hostOnly = obj.strictBoolean("hostOnly") ?: return null
        val secure = obj.strictBoolean("secure") ?: return null
        if (name.isBlank() || value.isBlank()) return null
        if (domain !in normalizedAllowed) return null
        if (!hostOnly || !secure || path != "/") return null
        result += CampusWebViewCookieSeed(
            name = name,
            value = value,
            domain = domain,
            path = path,
            hostOnly = true,
            secure = true,
        )
    }
    return result
}

private fun JsonObject.strictString(key: String): String? {
    val el = this[key] ?: return null
    if (el !is JsonPrimitive || el is JsonNull || !el.isString) return null
    return el.contentOrNull
}

private fun JsonObject.strictBoolean(key: String): Boolean? {
    val el = this[key] ?: return null
    if (el !is JsonPrimitive || el is JsonNull || el.isString) return null
    return el.booleanOrNull
}

internal data class IsolatedDirectories(
    val isolatedRoot: File,
    val namespaceDirectory: File,
    val journalDirectory: File,
    val vaultDirectory: File,
    val leaseDirectory: File,
)

/** Pure path/symlink check helper so host tests can verify rejection deterministically. */
internal fun validateCanonicalChild(
    expectedParent: File,
    child: File,
    canonicalChild: File,
    isSymbolicLink: Boolean,
) {
    require(!isSymbolicLink) { "symbolic links are forbidden inside isolated storage: ${child.name}" }
    val parentPath = expectedParent.path
    require(canonicalChild.path.startsWith(parentPath + File.separator)) {
        "isolated storage path escapes expected parent: ${child.name}"
    }
    require(canonicalChild == child) {
        "isolated storage path resolves through an unexpected alias: ${child.name}"
    }
}

private fun checkChild(expectedParent: File, name: String): File {
    val child = File(expectedParent, name)
    val isSymlink = Files.isSymbolicLink(child.toPath())
    val canonicalChild = child.canonicalFile
    validateCanonicalChild(expectedParent, child, canonicalChild, isSymlink)
    return canonicalChild
}

internal fun validateIsolatedDirectoryHierarchy(
    baseDirectory: File,
    providerId: SessionProviderId,
): IsolatedDirectories {
    val rawProvider = providerId.value
    require(rawProvider.isNotBlank()) { "providerId must not be blank" }
    require(rawProvider.none { it == '/' || it == '\\' || it.isWhitespace() }) {
        "providerId contains invalid path characters"
    }
    require(!rawProvider.contains("..")) { "providerId must not contain traversal segments" }
    require(!rawProvider.lowercase().contains("chaoxing")) {
        "providerId must not share chaoxing namespace"
    }
    val canonicalBase = baseDirectory.canonicalFile
    val isolatedRoot = checkChild(canonicalBase, AndroidCampusVaultAdapter.ISOLATED_ROOT_DIR_NAME)
    val namespaceDir = checkChild(isolatedRoot, rawProvider)
    val journalDir = checkChild(namespaceDir, "journal")
    val vaultDir = checkChild(namespaceDir, "vault")
    val leaseDir = checkChild(namespaceDir, "lease")
    val recordsDir = File(vaultDir, "records")
    if (recordsDir.exists() || Files.isSymbolicLink(recordsDir.toPath())) {
        checkChild(vaultDir, "records")
    }
    return IsolatedDirectories(
        isolatedRoot = isolatedRoot,
        namespaceDirectory = namespaceDir,
        journalDirectory = journalDir,
        vaultDirectory = vaultDir,
        leaseDirectory = leaseDir,
    )
}

/**
 * Isolated Android storage & Keystore-backed Vault adapter wrapping S1's
 * journal, lease, and encrypted vault stores under a dedicated namespace:
 * `<baseDirectory>/campus-kmp-isolated-v1/<providerId>/{journal,vault,lease}`.
 *
 * Security boundaries enforced here (without altering S1):
 * - Independent Keystore alias prefix (`mychu.campus.credential.vault.s3.isolated.`),
 *   rejecting S1's default alias and any shared/chaoxing alias.
 * - Strict canonical root + subdir + symlink checks.
 * - Private underlying journal/lease/vault handles + synthetic-account &
 *   root-seed format guards enforced at both vault and composition boundaries.
 * - Per-composition guard verifier bound to [CampusVaultWebViewSeedPort] so
 *   stale revisions cannot read newer root credentials.
 */
internal class AndroidCampusVaultAdapter private constructor(
    val namespaceDirectory: File,
    val journalDirectory: File,
    val vaultDirectory: File,
    val leaseDirectory: File,
    val keystoreAlias: String?,
    private val providerId: SessionProviderId,
    private val journalStore: AndroidCampusAuthorityJournalStore,
    private val leaseStore: AndroidCampusAuthorityLeaseStore,
    private val guardedVault: CampusCredentialVault,
) {
    private var lastSeedPort: CampusVaultWebViewSeedPort? = null

    fun buildComposition(
        legacyProbe: CampusLegacyNamespaceProbe = UnverifiedCampusLegacyNamespaceProbe,
        switchPort: CampusAuthoritySwitchPort = UnverifiedCampusAuthoritySwitchPort,
        privacyPort: CampusPrivacyCleanupPort = UnverifiedCampusPrivacyCleanupPort,
        scopedPort: CampusScopedStorePort = UnavailableCampusScopedStorePort,
        ids: CampusAuthorityIdSource? = null,
        nowMs: () -> Long = ::sessionNowEpochMs,
        transport: SessionHttpTransport = UnavailableSessionHttpTransport,
        fixturePort: CampusOfflineAuthFixturePort = UnavailableCampusOfflineAuthFixturePort,
    ): CampusIsolatedHostComposition {
        val seedPort = CampusVaultWebViewSeedPort(guardedVault, providerId)
        val composition = CampusIsolatedHostComposition(
            CampusIsolatedHostConfig(
                journalStore = journalStore,
                vault = guardedVault,
                legacyProbe = legacyProbe,
                switchPort = switchPort,
                privacyPort = privacyPort,
                scopedPort = scopedPort,
                leasePort = leaseStore,
                ids = ids,
                nowMs = nowMs,
                transport = transport,
                fixturePort = fixturePort,
                webViewSeedPort = seedPort,
                accountInstallValidator = { accountKey, rootSecret ->
                    accountKey.startsWith(SYNTHETIC_ACCOUNT_PREFIX) &&
                        decodeCampusRootCookieSeedJson(rootSecret, CampusSessionProvider.rootCookieDomains) != null
                },
                rootRefreshValidator = { currentAccountKey, rootSecret ->
                    currentAccountKey != null &&
                        currentAccountKey.startsWith(SYNTHETIC_ACCOUNT_PREFIX) &&
                        decodeCampusRootCookieSeedJson(rootSecret, CampusSessionProvider.rootCookieDomains) != null
                },
            ),
        )
        seedPort.bindCurrentGuardVerifier { guard ->
            composition.isGuardCurrentForTrustedSeed(guard)
        }
        lastSeedPort = seedPort
        return composition
    }

    suspend fun installSyntheticAccount(
        composition: CampusIsolatedHostComposition,
        accountKey: String,
        identityEpoch: String,
        rootCookies: List<CampusWebViewCookieSeed>,
        drainTimeoutMs: Long = 5_000L,
    ): CampusHostLifecycleResult {
        require(accountKey.startsWith(SYNTHETIC_ACCOUNT_PREFIX)) {
            "only synthetic RIN-33 accounts are allowed in this isolated adapter"
        }
        val encoded = encodeCampusRootCookieSeedJson(rootCookies)
        require(decodeCampusRootCookieSeedJson(encoded, CampusSessionProvider.rootCookieDomains) != null) {
            "root seed cookies failed scope validation"
        }
        return composition.installAccount(
            accountKey = accountKey,
            identityEpoch = identityEpoch,
            rootSecret = encoded,
            drainTimeoutMs = drainTimeoutMs,
        )
    }

    suspend fun refreshSyntheticRoot(
        composition: CampusIsolatedHostComposition,
        expectedAccountRevision: Long,
        rootCookies: List<CampusWebViewCookieSeed>,
        drainTimeoutMs: Long = 5_000L,
    ): CampusHostLifecycleResult {
        val encoded = encodeCampusRootCookieSeedJson(rootCookies)
        require(decodeCampusRootCookieSeedJson(encoded, CampusSessionProvider.rootCookieDomains) != null) {
            "root seed cookies failed scope validation"
        }
        return composition.applyRootRefresh(
            expectedAccountRevision = expectedAccountRevision,
            rootSecret = encoded,
            drainTimeoutMs = drainTimeoutMs,
        )
    }

    internal suspend fun loadRootSeedForTest(
        guard: SessionScopeGuard,
        allowedDomains: Set<String> = CampusSessionProvider.rootCookieDomains,
    ): CampusWebViewSeedLoad {
        val port = lastSeedPort ?: return CampusWebViewSeedLoad.Unavailable("ROOT_SEED_PORT_UNBOUND")
        return port.loadRootIdentitySeed(guard, allowedDomains)
    }

    internal fun createUnboundSeedPortForTest(): CampusVaultWebViewSeedPort =
        CampusVaultWebViewSeedPort(guardedVault, providerId)

    companion object {
        const val ISOLATED_ROOT_DIR_NAME: String = "campus-kmp-isolated-v1"
        const val SYNTHETIC_ACCOUNT_PREFIX: String = "synthetic:rin33:"
        const val ISOLATED_KEYSTORE_ALIAS_PREFIX: String = "mychu.campus.credential.vault.s3.isolated."

        internal fun resolveIsolatedKeystoreAlias(
            providerId: SessionProviderId,
            aliasOverride: String? = null,
        ): String {
            val candidate = aliasOverride ?: "$ISOLATED_KEYSTORE_ALIAS_PREFIX${providerId.value}"
            require(candidate.isNotBlank()) { "keystore alias must not be blank" }
            require(candidate.none { it.isWhitespace() }) { "keystore alias must not contain whitespace" }
            require(candidate != AndroidKeyStoreCampusVaultCipher.DEFAULT_ALIAS) {
                "isolated vault must not reuse S1 default keystore alias"
            }
            require(!candidate.lowercase().contains("chaoxing")) {
                "isolated vault keystore alias must not reference chaoxing"
            }
            require(candidate.startsWith(ISOLATED_KEYSTORE_ALIAS_PREFIX)) {
                "isolated vault keystore alias must use isolated prefix"
            }
            return candidate
        }

        /**
         * Isolated Android Keystore factory using a dedicated Keystore alias
         * separate from S1's default alias. Caller remains responsible for
         * wiring only after Keystore/KeyMint device verification.
         */
        fun createWithAndroidKeystore(
            baseDirectory: File,
            providerId: SessionProviderId = CampusSessionProvider.id,
            aliasOverride: String? = null,
            directorySync: CampusDirectorySync = CampusAuthorityFileIo.defaultDirectorySync,
        ): AndroidCampusVaultAdapter {
            val alias = resolveIsolatedKeystoreAlias(providerId, aliasOverride)
            val dirs = validateIsolatedDirectoryHierarchy(baseDirectory, providerId)
            val rawVault = AndroidCampusCredentialVault(
                isolatedDirectory = dirs.vaultDirectory,
                cipher = AndroidKeyStoreCampusVaultCipher(alias = alias),
                directorySync = directorySync,
            )
            return AndroidCampusVaultAdapter(
                namespaceDirectory = dirs.namespaceDirectory,
                journalDirectory = dirs.journalDirectory,
                vaultDirectory = dirs.vaultDirectory,
                leaseDirectory = dirs.leaseDirectory,
                keystoreAlias = alias,
                providerId = providerId,
                journalStore = AndroidCampusAuthorityJournalStore(
                    isolatedDirectory = dirs.journalDirectory,
                    directorySync = directorySync,
                ),
                leaseStore = AndroidCampusAuthorityLeaseStore(
                    isolatedDirectory = dirs.leaseDirectory,
                ),
                guardedVault = SyntheticGuardedCampusCredentialVault(rawVault),
            )
        }

        /** Test-only factory injecting a synthetic cipher for host JVM tests. */
        internal fun createWithTestCipher(
            baseDirectory: File,
            cipher: CampusVaultCipher,
            providerId: SessionProviderId = CampusSessionProvider.id,
            directorySync: CampusDirectorySync = CampusAuthorityFileIo.defaultDirectorySync,
        ): AndroidCampusVaultAdapter {
            val dirs = validateIsolatedDirectoryHierarchy(baseDirectory, providerId)
            val rawVault = AndroidCampusCredentialVault(
                isolatedDirectory = dirs.vaultDirectory,
                cipher = cipher,
                directorySync = directorySync,
            )
            return AndroidCampusVaultAdapter(
                namespaceDirectory = dirs.namespaceDirectory,
                journalDirectory = dirs.journalDirectory,
                vaultDirectory = dirs.vaultDirectory,
                leaseDirectory = dirs.leaseDirectory,
                keystoreAlias = null,
                providerId = providerId,
                journalStore = AndroidCampusAuthorityJournalStore(
                    isolatedDirectory = dirs.journalDirectory,
                    directorySync = directorySync,
                ),
                leaseStore = AndroidCampusAuthorityLeaseStore(
                    isolatedDirectory = dirs.leaseDirectory,
                ),
                guardedVault = SyntheticGuardedCampusCredentialVault(rawVault),
            )
        }
    }
}
