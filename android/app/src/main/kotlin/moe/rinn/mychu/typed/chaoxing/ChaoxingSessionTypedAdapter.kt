package moe.rinn.mychu.typed.chaoxing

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
import moe.rinn.mychu.HostEngineLifecycle
import moe.rinn.mychu.PendingReplyRegistry
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingBridgeReadKind
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingBridgeReadSummary
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingBridgeStatus
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingBridgeWebViewLeaseSummary
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingBridgeWebViewPage
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingIsolatedPlatformPort
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingSessionHostGate

/**
 * Debug/test-only registration helper. Never called by MainActivity,
 * AppContainer, or SharedAppContainer in RIN-104 C3.
 */
object ChaoxingSessionTypedRegistration {
    internal fun registerForDebugOrTestOnly(
        messenger: BinaryMessenger,
        port: ChaoxingIsolatedPlatformPort,
        lifecycle: HostEngineLifecycle,
        binding: HostEngineLifecycle.Binding,
        replies: PendingReplyRegistry,
        workerScope: CoroutineScope,
        revocationScope: CoroutineScope,
        engineBindingId: String,
        enabled: Boolean = ChaoxingSessionHostGate.DEFAULT_ENABLED,
        buildType: String,
        ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    ): () -> Unit {
        if (!ChaoxingSessionHostGate.isRegistrationAllowed(enabled, buildType) || !port.isEnabled) {
            return {}
        }
        val adapter = ChaoxingSessionTypedAdapter(
            port = port,
            lifecycle = lifecycle,
            binding = binding,
            replies = replies,
            workerScope = workerScope,
            revocationScope = revocationScope,
            engineBindingId = engineBindingId,
            ioDispatcher = ioDispatcher,
        )
        ChaoxingSessionHostApi.setUp(messenger, adapter)
        return {
            adapter.close()
            ChaoxingSessionHostApi.setUp(messenger, null)
        }
    }
}

/**
 * Engine-bound, sanitized Pigeon adapter for the isolated RIN-104 Chaoxing
 * platform port. Enforces a single envelope validation path, zero raw
 * exception/URL/Cookie/token leakage, and transparent CancellationException
 * propagation.
 */
internal class ChaoxingSessionTypedAdapter(
    private val port: ChaoxingIsolatedPlatformPort,
    private val lifecycle: HostEngineLifecycle,
    private val binding: HostEngineLifecycle.Binding,
    private val replies: PendingReplyRegistry,
    private val workerScope: CoroutineScope,
    private val revocationScope: CoroutineScope,
    private val engineBindingId: String,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) : ChaoxingSessionHostApi {
    private class PendingEntry(
        val job: Job,
        val complete: (ChaoxingSessionStatusDto) -> Unit,
    )

    private val lock = Any()
    private val pending = mutableMapOf<Long, PendingEntry>()
    private var closed = false

    private fun isCurrent(): Boolean = synchronized(lock) {
        !closed && lifecycle.isCurrent(binding)
    }

    override fun getGateStatus(): ChaoxingStatusSummaryDto {
        val summary = try {
            port.statusSummary()
        } catch (_: IllegalStateException) {
            throw FlutterError("HOST_ERROR", "status unavailable", null)
        }
        return ChaoxingStatusSummaryDto(
            enabled = port.isEnabled && summary.enabled && isCurrent(),
            privacyBlocked = summary.privacyBlocked,
            readOperationCount = summary.readOperationCount.toLong(),
            webViewPageCount = summary.webViewPageCount.toLong(),
        )
    }

    override fun executeTypedRead(
        requestId: Long,
        protocolVersion: Long,
        readKind: ChaoxingReadKindDto,
        argument: String?,
        callback: (Result<ChaoxingTypedReadSummaryDto>) -> Unit,
    ) {
        validateEnvelope(requestId, protocolVersion)?.let { (status, code) ->
            callback(Result.success(readDto(status, code, readKind)))
            return
        }
        submit(
            requestId = requestId,
            callback = callback,
            fallbackDto = { status, code -> readDto(status, code, readKind) },
        ) {
            port.executeTypedRead(engineBindingId, readKind.toHost(), argument).toDto()
        }
    }

    override fun executeTypedWrite(
        requestId: Long,
        protocolVersion: Long,
        readKind: ChaoxingReadKindDto,
        callback: (Result<ChaoxingTypedReadSummaryDto>) -> Unit,
    ) {
        validateEnvelope(requestId, protocolVersion)?.let { (status, code) ->
            callback(Result.success(readDto(status, code, readKind)))
            return
        }
        callback(
            Result.success(
                readDto(
                    status = ChaoxingSessionStatusDto.WRITE_FORBIDDEN,
                    code = "WRITE_FORBIDDEN_USE_WEBVIEW",
                    readKind = readKind,
                ),
            ),
        )
    }

    override fun acquireWebViewLease(
        requestId: Long,
        protocolVersion: Long,
        page: ChaoxingWebViewPageDto,
        noticeId: String?,
        callback: (Result<ChaoxingWebViewLeaseDto>) -> Unit,
    ) {
        validateEnvelope(requestId, protocolVersion)?.let { (status, code) ->
            callback(Result.success(leaseDto(status, code, page)))
            return
        }
        submit(
            requestId = requestId,
            callback = callback,
            fallbackDto = { status, code -> leaseDto(status, code, page) },
        ) {
            port.acquireWebViewLease(engineBindingId, page.toHost(), noticeId).toDto()
        }
    }

    override fun revokeWebViewLease(
        requestId: Long,
        protocolVersion: Long,
        leaseHandle: String,
        page: ChaoxingWebViewPageDto,
        callback: (Result<ChaoxingWebViewLeaseDto>) -> Unit,
    ) {
        validateEnvelope(requestId, protocolVersion)?.let { (status, code) ->
            callback(Result.success(leaseDto(status, code, page)))
            return
        }
        if (leaseHandle.isBlank()) {
            callback(Result.success(leaseDto(ChaoxingSessionStatusDto.INVALID_REQUEST, "INVALID_REQUEST", page)))
            return
        }
        submit(
            requestId = requestId,
            callback = callback,
            fallbackDto = { status, code -> leaseDto(status, code, page) },
        ) {
            port.revokeWebViewLease(engineBindingId, leaseHandle, page.toHost()).toDto()
        }
    }

    override fun cancelRequest(requestId: Long) {
        val entry = synchronized(lock) { pending.remove(requestId) } ?: return
        entry.complete(ChaoxingSessionStatusDto.FAILED)
        entry.job.cancel()
    }

    fun close() {
        val toCancel: List<PendingEntry>
        synchronized(lock) {
            if (closed) return
            closed = true
            toCancel = pending.values.toList()
            pending.clear()
        }
        for (entry in toCancel) {
            entry.complete(ChaoxingSessionStatusDto.ENGINE_DETACHED)
            entry.job.cancel()
        }
        revocationScope.launch {
            withContext(NonCancellable) {
                try {
                    port.detachEngine(engineBindingId)
                } catch (_: IllegalStateException) {
                    // Best-effort engine detach on teardown.
                }
            }
        }
    }

    private fun validateEnvelope(
        requestId: Long,
        protocolVersion: Long,
    ): Pair<ChaoxingSessionStatusDto, String>? {
        if (!port.isEnabled) {
            return ChaoxingSessionStatusDto.DISABLED to "CHAOXING_SESSION_DISABLED"
        }
        if (!isCurrent()) {
            return ChaoxingSessionStatusDto.ENGINE_DETACHED to "ENGINE_DETACHED"
        }
        if (protocolVersion != ChaoxingSessionHostGate.PROTOCOL_VERSION) {
            return ChaoxingSessionStatusDto.PROTOCOL_MISMATCH to "PROTOCOL_MISMATCH"
        }
        if (requestId <= 0L) {
            return ChaoxingSessionStatusDto.INVALID_REQUEST to "INVALID_REQUEST"
        }
        if (synchronized(lock) { pending.containsKey(requestId) || pending.size >= MAX_PENDING }) {
            return ChaoxingSessionStatusDto.INVALID_REQUEST to "REQUEST_REJECTED"
        }
        return null
    }

    private fun <T> submit(
        requestId: Long,
        callback: (Result<T>) -> Unit,
        fallbackDto: (ChaoxingSessionStatusDto, String) -> T,
        block: suspend () -> T,
    ) {
        var deliveredDto: T? = null
        val complete = replies.register { signal ->
            when {
                signal === DETACHED_SIGNAL ->
                    callback(Result.success(fallbackDto(ChaoxingSessionStatusDto.ENGINE_DETACHED, "ENGINE_DETACHED")))
                signal === CANCELLED_SIGNAL ->
                    callback(Result.success(fallbackDto(ChaoxingSessionStatusDto.FAILED, "CANCELLED")))
                signal != null ->
                    callback(Result.success(fallbackDto(ChaoxingSessionStatusDto.FAILED, "HOST_ERROR")))
                else -> {
                    val dto = deliveredDto ?: fallbackDto(ChaoxingSessionStatusDto.FAILED, "HOST_ERROR")
                    callback(Result.success(dto))
                }
            }
        }
        val completeFallback: (ChaoxingSessionStatusDto) -> Unit = { status ->
            complete(
                if (status == ChaoxingSessionStatusDto.ENGINE_DETACHED) DETACHED_SIGNAL else CANCELLED_SIGNAL,
            )
        }
        val job = workerScope.launch(ioDispatcher, start = CoroutineStart.LAZY) {
            try {
                val result = block()
                val removed = synchronized(lock) { pending.remove(requestId) != null }
                if (removed) {
                    deliveredDto = result
                    complete(null)
                }
            } catch (cancelled: CancellationException) {
                synchronized(lock) { pending.remove(requestId) }
                complete(CANCELLED_SIGNAL)
                throw cancelled
            } catch (_: IllegalArgumentException) {
                synchronized(lock) { pending.remove(requestId) }
                deliveredDto = fallbackDto(ChaoxingSessionStatusDto.INVALID_REQUEST, "INVALID_ARGUMENT")
                complete(null)
            } catch (_: IllegalStateException) {
                synchronized(lock) { pending.remove(requestId) }
                deliveredDto = fallbackDto(ChaoxingSessionStatusDto.FAILED, "HOST_ERROR")
                complete(null)
            }
        }
        synchronized(lock) {
            if (closed || !lifecycle.isCurrent(binding)) {
                complete(DETACHED_SIGNAL)
                job.cancel()
                return
            }
            pending[requestId] = PendingEntry(job, completeFallback)
        }
        job.start()
    }

    private fun readDto(
        status: ChaoxingSessionStatusDto,
        code: String?,
        readKind: ChaoxingReadKindDto,
    ): ChaoxingTypedReadSummaryDto = ChaoxingTypedReadSummaryDto(
        status = status,
        code = code,
        readKind = readKind,
        itemCount = null,
        hasNextPage = false,
    )

    private fun leaseDto(
        status: ChaoxingSessionStatusDto,
        code: String?,
        page: ChaoxingWebViewPageDto,
    ): ChaoxingWebViewLeaseDto = ChaoxingWebViewLeaseDto(
        status = status,
        code = code,
        leaseHandle = null,
        page = page,
    )

    private fun ChaoxingBridgeReadSummary.toDto(): ChaoxingTypedReadSummaryDto =
        ChaoxingTypedReadSummaryDto(
            status = status.toDto(),
            code = code,
            readKind = readKind.toDto(),
            itemCount = itemCount?.toLong(),
            hasNextPage = hasNextPage,
        )

    private fun ChaoxingBridgeWebViewLeaseSummary.toDto(): ChaoxingWebViewLeaseDto =
        ChaoxingWebViewLeaseDto(
            status = status.toDto(),
            code = code,
            leaseHandle = leaseHandle,
            page = page.toDto(),
        )

    private fun ChaoxingReadKindDto.toHost(): ChaoxingBridgeReadKind = when (this) {
        ChaoxingReadKindDto.COURSES -> ChaoxingBridgeReadKind.COURSES
        ChaoxingReadKindDto.ASSIGNMENTS -> ChaoxingBridgeReadKind.ASSIGNMENTS
        ChaoxingReadKindDto.EXAMS -> ChaoxingBridgeReadKind.EXAMS
        ChaoxingReadKindDto.NOTICES_PAGE -> ChaoxingBridgeReadKind.NOTICES_PAGE
        ChaoxingReadKindDto.NOTICE_DETAIL -> ChaoxingBridgeReadKind.NOTICE_DETAIL
        ChaoxingReadKindDto.LIBRARY_SEAT_SHORT -> ChaoxingBridgeReadKind.LIBRARY_SEAT_SHORT
        ChaoxingReadKindDto.LIBRARY_SEAT_LONG -> ChaoxingBridgeReadKind.LIBRARY_SEAT_LONG
    }

    private fun ChaoxingBridgeReadKind.toDto(): ChaoxingReadKindDto = when (this) {
        ChaoxingBridgeReadKind.COURSES -> ChaoxingReadKindDto.COURSES
        ChaoxingBridgeReadKind.ASSIGNMENTS -> ChaoxingReadKindDto.ASSIGNMENTS
        ChaoxingBridgeReadKind.EXAMS -> ChaoxingReadKindDto.EXAMS
        ChaoxingBridgeReadKind.NOTICES_PAGE -> ChaoxingReadKindDto.NOTICES_PAGE
        ChaoxingBridgeReadKind.NOTICE_DETAIL -> ChaoxingReadKindDto.NOTICE_DETAIL
        ChaoxingBridgeReadKind.LIBRARY_SEAT_SHORT -> ChaoxingReadKindDto.LIBRARY_SEAT_SHORT
        ChaoxingBridgeReadKind.LIBRARY_SEAT_LONG -> ChaoxingReadKindDto.LIBRARY_SEAT_LONG
    }

    private fun ChaoxingWebViewPageDto.toHost(): ChaoxingBridgeWebViewPage = when (this) {
        ChaoxingWebViewPageDto.LOGIN -> ChaoxingBridgeWebViewPage.LOGIN
        ChaoxingWebViewPageDto.COURSE_DETAIL -> ChaoxingBridgeWebViewPage.COURSE_DETAIL
        ChaoxingWebViewPageDto.NOTICE_DETAIL -> ChaoxingBridgeWebViewPage.NOTICE_DETAIL
        ChaoxingWebViewPageDto.LIBRARY_SEAT_SHORT -> ChaoxingBridgeWebViewPage.LIBRARY_SEAT_SHORT
        ChaoxingWebViewPageDto.LIBRARY_SEAT_LONG -> ChaoxingBridgeWebViewPage.LIBRARY_SEAT_LONG
    }

    private fun ChaoxingBridgeWebViewPage.toDto(): ChaoxingWebViewPageDto = when (this) {
        ChaoxingBridgeWebViewPage.LOGIN -> ChaoxingWebViewPageDto.LOGIN
        ChaoxingBridgeWebViewPage.COURSE_DETAIL -> ChaoxingWebViewPageDto.COURSE_DETAIL
        ChaoxingBridgeWebViewPage.NOTICE_DETAIL -> ChaoxingWebViewPageDto.NOTICE_DETAIL
        ChaoxingBridgeWebViewPage.LIBRARY_SEAT_SHORT -> ChaoxingWebViewPageDto.LIBRARY_SEAT_SHORT
        ChaoxingBridgeWebViewPage.LIBRARY_SEAT_LONG -> ChaoxingWebViewPageDto.LIBRARY_SEAT_LONG
    }

    private fun ChaoxingBridgeStatus.toDto(): ChaoxingSessionStatusDto = when (this) {
        ChaoxingBridgeStatus.OK -> ChaoxingSessionStatusDto.OK
        ChaoxingBridgeStatus.DISABLED -> ChaoxingSessionStatusDto.DISABLED
        ChaoxingBridgeStatus.ENGINE_DETACHED -> ChaoxingSessionStatusDto.ENGINE_DETACHED
        ChaoxingBridgeStatus.PROTOCOL_MISMATCH -> ChaoxingSessionStatusDto.PROTOCOL_MISMATCH
        ChaoxingBridgeStatus.INVALID_REQUEST -> ChaoxingSessionStatusDto.INVALID_REQUEST
        ChaoxingBridgeStatus.NOT_SIGNED_IN -> ChaoxingSessionStatusDto.NOT_SIGNED_IN
        ChaoxingBridgeStatus.AUTH_REQUIRED -> ChaoxingSessionStatusDto.AUTH_REQUIRED
        ChaoxingBridgeStatus.VERIFICATION_REQUIRED -> ChaoxingSessionStatusDto.VERIFICATION_REQUIRED
        ChaoxingBridgeStatus.PRIVACY_BLOCKED -> ChaoxingSessionStatusDto.PRIVACY_BLOCKED
        ChaoxingBridgeStatus.STALE_GUARD -> ChaoxingSessionStatusDto.STALE_GUARD
        ChaoxingBridgeStatus.REDIRECT_REJECTED -> ChaoxingSessionStatusDto.REDIRECT_REJECTED
        ChaoxingBridgeStatus.WRITE_FORBIDDEN -> ChaoxingSessionStatusDto.WRITE_FORBIDDEN
        ChaoxingBridgeStatus.WEBVIEW_UNAVAILABLE -> ChaoxingSessionStatusDto.WEB_VIEW_UNAVAILABLE
        ChaoxingBridgeStatus.FAILED -> ChaoxingSessionStatusDto.FAILED
    }

    companion object {
        private const val MAX_PENDING = 32
        private val CANCELLED_SIGNAL = CancellationException("CHAOXING_REQUEST_CANCELLED")
        private val DETACHED_SIGNAL = IllegalStateException("CHAOXING_ENGINE_DETACHED")
    }
}
