package moe.rinn.mychu.shared.chaoxing.authority

import moe.rinn.mychu.shared.campus.authority.CampusAuthorityOwner
import moe.rinn.mychu.shared.campus.authority.CampusOperationFence
import moe.rinn.mychu.shared.campus.authority.CampusScopeGuard
import moe.rinn.mychu.shared.session.core.SessionProviderId
import moe.rinn.mychu.shared.session.core.SessionScopeGuard

/**
 * Trusted host binding for the Chaoxing identity provider. Its provider id,
 * root service id, vault/scoped-store namespace tag, and Dart-side account
 * provider metadata are fixed compile-time constants, never business input.
 */
internal object ChaoxingSessionProvider {
    val id: SessionProviderId = SessionProviderId.trustedHostBinding("chaoxing")
    const val rootServiceId: String = "chaoxing-root"
    const val namespaceTag: String = "chaoxing"
    const val dartAccountProviderId: String = "account.chaoxing"

    /**
     * Maps a verified ASCII numeric Chaoxing uid (1..32 digits) to a stable
     * account key. Display names, whitespace, empty values, or non-ASCII digits
     * are rejected outright.
     */
    fun accountKeyForVerifiedUid(uid: String): String {
        require(isValidUid(uid)) { "verified Chaoxing uid must be 1..32 ASCII digits" }
        return "chaoxing-uid:$uid"
    }

    fun isValidUid(uid: String): Boolean =
        uid.length in 1..32 && uid.all { it in '0'..'9' }

    fun isChaoxingAccountKey(accountKey: String): Boolean =
        accountKey.startsWith("chaoxing-uid:") && isValidUid(accountKey.removePrefix("chaoxing-uid:"))
}

/**
 * Provider-neutral guard conversions for Chaoxing. Deliberately independent
 * from `CampusTransportAdapter` / `toSessionScopeGuard` so a Chaoxing guard
 * can never accidentally carry `CampusSessionProvider.id`.
 */
internal object ChaoxingScopeGuardFactory {
    fun fromGuard(guard: CampusScopeGuard): SessionScopeGuard = SessionScopeGuard(
        providerId = ChaoxingSessionProvider.id,
        processBootId = guard.processBootId,
        ownerTag = guard.owner.name,
        ownerGeneration = guard.ownerGeneration,
        accountKey = guard.accountKey,
        identityEpoch = guard.identityEpoch,
        accountRevision = guard.accountRevision,
        privacyEpoch = guard.privacyEpoch,
        serviceId = guard.serviceId,
        scopeKey = guard.scopeKey,
        serviceGeneration = guard.serviceGeneration,
        routeGeneration = guard.routeGeneration,
        cacheGeneration = guard.cacheGeneration,
    )

    fun fromFence(fence: CampusOperationFence): SessionScopeGuard = fromGuard(fence.guard)

    /** Converts back to an S1 guard only when [guard] belongs to Chaoxing. */
    fun toCampusGuard(guard: SessionScopeGuard): CampusScopeGuard? {
        if (guard.providerId != ChaoxingSessionProvider.id) return null
        val owner = CampusAuthorityOwner.entries.firstOrNull { it.name == guard.ownerTag } ?: return null
        return CampusScopeGuard(
            processBootId = guard.processBootId,
            owner = owner,
            ownerGeneration = guard.ownerGeneration,
            accountKey = guard.accountKey,
            identityEpoch = guard.identityEpoch,
            accountRevision = guard.accountRevision,
            serviceId = guard.serviceId,
            scopeKey = guard.scopeKey,
            serviceGeneration = guard.serviceGeneration,
            privacyEpoch = guard.privacyEpoch,
            routeGeneration = guard.routeGeneration,
            cacheGeneration = guard.cacheGeneration,
        )
    }
}
