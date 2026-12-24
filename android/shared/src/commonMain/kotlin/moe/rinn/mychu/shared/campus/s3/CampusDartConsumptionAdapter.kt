package moe.rinn.mychu.shared.campus.s3

import moe.rinn.mychu.shared.session.core.SessionRequestFailureReason
import moe.rinn.mychu.shared.session.core.SessionScopeGuard

/**
 * Isolated typed request from the future Dart consumption gateway. There is
 * intentionally no URL, header, cookie, token, body, or arbitrary script field.
 */
internal data class CampusDartTypedRequest(
    val operationId: String,
    val arguments: Map<String, String> = emptyMap(),
)

internal sealed interface CampusDartConsumptionResult {
    data object Disabled : CampusDartConsumptionResult
    data class Success(val operationId: String, val value: CampusTypedHostDto) : CampusDartConsumptionResult
    data class Unavailable(val code: String) : CampusDartConsumptionResult
    data class Invalid(val code: String) : CampusDartConsumptionResult
    data class Failed(val reason: SessionRequestFailureReason) : CampusDartConsumptionResult
}

/**
 * Default-off, isolated KMP typed consumption adapter for future Dart host
 * wiring. It is not registered by SharedAppContainer and cannot acquire a
 * context by itself: an enabled composition root must explicitly inject the
 * host gateway and its current guard. The existing Dart production authority
 * is untouched.
 */
internal class CampusDartConsumptionAdapter(
    private val enabled: Boolean = false,
    private val gateway: CampusTypedHostGateway? = null,
    private val currentGuard: (() -> SessionScopeGuard?)? = null,
) {
    suspend fun execute(request: CampusDartTypedRequest): CampusDartConsumptionResult {
        if (!enabled) return CampusDartConsumptionResult.Disabled
        val service = CampusServiceCatalog.serviceForOperation(request.operationId)
            ?: return CampusDartConsumptionResult.Invalid("UNKNOWN_OPERATION")
        if (request.arguments.isNotEmpty()) {
            return CampusDartConsumptionResult.Invalid("ARGUMENTS_NOT_SUPPORTED_IN_THIS_BATCH")
        }
        if (service.availability != CampusServiceAvailability.OFFLINE_TYPED_IMPLEMENTED) {
            return CampusDartConsumptionResult.Unavailable(
                service.unavailableReason ?: "NO_TYPED_HTTP_OPERATION",
            )
        }
        val hostGateway = gateway ?: return CampusDartConsumptionResult.Unavailable("HOST_GATEWAY_NOT_WIRED")
        val guard = currentGuard?.invoke() ?: return CampusDartConsumptionResult.Unavailable("NO_ACTIVE_HOST_GUARD")
        val outcome = hostGateway.executeRead(request.operationId, guard)
        return when (outcome) {
            is CampusTypedHostResult.Success -> CampusDartConsumptionResult.Success(request.operationId, outcome.value)
            is CampusTypedHostResult.Unavailable -> CampusDartConsumptionResult.Unavailable(outcome.reason)
            is CampusTypedHostResult.InvalidOperation -> CampusDartConsumptionResult.Invalid(outcome.reason)
            is CampusTypedHostResult.Failed -> CampusDartConsumptionResult.Failed(outcome.reason)
            is CampusTypedHostResult.Unknown -> CampusDartConsumptionResult.Unavailable("UNEXPECTED_WRITE_UNKNOWN")
        }
    }
}
