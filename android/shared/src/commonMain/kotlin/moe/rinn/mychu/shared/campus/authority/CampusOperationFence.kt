package moe.rinn.mychu.shared.campus.authority

/**
 * Complete persistent-cache scope. Every field is part of both validation and
 * the scoped-store storage key. A newer account/identity/service/privacy
 * generation can therefore never read a value written under an older scope.
 *
 * This guard is captured once by the authority and never refreshed. Route and
 * cache generations are monotonic authority state: an explicit route change
 * or explicit cache refresh invalidates every guard captured before it.
 */
data class CampusScopeGuard(
    val processBootId: String,
    val owner: CampusAuthorityOwner,
    val ownerGeneration: Long,
    val accountKey: String,
    val identityEpoch: String,
    val accountRevision: Long,
    val serviceId: String,
    val scopeKey: String,
    val serviceGeneration: Long,
    val privacyEpoch: Long,
    val routeGeneration: Long,
    val cacheGeneration: Long,
)

/**
 * Immutable operation fence. There is deliberately no refreshFence(),
 * recapture(), or mutating setter: once captured, a response or flight can
 * only be compared for equality with the current authority state and is
 * permanently rejected when any field no longer matches.
 *
 * The optional engine binding and lease ids are liveness handles, not part of
 * the single-flight key. Waiters live in the authority's flight registry and
 * are checked when a shared flight completes. Engine detach and lease
 * revocation invalidate only these transient handles; they do not change the
 * persistent generations.
 */
data class CampusOperationFence(
    val guard: CampusScopeGuard,
    val engineBindingId: String? = null,
    val leaseId: String? = null,
)

/** Result of asking the authority to capture a fence. */
data class CampusFenceCaptureResult(
    val code: CampusAuthorityCode,
    val fence: CampusOperationFence? = null,
) {
    val ok: Boolean get() = code == CampusAuthorityCode.OK
}

/** Opaque lease handle returned only to host composition. */
data class CampusLeaseHandle(
    val leaseId: String,
    val fence: CampusOperationFence,
)

data class CampusLeaseResult(
    val code: CampusAuthorityCode,
    val lease: CampusLeaseHandle? = null,
)

/**
 * Shared read-flight key. `guard` is the immutable equivalent fence;
 * normalized operation parameters are part of the key so different reads
 * never coalesce. Writes are never admitted through this registry.
 */
data class CampusFlightKey(
    val guard: CampusScopeGuard,
    val operationId: String,
    val normalizedParameters: String,
)

data class CampusFlightTicket(
    val flightId: String,
    val waiterId: String,
    val fence: CampusOperationFence,
    val key: CampusFlightKey,
)

/**
 * Non-transferable physical-flight completion capability. Only the caller
 * that started the physical flight receives it; joining waiters never do.
 * Cancelling the creator's waiter while another waiter remains does not
 * revoke this capability, while cancelling the last waiter or cancelling the
 * flight does.
 */
class CampusFlightCompletionToken internal constructor(
    val flightId: String,
    internal val token: String,
) {
    override fun toString(): String = "CampusFlightCompletionToken(flightId=$flightId)"
}

/** Non-secret business cache value accepted atomically with flight completion. */
data class CampusFlightCachePublication(
    val key: String,
    val value: String,
)

data class CampusFlightAdmission(
    val code: CampusAuthorityCode,
    val ticket: CampusFlightTicket? = null,
    val joinedExisting: Boolean = false,
    val completionToken: CampusFlightCompletionToken? = null,
)

data class CampusFlightCancelResult(
    val code: CampusAuthorityCode,
    val flightCancelled: Boolean = false,
)

data class CampusFlightCompletion(
    val code: CampusAuthorityCode,
    val deliveredWaiterIds: List<String> = emptyList(),
    val cacheWritten: Boolean = false,
)

data class CampusEngineDetachResult(
    val code: CampusAuthorityCode,
    val removedWaiters: Int = 0,
    val cancelledFlights: Int = 0,
    val revokedLeases: Int = 0,
)

data class CampusScopedReadResult(
    val code: CampusAuthorityCode,
    val value: String? = null,
)
