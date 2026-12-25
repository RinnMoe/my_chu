package moe.rinn.mychu.shared.chaoxing.authority

import java.io.File
import java.nio.file.Files
import moe.rinn.mychu.shared.campus.authority.AndroidCampusAuthorityJournalStore
import moe.rinn.mychu.shared.campus.authority.AndroidCampusAuthorityLeaseStore
import moe.rinn.mychu.shared.campus.authority.AndroidCampusCredentialVault
import moe.rinn.mychu.shared.campus.authority.AndroidKeyStoreCampusVaultCipher
import moe.rinn.mychu.shared.campus.authority.CAMPUS_ROOT_SCOPE_KEY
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
import moe.rinn.mychu.shared.campus.authority.UnverifiedCampusPrivacyCleanupPort
import moe.rinn.mychu.shared.campus.authority.campusRootVaultKey
import moe.rinn.mychu.shared.session.core.SessionProviderId
import moe.rinn.mychu.shared.session.core.SessionScopeGuard
import moe.rinn.mychu.shared.session.core.sessionNowEpochMs
import moe.rinn.mychu.shared.storage.StorageSha256

/**
 * Vault policy guard for Chaoxing: only `chaoxing-uid:<digits>` accounts and
 * valid `chaoxing-root` ROOT_COOKIE payloads may enter the vault. Never reads
 * or writes any campus path or campus domain.
 */
private class ChaoxingPolicyCredentialVault(
    private val delegate: CampusCredentialVault,
) : CampusCredentialVault {
    private fun isKeyAllowed(key: CampusVaultKey): Boolean {
        if (!ChaoxingSessionProvider.isChaoxingAccountKey(key.binding.accountKey)) return false
        if (key.id.kind == CampusVaultRecordKind.ROOT_COOKIE &&
            (key.id.serviceId != ChaoxingSessionProvider.rootServiceId ||
                key.id.scopeKey != CAMPUS_ROOT_SCOPE_KEY)
        ) {
            return false
        }
        return true
    }

    override suspend fun put(record: CampusVaultRecord): CampusVaultWriteResult {
        if (!isKeyAllowed(record.key)) {
            return CampusVaultWriteResult.Failed("CHAOXING_VAULT_POLICY_REJECTED")
        }
        if (record.key.id.kind == CampusVaultRecordKind.ROOT_COOKIE &&
            ChaoxingRootCookieCodec.decode(record.secret) !is ChaoxingRootCookieCodec.DecodeResult.Valid
        ) {
            return CampusVaultWriteResult.Failed("CHAOXING_VAULT_POLICY_REJECTED")
        }
        return delegate.put(record)
    }

    override suspend fun get(key: CampusVaultKey): CampusVaultReadResult {
        if (!isKeyAllowed(key)) {
            return CampusVaultReadResult.Failed("CHAOXING_VAULT_POLICY_REJECTED")
        }
        return delegate.get(key)
    }

    override suspend fun confirmDurable(
        key: CampusVaultKey,
        expectedPayloadDigest: String,
    ): CampusVaultDurabilityResult {
        if (!isKeyAllowed(key)) {
            return CampusVaultDurabilityResult.Failed("CHAOXING_VAULT_POLICY_REJECTED")
        }
        return delegate.confirmDurable(key, expectedPayloadDigest)
    }

    override suspend fun delete(key: CampusVaultKey): CampusVaultDeleteResult = delegate.delete(key)

    override suspend fun deleteAll(): CampusVaultDeleteAllResult = delegate.deleteAll()

    override suspend fun deleteAllExcept(keep: Set<CampusVaultKey>): CampusVaultDeleteAllResult =
        delegate.deleteAllExcept(keep)
}

internal data class ChaoxingIsolatedDirectories(
    val isolatedRoot: File,
    val namespaceDirectory: File,
    val journalDirectory: File,
    val vaultDirectory: File,
    val leaseDirectory: File,
)

internal fun validateChaoxingCanonicalChild(
    expectedParent: File,
    child: File,
    canonicalChild: File,
    isSymbolicLink: Boolean,
) {
    require(!isSymbolicLink) { "symbolic links are forbidden inside Chaoxing isolated storage: ${child.name}" }
    val parentPath = expectedParent.path
    require(canonicalChild.path.startsWith(parentPath + File.separator)) {
        "Chaoxing isolated storage path escapes expected parent: ${child.name}"
    }
    require(canonicalChild == child) {
        "Chaoxing isolated storage path resolves through an unexpected alias: ${child.name}"
    }
}

internal fun validateChaoxingDirectoryHierarchy(baseDirectory: File): ChaoxingIsolatedDirectories {
    val canonicalBase = baseDirectory.canonicalFile
    var ancestor: File? = canonicalBase
    while (ancestor != null) {
        require(!ancestor.name.lowercase().contains("campus")) {
            "Chaoxing storage base must not be nested under a campus directory: ${ancestor.name}"
        }
        ancestor = ancestor.parentFile
    }
    fun checkChild(parent: File, name: String): File {
        require(!name.lowercase().contains("campus")) { "Chaoxing directory must not reference campus: $name" }
        val child = File(parent, name)
        val isSymlink = Files.isSymbolicLink(child.toPath())
        val canonicalChild = child.canonicalFile
        validateChaoxingCanonicalChild(parent, child, canonicalChild, isSymlink)
        return canonicalChild
    }

    val isolatedRoot = checkChild(canonicalBase, AndroidChaoxingVaultAdapter.ISOLATED_ROOT_DIR_NAME)
    val namespaceDir = checkChild(isolatedRoot, ChaoxingSessionProvider.namespaceTag)
    val journalDir = checkChild(namespaceDir, "journal")
    val vaultDir = checkChild(namespaceDir, "vault")
    val leaseDir = checkChild(namespaceDir, "lease")
    val recordsDir = File(vaultDir, "records")
    if (recordsDir.exists() || Files.isSymbolicLink(recordsDir.toPath())) {
        checkChild(vaultDir, "records")
    }
    return ChaoxingIsolatedDirectories(
        isolatedRoot = isolatedRoot,
        namespaceDirectory = namespaceDir,
        journalDirectory = journalDir,
        vaultDirectory = vaultDir,
        leaseDirectory = leaseDir,
    )
}

sealed interface ChaoxingRootCookieLoadResult {
    data class Loaded(val cookies: List<ChaoxingStoredCookie>) : ChaoxingRootCookieLoadResult
    data class Unavailable(val code: String) : ChaoxingRootCookieLoadResult
}

/**
 * Android Chaoxing vault/journal/lease adapter on a sibling root directory:
 * `<base>/chaoxing-kmp-isolated-v1/chaoxing/{journal,vault,lease}` with its own
 * Keystore alias prefix `mychu.chaoxing.credential.vault.kmp.v1.`.
 */
internal class AndroidChaoxingVaultAdapter private constructor(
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
    private var boundService: ChaoxingAuthorityService? = null

    fun buildAuthorityService(
        legacyProbe: CampusLegacyNamespaceProbe = ChaoxingLegacyNamespaceProbe(),
        switchPort: CampusAuthoritySwitchPort = UnverifiedCampusAuthoritySwitchPort,
        privacyPort: CampusPrivacyCleanupPort = UnverifiedCampusPrivacyCleanupPort,
        scopedPort: CampusScopedStorePort = UnavailableCampusScopedStorePort,
        ids: CampusAuthorityIdSource? = null,
        nowMs: () -> Long = ::sessionNowEpochMs,
    ): ChaoxingAuthorityService {
        val service = ChaoxingAuthorityService(
            journalStore = journalStore,
            vault = guardedVault,
            legacyProbe = legacyProbe,
            switchPort = switchPort,
            privacyPort = privacyPort,
            scopedPort = scopedPort,
            leasePort = leaseStore,
            nowMs = nowMs,
            ids = ids ?: defaultIds(),
        )
        boundService = service
        return service
    }

    /**
     * Reads Chaoxing root cookies for a guard only when the guard belongs to
     * [ChaoxingSessionProvider.id] and is currently valid both before and after
     * vault I/O, and the payload passes [ChaoxingRootCookieCodec]. Otherwise
     * returns [ChaoxingRootCookieLoadResult.Unavailable].
     */
    suspend fun loadRootCookiesForGuard(
        service: ChaoxingAuthorityService,
        guard: SessionScopeGuard,
    ): ChaoxingRootCookieLoadResult {
        if (service !== boundService) {
            return ChaoxingRootCookieLoadResult.Unavailable("ROOT_COOKIE_SERVICE_NOT_BOUND")
        }
        if (guard.providerId != providerId || guard.providerId != ChaoxingSessionProvider.id) {
            return ChaoxingRootCookieLoadResult.Unavailable("ROOT_COOKIE_GUARD_PROVIDER_MISMATCH")
        }
        if (guard.ownerTag != CampusAuthorityOwner.KMP.name ||
            !ChaoxingSessionProvider.isChaoxingAccountKey(guard.accountKey)
        ) {
            return ChaoxingRootCookieLoadResult.Unavailable("ROOT_COOKIE_GUARD_SCOPE_INVALID")
        }
        val campusGuard = ChaoxingScopeGuardFactory.toCampusGuard(guard)
            ?: return ChaoxingRootCookieLoadResult.Unavailable("ROOT_COOKIE_GUARD_INVALID")
        if (!service.isGuardCurrentForTrustedSeed(guard)) {
            return ChaoxingRootCookieLoadResult.Unavailable("ROOT_COOKIE_GUARD_STALE")
        }
        val key = campusRootVaultKey(
            owner = campusGuard.owner,
            ownerGeneration = campusGuard.ownerGeneration,
            accountKey = campusGuard.accountKey,
            identityEpoch = campusGuard.identityEpoch,
            rootServiceId = ChaoxingSessionProvider.rootServiceId,
        )
        val raw = when (val read = guardedVault.get(key)) {
            is CampusVaultReadResult.Found -> read.record.secret
            CampusVaultReadResult.Missing ->
                return ChaoxingRootCookieLoadResult.Unavailable("ROOT_COOKIE_MISSING")
            is CampusVaultReadResult.Failed ->
                return ChaoxingRootCookieLoadResult.Unavailable("ROOT_COOKIE_VAULT_FAILED")
        }
        if (!service.isGuardCurrentForTrustedSeed(guard)) {
            return ChaoxingRootCookieLoadResult.Unavailable("ROOT_COOKIE_GUARD_STALE")
        }
        val decoded = ChaoxingRootCookieCodec.decode(raw)
            as? ChaoxingRootCookieCodec.DecodeResult.Valid
            ?: return ChaoxingRootCookieLoadResult.Unavailable("ROOT_COOKIE_INVALID")
        return ChaoxingRootCookieLoadResult.Loaded(decoded.cookies)
    }

    private fun defaultIds(): CampusAuthorityIdSource = object : CampusAuthorityIdSource {
        override fun nextHex(byteCount: Int): String {
            val bytes = ByteArray(byteCount)
            kotlin.random.Random.Default.nextBytes(bytes)
            return StorageSha256.hex(bytes)
        }
    }

    companion object {
        const val ISOLATED_ROOT_DIR_NAME: String = "chaoxing-kmp-isolated-v1"
        const val ISOLATED_KEYSTORE_ALIAS_PREFIX: String = "mychu.chaoxing.credential.vault.kmp.v1."

        internal fun resolveIsolatedKeystoreAlias(
            providerId: SessionProviderId,
            aliasOverride: String? = null,
        ): String {
            require(providerId == ChaoxingSessionProvider.id) {
                "Chaoxing isolated vault requires exact Chaoxing provider id"
            }
            val candidate = aliasOverride ?: "$ISOLATED_KEYSTORE_ALIAS_PREFIX${providerId.value}"
            require(candidate.isNotBlank()) { "keystore alias must not be blank" }
            require(candidate.none { it.isWhitespace() }) { "keystore alias must not contain whitespace" }
            require(candidate != AndroidKeyStoreCampusVaultCipher.DEFAULT_ALIAS) {
                "Chaoxing vault must not reuse S1 default keystore alias"
            }
            require(!candidate.startsWith("mychu.campus.")) {
                "Chaoxing vault keystore alias must not start with mychu.campus."
            }
            require(!candidate.lowercase().contains("campus")) {
                "Chaoxing vault keystore alias must not reference campus"
            }
            require(candidate.startsWith(ISOLATED_KEYSTORE_ALIAS_PREFIX)) {
                "Chaoxing vault keystore alias must use isolated prefix"
            }
            return candidate
        }

        fun createWithAndroidKeystore(
            baseDirectory: File,
            providerId: SessionProviderId = ChaoxingSessionProvider.id,
            aliasOverride: String? = null,
            directorySync: CampusDirectorySync = CampusAuthorityFileIo.defaultDirectorySync,
        ): AndroidChaoxingVaultAdapter {
            val alias = resolveIsolatedKeystoreAlias(providerId, aliasOverride)
            val dirs = validateChaoxingDirectoryHierarchy(baseDirectory)
            return assemble(dirs, providerId, alias, AndroidKeyStoreCampusVaultCipher(alias = alias), directorySync)
        }

        internal fun createWithTestCipher(
            baseDirectory: File,
            cipher: CampusVaultCipher,
            providerId: SessionProviderId = ChaoxingSessionProvider.id,
            directorySync: CampusDirectorySync = CampusAuthorityFileIo.defaultDirectorySync,
        ): AndroidChaoxingVaultAdapter {
            require(providerId == ChaoxingSessionProvider.id) {
                "Chaoxing test vault requires exact Chaoxing provider id"
            }
            val dirs = validateChaoxingDirectoryHierarchy(baseDirectory)
            return assemble(dirs, providerId, null, cipher, directorySync)
        }

        private fun assemble(
            dirs: ChaoxingIsolatedDirectories,
            providerId: SessionProviderId,
            alias: String?,
            cipher: CampusVaultCipher,
            directorySync: CampusDirectorySync,
        ): AndroidChaoxingVaultAdapter {
            val rawVault = AndroidCampusCredentialVault(
                isolatedDirectory = dirs.vaultDirectory,
                cipher = cipher,
                directorySync = directorySync,
                namespaceTag = ChaoxingSessionProvider.namespaceTag,
            )
            return AndroidChaoxingVaultAdapter(
                namespaceDirectory = dirs.namespaceDirectory,
                journalDirectory = dirs.journalDirectory,
                vaultDirectory = dirs.vaultDirectory,
                leaseDirectory = dirs.leaseDirectory,
                keystoreAlias = alias,
                providerId = providerId,
                journalStore = AndroidCampusAuthorityJournalStore(
                    isolatedDirectory = dirs.journalDirectory,
                    directorySync = directorySync,
                    expectedRootServiceId = ChaoxingSessionProvider.rootServiceId,
                ),
                leaseStore = AndroidCampusAuthorityLeaseStore(
                    isolatedDirectory = dirs.leaseDirectory,
                ),
                guardedVault = ChaoxingPolicyCredentialVault(rawVault),
            )
        }
    }
}
