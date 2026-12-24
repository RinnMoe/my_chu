package moe.rinn.mychu.shared.campus.authority

/**
 * Legacy Dart credential namespace observation. This is a host-owned probe,
 * not a heuristic. Missing journal may bootstrap only on a proven fresh
 * install or a proven legacy-Dart-only upgrade. Every other answer,
 * including unavailable/unknown, must fail closed.
 */
enum class CampusLegacyNamespaceState {
    FRESH,
    LEGACY_DART_ONLY,
    MIXED,
    KMP_PRESENT,
    TOMBSTONE_PRESENT,
    UNKNOWN,
}

fun interface CampusLegacyNamespaceProbe {
    fun observe(): CampusLegacyNamespaceState
}

/** Default S1 probe: real legacy namespace inspection is not wired. */
object UnverifiedCampusLegacyNamespaceProbe : CampusLegacyNamespaceProbe {
    override fun observe(): CampusLegacyNamespaceState = CampusLegacyNamespaceState.UNKNOWN
}

sealed interface CampusCleanupOutcome {
    data object Verified : CampusCleanupOutcome
    data class Failed(val code: String) : CampusCleanupOutcome
    data class Unverified(val code: String) : CampusCleanupOutcome
}

/**
 * Platform cleanup/recovery boundary for owner switching.
 *
 * S1 ships only the fail-closed default. Real platform WebView/Cookie/Storage
 * cleanup and real legacy Dart-namespace deletion are S3/S4 work; until they
 * are implemented and verified, a switch can never reach ACTIVE. Every method
 * is called outside the authority mailbox and must be idempotent because
 * recovery may replay a step after a crash.
 */
interface CampusAuthoritySwitchPort {
    suspend fun clearPlatformWebState(): CampusCleanupOutcome
    suspend fun deleteOwnerNamespace(owner: CampusAuthorityOwner): CampusCleanupOutcome
    suspend fun initializeOwnerNamespace(
        owner: CampusAuthorityOwner,
        ownerGeneration: Long,
    ): CampusCleanupOutcome

    suspend fun verifyFinalState(
        owner: CampusAuthorityOwner,
        ownerGeneration: Long,
    ): CampusCleanupOutcome
}

object UnverifiedCampusAuthoritySwitchPort : CampusAuthoritySwitchPort {
    private val outcome = CampusCleanupOutcome.Unverified("S1_SWITCH_CLEANUP_NOT_VERIFIED")

    override suspend fun clearPlatformWebState(): CampusCleanupOutcome = outcome
    override suspend fun deleteOwnerNamespace(owner: CampusAuthorityOwner): CampusCleanupOutcome = outcome
    override suspend fun initializeOwnerNamespace(
        owner: CampusAuthorityOwner,
        ownerGeneration: Long,
    ): CampusCleanupOutcome = outcome

    override suspend fun verifyFinalState(
        owner: CampusAuthorityOwner,
        ownerGeneration: Long,
    ): CampusCleanupOutcome = outcome
}

/**
 * Privacy-withdrawal cleanup boundary. Vault deletion is performed directly
 * by the authority through CampusCredentialVault; the other stores remain
 * isolated ports because S1 must not touch real Dart user records or RIN-30
 * production storage.
 *
 * Non-rebuildable user records are never deleted here: the implementation is
 * asked only to isolate them from the account scope until a separate policy
 * decision is made.
 */
interface CampusPrivacyCleanupPort {
    suspend fun clearPlatformWebState(): CampusCleanupOutcome
    suspend fun clearAccountProfile(accountKey: String?): CampusCleanupOutcome
    suspend fun clearRebuildableAccountCaches(accountKey: String?): CampusCleanupOutcome
    suspend fun isolateNonRebuildableUserRecords(accountKey: String?): CampusCleanupOutcome
    suspend fun verifyFinalState(accountKey: String?): CampusCleanupOutcome
}

object UnverifiedCampusPrivacyCleanupPort : CampusPrivacyCleanupPort {
    private val outcome = CampusCleanupOutcome.Unverified("S1_PRIVACY_CLEANUP_NOT_VERIFIED")

    override suspend fun clearPlatformWebState(): CampusCleanupOutcome = outcome
    override suspend fun clearAccountProfile(accountKey: String?): CampusCleanupOutcome = outcome
    override suspend fun clearRebuildableAccountCaches(accountKey: String?): CampusCleanupOutcome = outcome
    override suspend fun isolateNonRebuildableUserRecords(accountKey: String?): CampusCleanupOutcome = outcome
    override suspend fun verifyFinalState(accountKey: String?): CampusCleanupOutcome = outcome
}

/**
 * Non-sensitive, guard-scoped business cache storage. The authority computes
 * a storage key that includes every ScopeGuard field and performs validation
 * plus this write under its single mailbox lock. The port never sees a
 * credential or raw HTTP response.
 */
interface CampusScopedStorePort {
    fun read(storageKey: String): String?
    fun write(storageKey: String, value: String): Boolean
    fun delete(storageKey: String): Boolean
}

object UnavailableCampusScopedStorePort : CampusScopedStorePort {
    override fun read(storageKey: String): String? = null
    override fun write(storageKey: String, value: String): Boolean = false
    override fun delete(storageKey: String): Boolean = false
}

/**
 * Cross-instance/cross-process exclusive authority lease.
 *
 * The host must back this port with a lock scoped to the same storage domain
 * as the journal (the Android adapter uses an OS FileLock plus a same-JVM
 * registry). `tryAcquire` is non-blocking and atomic; `isHeld` must reflect
 * whether this exact lease is still alive; `release` must make old holders
 * fail thereafter. The OS lock releases automatically on process death so a
 * new process can recover the journal.
 *
 * The default is deliberately unavailable/fail-closed: without a shared
 * lease, two authorities must never both become active on one journal. A
 * host-composition singleton alone is not a substitute for this contract.
 */
interface CampusAuthorityLeasePort {
    fun tryAcquire(leaseId: String): Boolean
    fun isHeld(leaseId: String): Boolean
    fun release(leaseId: String)
}

object UnavailableCampusAuthorityLeasePort : CampusAuthorityLeasePort {
    override fun tryAcquire(leaseId: String): Boolean = false
    override fun isHeld(leaseId: String): Boolean = false
    override fun release(leaseId: String) = Unit
}

/**
 * Random-ish identifiers for switch ids, waiter ids, and process boot ids.
 * These are not secret keys and the default may use a non-cryptographic RNG;
 * tests inject a deterministic source. No production credential is derived
 * from these values.
 */
fun interface CampusAuthorityIdSource {
    fun nextHex(byteCount: Int): String
}
