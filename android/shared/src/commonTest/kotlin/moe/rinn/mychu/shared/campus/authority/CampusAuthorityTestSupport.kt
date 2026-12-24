package moe.rinn.mychu.shared.campus.authority

/**
 * Shared synthetic ports for the S1 authority tests. None of these read a
 * real Dart credential store, production journal, user cache, or Android
 * Keystore. They exist only in test compilation.
 */

internal const val TEST_CONSENT_VERSION = "synthetic-privacy-v1"
internal const val TEST_CONSENT_HASH = "synthetic-privacy-hash"
internal const val TEST_ACCOUNT = "synthetic:rin33:account-a"
internal const val TEST_EPOCH = "synthetic-epoch-1"
internal const val TEST_ROOT_SECRET = "synthetic-root-cookie-secret"

internal class SimulatedCrash(message: String) : Error(message)

internal class SequentialCampusIds(private val prefix: String = "id") : CampusAuthorityIdSource {
    private var counter = 0

    override fun nextHex(byteCount: Int): String {
        counter += 1
        return "$prefix-${counter.toString(16).padStart(6, '0')}"
    }
}

internal class InMemoryJournalStore(
    initial: CampusAuthorityJournal? = null,
) : CampusAuthorityJournalStore {
    var current: CampusAuthorityJournal? = initial
    var readOverride: CampusAuthorityJournalRead? = null
    var casCalls: Int = 0
    var failOnCasCall: Int? = null
    var applyThenThrowOnCasCall: Int? = null

    override fun read(): CampusAuthorityJournalRead =
        readOverride ?: current?.let { CampusAuthorityJournalRead.Present(it) }
            ?: CampusAuthorityJournalRead.Missing

    override fun compareAndSwap(
        expectedJournalSeq: Long,
        next: CampusAuthorityJournal,
    ): CampusAuthorityJournalWrite {
        casCalls += 1
        if (failOnCasCall == casCalls) return CampusAuthorityJournalWrite.IO_FAILED
        val currentValue = current
        val matches = when {
            expectedJournalSeq == 0L -> currentValue == null
            currentValue == null -> false
            else -> currentValue.journalSeq == expectedJournalSeq
        }
        if (!matches) return CampusAuthorityJournalWrite.CONFLICT
        current = next
        if (applyThenThrowOnCasCall == casCalls) throw SimulatedCrash("journal CAS applied then crashed")
        return CampusAuthorityJournalWrite.APPLIED
    }
}

internal class InMemoryAuthorityLeaseStore : CampusAuthorityLeasePort {
    private var holder: String? = null

    override fun tryAcquire(leaseId: String): Boolean {
        if (leaseId.isBlank()) return false
        if (holder != null) return false
        holder = leaseId
        return true
    }

    override fun isHeld(leaseId: String): Boolean = holder == leaseId

    override fun release(leaseId: String) {
        if (holder == leaseId) holder = null
    }

    /** Test-only simulation of OS releasing a dead process's exclusive lock. */
    fun simulateProcessDeath() {
        holder = null
    }
}

internal class FakeCredentialVault : CampusCredentialVault {
    val records = mutableMapOf<CampusVaultKey, CampusVaultRecord>()
    var failPuts: Int = 0
    var failGets: Int = 0
    var failDeleteAll: Int = 0
    var failDeleteAllExcept: Int = 0
    var visiblePutFailureCount: Int = 0
    var durabilityConfirmFailures: Int = 0
    private val visibleUnconfirmedKeys = mutableSetOf<CampusVaultKey>()
    var beforePut: (suspend (CampusVaultRecord) -> Unit)? = null
    var afterPutWrite: (suspend () -> Unit)? = null
    var beforeGet: (suspend (CampusVaultKey) -> Unit)? = null

    override suspend fun put(record: CampusVaultRecord): CampusVaultWriteResult {
        beforePut?.invoke(record)
        if (failPuts > 0) {
            failPuts -= 1
            return CampusVaultWriteResult.Failed("TEST_VAULT_PUT_FAILED")
        }
        records[record.key] = record
        if (visiblePutFailureCount > 0) {
            visiblePutFailureCount -= 1
            visibleUnconfirmedKeys.add(record.key)
            return CampusVaultWriteResult.Failed("TEST_VAULT_WRITE_UNCONFIRMED")
        }
        visibleUnconfirmedKeys.remove(record.key)
        afterPutWrite?.invoke()
        return CampusVaultWriteResult.Stored
    }

    override suspend fun get(key: CampusVaultKey): CampusVaultReadResult {
        beforeGet?.invoke(key)
        if (failGets > 0) {
            failGets -= 1
            return CampusVaultReadResult.Failed("TEST_VAULT_GET_FAILED")
        }
        return records[key]?.let { CampusVaultReadResult.Found(it) }
            ?: CampusVaultReadResult.Missing
    }

    override suspend fun confirmDurable(
        key: CampusVaultKey,
        expectedPayloadDigest: String,
    ): CampusVaultDurabilityResult {
        if (durabilityConfirmFailures > 0) {
            durabilityConfirmFailures -= 1
            return CampusVaultDurabilityResult.Failed("TEST_VAULT_DURABILITY_CONFIRM_FAILED")
        }
        val record = records[key] ?: return CampusVaultDurabilityResult.Missing
        if (record.payloadDigest() != expectedPayloadDigest) {
            return CampusVaultDurabilityResult.Failed("TEST_VAULT_DIGEST_MISMATCH")
        }
        // A fresh durable barrier re-confirms a previously visible-only write.
        visibleUnconfirmedKeys.remove(key)
        return CampusVaultDurabilityResult.Confirmed
    }

    override suspend fun delete(key: CampusVaultKey): CampusVaultDeleteResult =
        if (records.remove(key) != null) {
            visibleUnconfirmedKeys.remove(key)
            CampusVaultDeleteResult.Deleted
        } else {
            CampusVaultDeleteResult.Missing
        }

    override suspend fun deleteAll(): CampusVaultDeleteAllResult {
        if (failDeleteAll > 0) {
            failDeleteAll -= 1
            return CampusVaultDeleteAllResult(
                verified = false,
                code = "TEST_VAULT_DELETE_ALL_FAILED",
            )
        }
        val count = records.size
        records.clear()
        visibleUnconfirmedKeys.clear()
        return CampusVaultDeleteAllResult(verified = true, deletedCount = count)
    }

    override suspend fun deleteAllExcept(keep: Set<CampusVaultKey>): CampusVaultDeleteAllResult {
        if (failDeleteAllExcept > 0) {
            failDeleteAllExcept -= 1
            return CampusVaultDeleteAllResult(
                verified = false,
                code = "TEST_VAULT_DELETE_ALL_EXCEPT_FAILED",
            )
        }
        val keys = records.keys.filter { it !in keep }
        for (key in keys) {
            records.remove(key)
            visibleUnconfirmedKeys.remove(key)
        }
        return CampusVaultDeleteAllResult(verified = true, deletedCount = keys.size)
    }

    fun removeOwner(owner: CampusAuthorityOwner): Int {
        val keys = records.keys.filter { it.binding.owner == owner }
        for (key in keys) {
            records.remove(key)
            visibleUnconfirmedKeys.remove(key)
        }
        return keys.size
    }
}

internal class SyntheticUserDataStore {
    val profiles = mutableMapOf<String, String>()
    val rebuildableCaches = mutableMapOf<String, String>()
    val nonRebuildableRecords = mutableMapOf<String, String>()
    val isolatedAccounts = mutableSetOf<String>()

    fun seed(accountKey: String) {
        profiles[accountKey] = "synthetic-profile"
        rebuildableCaches[accountKey] = "synthetic-rebuildable-cache"
        nonRebuildableRecords[accountKey] = "synthetic-user-note"
    }
}

internal class FakeOwnerSwitchPort(
    private val vault: FakeCredentialVault? = null,
) : CampusAuthoritySwitchPort {
    var failWebState: Boolean = false
    var failDeleteNamespace: Boolean = false
    var failInitialize: Boolean = false
    var failVerify: Boolean = false
    var crashAtCall: Int? = null
    var calls: Int = 0
    val deletedOwners = mutableListOf<CampusAuthorityOwner>()
    val initialized = mutableListOf<Pair<CampusAuthorityOwner, Long>>()
    val verified = mutableListOf<Pair<CampusAuthorityOwner, Long>>()

    private fun enter() {
        calls += 1
        if (crashAtCall == calls) throw SimulatedCrash("switch port crash at call $calls")
    }

    override suspend fun clearPlatformWebState(): CampusCleanupOutcome {
        enter()
        return if (failWebState) {
            CampusCleanupOutcome.Unverified("TEST_SWITCH_WEB_UNVERIFIED")
        } else {
            CampusCleanupOutcome.Verified
        }
    }

    override suspend fun deleteOwnerNamespace(owner: CampusAuthorityOwner): CampusCleanupOutcome {
        enter()
        if (failDeleteNamespace) {
            return CampusCleanupOutcome.Unverified("TEST_SWITCH_DELETE_UNVERIFIED")
        }
        vault?.removeOwner(owner)
        deletedOwners.add(owner)
        return CampusCleanupOutcome.Verified
    }

    override suspend fun initializeOwnerNamespace(
        owner: CampusAuthorityOwner,
        ownerGeneration: Long,
    ): CampusCleanupOutcome {
        enter()
        if (failInitialize) {
            return CampusCleanupOutcome.Unverified("TEST_SWITCH_INIT_UNVERIFIED")
        }
        vault?.removeOwner(owner)
        initialized.add(owner to ownerGeneration)
        return CampusCleanupOutcome.Verified
    }

    override suspend fun verifyFinalState(
        owner: CampusAuthorityOwner,
        ownerGeneration: Long,
    ): CampusCleanupOutcome {
        enter()
        if (failVerify) {
            return CampusCleanupOutcome.Unverified("TEST_SWITCH_VERIFY_UNVERIFIED")
        }
        val remaining = vault?.records?.keys?.count { it.binding.owner == owner } ?: 0
        if (remaining != 0) {
            return CampusCleanupOutcome.Failed("TEST_SWITCH_NAMESPACE_NOT_EMPTY")
        }
        verified.add(owner to ownerGeneration)
        return CampusCleanupOutcome.Verified
    }
}

internal class FakePrivacyPort(
    val data: SyntheticUserDataStore,
) : CampusPrivacyCleanupPort {
    var failWebState: Boolean = false
    var failProfile: Boolean = false
    var failRebuildable: Boolean = false
    var failIsolate: Boolean = false
    var failVerify: Boolean = false
    var calls: Int = 0

    private fun enter() {
        calls += 1
    }

    override suspend fun clearPlatformWebState(): CampusCleanupOutcome {
        enter()
        return if (failWebState) {
            CampusCleanupOutcome.Unverified("TEST_PRIVACY_WEB_UNVERIFIED")
        } else {
            CampusCleanupOutcome.Verified
        }
    }

    override suspend fun clearAccountProfile(accountKey: String?): CampusCleanupOutcome {
        enter()
        if (failProfile) return CampusCleanupOutcome.Unverified("TEST_PRIVACY_PROFILE_UNVERIFIED")
        if (accountKey != null) data.profiles.remove(accountKey)
        return CampusCleanupOutcome.Verified
    }

    override suspend fun clearRebuildableAccountCaches(accountKey: String?): CampusCleanupOutcome {
        enter()
        if (failRebuildable) return CampusCleanupOutcome.Unverified("TEST_PRIVACY_CACHE_UNVERIFIED")
        if (accountKey != null) data.rebuildableCaches.remove(accountKey)
        return CampusCleanupOutcome.Verified
    }

    override suspend fun isolateNonRebuildableUserRecords(accountKey: String?): CampusCleanupOutcome {
        enter()
        if (failIsolate) return CampusCleanupOutcome.Unverified("TEST_PRIVACY_ISOLATE_UNVERIFIED")
        if (accountKey != null) data.isolatedAccounts.add(accountKey)
        return CampusCleanupOutcome.Verified
    }

    override suspend fun verifyFinalState(accountKey: String?): CampusCleanupOutcome {
        enter()
        if (failVerify) return CampusCleanupOutcome.Unverified("TEST_PRIVACY_VERIFY_UNVERIFIED")
        if (accountKey != null) {
            if (data.profiles.containsKey(accountKey) || data.rebuildableCaches.containsKey(accountKey)) {
                return CampusCleanupOutcome.Failed("TEST_PRIVACY_DATA_REMAINS")
            }
            if (!data.nonRebuildableRecords.containsKey(accountKey)) {
                return CampusCleanupOutcome.Failed("TEST_PRIVACY_NON_REBUILDABLE_DELETED")
            }
            if (accountKey !in data.isolatedAccounts) {
                return CampusCleanupOutcome.Failed("TEST_PRIVACY_NON_REBUILDABLE_NOT_ISOLATED")
            }
        }
        return CampusCleanupOutcome.Verified
    }
}

internal class MemoryScopedStorePort : CampusScopedStorePort {
    val entries = mutableMapOf<String, String>()
    var onWrite: (() -> Unit)? = null
    var failWrites: Boolean = false

    override fun read(storageKey: String): String? = entries[storageKey]

    override fun write(storageKey: String, value: String): Boolean {
        if (failWrites) return false
        onWrite?.invoke()
        entries[storageKey] = value
        return true
    }

    override fun delete(storageKey: String): Boolean = entries.remove(storageKey) != null
}

internal class AuthorityFixture(
    initialProbe: CampusLegacyNamespaceState = CampusLegacyNamespaceState.FRESH,
    val store: InMemoryJournalStore = InMemoryJournalStore(),
    val vault: FakeCredentialVault = FakeCredentialVault(),
    val userData: SyntheticUserDataStore = SyntheticUserDataStore(),
    val scopedPort: MemoryScopedStorePort = MemoryScopedStorePort(),
    private val scopedStoreOverride: CampusScopedStorePort? = null,
    val leaseStore: InMemoryAuthorityLeaseStore = InMemoryAuthorityLeaseStore(),
) {
    var probeState: CampusLegacyNamespaceState = initialProbe
    val switchPort = FakeOwnerSwitchPort(vault)
    val privacyPort = FakePrivacyPort(userData)
    val ids = SequentialCampusIds()
    val legacyProbe = CampusLegacyNamespaceProbe { probeState }

    var authority: CampusSessionAuthority = newAuthority()
        private set

    fun newAuthority(): CampusSessionAuthority = CampusSessionAuthority(
        journalStore = store,
        vault = vault,
        legacyProbe = legacyProbe,
        switchPort = switchPort,
        privacyPort = privacyPort,
        scopedPort = scopedStoreOverride ?: scopedPort,
        leasePort = leaseStore,
        ids = ids,
    )

    /** Replaces the process instance as if the previous process died. */
    fun restart(): CampusSessionAuthority {
        leaseStore.simulateProcessDeath()
        authority = newAuthority()
        return authority
    }

    suspend fun openFresh(): CampusAuthorityOpenResult = authority.open()

    suspend fun grantSyntheticConsent(): CampusAuthorityCommandResult =
        authority.grantConsent(TEST_CONSENT_VERSION, TEST_CONSENT_HASH)

    suspend fun switchTo(
        target: CampusAuthorityOwner,
        clearFailures: Boolean = true,
    ): CampusAuthorityCommandResult {
        if (clearFailures) {
            switchPort.failWebState = false
            switchPort.failDeleteNamespace = false
            switchPort.failInitialize = false
            switchPort.failVerify = false
            switchPort.crashAtCall = null
        }
        return authority.switchOwner(target)
    }

    suspend fun rootRecord(
        accountKey: String,
        identityEpoch: String,
        secret: String = TEST_ROOT_SECRET,
    ): CampusVaultRecord {
        val snapshot = authority.snapshot()
        val owner = checkNotNull(snapshot.owner) { "authority has no journal" }
        return CampusVaultRecord(
            key = campusRootVaultKey(owner, snapshot.ownerGeneration, accountKey, identityEpoch),
            secret = secret,
        )
    }

    suspend fun installAccount(
        accountKey: String = TEST_ACCOUNT,
        identityEpoch: String = TEST_EPOCH,
        secret: String = TEST_ROOT_SECRET,
    ): CampusAuthorityCommandResult =
        authority.installAccount(accountKey, identityEpoch, rootRecord(accountKey, identityEpoch, secret))

    /**
     * Fresh bootstrap -> privacy consent -> owner switch to KMP -> synthetic
     * account install. Only the given isolated fixture ports are touched.
     */
    suspend fun admittedKmp(
        accountKey: String = TEST_ACCOUNT,
        identityEpoch: String = TEST_EPOCH,
        rootSecret: String = TEST_ROOT_SECRET,
    ): CampusSessionAuthority {
        val openResult = authority.open()
        check(openResult.code == CampusAuthorityCode.OK) { "open failed: ${openResult.code}" }
        if (authority.snapshot().privacyState == CampusPrivacyState.RE_CONSENT_REQUIRED) {
            check(grantSyntheticConsent().ok) { "consent failed" }
        }
        if (authority.snapshot().owner == CampusAuthorityOwner.DART) {
            check(switchTo(CampusAuthorityOwner.KMP).ok) { "switch failed" }
        }
        if (authority.snapshot().accountKey == null) {
            check(installAccount(accountKey, identityEpoch, rootSecret).ok) { "install failed" }
        }
        return authority
    }
}
