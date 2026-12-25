package moe.rinn.mychu.shared.session.core

import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import moe.rinn.mychu.shared.storage.sha256Hex
import kotlin.time.Clock

/**
 * Stable, host-bound provider identity.
 *
 * It is intentionally not derived from a request/DTO field: the trusted host
 * composition creates one value per provider and injects it into that
 * provider's runtime and stores. A business payload never chooses this value.
 * Provider-neutral S2 contracts use it in every scope, ticket, flight key, and
 * namespace key so two providers with the same account/service strings never
 * alias each other.
 */
internal class SessionProviderId internal constructor(val value: String) {
    init {
        require(
            value.isNotEmpty() &&
                value.length <= 128 &&
                value.all {
                    it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' ||
                        it == '.' || it == '_' || it == '-'
                },
        ) { "invalid session provider id" }
    }

    override fun equals(other: Any?): Boolean =
        other is SessionProviderId && other.value == value

    override fun hashCode(): Int = value.hashCode()

    override fun toString(): String = "SessionProviderId($value)"

    companion object {
        /**
         * Only trusted host composition calls this when binding a provider.
         * S2 never derives a provider id from an operation arguments or DTO.
         */
        internal fun trustedHostBinding(value: String): SessionProviderId = SessionProviderId(value)
    }
}

/** Stable account identity scope independent of a process boot or account revision. */
internal data class SessionIdentityScope(
    val providerId: SessionProviderId,
    val ownerTag: String,
    val ownerGeneration: Long,
    val accountKey: String,
    val identityEpoch: String,
    val privacyEpoch: Long,
) {
    init {
        require(ownerTag.isNotBlank() && ownerTag.length <= 64)
        require(ownerGeneration >= 1L && privacyEpoch >= 0L)
        require(accountKey.isNotBlank() && accountKey.length <= 1024)
        require(identityEpoch.isNotBlank() && identityEpoch.length <= 256)
    }
}

/** Budget bucket: provider + credential owner + account, not identity epoch. */
internal data class SessionPermitScope(
    val providerId: SessionProviderId,
    val ownerTag: String,
    val ownerGeneration: Long,
    val accountKey: String,
)

/**
 * Provider-neutral immutable operation guard. It mirrors the accepted S1
 * guard fields and adds [providerId] at the front; S1's own
 * `CampusScopeGuard` is not modified.
 */
internal data class SessionScopeGuard(
    val providerId: SessionProviderId,
    val processBootId: String,
    val ownerTag: String,
    val ownerGeneration: Long,
    val accountKey: String,
    val identityEpoch: String,
    val accountRevision: Long,
    val privacyEpoch: Long,
    val serviceId: String,
    val scopeKey: String,
    val serviceGeneration: Long,
    val routeGeneration: Long,
    val cacheGeneration: Long,
) {
    init {
        require(processBootId.isNotBlank() && processBootId.length <= 256)
        require(ownerTag.isNotBlank() && ownerTag.length <= 64)
        require(ownerGeneration >= 1L)
        require(accountKey.isNotBlank() && accountKey.length <= 1024)
        require(identityEpoch.isNotBlank() && identityEpoch.length <= 256)
        require(accountRevision >= 1L)
        require(privacyEpoch >= 0L)
        require(serviceId.isNotBlank() && serviceId.length <= 256)
        require(scopeKey.isNotBlank() && scopeKey.length <= 1024)
        require(serviceGeneration >= 1L && routeGeneration >= 0L && cacheGeneration >= 0L)
    }

    val identityScope: SessionIdentityScope
        get() = SessionIdentityScope(
            providerId = providerId,
            ownerTag = ownerTag,
            ownerGeneration = ownerGeneration,
            accountKey = accountKey,
            identityEpoch = identityEpoch,
            privacyEpoch = privacyEpoch,
        )

    val permitScope: SessionPermitScope
        get() = SessionPermitScope(
            providerId = providerId,
            ownerTag = ownerTag,
            ownerGeneration = ownerGeneration,
            accountKey = accountKey,
        )

    val operationKey: SessionOperationKey
        get() = SessionOperationKey(
            providerId = providerId,
            ownerTag = ownerTag,
            ownerGeneration = ownerGeneration,
            accountKey = accountKey,
            identityEpoch = identityEpoch,
            privacyEpoch = privacyEpoch,
            serviceId = serviceId,
            scopeKey = scopeKey,
        )

    /**
     * A retry may adopt only a newer accountRevision produced by the same
     * authority (for example a successful root refresh). Owner/account/
     * identity/privacy/service/scope/route/cache generations must not change.
     */
    fun canRetryFrom(original: SessionScopeGuard): Boolean =
        accountRevision >= original.accountRevision &&
            copy(accountRevision = original.accountRevision) == original
}

internal data class SessionOperationKey(
    val providerId: SessionProviderId,
    val ownerTag: String,
    val ownerGeneration: Long,
    val accountKey: String,
    val identityEpoch: String,
    val privacyEpoch: Long,
    val serviceId: String,
    val scopeKey: String,
) {
    fun matches(guard: SessionScopeGuard): Boolean = guard.operationKey == this
}

internal fun SessionScopeGuard.isCompatibleRetry(original: SessionScopeGuard): Boolean =
    canRetryFrom(original)

internal fun SessionScopeGuard.matchesRequestScope(request: SessionHttpRequest): Boolean =
    providerId == request.providerId &&
        serviceId == request.serviceId &&
        scopeKey == request.scopeKey

/**
 * Provider-neutral cache namespace key. It is deliberately length-prefixed and
 * includes providerId plus every guard field, so even a shared backend cannot
 * collide two synthetic providers with identical account/service strings.
 */
internal fun sessionProviderScopedKey(
    category: String,
    guard: SessionScopeGuard,
    key: String,
): String {
    require(category.isNotBlank() && key.isNotBlank())
    val fields = listOf(
        "category" to category,
        "providerId" to guard.providerId.value,
        "processBootId" to guard.processBootId,
        "ownerTag" to guard.ownerTag,
        "ownerGeneration" to guard.ownerGeneration.toString(),
        "accountKey" to guard.accountKey,
        "identityEpoch" to guard.identityEpoch,
        "accountRevision" to guard.accountRevision.toString(),
        "privacyEpoch" to guard.privacyEpoch.toString(),
        "serviceId" to guard.serviceId,
        "scopeKey" to guard.scopeKey,
        "serviceGeneration" to guard.serviceGeneration.toString(),
        "routeGeneration" to guard.routeGeneration.toString(),
        "cacheGeneration" to guard.cacheGeneration.toString(),
        "key" to key,
    )
    val canonical = buildString {
        for ((name, value) in fields) {
            append(name.length).append(':').append(name)
            append('=').append(value.length).append(':').append(value).append(';')
        }
    }
    return "s2-${sha256Hex(canonical)}"
}

/**
 * Provider-owned cache surface used by S2 isolation fixtures. It never accepts
 * a guard from another provider; a shared backend still cannot alias keys.
 */
internal class SessionScopedCache(val providerId: SessionProviderId) {
    private val mutex = Mutex()
    private val entries = mutableMapOf<String, String>()

    suspend fun put(guard: SessionScopeGuard, key: String, value: String): Boolean {
        if (guard.providerId != providerId) return false
        if (key.isBlank() || key.length > 512 || value.length > 1_048_576) return false
        val storageKey = sessionProviderScopedKey("cache", guard, key)
        mutex.withLock { entries[storageKey] = value }
        return true
    }

    suspend fun get(guard: SessionScopeGuard, key: String): String? {
        if (guard.providerId != providerId || key.isBlank() || key.length > 512) return null
        return mutex.withLock { entries[sessionProviderScopedKey("cache", guard, key)] }
    }

    suspend fun remove(guard: SessionScopeGuard, key: String): Boolean {
        if (guard.providerId != providerId) return false
        return mutex.withLock { entries.remove(sessionProviderScopedKey("cache", guard, key)) != null }
    }
}

/**
 * Minimal provider-neutral global privacy barrier for S2 synthetic evidence.
 * Cross-provider coordination and actual platform cleanup are M4.5/S3/S4 work;
 * this gate only proves that one persisted block can deny every provider's
 * request lifecycle without sharing their credential state.
 */
internal class SessionGlobalPrivacyGate {
    private val mutex = Mutex()
    private var blocked = false
    private var epoch = 0L

    suspend fun block(): Long = mutex.withLock {
        blocked = true
        epoch += 1L
        epoch
    }

    suspend fun grant(): Long = mutex.withLock {
        blocked = false
        epoch += 1L
        epoch
    }

    suspend fun isBlocked(): Boolean = mutex.withLock { blocked }

    suspend fun currentEpoch(): Long = mutex.withLock { epoch }

    /**
     * Runs a short authority admission/settlement block under the same lock
     * used by [block]. A privacy transition therefore cannot interleave
     * between "not blocked" and the dispatch/publication side effect.
     */
    suspend fun <T> withAllowed(block: suspend () -> T): T? = mutex.withLock {
        if (blocked) null else block()
    }
}

internal fun sessionNowEpochMs(): Long = Clock.System.now().toEpochMilliseconds()
