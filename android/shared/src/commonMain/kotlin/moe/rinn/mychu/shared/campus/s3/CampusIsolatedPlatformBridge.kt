package moe.rinn.mychu.shared.campus.s3

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import moe.rinn.mychu.shared.session.core.SessionRequestFailureReason

/**
 * Default-off registration gate for the isolated RIN-33 CampusSession bridge.
 * Even in `debug` builds, [DEFAULT_ENABLED] stays `false` and the host must
 * explicitly opt in during isolated debug/test wiring.
 */
object CampusSessionHostGate {
    const val DEFAULT_ENABLED: Boolean = false
    const val PROTOCOL_VERSION: Long = 1L

    fun isRegistrationAllowed(enabled: Boolean, buildType: String): Boolean =
        enabled && buildType == "debug"
}

enum class CampusHostStatusCode {
    OK,
    DISABLED,
    ENGINE_DETACHED,
    PROTOCOL_MISMATCH,
    INVALID_REQUEST,
    INVALID_OPERATION,
    UNAVAILABLE,
    AUTH_REQUIRED,
    PRIVACY_BLOCKED,
    LEASE_REJECTED,
    ISOLATION_UNVERIFIED,
    CLEANUP_UNVERIFIED,
    CANCELLED,
    FAILED,
}

enum class CampusHostReadPayloadKind {
    NONE,
    PORTAL_USER,
    COURSE_PROFILE,
    GRADUATE_SCHEDULE,
    GRADUATE_EXAMS,
    GRADUATE_GRADES,
    ROOMIS_SCHEDULES,
}

enum class CampusHostWebViewService {
    TRONCLASS_MOBILE,
    SPORTS_PORTAL,
    SERVICE_HALL,
}

data class CampusHostTypedReadOutcome(
    val status: CampusHostStatusCode,
    val code: String? = null,
    val operationId: String,
    val payloadKind: CampusHostReadPayloadKind = CampusHostReadPayloadKind.NONE,
    val displayName: String? = null,
    val term: String? = null,
    val itemCount: Int? = null,
)

data class CampusHostWebViewLeaseOutcome(
    val status: CampusHostStatusCode,
    val code: String? = null,
    val leaseHandle: String? = null,
    val service: CampusHostWebViewService,
)

data class CampusHostAvailabilitySummary(
    val enabled: Boolean,
    val totalServices: Int,
    val typedServiceCount: Int,
    val webViewServiceCount: Int,
    val rootOnlyServiceCount: Int,
    val unavailableServiceCount: Int,
)

/**
 * Minimal sanitized surface consumed by `:app`'s isolated Pigeon adapter.
 * Exposes NO raw HTTP, URL, header, cookie, token, credential, JS execution,
 * authority reference, or exception text.
 */
interface CampusSessionTypedHostPort {
    val isEnabled: Boolean

    fun availabilitySummary(): CampusHostAvailabilitySummary

    suspend fun executeTypedRead(
        engineBindingId: String,
        bindingLeaseId: String,
        operationId: String,
    ): CampusHostTypedReadOutcome

    suspend fun acquireWebViewLease(
        engineBindingId: String,
        bindingLeaseId: String,
        service: CampusHostWebViewService,
    ): CampusHostWebViewLeaseOutcome

    suspend fun revokeWebViewLease(
        engineBindingId: String,
        leaseHandle: String,
        service: CampusHostWebViewService,
    ): CampusHostWebViewLeaseOutcome

    suspend fun detachEngine(engineBindingId: String): Boolean
}

object DisabledCampusSessionTypedHostPort : CampusSessionTypedHostPort {
    override val isEnabled: Boolean = false

    override fun availabilitySummary(): CampusHostAvailabilitySummary {
        val rows = CampusServiceCatalog.availabilityMatrix()
        return CampusHostAvailabilitySummary(
            enabled = false,
            totalServices = rows.size,
            typedServiceCount = rows.count { it.availability == CampusServiceAvailability.OFFLINE_TYPED_IMPLEMENTED },
            webViewServiceCount = rows.count { it.availability == CampusServiceAvailability.OFFLINE_WEBVIEW_IMPLEMENTED },
            rootOnlyServiceCount = rows.count { it.availability == CampusServiceAvailability.HOST_ROOT_IDENTITY_ONLY },
            unavailableServiceCount = rows.count { it.availability == CampusServiceAvailability.UNAVAILABLE },
        )
    }

    override suspend fun executeTypedRead(
        engineBindingId: String,
        bindingLeaseId: String,
        operationId: String,
    ): CampusHostTypedReadOutcome = CampusHostTypedReadOutcome(
        status = CampusHostStatusCode.DISABLED,
        code = "CAMPUS_SESSION_DISABLED",
        operationId = operationId,
    )

    override suspend fun acquireWebViewLease(
        engineBindingId: String,
        bindingLeaseId: String,
        service: CampusHostWebViewService,
    ): CampusHostWebViewLeaseOutcome = CampusHostWebViewLeaseOutcome(
        status = CampusHostStatusCode.DISABLED,
        code = "CAMPUS_SESSION_DISABLED",
        service = service,
    )

    override suspend fun revokeWebViewLease(
        engineBindingId: String,
        leaseHandle: String,
        service: CampusHostWebViewService,
    ): CampusHostWebViewLeaseOutcome = CampusHostWebViewLeaseOutcome(
        status = CampusHostStatusCode.DISABLED,
        code = "CAMPUS_SESSION_DISABLED",
        service = service,
    )

    override suspend fun detachEngine(engineBindingId: String): Boolean = true
}

/**
 * Internal bridge adapting [CampusIsolatedHostComposition] and
 * [CampusWebViewPlatformController] to [CampusSessionTypedHostPort].
 * Keeps opaque handle tokens private inside this instance so Dart never sees
 * authority lease IDs directly.
 */
internal class CampusIsolatedPlatformBridge(
    private val composition: CampusIsolatedHostComposition,
    private val webViewController: CampusWebViewPlatformController,
    override val isEnabled: Boolean = false,
    private val detachDrainTimeoutMs: Long = 5_000L,
) : CampusSessionTypedHostPort {
    private val handleMutex = Mutex()
    private var handleSeq = 0L
    private val webViewHandles = mutableMapOf<String, IssuedHandle>()
    private val unverifiedHandles = mutableMapOf<String, IssuedHandle>()
    private val detachedEngines = mutableSetOf<String>()
    internal var onAfterOpenBeforeRegisterForTest: (suspend () -> Unit)? = null

    override fun availabilitySummary(): CampusHostAvailabilitySummary {
        val rows = CampusServiceCatalog.availabilityMatrix()
        return CampusHostAvailabilitySummary(
            enabled = isEnabled,
            totalServices = rows.size,
            typedServiceCount = rows.count { it.availability == CampusServiceAvailability.OFFLINE_TYPED_IMPLEMENTED },
            webViewServiceCount = rows.count { it.availability == CampusServiceAvailability.OFFLINE_WEBVIEW_IMPLEMENTED },
            rootOnlyServiceCount = rows.count { it.availability == CampusServiceAvailability.HOST_ROOT_IDENTITY_ONLY },
            unavailableServiceCount = rows.count { it.availability == CampusServiceAvailability.UNAVAILABLE },
        )
    }

    override suspend fun executeTypedRead(
        engineBindingId: String,
        bindingLeaseId: String,
        operationId: String,
    ): CampusHostTypedReadOutcome {
        if (!isEnabled) {
            return CampusHostTypedReadOutcome(
                status = CampusHostStatusCode.DISABLED,
                code = "CAMPUS_SESSION_DISABLED",
                operationId = operationId,
            )
        }
        val service = CampusServiceCatalog.serviceForOperation(operationId)
            ?: return CampusHostTypedReadOutcome(
                status = CampusHostStatusCode.INVALID_OPERATION,
                code = "UNKNOWN_OPERATION",
                operationId = operationId,
            )
        if (service.availability != CampusServiceAvailability.OFFLINE_TYPED_IMPLEMENTED) {
            return CampusHostTypedReadOutcome(
                status = CampusHostStatusCode.UNAVAILABLE,
                code = service.unavailableReason ?: "NO_TYPED_HTTP_OPERATION",
                operationId = operationId,
            )
        }
        val operation = CampusServiceCatalog.operation(operationId)
            ?: return CampusHostTypedReadOutcome(
                status = CampusHostStatusCode.INVALID_OPERATION,
                code = "UNKNOWN_OPERATION",
                operationId = operationId,
            )
        if (operation.fixtureOnly) {
            return CampusHostTypedReadOutcome(
                status = CampusHostStatusCode.UNAVAILABLE,
                code = "READ_ONLY_POST_AUTH_REPLAY_NOT_APPROVED",
                operationId = operationId,
            )
        }
        val binding = composition.resolveBindingForPlatform(engineBindingId, bindingLeaseId)
            ?: return CampusHostTypedReadOutcome(
                status = CampusHostStatusCode.LEASE_REJECTED,
                code = "BINDING_NOT_CURRENT",
                operationId = operationId,
            )
        return when (val result = composition.executeRead(binding, operationId)) {
            is CampusTypedHostResult.Success -> result.value.toHostOutcome(operationId)
            is CampusTypedHostResult.Unavailable -> CampusHostTypedReadOutcome(
                status = CampusHostStatusCode.UNAVAILABLE,
                code = result.reason,
                operationId = operationId,
            )
            is CampusTypedHostResult.InvalidOperation -> CampusHostTypedReadOutcome(
                status = CampusHostStatusCode.INVALID_OPERATION,
                code = result.reason,
                operationId = operationId,
            )
            is CampusTypedHostResult.Failed -> CampusHostTypedReadOutcome(
                status = result.reason.toHostStatus(),
                code = result.reason.name,
                operationId = operationId,
            )
            is CampusTypedHostResult.Unknown -> CampusHostTypedReadOutcome(
                status = CampusHostStatusCode.UNAVAILABLE,
                code = "UNEXPECTED_WRITE_UNKNOWN",
                operationId = operationId,
            )
        }
    }

    override suspend fun acquireWebViewLease(
        engineBindingId: String,
        bindingLeaseId: String,
        service: CampusHostWebViewService,
    ): CampusHostWebViewLeaseOutcome {
        if (!isEnabled) {
            return CampusHostWebViewLeaseOutcome(
                status = CampusHostStatusCode.DISABLED,
                code = "CAMPUS_SESSION_DISABLED",
                service = service,
            )
        }
        val alreadyDetached = handleMutex.withLock { engineBindingId in detachedEngines }
        if (alreadyDetached) {
            return CampusHostWebViewLeaseOutcome(
                status = CampusHostStatusCode.ENGINE_DETACHED,
                code = "ENGINE_DETACHED",
                service = service,
            )
        }
        val serviceId = service.toServiceId()
        val opened = webViewController.openSessionByBindingId(
            engineBindingId = engineBindingId,
            bindingLeaseId = bindingLeaseId,
            request = CampusWebViewLeaseRequest(
                serviceId = serviceId,
                engineBindingId = engineBindingId,
            ),
        )
        val handle = opened.handle
        if (!opened.ok || handle == null) {
            return CampusHostWebViewLeaseOutcome(
                status = opened.status.toHostStatus(),
                code = opened.detailCode,
                service = service,
            )
        }
        var registeredToken: String? = null
        return try {
            onAfterOpenBeforeRegisterForTest?.invoke()
            withContext(NonCancellable) {
                val active = composition.isWebViewLeaseActive(handle) && webViewController.isSessionActive(handle)
                var rejectedStatus: CampusHostStatusCode? = null
                var rejectedCode: String? = null
                val token = handleMutex.withLock {
                    when {
                        engineBindingId in detachedEngines -> {
                            rejectedStatus = CampusHostStatusCode.ENGINE_DETACHED
                            rejectedCode = "ENGINE_DETACHED"
                            null
                        }
                        !active -> {
                            rejectedStatus = CampusHostStatusCode.LEASE_REJECTED
                            rejectedCode = "LEASE_REVOKED"
                            null
                        }
                        else -> {
                            handleSeq += 1L
                            val issued = "wv-handle-$handleSeq"
                            webViewHandles[issued] = IssuedHandle(
                                engineBindingId = engineBindingId,
                                service = service,
                                handle = handle,
                            )
                            issued
                        }
                    }
                }
                if (token == null) {
                    rollbackUnregisteredHandle(engineBindingId, service, handle, "detached_or_inactive_before_register")
                    CampusHostWebViewLeaseOutcome(
                        status = rejectedStatus ?: CampusHostStatusCode.LEASE_REJECTED,
                        code = rejectedCode ?: "LEASE_REVOKED",
                        service = service,
                    )
                } else {
                    registeredToken = token
                    CampusHostWebViewLeaseOutcome(
                        status = CampusHostStatusCode.OK,
                        leaseHandle = token,
                        service = service,
                    )
                }
            }
        } catch (cancelled: CancellationException) {
            withContext(NonCancellable) {
                if (registeredToken == null) {
                    rollbackUnregisteredHandle(engineBindingId, service, handle, "acquire_cancelled_before_register")
                }
            }
            throw cancelled
        } catch (_: Exception) {
            withContext(NonCancellable) {
                if (registeredToken == null) {
                    rollbackUnregisteredHandle(engineBindingId, service, handle, "acquire_failed_before_register")
                }
            }
            CampusHostWebViewLeaseOutcome(
                status = CampusHostStatusCode.FAILED,
                code = "HOST_ERROR",
                service = service,
            )
        }
    }

    override suspend fun revokeWebViewLease(
        engineBindingId: String,
        leaseHandle: String,
        service: CampusHostWebViewService,
    ): CampusHostWebViewLeaseOutcome {
        if (!isEnabled) {
            return CampusHostWebViewLeaseOutcome(
                status = CampusHostStatusCode.DISABLED,
                code = "CAMPUS_SESSION_DISABLED",
                service = service,
            )
        }
        val issued = handleMutex.withLock {
            val active = webViewHandles[leaseHandle]
            val candidate = if (active != null) {
                if (active.engineBindingId != engineBindingId || active.service != service) {
                    return@withLock null
                }
                webViewHandles.remove(leaseHandle)
                unverifiedHandles[leaseHandle] = active
                active
            } else {
                val pending = unverifiedHandles[leaseHandle] ?: return@withLock null
                if (pending.engineBindingId != engineBindingId || pending.service != service) {
                    return@withLock null
                }
                pending
            }
            candidate
        } ?: return CampusHostWebViewLeaseOutcome(
            status = CampusHostStatusCode.LEASE_REJECTED,
            code = "HANDLE_NOT_ACTIVE",
            service = service,
        )
        val result = webViewController.revokeSession(
            handle = issued.handle,
            reason = "host_revoked",
            drainTimeoutMs = detachDrainTimeoutMs,
        )
        if (result.cleanupVerified) {
            handleMutex.withLock {
                unverifiedHandles.remove(leaseHandle)
            }
        }
        return CampusHostWebViewLeaseOutcome(
            status = result.status.toHostStatus(),
            code = if (result.cleanupVerified) "REVOKED" else result.status.code,
            service = service,
        )
    }

    override suspend fun detachEngine(engineBindingId: String): Boolean {
        val victims = handleMutex.withLock {
            detachedEngines += engineBindingId
            val activeMatched = webViewHandles.entries.filter { it.value.engineBindingId == engineBindingId }
            for (entry in activeMatched) {
                webViewHandles.remove(entry.key)
                unverifiedHandles[entry.key] = entry.value
            }
            unverifiedHandles.entries
                .filter { it.value.engineBindingId == engineBindingId }
                .map { it.key to it.value }
        }
        var allHandlesClean = true
        for ((token, issued) in victims) {
            val result = try {
                webViewController.revokeSession(
                    handle = issued.handle,
                    reason = "engine_detached",
                    drainTimeoutMs = detachDrainTimeoutMs,
                )
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                CampusWebViewTeardownResult(
                    revoked = true,
                    cleanupVerified = false,
                    status = CampusWebViewPlatformStatus.CLEANUP_UNVERIFIED,
                )
            }
            if (result.cleanupVerified) {
                handleMutex.withLock {
                    unverifiedHandles.remove(token)
                }
            } else {
                allHandlesClean = false
            }
        }
        val detachResult = composition.detachEngine(engineBindingId, drainTimeoutMs = detachDrainTimeoutMs)
        val remainingUnverified = handleMutex.withLock {
            unverifiedHandles.values.count { it.engineBindingId == engineBindingId }
        }
        return allHandlesClean && detachResult.drained && remainingUnverified == 0
    }

    private suspend fun rollbackUnregisteredHandle(
        engineBindingId: String,
        service: CampusHostWebViewService,
        handle: CampusWebViewLeaseHandle,
        reason: String,
    ) {
        val result = try {
            webViewController.revokeSession(
                handle = handle,
                reason = reason,
                drainTimeoutMs = detachDrainTimeoutMs,
            )
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            CampusWebViewTeardownResult(
                revoked = true,
                cleanupVerified = false,
                status = CampusWebViewPlatformStatus.CLEANUP_UNVERIFIED,
            )
        }
        if (!result.cleanupVerified) {
            handleMutex.withLock {
                handleSeq += 1L
                unverifiedHandles["unregistered-$handleSeq"] = IssuedHandle(
                    engineBindingId = engineBindingId,
                    service = service,
                    handle = handle,
                )
            }
        }
    }

    internal suspend fun activeHandleCountForTest(): Int =
        handleMutex.withLock { webViewHandles.size }

    internal suspend fun unverifiedHandleCountForTest(): Int =
        handleMutex.withLock { unverifiedHandles.size }

    private fun CampusTypedHostDto.toHostOutcome(operationId: String): CampusHostTypedReadOutcome =
        when (this) {
            is CampusPortalUserDto -> CampusHostTypedReadOutcome(
                status = CampusHostStatusCode.OK,
                operationId = operationId,
                payloadKind = CampusHostReadPayloadKind.PORTAL_USER,
                displayName = displayName,
            )
            is CampusCourseProfileDto -> CampusHostTypedReadOutcome(
                status = CampusHostStatusCode.OK,
                operationId = operationId,
                payloadKind = CampusHostReadPayloadKind.COURSE_PROFILE,
                displayName = displayName,
            )
            is CampusGraduateScheduleDto -> CampusHostTypedReadOutcome(
                status = CampusHostStatusCode.OK,
                operationId = operationId,
                payloadKind = CampusHostReadPayloadKind.GRADUATE_SCHEDULE,
                term = term,
                itemCount = courseCount,
            )
            is CampusGraduateExamsDto -> CampusHostTypedReadOutcome(
                status = CampusHostStatusCode.OK,
                operationId = operationId,
                payloadKind = CampusHostReadPayloadKind.GRADUATE_EXAMS,
                term = term,
                itemCount = examCount,
            )
            is CampusGraduateGradesDto -> CampusHostTypedReadOutcome(
                status = CampusHostStatusCode.OK,
                operationId = operationId,
                payloadKind = CampusHostReadPayloadKind.GRADUATE_GRADES,
                term = term,
                itemCount = gradeCount,
            )
            is CampusRoomisSchedulesDto -> CampusHostTypedReadOutcome(
                status = CampusHostStatusCode.OK,
                operationId = operationId,
                payloadKind = CampusHostReadPayloadKind.ROOMIS_SCHEDULES,
                itemCount = scheduleCount,
            )
        }

    private fun SessionRequestFailureReason.toHostStatus(): CampusHostStatusCode =
        when (this) {
            SessionRequestFailureReason.PRIVACY_BLOCKED -> CampusHostStatusCode.PRIVACY_BLOCKED
            SessionRequestFailureReason.AUTHENTICATION_REQUIRED -> CampusHostStatusCode.AUTH_REQUIRED
            SessionRequestFailureReason.GUARD_NOT_CURRENT,
            SessionRequestFailureReason.WAITER_NOT_LIVE,
            -> CampusHostStatusCode.LEASE_REJECTED
            SessionRequestFailureReason.OPERATION_SCOPE_MISMATCH,
            SessionRequestFailureReason.NETWORK_REJECTED,
            SessionRequestFailureReason.REDIRECT_REJECTED,
            -> CampusHostStatusCode.INVALID_OPERATION
            else -> CampusHostStatusCode.FAILED
        }

    private fun CampusWebViewPlatformStatus.toHostStatus(): CampusHostStatusCode =
        when (this) {
            CampusWebViewPlatformStatus.OK -> CampusHostStatusCode.OK
            CampusWebViewPlatformStatus.ISOLATION_UNVERIFIED,
            CampusWebViewPlatformStatus.PLATFORM_UNAVAILABLE,
            -> CampusHostStatusCode.ISOLATION_UNVERIFIED
            CampusWebViewPlatformStatus.CLEANUP_UNVERIFIED,
            CampusWebViewPlatformStatus.CLEANUP_IN_PROGRESS,
            -> CampusHostStatusCode.CLEANUP_UNVERIFIED
            CampusWebViewPlatformStatus.NAMESPACE_BUSY -> CampusHostStatusCode.INVALID_REQUEST
            CampusWebViewPlatformStatus.LEASE_REJECTED,
            CampusWebViewPlatformStatus.LEASE_REVOKED,
            CampusWebViewPlatformStatus.REVOKED_DURING_INJECTION,
            -> CampusHostStatusCode.LEASE_REJECTED
            CampusWebViewPlatformStatus.LEASE_UNAVAILABLE -> CampusHostStatusCode.UNAVAILABLE
            CampusWebViewPlatformStatus.HOST_CLOSED -> CampusHostStatusCode.ENGINE_DETACHED
            else -> CampusHostStatusCode.FAILED
        }

    private fun CampusHostWebViewService.toServiceId(): CampusServiceId =
        when (this) {
            CampusHostWebViewService.TRONCLASS_MOBILE -> CampusServices.tronclassMobile
            CampusHostWebViewService.SPORTS_PORTAL -> CampusServices.sportsPortal
            CampusHostWebViewService.SERVICE_HALL -> CampusServices.serviceHall
        }

    private data class IssuedHandle(
        val engineBindingId: String,
        val service: CampusHostWebViewService,
        val handle: CampusWebViewLeaseHandle,
    )
}
