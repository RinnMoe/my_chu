package moe.rinn.mychu.shared.campus.authority

import moe.rinn.mychu.shared.storage.sha256Hex

/**
 * Host-owned guard-scoped store facade.
 *
 * `putAsTrustedHost` is the explicit host-owned maintenance write channel:
 * it validates the complete guard and performs the storage write inside the
 * same authority mailbox critical section that serializes lifecycle events.
 * It is not the business flight-result channel. A late business result must
 * go through CampusSessionAuthority.completeFlight(completionToken,
 * publication), which checks the physical flight and live waiters in that
 * same commit; guards and waiter tickets confer no publish right by
 * themselves.
 *
 * The storage key contains every guard field, so a newer fence cannot read a
 * value written by an older process, owner, account, identity, service,
 * privacy epoch, route epoch, or cache epoch.
 */
class CampusScopedStore internal constructor(
    private val authority: CampusSessionAuthority,
) {
    suspend fun putAsTrustedHost(
        guard: CampusScopeGuard,
        key: String,
        value: String,
    ): CampusAuthorityCommandResult = authority.scopedPutAsTrustedHost(guard, key, value)

    /**
     * Variant that also requires the fence's engine binding and lease to be
     * alive at publication time.
     */
    suspend fun putAsTrustedHost(
        fence: CampusOperationFence,
        key: String,
        value: String,
    ): CampusAuthorityCommandResult = authority.scopedPutAsTrustedHost(fence, key, value)

    suspend fun get(
        guard: CampusScopeGuard,
        key: String,
    ): CampusScopedReadResult = authority.scopedGet(guard, key)

    suspend fun removeAsTrustedHost(
        guard: CampusScopeGuard,
        key: String,
    ): CampusAuthorityCommandResult = authority.scopedRemove(guard, key)
}

internal fun campusScopedStorageKey(
    guard: CampusScopeGuard,
    key: String,
    namespaceTag: String = "campus",
): String {
    require(isValidVaultNamespaceTag(namespaceTag)) { "invalid namespace tag" }
    val out = StringBuilder()
    fun append(value: String) {
        out.append(value.length).append(':').append(value).append('|')
    }
    append("$namespaceTag-scoped-v1")
    append(guard.processBootId)
    append(guard.owner.name)
    append(guard.ownerGeneration.toString())
    append(guard.accountKey)
    append(guard.identityEpoch)
    append(guard.accountRevision.toString())
    append(guard.serviceId)
    append(guard.scopeKey)
    append(guard.serviceGeneration.toString())
    append(guard.privacyEpoch.toString())
    append(guard.routeGeneration.toString())
    append(guard.cacheGeneration.toString())
    append(key)
    return sha256Hex(out.toString())
}
