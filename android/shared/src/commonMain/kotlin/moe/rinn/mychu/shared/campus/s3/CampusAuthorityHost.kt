package moe.rinn.mychu.shared.campus.s3

import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import moe.rinn.mychu.shared.campus.authority.CampusAcademicRoute
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityCode
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityCommandResult
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityIdSource
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityJournalStore
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityLeasePort
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityOpenResult
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityOwner
import moe.rinn.mychu.shared.campus.authority.CampusAuthoritySnapshot
import moe.rinn.mychu.shared.campus.authority.CampusCredentialVault
import moe.rinn.mychu.shared.campus.authority.CampusEngineDetachResult
import moe.rinn.mychu.shared.campus.authority.CampusFenceCaptureResult
import moe.rinn.mychu.shared.campus.authority.CampusFlightAdmission
import moe.rinn.mychu.shared.campus.authority.CampusFlightCancelResult
import moe.rinn.mychu.shared.campus.authority.CampusFlightCompletion
import moe.rinn.mychu.shared.campus.authority.CampusFlightCompletionToken
import moe.rinn.mychu.shared.campus.authority.CampusFlightTicket
import moe.rinn.mychu.shared.campus.authority.CampusLeaseResult
import moe.rinn.mychu.shared.campus.authority.CampusLegacyNamespaceProbe
import moe.rinn.mychu.shared.campus.authority.CampusOperationFence
import moe.rinn.mychu.shared.campus.authority.CampusPrivacyCleanupPort
import moe.rinn.mychu.shared.campus.authority.CampusScopedReadResult
import moe.rinn.mychu.shared.campus.authority.CampusScopedStorePort
import moe.rinn.mychu.shared.campus.authority.CampusAuthoritySwitchPort
import moe.rinn.mychu.shared.campus.authority.CampusSessionAuthority
import moe.rinn.mychu.shared.campus.authority.CampusVaultRecord
import moe.rinn.mychu.shared.campus.authority.UnavailableCampusAuthorityLeasePort
import moe.rinn.mychu.shared.campus.authority.UnavailableCampusScopedStorePort
import moe.rinn.mychu.shared.campus.authority.UnverifiedCampusAuthoritySwitchPort
import moe.rinn.mychu.shared.campus.authority.UnverifiedCampusLegacyNamespaceProbe
import moe.rinn.mychu.shared.campus.authority.UnverifiedCampusPrivacyCleanupPort
import moe.rinn.mychu.shared.campus.authority.campusRootVaultKey
import moe.rinn.mychu.shared.session.core.SessionConcurrencyGovernor
import moe.rinn.mychu.shared.session.core.sessionNowEpochMs

internal sealed interface CampusAuthorityInvalidation {
    data class LeaseRevoked(val leaseId: String) : CampusAuthorityInvalidation
    data class EngineDetached(val engineBindingId: String) : CampusAuthorityInvalidation
    data class ServiceInvalidated(val serviceId: String, val scopeKey: String) : CampusAuthorityInvalidation
    data object All : CampusAuthorityInvalidation
    data object PrivacyBlocked : CampusAuthorityInvalidation
}

/**
 * Trusted host boundary around the single S1 authority instance.
 *
 * S3 host composition owns this object and never exposes the wrapped
 * [CampusSessionAuthority]. Every guard-changing lifecycle mutation
 * (lease revoke, engine detach, root refresh, privacy withdrawal, service
 * invalidation) and every S2 admission/settlement critical section run through
 * the same [linearize] mutex. That makes reservation/settlement atomic relative
 * to withdrawals without holding the S1 mailbox over network work and without
 * changing an already accepted S1 contract. This is the "equivalent trusted
 * boundary" option; it does not claim an internal S1 transaction API.
 */
internal class CampusAuthorityHost(
    private val authority: CampusSessionAuthority,
    authGovernor: SessionConcurrencyGovernor = SessionConcurrencyGovernor(),
    authFlightTimeoutMs: Long = 15_000L,
    beforeAuthCommitForTest: (suspend () -> Unit)? = null,
) {
    private val mutex = Mutex()
    private val invalidationListeners = mutableListOf<(CampusAuthorityInvalidation) -> Unit>()
    private var authDrainIncomplete = false
    private var externalDrainBlocked: () -> Boolean = { false }
    internal val authFlights: CampusAuthorityAuthFlightCoordinator =
        CampusAuthorityAuthFlightCoordinator(this, authGovernor, authFlightTimeoutMs, beforeAuthCommitForTest)

    internal fun setExternalDrainBlocked(check: () -> Boolean) {
        externalDrainBlocked = check
    }

    suspend fun <T> linearize(block: suspend (CampusSessionAuthority) -> T): T =
        mutex.withLock { block(authority) }

    suspend fun open(): CampusAuthorityOpenResult = linearize { it.open() }

    suspend fun recover(
        onAfterLocked: suspend (CampusAuthorityCommandResult, CampusAuthoritySnapshot) -> Unit = { _, _ -> },
    ): CampusAuthorityCommandResult = linearize { authority ->
        val result = authority.recover()
        val snap = authority.snapshot()
        if (snap.admissionBlocked) {
            authFlights.onAuthorityBlockedLocked(authority)
            notifyInvalidationLocked(CampusAuthorityInvalidation.All)
        }
        onAfterLocked(result, snap)
        result
    }

    suspend fun grantConsent(version: String, hash: String): CampusAuthorityCommandResult =
        linearize { it.grantConsent(version, hash) }

    suspend fun upgradeConsent(version: String, hash: String): CampusAuthorityCommandResult =
        linearize { it.upgradeConsent(version, hash) }

    suspend fun switchOwner(
        targetOwner: CampusAuthorityOwner,
        onAfterLocked: suspend (CampusAuthorityCommandResult, Boolean) -> Unit = { _, _ -> },
    ): CampusAuthorityCommandResult = linearize { authority ->
        val result = authority.switchOwner(targetOwner)
        val shouldInvalidate = result.code !in setOf(
            CampusAuthorityCode.NOT_OPENED,
            CampusAuthorityCode.INVALID_STATE,
            CampusAuthorityCode.PRIVACY_NOT_GRANTED,
            CampusAuthorityCode.PRIVACY_CLEANUP_PENDING,
            CampusAuthorityCode.PENDING_TRANSACTION,
            CampusAuthorityCode.OWNER_ALREADY_ACTIVE,
            CampusAuthorityCode.AUTHORITY_CLOSING,
        )
        if (shouldInvalidate) {
            authFlights.onAuthorityBlockedLocked(authority)
            notifyInvalidationLocked(CampusAuthorityInvalidation.All)
        }
        onAfterLocked(result, shouldInvalidate)
        result
    }

    suspend fun installAccount(
        accountKey: String,
        identityEpoch: String,
        rootRecord: CampusVaultRecord,
        onAfterLocked: suspend (CampusAuthorityCommandResult, Boolean) -> Unit = { _, _ -> },
    ): CampusAuthorityCommandResult = linearize { authority ->
        if (authDrainBlocksNewRegistrationLocked()) {
            val rejected = CampusAuthorityCommandResult(CampusAuthorityCode.AUTHORITY_CLOSING)
            onAfterLocked(rejected, false)
            return@linearize rejected
        }
        val result = authority.installAccount(accountKey, identityEpoch, rootRecord)
        val shouldInvalidate = result.code !in setOf(
            CampusAuthorityCode.NOT_OPENED,
            CampusAuthorityCode.INVALID_ARGUMENT,
            CampusAuthorityCode.NOT_OWNER,
            CampusAuthorityCode.PRIVACY_NOT_GRANTED,
            CampusAuthorityCode.PRIVACY_CLEANUP_PENDING,
            CampusAuthorityCode.PENDING_TRANSACTION,
            CampusAuthorityCode.IDENTITY_EPOCH_REUSED,
            CampusAuthorityCode.AUTHORITY_CLOSING,
        )
        if (shouldInvalidate) {
            authFlights.onAuthorityBlockedLocked(authority)
            notifyInvalidationLocked(CampusAuthorityInvalidation.All)
        }
        onAfterLocked(result, shouldInvalidate)
        result
    }

    suspend fun installAccountWithSecret(
        accountKey: String,
        identityEpoch: String,
        rootSecret: String,
        onAfterLocked: suspend (CampusAuthorityCommandResult, Boolean) -> Unit = { _, _ -> },
    ): CampusAuthorityCommandResult = linearize { authority ->
        if (authDrainBlocksNewRegistrationLocked()) {
            val rejected = CampusAuthorityCommandResult(CampusAuthorityCode.AUTHORITY_CLOSING)
            onAfterLocked(rejected, false)
            return@linearize rejected
        }
        val snap = authority.snapshot()
        val owner = snap.owner
        if (owner == null || rootSecret.isBlank()) {
            val code = if (owner == null) CampusAuthorityCode.NOT_OPENED else CampusAuthorityCode.INVALID_ARGUMENT
            val rejected = CampusAuthorityCommandResult(code)
            onAfterLocked(rejected, false)
            return@linearize rejected
        }
        val rootRecord = CampusVaultRecord(
            key = campusRootVaultKey(owner, snap.ownerGeneration, accountKey, identityEpoch),
            secret = rootSecret,
        )
        val result = authority.installAccount(accountKey, identityEpoch, rootRecord)
        val shouldInvalidate = result.code !in setOf(
            CampusAuthorityCode.NOT_OPENED,
            CampusAuthorityCode.INVALID_ARGUMENT,
            CampusAuthorityCode.NOT_OWNER,
            CampusAuthorityCode.PRIVACY_NOT_GRANTED,
            CampusAuthorityCode.PRIVACY_CLEANUP_PENDING,
            CampusAuthorityCode.PENDING_TRANSACTION,
            CampusAuthorityCode.IDENTITY_EPOCH_REUSED,
            CampusAuthorityCode.AUTHORITY_CLOSING,
        )
        if (shouldInvalidate) {
            authFlights.onAuthorityBlockedLocked(authority)
            notifyInvalidationLocked(CampusAuthorityInvalidation.All)
        }
        onAfterLocked(result, shouldInvalidate)
        result
    }

    suspend fun advanceCacheGeneration(
        onAfterLocked: suspend (CampusAuthorityCommandResult, Boolean) -> Unit = { _, _ -> },
    ): CampusAuthorityCommandResult = linearize { authority ->
        val result = authority.advanceCacheGeneration()
        val shouldInvalidate = result.code == CampusAuthorityCode.OK || authority.snapshot().admissionBlocked
        if (shouldInvalidate) {
            authFlights.onAuthorityBlockedLocked(authority)
            notifyInvalidationLocked(CampusAuthorityInvalidation.All)
        }
        onAfterLocked(result, shouldInvalidate)
        result
    }

    suspend fun setAcademicRoute(
        route: CampusAcademicRoute,
        onAfterLocked: suspend (CampusAuthorityCommandResult, Boolean) -> Unit = { _, _ -> },
    ): CampusAuthorityCommandResult = linearize { authority ->
        val previous = authority.snapshot().academicRoute
        val result = authority.setAcademicRoute(route)
        val changed = result.code == CampusAuthorityCode.OK && previous != route
        val shouldInvalidate = changed || authority.snapshot().admissionBlocked
        if (shouldInvalidate) {
            authFlights.onAuthorityBlockedLocked(authority)
            notifyInvalidationLocked(CampusAuthorityInvalidation.All)
        }
        onAfterLocked(result, shouldInvalidate)
        result
    }

    suspend fun scopedPutAsTrustedHost(
        guard: moe.rinn.mychu.shared.campus.authority.CampusScopeGuard,
        key: String,
        value: String,
    ): CampusAuthorityCommandResult = linearize { it.scopedPutAsTrustedHost(guard, key, value) }

    suspend fun scopedPutAsTrustedHost(
        fence: CampusOperationFence,
        key: String,
        value: String,
    ): CampusAuthorityCommandResult = linearize { it.scopedPutAsTrustedHost(fence, key, value) }

    suspend fun scopedGet(
        guard: moe.rinn.mychu.shared.campus.authority.CampusScopeGuard,
        key: String,
    ): CampusScopedReadResult = linearize { it.scopedGet(guard, key) }

    suspend fun scopedRemove(
        guard: moe.rinn.mychu.shared.campus.authority.CampusScopeGuard,
        key: String,
    ): CampusAuthorityCommandResult = linearize { it.scopedRemove(guard, key) }

    suspend fun closeAuthority() {
        linearize { it.close() }
    }

    suspend fun snapshot(): CampusAuthoritySnapshot = linearize { it.snapshot() }

    internal fun addInvalidationListener(listener: (CampusAuthorityInvalidation) -> Unit) {
        invalidationListeners += listener
    }

    private fun notifyInvalidationLocked(event: CampusAuthorityInvalidation) {
        invalidationListeners.toList().forEach { it(event) }
    }

    suspend fun registerEngine(engineBindingId: String): CampusAuthorityCommandResult =
        linearize { authority ->
            if (authDrainBlocksNewRegistrationLocked()) {
                return@linearize CampusAuthorityCommandResult(
                    CampusAuthorityCode.AUTHORITY_CLOSING,
                )
            }
            authority.registerEngine(engineBindingId)
        }

    suspend fun detachEngine(
        engineBindingId: String,
        onAfterLocked: suspend (CampusEngineDetachResult) -> Unit = {},
    ): CampusEngineDetachResult =
        linearize { authority ->
            val result = authority.detachEngine(engineBindingId)
            authFlights.onEngineDetachedLocked(engineBindingId, authority)
            notifyInvalidationLocked(CampusAuthorityInvalidation.EngineDetached(engineBindingId))
            onAfterLocked(result)
            result
        }

    suspend fun createLease(
        serviceId: String,
        scopeKey: String,
        engineBindingId: String?,
        ttlMs: Long?,
    ): CampusLeaseResult = linearize { it.createLease(serviceId, scopeKey, engineBindingId, ttlMs) }

    suspend fun revokeLease(
        leaseId: String,
        onAfterLocked: suspend (CampusAuthorityCommandResult) -> Unit = {},
    ): CampusAuthorityCommandResult =
        linearize { authority ->
            val result = authority.revokeLease(leaseId)
            authFlights.onLeaseRevokedLocked(leaseId, authority)
            notifyInvalidationLocked(CampusAuthorityInvalidation.LeaseRevoked(leaseId))
            onAfterLocked(result)
            result
        }

    suspend fun isLeaseActive(leaseId: String): Boolean = linearize { it.isLeaseActive(leaseId) }

    suspend fun captureFence(
        serviceId: String,
        scopeKey: String,
        engineBindingId: String?,
        leaseId: String?,
    ): CampusFenceCaptureResult =
        linearize { it.captureFence(serviceId, scopeKey, engineBindingId, leaseId) }

    suspend fun isFenceCurrent(fence: CampusOperationFence): Boolean =
        linearize { it.isFenceCurrent(fence) }

    suspend fun isGuardCurrent(guard: moe.rinn.mychu.shared.campus.authority.CampusScopeGuard): Boolean =
        linearize { it.isGuardCurrent(guard) }

    suspend fun beginPrivacyWithdrawal(
        onAfterLocked: suspend (CampusAuthorityCommandResult) -> Unit = {},
    ): CampusAuthorityCommandResult =
        linearize { authority ->
            val result = authority.beginPrivacyWithdrawal()
            authFlights.onAuthorityBlockedLocked(authority)
            notifyInvalidationLocked(CampusAuthorityInvalidation.PrivacyBlocked)
            onAfterLocked(result)
            result
        }

    suspend fun invalidateService(
        serviceId: String,
        scopeKey: String = "/",
        onAfterLocked: suspend (CampusAuthorityCommandResult) -> Unit = {},
    ): CampusAuthorityCommandResult =
        linearize { authority ->
            val result = authority.invalidateService(serviceId, scopeKey)
            authFlights.onServiceInvalidatedLocked(serviceId, scopeKey, authority)
            notifyInvalidationLocked(CampusAuthorityInvalidation.ServiceInvalidated(serviceId, scopeKey))
            onAfterLocked(result)
            result
        }

    suspend fun awaitAuthFlightsIdle(timeoutMs: Long = 5_000L): Boolean {
        val drained = authFlights.awaitIdle(timeoutMs)
        linearize { if (drained) authDrainIncomplete = false else authDrainIncomplete = true }
        return drained
    }

    suspend fun awaitAuthFlightsStopped(timeoutMs: Long = 5_000L): Boolean {
        val drained = authFlights.awaitStoppedJobs(timeoutMs)
        linearize { if (drained) authDrainIncomplete = false else authDrainIncomplete = true }
        return drained
    }

    suspend fun closeAuthFlights(timeoutMs: Long = 5_000L): Boolean {
        val drained = authFlights.closeAll(timeoutMs)
        linearize { if (drained) authDrainIncomplete = false else authDrainIncomplete = true }
        return drained
    }

    internal fun authDrainBlocksNewRegistrationLocked(): Boolean =
        authDrainIncomplete || authFlights.hasStoppedJobsLocked() || externalDrainBlocked()

    suspend fun authActiveForTest(scope: moe.rinn.mychu.shared.session.core.SessionPermitScope): Int =
        authFlights.authActiveForTest(scope)

    suspend fun applyRootRefresh(
        expectedAccountRevision: Long,
        rootRecord: moe.rinn.mychu.shared.campus.authority.CampusVaultRecord,
        onAfterLocked: suspend (CampusAuthorityCommandResult, Boolean) -> Unit = { _, _ -> },
    ): CampusAuthorityCommandResult = linearize { authority ->
        val result = authority.applyRootRefresh(expectedAccountRevision, rootRecord)
        val shouldInvalidate = result.code !in setOf(
            CampusAuthorityCode.ACCOUNT_REVISION_CONFLICT,
            CampusAuthorityCode.INVALID_ARGUMENT,
            CampusAuthorityCode.NOT_OPENED,
            CampusAuthorityCode.NOT_OWNER,
            CampusAuthorityCode.PRIVACY_NOT_GRANTED,
            CampusAuthorityCode.PRIVACY_CLEANUP_PENDING,
            CampusAuthorityCode.PENDING_TRANSACTION,
            CampusAuthorityCode.NO_ACTIVE_ACCOUNT,
            CampusAuthorityCode.AUTHORITY_CLOSING,
        )
        if (shouldInvalidate) {
            authFlights.onAuthorityBlockedLocked(authority)
            notifyInvalidationLocked(CampusAuthorityInvalidation.All)
        }
        onAfterLocked(result, shouldInvalidate)
        result
    }

    suspend fun applyRootRefreshWithSecret(
        expectedAccountRevision: Long,
        rootSecret: String,
        onAfterLocked: suspend (CampusAuthorityCommandResult, Boolean) -> Unit = { _, _ -> },
    ): CampusAuthorityCommandResult = linearize { authority ->
        val snap = authority.snapshot()
        val owner = snap.owner
        val accountKey = snap.accountKey
        val identityEpoch = snap.identityEpoch
        if (owner == null || accountKey == null || identityEpoch == null || rootSecret.isBlank()) {
            val code = when {
                owner == null -> CampusAuthorityCode.NOT_OPENED
                accountKey == null || identityEpoch == null -> CampusAuthorityCode.NO_ACTIVE_ACCOUNT
                else -> CampusAuthorityCode.INVALID_ARGUMENT
            }
            val rejected = CampusAuthorityCommandResult(code)
            onAfterLocked(rejected, false)
            return@linearize rejected
        }
        val rootRecord = CampusVaultRecord(
            key = campusRootVaultKey(owner, snap.ownerGeneration, accountKey, identityEpoch),
            secret = rootSecret,
        )
        val result = authority.applyRootRefresh(expectedAccountRevision, rootRecord)
        val shouldInvalidate = result.code !in setOf(
            CampusAuthorityCode.ACCOUNT_REVISION_CONFLICT,
            CampusAuthorityCode.INVALID_ARGUMENT,
            CampusAuthorityCode.NOT_OPENED,
            CampusAuthorityCode.NOT_OWNER,
            CampusAuthorityCode.PRIVACY_NOT_GRANTED,
            CampusAuthorityCode.PRIVACY_CLEANUP_PENDING,
            CampusAuthorityCode.PENDING_TRANSACTION,
            CampusAuthorityCode.NO_ACTIVE_ACCOUNT,
            CampusAuthorityCode.AUTHORITY_CLOSING,
        )
        if (shouldInvalidate) {
            authFlights.onAuthorityBlockedLocked(authority)
            notifyInvalidationLocked(CampusAuthorityInvalidation.All)
        }
        onAfterLocked(result, shouldInvalidate)
        result
    }

    suspend fun beginOrJoinFlight(
        fence: CampusOperationFence,
        operationId: String,
        normalizedParameters: String,
    ): CampusFlightAdmission =
        linearize { it.beginOrJoinFlight(fence, operationId, normalizedParameters) }

    suspend fun cancelWaiter(ticket: CampusFlightTicket): CampusFlightCancelResult =
        linearize { it.cancelWaiter(ticket) }

    suspend fun completeFlight(token: CampusFlightCompletionToken): CampusFlightCompletion =
        linearize { it.completeFlight(token) }

    suspend fun revokeOwnedLeaseForTest(leaseId: String): Boolean =
        revokeLease(leaseId).code == CampusAuthorityCode.OK

    internal companion object {
        fun createOwned(
            journalStore: CampusAuthorityJournalStore,
            vault: CampusCredentialVault,
            legacyProbe: CampusLegacyNamespaceProbe = UnverifiedCampusLegacyNamespaceProbe,
            switchPort: CampusAuthoritySwitchPort = UnverifiedCampusAuthoritySwitchPort,
            privacyPort: CampusPrivacyCleanupPort = UnverifiedCampusPrivacyCleanupPort,
            scopedPort: CampusScopedStorePort = UnavailableCampusScopedStorePort,
            leasePort: CampusAuthorityLeasePort = UnavailableCampusAuthorityLeasePort,
            ids: CampusAuthorityIdSource? = null,
            nowMs: () -> Long = ::sessionNowEpochMs,
            authGovernor: SessionConcurrencyGovernor = SessionConcurrencyGovernor(),
            authFlightTimeoutMs: Long = 15_000L,
            beforeAuthCommitForTest: (suspend () -> Unit)? = null,
        ): CampusAuthorityHost {
            val authority = if (ids != null) {
                CampusSessionAuthority(
                    journalStore = journalStore,
                    vault = vault,
                    legacyProbe = legacyProbe,
                    switchPort = switchPort,
                    privacyPort = privacyPort,
                    scopedPort = scopedPort,
                    leasePort = leasePort,
                    ids = ids,
                    nowMs = nowMs,
                )
            } else {
                CampusSessionAuthority(
                    journalStore = journalStore,
                    vault = vault,
                    legacyProbe = legacyProbe,
                    switchPort = switchPort,
                    privacyPort = privacyPort,
                    scopedPort = scopedPort,
                    leasePort = leasePort,
                    nowMs = nowMs,
                )
            }
            return CampusAuthorityHost(
                authority = authority,
                authGovernor = authGovernor,
                authFlightTimeoutMs = authFlightTimeoutMs,
                beforeAuthCommitForTest = beforeAuthCommitForTest,
            )
        }
    }
}
