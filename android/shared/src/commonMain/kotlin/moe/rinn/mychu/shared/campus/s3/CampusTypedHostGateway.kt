package moe.rinn.mychu.shared.campus.s3

import moe.rinn.mychu.shared.campus.transport.CampusSessionProvider
import moe.rinn.mychu.shared.session.core.SessionHttpRequest
import moe.rinn.mychu.shared.session.core.SessionHttpResponse
import moe.rinn.mychu.shared.session.core.SessionReadAttempt
import moe.rinn.mychu.shared.session.core.SessionReadOperation
import moe.rinn.mychu.shared.session.core.SessionReadOutcome
import moe.rinn.mychu.shared.session.core.SessionRequestEngine
import moe.rinn.mychu.shared.session.core.SessionRequestFailureReason
import moe.rinn.mychu.shared.session.core.SessionScopeGuard

internal sealed interface CampusTypedHostResult<out T> {
    data class Success<T>(val value: T, val attempts: Int) : CampusTypedHostResult<T>
    data class Failed(
        val serviceId: CampusServiceId,
        val reason: SessionRequestFailureReason,
        val attempts: Int,
    ) : CampusTypedHostResult<Nothing>

    data class Unavailable(
        val serviceId: CampusServiceId,
        val reason: String,
    ) : CampusTypedHostResult<Nothing>

    data class InvalidOperation(
        val operationId: String,
        val reason: String,
    ) : CampusTypedHostResult<Nothing>

    data class Unknown(
        val serviceId: CampusServiceId,
        val reconciliationRecordId: String?,
    ) : CampusTypedHostResult<Nothing>
}

/**
 * Host-only typed operation facade with per-operation DTO parsing. Business
 * code supplies only a reviewed operation id; it cannot supply URL, method,
 * headers, Cookie, Token, raw body, or a raw-response callback. Unregistered
 * writes are rejected before any engine/network call.
 */
internal class CampusTypedHostGateway(
    private val engine: SessionRequestEngine,
    val providerId: moe.rinn.mychu.shared.session.core.SessionProviderId = CampusSessionProvider.id,
    private val setCookieEvents: (SessionHttpResponse) -> List<moe.rinn.mychu.shared.session.core.SessionSetCookieEvent> =
        { emptyList() },
    private val operationMaterializer: CampusOperationMaterializer? = null,
) {
    suspend fun executeRead(
        operationId: String,
        guard: SessionScopeGuard,
    ): CampusTypedHostResult<CampusTypedHostDto> {
        if (guard.providerId != providerId) {
            return CampusTypedHostResult.InvalidOperation(operationId, "provider_mismatch")
        }
        val service = CampusServiceCatalog.serviceForOperation(operationId)
            ?: return CampusTypedHostResult.InvalidOperation(operationId, "unknown_operation")
        if (service.availability == CampusServiceAvailability.UNAVAILABLE) {
            return CampusTypedHostResult.Unavailable(
                service.id,
                service.unavailableReason ?: "unavailable",
            )
        }
        if (service.availability != CampusServiceAvailability.OFFLINE_TYPED_IMPLEMENTED) {
            return CampusTypedHostResult.Unavailable(service.id, "no_typed_http_operation")
        }
        val operation = CampusServiceCatalog.operation(operationId)
            ?: return CampusTypedHostResult.InvalidOperation(operationId, "unknown_operation")
        if (operation.fixtureOnly) {
            return CampusTypedHostResult.Unavailable(
                service.id,
                "READ_ONLY_POST_AUTH_REPLAY_NOT_APPROVED",
            )
        }
        val contract = CampusServiceCatalog.contractFor(operationId, guard)
            ?: return CampusTypedHostResult.InvalidOperation(operationId, "scope_mismatch")
        val request = SessionHttpRequest(
            providerId = providerId,
            serviceId = operation.serviceId.value,
            scopeKey = operation.scopeKey,
            method = operation.method,
            url = operation.url,
            headers = emptyList(),
            body = operation.requestBody?.encodeToByteArray(),
        )
        val readOperation = SessionReadOperation(contract, service.serializationKey)
        var classifiedDto: CampusTypedHostDto? = null
        var lastRetryCause: CampusReadRetryCause? = null
        var lastContext: CampusAttemptMaterialContext? = null
        var materializeFailureReason: SessionRequestFailureReason? = null
        val outcome = engine.executeRead(
            operation = readOperation,
            materialize = { attemptNumber, previous ->
                if (operationMaterializer == null) {
                    if (attemptNumber > 1 && lastRetryCause == CampusReadRetryCause.AUTH_REQUIRED) {
                        materializeFailureReason = SessionRequestFailureReason.AUTHENTICATION_REQUIRED
                        return@executeRead null
                    }
                    SessionReadAttempt(
                        guard = guard,
                        request = request,
                        serializationKey = service.serializationKey,
                        setCookieEvents = { response ->
                            if (response.statusCode == 401 || response.statusCode == 403) {
                                lastRetryCause = CampusReadRetryCause.AUTH_REQUIRED
                            } else if (response.statusCode == 408 || response.statusCode == 425 ||
                                response.statusCode == 429 || response.statusCode in 500..599
                            ) {
                                lastRetryCause = CampusReadRetryCause.TRANSIENT
                            } else {
                                lastRetryCause = null
                            }
                            setCookieEvents(response)
                        },
                    )
                } else {
                    val cause = if (attemptNumber == 1) {
                        CampusReadRetryCause.INITIAL
                    } else {
                        lastRetryCause ?: CampusReadRetryCause.TRANSIENT
                    }
                    when (val mat = operationMaterializer.materializeReadAttempt(
                        guard = guard,
                        service = service,
                        operation = operation,
                        attemptNumber = attemptNumber,
                        retryCause = cause,
                        previous = previous,
                        previousContext = lastContext,
                    )) {
                        is CampusMaterializedAttemptResult.Ready -> {
                            lastContext = mat.context
                            val inner = mat.attempt.setCookieEvents
                            mat.attempt.copy(
                                setCookieEvents = { response ->
                                    if (response.statusCode == 401 || response.statusCode == 403) {
                                        lastRetryCause = CampusReadRetryCause.AUTH_REQUIRED
                                    } else if (response.statusCode == 408 || response.statusCode == 425 ||
                                        response.statusCode == 429 || response.statusCode in 500..599
                                    ) {
                                        lastRetryCause = CampusReadRetryCause.TRANSIENT
                                    } else {
                                        lastRetryCause = null
                                    }
                                    inner(response)
                                },
                            )
                        }
                        is CampusMaterializedAttemptResult.Failed -> {
                            materializeFailureReason = mat.reason
                            null
                        }
                    }
                }
            },
            classifyResponse = { response ->
                val httpClassification =
                    SessionRequestEngine.defaultReadClassification(response.statusCode)
                if (httpClassification != moe.rinn.mychu.shared.session.core.SessionReadClassification.Success) {
                    httpClassification
                } else {
                    when (val parsed = CampusTypedHostDtoParser.parse(operationId, response.body.decodeToString())) {
                        is CampusDtoParseResult.Success -> {
                            classifiedDto = parsed.dto
                            moe.rinn.mychu.shared.session.core.SessionReadClassification.Success
                        }
                        CampusDtoParseResult.AuthenticationRequired -> {
                            lastRetryCause = CampusReadRetryCause.AUTH_REQUIRED
                            moe.rinn.mychu.shared.session.core.SessionReadClassification.AuthenticationRequired
                        }
                        is CampusDtoParseResult.Failed ->
                            moe.rinn.mychu.shared.session.core.SessionReadClassification.Fatal(
                                SessionRequestFailureReason.RESPONSE_CLASSIFICATION_FAILED,
                            )
                    }
                }
            },
        )
        return when (outcome) {
            is SessionReadOutcome.Completed -> classifiedDto?.let {
                CampusTypedHostResult.Success(it, outcome.attempts)
            } ?: CampusTypedHostResult.Failed(
                service.id,
                SessionRequestFailureReason.RESPONSE_CLASSIFICATION_FAILED,
                outcome.attempts,
            )
            is SessionReadOutcome.Failed -> {
                val reason = if (outcome.reason == SessionRequestFailureReason.INVALID_ATTEMPT &&
                    materializeFailureReason != null
                ) {
                    materializeFailureReason
                } else {
                    outcome.reason
                }
                CampusTypedHostResult.Failed(service.id, reason, outcome.attempts)
            }
        }
    }

    /** No write operation is approved in this batch: reject before any send. */
    suspend fun executeWrite(
        operationId: String,
        guard: SessionScopeGuard,
    ): CampusTypedHostResult<CampusTypedHostDto> {
        return CampusTypedHostResult.InvalidOperation(operationId, "UNREGISTERED_WRITE")
    }
}
