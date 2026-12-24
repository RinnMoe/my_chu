package moe.rinn.mychu.shared.campus.authority

enum class CampusAuthorityCode {
    OK,
    NOT_OPENED,
    INVALID_ARGUMENT,
    INVALID_STATE,
    NOT_OWNER,
    BLOCKED,
    STALE_AUTHORITY,
    JOURNAL_CORRUPT,
    JOURNAL_UNSUPPORTED_SCHEMA,
    JOURNAL_UNAVAILABLE,
    LEGACY_NAMESPACE_UNPROVEN,
    PRIVACY_NOT_GRANTED,
    PRIVACY_CLEANUP_PENDING,
    PENDING_TRANSACTION,
    NO_ACTIVE_ACCOUNT,
    ACCOUNT_REVISION_CONFLICT,
    OWNER_ALREADY_ACTIVE,
    CLEANUP_FAILED,
    CLEANUP_UNVERIFIED,
    VAULT_FAILED,
    VAULT_VERIFY_FAILED,
    ENGINE_REQUIRED,
    ENGINE_NOT_BOUND,
    ENGINE_ALREADY_BOUND,
    ENGINE_DETACHED,
    LEASE_NOT_FOUND,
    LEASE_EXPIRED,
    STALE_FENCE,
    STALE_GUARD,
    FLIGHT_NOT_FOUND,
    FLIGHT_CANCELLED,
    FLIGHT_STALE,
    WAITER_NOT_FOUND,
    SCOPED_STORE_FAILED,
    SCOPED_STORE_UNAVAILABLE,
    ROUTE_CONFLICT,
    AUTHORITY_LEASE_HELD,
    AUTHORITY_LEASE_LOST,
    AUTHORITY_CLOSING,
    IDENTITY_EPOCH_REUSED,
    PROTOCOL_UNVERIFIED,
    IDENTITY_UNVERIFIED,
}

data class CampusAuthorityCommandResult(
    val code: CampusAuthorityCode,
) {
    val ok: Boolean get() = code == CampusAuthorityCode.OK
}

data class CampusAuthorityOpenResult(
    val code: CampusAuthorityCode,
    val snapshot: CampusAuthoritySnapshot,
)

enum class CampusAuthorityLifecycle {
    UNINITIALIZED,
    DART_ACTIVE,
    KMP_ACTIVE,
    SWITCHING_TO_KMP,
    SWITCHING_TO_DART,
    BLOCKED,
}

/**
 * Non-secret observation for tests, diagnostics, and later host adapters.
 * It intentionally contains no cookie, token, password, or vault value.
 */
data class CampusAuthoritySnapshot(
    val lifecycle: CampusAuthorityLifecycle,
    val admissionBlocked: Boolean,
    val blockedReason: CampusAuthorityCode?,
    val journalSeq: Long = 0,
    val owner: CampusAuthorityOwner? = null,
    val phase: CampusAuthorityPhase? = null,
    val targetOwner: CampusAuthorityOwner? = null,
    val ownerGeneration: Long = 0,
    val academicRoute: CampusAcademicRoute? = null,
    val routeGeneration: Long = 0,
    val cacheGeneration: Long = 0,
    val requiresRelogin: Boolean = true,
    val accountKey: String? = null,
    val identityEpoch: String? = null,
    val accountRevision: Long? = null,
    val privacyState: CampusPrivacyState? = null,
    val privacyEpoch: Long = 0,
    val cleanupKind: CampusCleanupKind? = null,
    val cleanupStepsDone: Int = 0,
    val cleanupErrorCode: String? = null,
    val pendingTransactionKind: CampusPendingTransactionKind? = null,
    val nonRebuildablePolicyPending: Boolean = false,
    val privacyCleanupStepsDone: Int = 0,
    val ownerSwitchCleanupStepsDone: Int = 0,
    val usedIdentityEpochs: List<String> = emptyList(),
)
