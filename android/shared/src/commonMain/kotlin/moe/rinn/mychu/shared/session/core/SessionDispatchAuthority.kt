package moe.rinn.mychu.shared.session.core

enum class SessionOperationEffect {
    READ_ONLY,
    NON_IDEMPOTENT_WRITE,
}

/**
 * Trusted, immutable operation definition from a fixed host catalog. A retry
 * may rebuild form fields/headers for a new attempt but cannot change method,
 * exact URL target, provider/service/scope, or effect.
 */
internal data class SessionOperationContract(
    val key: SessionOperationKey,
    val effect: SessionOperationEffect,
    val method: SessionHttpMethod,
    val target: SessionUrl,
    val allowAuthRecoveryForReadOnlyPost: Boolean = false,
    val allowReadOnlyPost: Boolean = allowAuthRecoveryForReadOnlyPost,
) {
    init {
        when (effect) {
            SessionOperationEffect.READ_ONLY -> {
                require(
                    method.isReadSafeMethod ||
                        (method == SessionHttpMethod.POST && allowReadOnlyPost),
                ) { "read-only operation has an unapproved method" }
                require(!allowAuthRecoveryForReadOnlyPost || (allowReadOnlyPost && method == SessionHttpMethod.POST)) {
                    "auth recovery for read-only POST requires allowReadOnlyPost and POST"
                }
            }
            SessionOperationEffect.NON_IDEMPOTENT_WRITE -> {
                require(
                    method == SessionHttpMethod.POST ||
                        method == SessionHttpMethod.PUT ||
                        method == SessionHttpMethod.PATCH ||
                        method == SessionHttpMethod.DELETE,
                ) { "write operation method cannot be a replay-safe read method" }
                require(!allowAuthRecoveryForReadOnlyPost && !allowReadOnlyPost)
            }
        }
    }

    fun matches(request: SessionHttpRequest): Boolean =
        request.providerId == key.providerId &&
            request.serviceId == key.serviceId &&
            request.scopeKey == key.scopeKey &&
            request.method == method &&
            request.url == target
}

/**
 * Atomic admission/settlement port. S2 supplies a synthetic linearizable
 * implementation in tests; S3/S4 must bind this contract to the S1 authority
 * mailbox (no network wait under that lock). The port owns dispatch capability
 * issuance and settlement liveness; tickets/guards/records are data, not
 * independent publication authority.
 */
internal interface SessionDispatchAuthority {
    val providerId: SessionProviderId

    suspend fun isBlocked(): Boolean

    /**
     * Under one linearization point: verify current guard, privacy gate,
     * immutable operation contract, run the short local reservation (cookie
     * ticket issue and/or durable Unknown ledger record), and register an
     * irrevocable dispatch admission. No transport call occurs here. A failure
     * in reservation returns [SessionAdmissionDecision.Rejected], so the caller
     * must not call transport.
     */
    suspend fun admitDispatch(
        guard: SessionScopeGuard,
        contract: SessionOperationContract,
        request: SessionHttpRequest,
        reservation: suspend () -> SessionDispatchReservation,
    ): SessionAdmissionDecision

    /**
     * Consumes one admission and atomically checks: admitted waiter still
     * exists, guard still equals current, privacy gate still allows. Only then
     * runs the short settlement block (cookie/cache/ledger publication). The
     * settlement block must not await network.
     */
    suspend fun <T> settleDispatch(
        admission: SessionDispatchAdmission,
        settlement: suspend () -> T,
    ): SessionSettlementOutcome<T>

    /** Cancels an admitted waiter without publishing a result. */
    suspend fun abandonDispatch(admission: SessionDispatchAdmission)

    /** Short authority assertion/publication block for auth-flight settlement. */
    suspend fun <T> withCurrentAllowed(
        guard: SessionScopeGuard,
        block: suspend () -> T,
    ): T?
}

internal data class SessionDispatchReservation(
    val cookieTicket: SessionCookieWriteTicket? = null,
    val reconciliationRecordId: String? = null,
)

internal data class SessionDispatchAdmission(
    val admissionId: Long,
    val guard: SessionScopeGuard,
    val effect: SessionOperationEffect,
    val request: SessionHttpRequest,
)

internal sealed interface SessionAdmissionDecision {
    data class Admitted(
        val admission: SessionDispatchAdmission,
        val cookieTicket: SessionCookieWriteTicket?,
        val reconciliationRecordId: String?,
    ) : SessionAdmissionDecision

    data class Rejected(val reason: SessionRequestFailureReason) : SessionAdmissionDecision
}

internal sealed interface SessionSettlementOutcome<out T> {
    data class Applied<T>(val value: T) : SessionSettlementOutcome<T>
    data object GuardNotCurrent : SessionSettlementOutcome<Nothing>
    data object PrivacyBlocked : SessionSettlementOutcome<Nothing>
    data object WaiterNotLive : SessionSettlementOutcome<Nothing>
}

/**
 * Durable snapshot/CAS port used by the S2 state machines. Actual Android
 * encrypted file/DB adapters are not wired in S2; the synthetic fixture uses
 * this compare-and-set interface to prove restart behavior and injected write
 * failures. Implementations must atomically persist the whole next snapshot
 * or leave the previous snapshot intact.
 */
internal interface SessionDurableStateStore<State> {
    suspend fun load(): State?
    suspend fun commit(expected: State?, next: State): Boolean
}

internal class SessionDurableStateException(message: String) : Exception(message)
