package moe.rinn.mychu.shared.chaoxing.authority

import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityCode
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityCommandResult
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityIdSource
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityJournalStore
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityLeasePort
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityOpenResult
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityOwner
import moe.rinn.mychu.shared.campus.authority.CampusAuthoritySnapshot
import moe.rinn.mychu.shared.campus.authority.CampusAuthoritySwitchPort
import moe.rinn.mychu.shared.campus.authority.CampusCredentialVault
import moe.rinn.mychu.shared.campus.authority.CampusEngineDetachResult
import moe.rinn.mychu.shared.campus.authority.CampusFenceCaptureResult
import moe.rinn.mychu.shared.campus.authority.CampusLeaseResult
import moe.rinn.mychu.shared.campus.authority.CampusLegacyNamespaceProbe
import moe.rinn.mychu.shared.campus.authority.CampusOperationFence
import moe.rinn.mychu.shared.campus.authority.CampusPrivacyCleanupPort
import moe.rinn.mychu.shared.campus.authority.CampusScopedReadResult
import moe.rinn.mychu.shared.campus.authority.CampusScopedStorePort
import moe.rinn.mychu.shared.campus.authority.CampusSessionAuthority
import moe.rinn.mychu.shared.campus.authority.CampusVaultRecord
import moe.rinn.mychu.shared.campus.authority.UnavailableCampusAuthorityLeasePort
import moe.rinn.mychu.shared.campus.authority.UnavailableCampusScopedStorePort
import moe.rinn.mychu.shared.campus.authority.UnverifiedCampusAuthoritySwitchPort
import moe.rinn.mychu.shared.campus.authority.UnverifiedCampusLegacyNamespaceProbe
import moe.rinn.mychu.shared.campus.authority.UnverifiedCampusPrivacyCleanupPort
import moe.rinn.mychu.shared.campus.authority.campusRootVaultKey
import moe.rinn.mychu.shared.session.core.SessionScopeGuard
import moe.rinn.mychu.shared.session.core.sessionNowEpochMs
import moe.rinn.mychu.shared.session.host.SessionAuthorityBridgePort
import moe.rinn.mychu.shared.storage.StorageSha256

/**
 * Provider-isolated lifecycle facade for Chaoxing. Wraps a single S1
 * [CampusSessionAuthority] configured with Chaoxing's own rootServiceId and
 * namespaceTag. Never exposes the raw authority, vault, or `setAcademicRoute`;
 * academicRoute stays OFFLINE.
 */
internal class ChaoxingAuthorityService(
    journalStore: CampusAuthorityJournalStore,
    vault: CampusCredentialVault,
    legacyProbe: CampusLegacyNamespaceProbe = UnverifiedCampusLegacyNamespaceProbe,
    switchPort: CampusAuthoritySwitchPort = UnverifiedCampusAuthoritySwitchPort,
    privacyPort: CampusPrivacyCleanupPort = UnverifiedCampusPrivacyCleanupPort,
    scopedPort: CampusScopedStorePort = UnavailableCampusScopedStorePort,
    leasePort: CampusAuthorityLeasePort = UnavailableCampusAuthorityLeasePort,
    ids: CampusAuthorityIdSource = DefaultChaoxingAuthorityIdSource(),
    nowMs: () -> Long = { sessionNowEpochMs() },
) : SessionAuthorityBridgePort {
    private val authority = CampusSessionAuthority(
        journalStore = journalStore,
        vault = vault,
        legacyProbe = legacyProbe,
        switchPort = switchPort,
        privacyPort = privacyPort,
        scopedPort = scopedPort,
        leasePort = leasePort,
        ids = ids,
        nowMs = nowMs,
        rootServiceId = ChaoxingSessionProvider.rootServiceId,
        namespaceTag = ChaoxingSessionProvider.namespaceTag,
    )

    private val lifecycleMutex = Mutex()

    suspend fun open(): CampusAuthorityOpenResult = lifecycleMutex.withLock { authority.open() }

    suspend fun recover(): CampusAuthorityCommandResult = lifecycleMutex.withLock { authority.recover() }

    suspend fun snapshot(): CampusAuthoritySnapshot = lifecycleMutex.withLock { authority.snapshot() }

    suspend fun grantConsent(version: String, hash: String): CampusAuthorityCommandResult =
        lifecycleMutex.withLock { authority.grantConsent(version, hash) }

    suspend fun upgradeConsent(version: String, hash: String): CampusAuthorityCommandResult =
        lifecycleMutex.withLock { authority.upgradeConsent(version, hash) }

    suspend fun beginPrivacyWithdrawal(): CampusAuthorityCommandResult =
        lifecycleMutex.withLock { authority.beginPrivacyWithdrawal() }

    suspend fun switchOwner(targetOwner: CampusAuthorityOwner): CampusAuthorityCommandResult =
        lifecycleMutex.withLock { authority.switchOwner(targetOwner) }

    suspend fun installVerifiedAccount(
        verifiedUid: String,
        identityEpoch: String,
        cookies: List<ChaoxingStoredCookie>,
    ): CampusAuthorityCommandResult = lifecycleMutex.withLock {
        val accountKey = try {
            ChaoxingSessionProvider.accountKeyForVerifiedUid(verifiedUid)
        } catch (_: IllegalArgumentException) {
            return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.INVALID_ARGUMENT)
        }
        if (identityEpoch.isBlank() || identityEpoch.length > 256) {
            return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.INVALID_ARGUMENT)
        }
        val encoded = try {
            ChaoxingRootCookieCodec.encode(cookies)
        } catch (_: IllegalArgumentException) {
            return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.INVALID_ARGUMENT)
        }
        val snap = authority.snapshot()
        val owner = snap.owner ?: return@withLock CampusAuthorityCommandResult(
            snap.blockedReason ?: CampusAuthorityCode.NOT_OPENED,
        )
        val rootRecord = CampusVaultRecord(
            key = campusRootVaultKey(
                owner = owner,
                ownerGeneration = snap.ownerGeneration,
                accountKey = accountKey,
                identityEpoch = identityEpoch,
                rootServiceId = ChaoxingSessionProvider.rootServiceId,
            ),
            secret = encoded,
        )
        authority.installAccount(accountKey, identityEpoch, rootRecord)
    }

    suspend fun applyRootRefresh(
        expectedAccountRevision: Long,
        cookies: List<ChaoxingStoredCookie>,
    ): CampusAuthorityCommandResult = lifecycleMutex.withLock {
        val encoded = try {
            ChaoxingRootCookieCodec.encode(cookies)
        } catch (_: IllegalArgumentException) {
            return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.INVALID_ARGUMENT)
        }
        val snap = authority.snapshot()
        val owner = snap.owner ?: return@withLock CampusAuthorityCommandResult(
            snap.blockedReason ?: CampusAuthorityCode.NOT_OPENED,
        )
        val accountKey = snap.accountKey
            ?: return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.NO_ACTIVE_ACCOUNT)
        val identityEpoch = snap.identityEpoch
            ?: return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.NO_ACTIVE_ACCOUNT)
        val rootRecord = CampusVaultRecord(
            key = campusRootVaultKey(
                owner = owner,
                ownerGeneration = snap.ownerGeneration,
                accountKey = accountKey,
                identityEpoch = identityEpoch,
                rootServiceId = ChaoxingSessionProvider.rootServiceId,
            ),
            secret = encoded,
        )
        authority.applyRootRefresh(expectedAccountRevision, rootRecord)
    }

    suspend fun signOutAccount(): CampusAuthorityCommandResult =
        lifecycleMutex.withLock { authority.signOutAccount() }

    suspend fun registerEngine(engineBindingId: String): CampusAuthorityCommandResult =
        lifecycleMutex.withLock { authority.registerEngine(engineBindingId) }

    suspend fun detachEngine(engineBindingId: String): CampusEngineDetachResult =
        lifecycleMutex.withLock { authority.detachEngine(engineBindingId) }

    suspend fun captureFence(
        serviceId: String,
        scopeKey: String = "/",
        engineBindingId: String? = null,
        leaseId: String? = null,
    ): CampusFenceCaptureResult = lifecycleMutex.withLock {
        authority.captureFence(serviceId, scopeKey, engineBindingId, leaseId)
    }

    suspend fun createLease(
        serviceId: String,
        scopeKey: String = "/",
        engineBindingId: String? = null,
        ttlMs: Long? = null,
    ): CampusLeaseResult = lifecycleMutex.withLock {
        authority.createLease(serviceId, scopeKey, engineBindingId, ttlMs)
    }

    suspend fun revokeLease(leaseId: String): CampusAuthorityCommandResult =
        lifecycleMutex.withLock { authority.revokeLease(leaseId) }

    suspend fun scopedPut(
        guard: SessionScopeGuard,
        key: String,
        value: String,
    ): CampusAuthorityCommandResult = lifecycleMutex.withLock {
        val campusGuard = ChaoxingScopeGuardFactory.toCampusGuard(guard)
            ?: return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.STALE_GUARD)
        authority.scopedPutAsTrustedHost(campusGuard, key, value)
    }

    suspend fun scopedPut(
        fence: CampusOperationFence,
        key: String,
        value: String,
    ): CampusAuthorityCommandResult = lifecycleMutex.withLock {
        authority.scopedPutAsTrustedHost(fence, key, value)
    }

    suspend fun scopedGet(guard: SessionScopeGuard, key: String): CampusScopedReadResult =
        lifecycleMutex.withLock {
            val campusGuard = ChaoxingScopeGuardFactory.toCampusGuard(guard)
                ?: return@withLock CampusScopedReadResult(CampusAuthorityCode.STALE_GUARD)
            authority.scopedGet(campusGuard, key)
        }

    suspend fun scopedRemove(guard: SessionScopeGuard, key: String): CampusAuthorityCommandResult =
        lifecycleMutex.withLock {
            val campusGuard = ChaoxingScopeGuardFactory.toCampusGuard(guard)
                ?: return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.STALE_GUARD)
            authority.scopedRemove(campusGuard, key)
        }

    suspend fun close() = lifecycleMutex.withLock { authority.close() }

    /**
     * Guard-only currency check for trusted root-cookie readers. Never exposes
     * the underlying authority or vault handle.
     */
    suspend fun isGuardCurrentForTrustedSeed(guard: SessionScopeGuard): Boolean =
        lifecycleMutex.withLock { isGuardCurrentUnlocked(guard) }

    private suspend fun isGuardCurrentUnlocked(guard: SessionScopeGuard): Boolean {
        val campusGuard = ChaoxingScopeGuardFactory.toCampusGuard(guard) ?: return false
        return authority.isGuardCurrent(campusGuard)
    }

    // -- SessionAuthorityBridgePort (called inside [linearize]; never re-locks lifecycleMutex) --

    override suspend fun <T> linearize(block: suspend () -> T): T =
        lifecycleMutex.withLock { block() }

    override suspend fun isBridgeAdmissionBlocked(): Boolean {
        val snap = authority.snapshot()
        return snap.admissionBlocked || snap.privacyState != moe.rinn.mychu.shared.campus.authority.CampusPrivacyState.GRANTED
    }

    override suspend fun isBridgeGuardCurrent(guard: SessionScopeGuard): Boolean =
        isGuardCurrentUnlocked(guard)
}

private class DefaultChaoxingAuthorityIdSource : CampusAuthorityIdSource {
    override fun nextHex(byteCount: Int): String {
        val bytes = ByteArray(byteCount)
        kotlin.random.Random.Default.nextBytes(bytes)
        return StorageSha256.hex(bytes)
    }
}
