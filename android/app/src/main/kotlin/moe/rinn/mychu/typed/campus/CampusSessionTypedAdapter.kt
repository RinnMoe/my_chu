package moe.rinn.mychu.typed.campus

import io.flutter.plugin.common.BinaryMessenger
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import moe.rinn.mychu.HostEngineLifecycle
import moe.rinn.mychu.PendingReplyRegistry
import moe.rinn.mychu.shared.campus.s3.CampusHostAvailabilitySummary
import moe.rinn.mychu.shared.campus.s3.CampusHostReadPayloadKind
import moe.rinn.mychu.shared.campus.s3.CampusHostStatusCode
import moe.rinn.mychu.shared.campus.s3.CampusHostTypedReadOutcome
import moe.rinn.mychu.shared.campus.s3.CampusHostWebViewLeaseOutcome
import moe.rinn.mychu.shared.campus.s3.CampusHostWebViewService
import moe.rinn.mychu.shared.campus.s3.CampusSessionHostGate
import moe.rinn.mychu.shared.campus.s3.CampusSessionTypedHostPort

/**
 * Debug/test-only registration helper. Never called by MainActivity,
 * AppContainer, or SharedAppContainer in RIN-33 S3 Batch 3.
 */
object CampusSessionTypedRegistration {
    internal fun registerForDebugOrTestOnly(
        messenger: BinaryMessenger,
        port: CampusSessionTypedHostPort,
        lifecycle: HostEngineLifecycle,
        binding: HostEngineLifecycle.Binding,
        replies: PendingReplyRegistry,
        workerScope: CoroutineScope,
        revocationScope: CoroutineScope,
        engineBindingId: String,
        enabled: Boolean = CampusSessionHostGate.DEFAULT_ENABLED,
        buildType: String,
        ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    ): () -> Unit {
        if (!CampusSessionHostGate.isRegistrationAllowed(enabled, buildType) || !port.isEnabled) {
            return {}
        }
        val adapter = CampusSessionTypedAdapter(
            port = port,
            lifecycle = lifecycle,
            binding = binding,
            replies = replies,
            workerScope = workerScope,
            revocationScope = revocationScope,
            engineBindingId = engineBindingId,
            ioDispatcher = ioDispatcher,
        )
        CampusSessionHostApi.setUp(messenger, adapter)
        return {
            adapter.close()
            CampusSessionHostApi.setUp(messenger, null)
        }
    }
}

/**
 * Engine-bound, sanitized Pigeon adapter for the isolated RIN-33 CampusSession
 * host port. Never leaks raw exceptions, URLs, headers, Cookies, Tokens, or
 * JS execution to Dart.
 */
internal class CampusSessionTypedAdapter(
    private val port: CampusSessionTypedHostPort,
    private val lifecycle: HostEngineLifecycle,
    private val binding: HostEngineLifecycle.Binding,
    private val replies: PendingReplyRegistry,
    private val workerScope: CoroutineScope,
    private val revocationScope: CoroutineScope,
    private val engineBindingId: String,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) : CampusSessionHostApi {
    private class RequestEntry(
        val job: Job,
        val complete: (Throwable?) -> Unit,
        val onCancelled: () -> Unit,
        @Volatile var cancelled: Boolean = false,
    )

    private val lock = Any()
    private val requests = mutableMapOf<Long, RequestEntry>()
    private val allInFlightJobs = mutableSetOf<Job>()
    private val unverifiedRollbackHandles = mutableMapOf<String, CampusHostWebViewService>()
    private var detachJob: Job? = null
    private var detachVerified = false
    private var closed = false
    internal var onAfterAcquireBeforeReplyForTest: (suspend (Long) -> Unit)? = null

    private fun isCurrent(): Boolean = synchronized(lock) {
        !closed && lifecycle.isCurrent(binding)
    }

    override fun getGateStatus(): CampusAvailabilitySummaryDto {
        val summary: CampusHostAvailabilitySummary = try {
            port.availabilitySummary()
        } catch (_: Throwable) {
            return CampusAvailabilitySummaryDto(
                enabled = false,
                totalServices = 0L,
                typedServiceCount = 0L,
                webViewServiceCount = 0L,
                rootOnlyServiceCount = 0L,
                unavailableServiceCount = 0L,
            )
        }
        return CampusAvailabilitySummaryDto(
            enabled = port.isEnabled && summary.enabled && isCurrent(),
            totalServices = summary.totalServices.toLong(),
            typedServiceCount = summary.typedServiceCount.toLong(),
            webViewServiceCount = summary.webViewServiceCount.toLong(),
            rootOnlyServiceCount = summary.rootOnlyServiceCount.toLong(),
            unavailableServiceCount = summary.unavailableServiceCount.toLong(),
        )
    }

    override fun executeTypedRead(
        requestId: Long,
        protocolVersion: Long,
        bindingLeaseId: String,
        operationId: String,
        callback: (Result<CampusTypedReadResultDto>) -> Unit,
    ) {
        val rejection = validateReadEnvelope(requestId, protocolVersion, bindingLeaseId, operationId)
        if (rejection != null) {
            callback(Result.success(rejection))
            return
        }
        submitRead(
            requestId = requestId,
            operationId = operationId,
            callback = callback,
            cancelledDto = { readDto(CampusSessionStatusDto.CANCELLED, "CANCELLED", operationId) },
            detachedDto = { readDto(CampusSessionStatusDto.ENGINE_DETACHED, "ENGINE_DETACHED", operationId) },
            failedDto = { readDto(CampusSessionStatusDto.FAILED, "HOST_ERROR", operationId) },
        ) {
            port.executeTypedRead(engineBindingId, bindingLeaseId, operationId).toDto()
        }
    }

    override fun executeTypedWrite(
        requestId: Long,
        protocolVersion: Long,
        bindingLeaseId: String,
        operationId: String,
        callback: (Result<CampusTypedReadResultDto>) -> Unit,
    ) {
        val rejection = validateReadEnvelope(requestId, protocolVersion, bindingLeaseId, operationId)
        if (rejection != null) {
            callback(Result.success(rejection))
            return
        }
        callback(
            Result.success(
                readDto(
                    status = CampusSessionStatusDto.INVALID_OPERATION,
                    code = "UNREGISTERED_WRITE",
                    operationId = operationId,
                ),
            ),
        )
    }

    override fun acquireWebViewLease(
        requestId: Long,
        protocolVersion: Long,
        bindingLeaseId: String,
        service: CampusWebViewServiceDto,
        callback: (Result<CampusWebViewLeaseDto>) -> Unit,
    ) {
        val rejection = validateLeaseEnvelope(requestId, protocolVersion, bindingLeaseId, service)
        if (rejection != null) {
            callback(Result.success(rejection))
            return
        }
        submitAcquireWebViewLease(
            requestId = requestId,
            bindingLeaseId = bindingLeaseId,
            service = service,
            callback = callback,
        )
    }

    override fun revokeWebViewLease(
        requestId: Long,
        protocolVersion: Long,
        leaseHandle: String,
        service: CampusWebViewServiceDto,
        callback: (Result<CampusWebViewLeaseDto>) -> Unit,
    ) {
        val rejection = validateLeaseEnvelope(requestId, protocolVersion, leaseHandle, service)
        if (rejection != null) {
            callback(Result.success(rejection))
            return
        }
        submitRead(
            requestId = requestId,
            operationId = service.name,
            callback = callback,
            cancelledDto = { leaseDto(CampusSessionStatusDto.CANCELLED, "CANCELLED", service) },
            detachedDto = { leaseDto(CampusSessionStatusDto.ENGINE_DETACHED, "ENGINE_DETACHED", service) },
            failedDto = { leaseDto(CampusSessionStatusDto.FAILED, "HOST_ERROR", service) },
        ) {
            port.revokeWebViewLease(engineBindingId, leaseHandle, service.toHost()).toDto()
        }
    }

    override fun cancelRequest(requestId: Long) {
        val entry = synchronized(lock) { requests.remove(requestId) } ?: return
        entry.cancelled = true
        entry.onCancelled()
        entry.complete(CANCELLED_SIGNAL)
        entry.job.cancel()
    }

    fun close() {
        val pending: List<RequestEntry>
        val inFlight: List<Job>
        synchronized(lock) {
            if (closed) return
            closed = true
            pending = requests.values.toList()
            requests.clear()
            inFlight = allInFlightJobs.toList()
        }
        for (entry in pending) {
            entry.cancelled = true
            entry.complete(DETACHED_SIGNAL)
            entry.job.cancel()
        }
        val cleanup = revocationScope.launch {
            withContext(NonCancellable) {
                for (job in inFlight) {
                    try {
                        job.join()
                    } catch (_: Throwable) {
                        // Proceed to retry unverified rollbacks and detach engine.
                    }
                }
                val rollbacksClean = retryUnverifiedRollbacks()
                val hostDrained = try {
                    port.detachEngine(engineBindingId)
                } catch (_: Throwable) {
                    false
                }
                synchronized(lock) {
                    detachVerified = rollbacksClean && hostDrained && unverifiedRollbackHandles.isEmpty()
                }
            }
        }
        synchronized(lock) {
            detachJob = cleanup
        }
    }

    internal suspend fun awaitCloseDrained(timeoutMs: Long = 5_000L): Boolean {
        val (detach, inFlight, isClosed) = synchronized(lock) {
            Triple(detachJob, allInFlightJobs.toList(), closed)
        }
        if (!isClosed) return false
        val joined = withContext(NonCancellable) {
            withTimeoutOrNull(timeoutMs) {
                inFlight.forEach { it.join() }
                detach?.join()
                true
            } ?: false
        }
        if (!joined) return false
        val alreadyVerified = synchronized(lock) {
            detachVerified && unverifiedRollbackHandles.isEmpty()
        }
        if (alreadyVerified) return true
        val recheck = withContext(NonCancellable) {
            withTimeoutOrNull(timeoutMs) {
                val rollbacksClean = retryUnverifiedRollbacks()
                val hostDrained = try {
                    port.detachEngine(engineBindingId)
                } catch (_: Throwable) {
                    false
                }
                rollbacksClean && hostDrained
            } ?: false
        }
        return synchronized(lock) {
            val verified = recheck && unverifiedRollbackHandles.isEmpty()
            detachVerified = verified
            verified
        }
    }

    internal fun unverifiedRollbackCountForTest(): Int =
        synchronized(lock) { unverifiedRollbackHandles.size }

    private suspend fun retryUnverifiedRollbacks(): Boolean {
        val pending = synchronized(lock) {
            unverifiedRollbackHandles.entries.map { it.key to it.value }
        }
        var allClean = true
        for ((handle, service) in pending) {
            val ok = try {
                port.revokeWebViewLease(engineBindingId, handle, service).status == CampusHostStatusCode.OK
            } catch (_: Throwable) {
                false
            }
            if (ok) {
                synchronized(lock) {
                    unverifiedRollbackHandles.remove(handle)
                }
            } else {
                allClean = false
            }
        }
        return allClean
    }

    private fun validateReadEnvelope(
        requestId: Long,
        protocolVersion: Long,
        bindingLeaseId: String,
        operationId: String,
    ): CampusTypedReadResultDto? {
        if (!port.isEnabled) {
            return readDto(CampusSessionStatusDto.DISABLED, "CAMPUS_SESSION_DISABLED", operationId)
        }
        if (!isCurrent()) {
            return readDto(CampusSessionStatusDto.ENGINE_DETACHED, "ENGINE_DETACHED", operationId)
        }
        if (protocolVersion != CampusSessionHostGate.PROTOCOL_VERSION) {
            return readDto(CampusSessionStatusDto.PROTOCOL_MISMATCH, "PROTOCOL_MISMATCH", operationId)
        }
        if (requestId <= 0L || bindingLeaseId.isBlank() || operationId.isBlank()) {
            return readDto(CampusSessionStatusDto.INVALID_REQUEST, "INVALID_REQUEST", operationId)
        }
        if (synchronized(lock) { requests.containsKey(requestId) || requests.size >= MAX_PENDING }) {
            return readDto(CampusSessionStatusDto.INVALID_REQUEST, "REQUEST_REJECTED", operationId)
        }
        return null
    }

    private fun validateLeaseEnvelope(
        requestId: Long,
        protocolVersion: Long,
        handleOrLeaseId: String,
        service: CampusWebViewServiceDto,
    ): CampusWebViewLeaseDto? {
        if (!port.isEnabled) {
            return leaseDto(CampusSessionStatusDto.DISABLED, "CAMPUS_SESSION_DISABLED", service)
        }
        if (!isCurrent()) {
            return leaseDto(CampusSessionStatusDto.ENGINE_DETACHED, "ENGINE_DETACHED", service)
        }
        if (protocolVersion != CampusSessionHostGate.PROTOCOL_VERSION) {
            return leaseDto(CampusSessionStatusDto.PROTOCOL_MISMATCH, "PROTOCOL_MISMATCH", service)
        }
        if (requestId <= 0L || handleOrLeaseId.isBlank()) {
            return leaseDto(CampusSessionStatusDto.INVALID_REQUEST, "INVALID_REQUEST", service)
        }
        if (synchronized(lock) { requests.containsKey(requestId) || requests.size >= MAX_PENDING }) {
            return leaseDto(CampusSessionStatusDto.INVALID_REQUEST, "REQUEST_REJECTED", service)
        }
        return null
    }

    private fun submitAcquireWebViewLease(
        requestId: Long,
        bindingLeaseId: String,
        service: CampusWebViewServiceDto,
        callback: (Result<CampusWebViewLeaseDto>) -> Unit,
    ) {
        var deliveredDto: CampusWebViewLeaseDto? = null
        var deliveredToCaller = false
        val complete = replies.register { signal ->
            when {
                signal === CANCELLED_SIGNAL ->
                    callback(Result.success(leaseDto(CampusSessionStatusDto.CANCELLED, "CANCELLED", service)))
                signal === DETACHED_SIGNAL ->
                    callback(Result.success(leaseDto(CampusSessionStatusDto.ENGINE_DETACHED, "ENGINE_DETACHED", service)))
                signal != null ->
                    callback(Result.success(leaseDto(CampusSessionStatusDto.FAILED, "HOST_ERROR", service)))
                else -> {
                    val dto = deliveredDto ?: leaseDto(CampusSessionStatusDto.FAILED, "HOST_ERROR", service)
                    deliveredToCaller = true
                    callback(Result.success(dto))
                }
            }
        }
        lateinit var entry: RequestEntry
        val job = workerScope.launch(ioDispatcher, start = CoroutineStart.LAZY) {
            var acquiredHandle: String? = null
            var ownershipTransferred = false
            try {
                val outcome = port.acquireWebViewLease(engineBindingId, bindingLeaseId, service.toHost())
                if (outcome.status == CampusHostStatusCode.OK && outcome.leaseHandle != null) {
                    acquiredHandle = outcome.leaseHandle
                }
                onAfterAcquireBeforeReplyForTest?.invoke(requestId)
                val dto = outcome.toDto()
                val shouldDeliver = synchronized(lock) {
                    val valid = !closed &&
                        lifecycle.isCurrent(binding) &&
                        !entry.cancelled &&
                        requests[requestId] === entry
                    if (valid) {
                        requests.remove(requestId)
                    }
                    valid
                }
                if (shouldDeliver) {
                    deliveredDto = dto
                    complete(null)
                    ownershipTransferred = deliveredToCaller
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Throwable) {
                val shouldDeliver = synchronized(lock) {
                    val valid = !closed &&
                        lifecycle.isCurrent(binding) &&
                        !entry.cancelled &&
                        requests[requestId] === entry
                    if (valid) {
                        requests.remove(requestId)
                    }
                    valid
                }
                if (shouldDeliver) {
                    deliveredDto = leaseDto(CampusSessionStatusDto.FAILED, "HOST_ERROR", service)
                    complete(null)
                }
            } finally {
                val handleToRollback = if (acquiredHandle != null && !ownershipTransferred) acquiredHandle else null
                val currentJob = kotlin.coroutines.coroutineContext[Job]
                withContext(NonCancellable) {
                    if (handleToRollback != null) {
                        synchronized(lock) {
                            unverifiedRollbackHandles[handleToRollback] = service.toHost()
                        }
                        val rollbackClean = try {
                            port.revokeWebViewLease(
                                engineBindingId,
                                handleToRollback,
                                service.toHost(),
                            ).status == CampusHostStatusCode.OK
                        } catch (_: Throwable) {
                            false
                        }
                        if (rollbackClean) {
                            synchronized(lock) {
                                unverifiedRollbackHandles.remove(handleToRollback)
                            }
                        }
                    }
                    synchronized(lock) {
                        if (requests[requestId] === entry) {
                            requests.remove(requestId)
                        }
                        if (currentJob != null) {
                            allInFlightJobs.remove(currentJob)
                        }
                    }
                }
            }
        }
        entry = RequestEntry(
            job = job,
            complete = complete,
            onCancelled = { entry.cancelled = true },
        )
        synchronized(lock) {
            if (closed || !lifecycle.isCurrent(binding)) {
                complete(DETACHED_SIGNAL)
                job.cancel()
                return
            }
            if (requests.containsKey(requestId) || requests.size >= MAX_PENDING) {
                complete(null)
                job.cancel()
                return
            }
            requests[requestId] = entry
            allInFlightJobs += job
        }
        job.start()
    }

    private fun <T> submitRead(
        requestId: Long,
        @Suppress("UNUSED_PARAMETER") operationId: String,
        callback: (Result<T>) -> Unit,
        cancelledDto: () -> T,
        detachedDto: () -> T,
        failedDto: () -> T,
        block: suspend () -> T,
    ) {
        var outcome: T? = null
        var cancelledLocally = false
        val complete = replies.register { signal ->
            when {
                signal === CANCELLED_SIGNAL -> callback(Result.success(cancelledDto()))
                signal === DETACHED_SIGNAL -> callback(Result.success(detachedDto()))
                signal != null -> callback(Result.success(failedDto()))
                isCurrent() -> callback(Result.success(outcome ?: failedDto()))
            }
        }
        lateinit var entry: RequestEntry
        val job = workerScope.launch(start = CoroutineStart.LAZY) {
            try {
                outcome = withContext(ioDispatcher) { block() }
                if (!cancelledLocally) {
                    complete(null)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Throwable) {
                outcome = failedDto()
                if (!cancelledLocally) {
                    complete(null)
                }
            } finally {
                synchronized(lock) {
                    if (requests[requestId] === entry) {
                        requests.remove(requestId)
                    }
                }
            }
        }
        entry = RequestEntry(
            job = job,
            complete = complete,
            onCancelled = { cancelledLocally = true },
        )
        synchronized(lock) {
            if (closed || !lifecycle.isCurrent(binding)) {
                complete(DETACHED_SIGNAL)
                job.cancel()
                return
            }
            if (requests.containsKey(requestId) || requests.size >= MAX_PENDING) {
                complete(null)
                job.cancel()
                return
            }
            requests[requestId] = entry
        }
        job.start()
    }

    private fun readDto(
        status: CampusSessionStatusDto,
        code: String?,
        operationId: String,
        payloadKind: CampusReadPayloadKindDto = CampusReadPayloadKindDto.NONE,
        displayName: String? = null,
        term: String? = null,
        itemCount: Long? = null,
    ) = CampusTypedReadResultDto(
        status = status,
        code = code,
        operationId = operationId,
        payloadKind = payloadKind,
        displayName = displayName,
        term = term,
        itemCount = itemCount,
    )

    private fun leaseDto(
        status: CampusSessionStatusDto,
        code: String?,
        service: CampusWebViewServiceDto,
        leaseHandle: String? = null,
    ) = CampusWebViewLeaseDto(
        status = status,
        code = code,
        leaseHandle = leaseHandle,
        service = service,
    )

    private fun CampusHostTypedReadOutcome.toDto() = readDto(
        status = status.toPigeon(),
        code = code,
        operationId = operationId,
        payloadKind = payloadKind.toPigeon(),
        displayName = displayName,
        term = term,
        itemCount = itemCount?.toLong(),
    )

    private fun CampusHostWebViewLeaseOutcome.toDto() = leaseDto(
        status = status.toPigeon(),
        code = code,
        service = service.toPigeon(),
        leaseHandle = leaseHandle,
    )

    private fun CampusHostStatusCode.toPigeon(): CampusSessionStatusDto =
        when (this) {
            CampusHostStatusCode.OK -> CampusSessionStatusDto.OK
            CampusHostStatusCode.DISABLED -> CampusSessionStatusDto.DISABLED
            CampusHostStatusCode.ENGINE_DETACHED -> CampusSessionStatusDto.ENGINE_DETACHED
            CampusHostStatusCode.PROTOCOL_MISMATCH -> CampusSessionStatusDto.PROTOCOL_MISMATCH
            CampusHostStatusCode.INVALID_REQUEST -> CampusSessionStatusDto.INVALID_REQUEST
            CampusHostStatusCode.INVALID_OPERATION -> CampusSessionStatusDto.INVALID_OPERATION
            CampusHostStatusCode.UNAVAILABLE -> CampusSessionStatusDto.UNAVAILABLE
            CampusHostStatusCode.AUTH_REQUIRED -> CampusSessionStatusDto.AUTH_REQUIRED
            CampusHostStatusCode.PRIVACY_BLOCKED -> CampusSessionStatusDto.PRIVACY_BLOCKED
            CampusHostStatusCode.LEASE_REJECTED -> CampusSessionStatusDto.LEASE_REJECTED
            CampusHostStatusCode.ISOLATION_UNVERIFIED -> CampusSessionStatusDto.ISOLATION_UNVERIFIED
            CampusHostStatusCode.CLEANUP_UNVERIFIED -> CampusSessionStatusDto.CLEANUP_UNVERIFIED
            CampusHostStatusCode.CANCELLED -> CampusSessionStatusDto.CANCELLED
            CampusHostStatusCode.FAILED -> CampusSessionStatusDto.FAILED
        }

    private fun CampusHostReadPayloadKind.toPigeon(): CampusReadPayloadKindDto =
        when (this) {
            CampusHostReadPayloadKind.NONE -> CampusReadPayloadKindDto.NONE
            CampusHostReadPayloadKind.PORTAL_USER -> CampusReadPayloadKindDto.PORTAL_USER
            CampusHostReadPayloadKind.COURSE_PROFILE -> CampusReadPayloadKindDto.COURSE_PROFILE
            CampusHostReadPayloadKind.GRADUATE_SCHEDULE -> CampusReadPayloadKindDto.GRADUATE_SCHEDULE
            CampusHostReadPayloadKind.GRADUATE_EXAMS -> CampusReadPayloadKindDto.GRADUATE_EXAMS
            CampusHostReadPayloadKind.GRADUATE_GRADES -> CampusReadPayloadKindDto.GRADUATE_GRADES
            CampusHostReadPayloadKind.ROOMIS_SCHEDULES -> CampusReadPayloadKindDto.ROOMIS_SCHEDULES
        }

    private fun CampusWebViewServiceDto.toHost(): CampusHostWebViewService =
        when (this) {
            CampusWebViewServiceDto.TRONCLASS_MOBILE -> CampusHostWebViewService.TRONCLASS_MOBILE
            CampusWebViewServiceDto.SPORTS_PORTAL -> CampusHostWebViewService.SPORTS_PORTAL
            CampusWebViewServiceDto.SERVICE_HALL -> CampusHostWebViewService.SERVICE_HALL
        }

    private fun CampusHostWebViewService.toPigeon(): CampusWebViewServiceDto =
        when (this) {
            CampusHostWebViewService.TRONCLASS_MOBILE -> CampusWebViewServiceDto.TRONCLASS_MOBILE
            CampusHostWebViewService.SPORTS_PORTAL -> CampusWebViewServiceDto.SPORTS_PORTAL
            CampusHostWebViewService.SERVICE_HALL -> CampusWebViewServiceDto.SERVICE_HALL
        }

    private companion object {
        const val MAX_PENDING = 16
        val CANCELLED_SIGNAL = RuntimeException("cancelled")
        val DETACHED_SIGNAL = RuntimeException("detached")
    }
}
