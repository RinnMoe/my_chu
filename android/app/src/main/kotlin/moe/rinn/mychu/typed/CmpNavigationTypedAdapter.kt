package moe.rinn.mychu.typed

import android.app.Activity
import android.content.Intent
import android.os.Handler
import android.os.Looper
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import moe.rinn.mychu.HostEngineLifecycle
import moe.rinn.mychu.PendingReplyRegistry
import moe.rinn.mychu.cmp.CmpHostLaunchContract
import moe.rinn.mychu.cmp.CmpNavigationCoordinator

/**
 * Typed host adapter for the Flutter <-> CMP hybrid navigation pilot (RIN-29 / T2).
 *
 * Enforces:
 * - protocol version gate ([TypedBridgeContract.PROTOCOL_VERSION]);
 * - single-flight / duplicate-request admission via [CmpNavigationCoordinator]
 *   using closureless `ownerToken` and exclusively reserved `activityRequestCode`;
 * - binding-owned reply lifecycle via [PendingReplyRegistry] so detaching an Engine
 *   immediately drops all Pigeon callback references;
 * - fail-closed settlement on malformed results or host finish without a valid
 *   Activity result after a bounded grace window, while discarding stale/late
 *   results without evicting a live session.
 */
internal class CmpNavigationTypedAdapter(
    private val coordinator: CmpNavigationCoordinator,
    private val hostEngineLifecycle: HostEngineLifecycle,
    private val binding: HostEngineLifecycle.Binding,
    private val replies: PendingReplyRegistry,
    private val launchActivity: (CmpHostLaunchContract.LaunchPayload) -> Boolean,
    private val mainExecutor: MainExecutor = MainExecutor.android(),
    private val delayScheduler: DelayScheduler = DelayScheduler.android(),
    private val hostFinishedGraceMs: Long = DEFAULT_HOST_FINISHED_GRACE_MS,
) : CmpNavigationHostApi {

    interface DelayScheduler {
        fun schedule(delayMs: Long, action: () -> Unit): () -> Unit

        companion object {
            fun android(): DelayScheduler = object : DelayScheduler {
                private val handler by lazy { Handler(Looper.getMainLooper()) }

                override fun schedule(delayMs: Long, action: () -> Unit): () -> Unit {
                    val cancelled = AtomicBoolean(false)
                    val runnable = Runnable {
                        if (!cancelled.get()) {
                            action()
                        }
                    }
                    handler.postDelayed(runnable, delayMs)
                    return {
                        if (cancelled.compareAndSet(false, true)) {
                            handler.removeCallbacks(runnable)
                        }
                    }
                }
            }
        }
    }

    private class Entry(
        val requestId: Long,
        val sessionToken: Long,
        val activityRequestCode: Int,
        val invoke: (Throwable?) -> Unit,
        val resultPayload: AtomicReference<CmpRouteResultDto?> = AtomicReference(null),
        var finishGraceCancel: (() -> Unit)? = null,
    ) {
        fun cancelFinishGrace() {
            finishGraceCancel?.invoke()
            finishGraceCancel = null
        }
    }

    private val ownerToken: Long = coordinator.allocateOwnerToken()
    private val inFlight = HashMap<Long, Entry>()
    private val disposed = AtomicBoolean(false)

    private val ownerObserver = object : CmpNavigationCoordinator.OwnerObserver {
        override fun onHostActivityFinished(sessionToken: Long, requestId: Long) {
            mainExecutor.post { scheduleFinishedGrace(sessionToken, requestId) }
        }
    }

    init {
        coordinator.registerOwnerObserver(ownerToken, ownerObserver)
    }

    /** Number of active pending entries owned by this adapter. Tests only. */
    val pendingCount: Int get() = inFlight.size

    override fun openRoute(
        request: CmpOpenRouteRequestDto,
        callback: (Result<CmpRouteResultDto>) -> Unit,
    ) {
        mainExecutor.post { start(request, callback) }
    }

    override fun cancelRoute(requestId: Long) {
        mainExecutor.post { cancel(requestId) }
    }

    /** Delivers an Android `Activity` result back from `MainActivity.onActivityResult`. */
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        val decoded = CmpHostLaunchContract.decodeResultFromIntent(
            intent = data,
            fallbackCancelled = resultCode == Activity.RESULT_CANCELED,
        )
        onDecodedActivityResult(requestCode, resultCode, decoded)
    }

    /** JVM-testable entry point for decoded Activity results. */
    internal fun onDecodedActivityResult(
        requestCode: Int,
        resultCode: Int,
        decoded: CmpHostLaunchContract.DecodedResult,
    ) {
        mainExecutor.post { handleResult(requestCode, resultCode, decoded) }
    }

    /**
     * Releases every pending reply owned by this adapter and notifies [coordinator]
     * that [ownerToken] detached. Idempotent.
     */
    fun dispose(onDetached: () -> Unit = {}) {
        if (!disposed.compareAndSet(false, true)) return
        mainExecutor.post {
            val entries = inFlight.values.toList()
            inFlight.clear()
            entries.forEach { entry ->
                entry.cancelFinishGrace()
                entry.invoke(engineDetached())
            }
            coordinator.onOwnerDetached(ownerToken)
            onDetached()
        }
    }

    private fun start(
        request: CmpOpenRouteRequestDto,
        callback: (Result<CmpRouteResultDto>) -> Unit,
    ) {
        if (disposed.get() || !hostEngineLifecycle.isCurrent(binding)) {
            callback(Result.failure(engineDetached()))
            return
        }
        if (request.protocolVersion != TypedBridgeContract.PROTOCOL_VERSION) {
            callback(
                Result.failure(
                    FlutterError(
                        TypedBridgeContract.CODE_PROTOCOL_MISMATCH,
                        TypedBridgeContract.MESSAGE_PROTOCOL_MISMATCH,
                        null,
                    ),
                ),
            )
            return
        }
        if (request.requestId <= 0L) {
            callback(
                Result.failure(
                    FlutterError(
                        TypedBridgeContract.CODE_CMP_NAV_INVALID_REQUEST,
                        TypedBridgeContract.MESSAGE_CMP_NAV_INVALID_REQUEST,
                        null,
                    ),
                ),
            )
            return
        }
        if (inFlight.containsKey(request.requestId)) {
            callback(
                Result.failure(
                    FlutterError(
                        TypedBridgeContract.CODE_CMP_NAV_DUPLICATE,
                        TypedBridgeContract.MESSAGE_CMP_NAV_DUPLICATE,
                        null,
                    ),
                ),
            )
            return
        }

        val accepted = when (
            val begin = coordinator.tryBeginSession(ownerToken, request.requestId, request.route)
        ) {
            is CmpNavigationCoordinator.BeginResult.Accepted -> begin
            CmpNavigationCoordinator.BeginResult.DuplicateRequest -> {
                callback(
                    Result.failure(
                        FlutterError(
                            TypedBridgeContract.CODE_CMP_NAV_DUPLICATE,
                            TypedBridgeContract.MESSAGE_CMP_NAV_DUPLICATE,
                            null,
                        ),
                    ),
                )
                return
            }
            CmpNavigationCoordinator.BeginResult.Busy -> {
                callback(
                    Result.failure(
                        FlutterError(
                            TypedBridgeContract.CODE_CMP_NAV_BUSY,
                            TypedBridgeContract.MESSAGE_CMP_NAV_BUSY,
                            null,
                        ),
                    ),
                )
                return
            }
            CmpNavigationCoordinator.BeginResult.LaunchCapacityExhausted -> {
                callback(Result.failure(launchFailedError()))
                return
            }
        }

        val launchPayload = CmpHostLaunchContract.encodeLaunch(
            request = request,
            processInstanceId = coordinator.processInstanceId,
            sessionToken = accepted.sessionToken,
            activityRequestCode = accepted.activityRequestCode,
        )

        lateinit var entry: Entry
        val invoke = replies.register { failure ->
            if (failure == null) {
                val result = entry.resultPayload.get()
                if (result != null) {
                    callback(Result.success(result))
                } else {
                    callback(Result.failure(launchFailedError()))
                }
            } else {
                callback(Result.failure(failure))
            }
        }
        entry = Entry(
            requestId = request.requestId,
            sessionToken = accepted.sessionToken,
            activityRequestCode = accepted.activityRequestCode,
            invoke = invoke,
        )
        inFlight[request.requestId] = entry

        val launched = try {
            launchActivity(launchPayload)
        } catch (error: Throwable) {
            TypedDiagnostics.record(error, "cmpNav.launchActivity")
            false
        }

        if (!launched) {
            if (inFlight[request.requestId] === entry) {
                inFlight.remove(request.requestId)
            }
            entry.cancelFinishGrace()
            coordinator.abortLaunch(ownerToken, accepted.sessionToken)
            entry.invoke(launchFailedError())
        }
    }

    private fun cancel(requestId: Long) {
        if (disposed.get() || !hostEngineLifecycle.isCurrent(binding)) return
        val entry = inFlight.remove(requestId)
        entry?.cancelFinishGrace()
        coordinator.cancelSession(ownerToken, requestId)
        if (entry != null) {
            entry.invoke(
                FlutterError(
                    TypedBridgeContract.CODE_CMP_NAV_CANCELLED,
                    TypedBridgeContract.MESSAGE_CMP_NAV_CANCELLED,
                    null,
                ),
            )
        }
    }

    private fun scheduleFinishedGrace(sessionToken: Long, requestId: Long) {
        if (disposed.get() || !hostEngineLifecycle.isCurrent(binding)) return
        val entry = inFlight[requestId] ?: return
        if (entry.sessionToken != sessionToken || entry.finishGraceCancel != null) return
        entry.finishGraceCancel = delayScheduler.schedule(hostFinishedGraceMs) {
            mainExecutor.post { onHostFinishedGraceExpired(entry) }
        }
    }

    private fun onHostFinishedGraceExpired(entry: Entry) {
        if (disposed.get() || !hostEngineLifecycle.isCurrent(binding)) return
        if (inFlight[entry.requestId] !== entry) return
        val expired = coordinator.expireFinishedHostWithoutResult(
            ownerToken = ownerToken,
            sessionToken = entry.sessionToken,
            requestId = entry.requestId,
            activityRequestCode = entry.activityRequestCode,
        )
        if (!expired) return
        inFlight.remove(entry.requestId)
        entry.finishGraceCancel = null
        entry.invoke(launchFailedError())
    }

    private fun handleResult(
        requestCode: Int,
        resultCode: Int,
        decoded: CmpHostLaunchContract.DecodedResult,
    ) {
        if (disposed.get() || !hostEngineLifecycle.isCurrent(binding)) {
            coordinator.onOrphanedResult(
                processInstanceId = decoded.processInstanceId,
                sessionToken = decoded.sessionToken,
                activityRequestCode = requestCode,
            )
            return
        }

        val entry = inFlight.values.firstOrNull { it.activityRequestCode == requestCode }
        if (entry == null) {
            coordinator.onOrphanedResult(
                processInstanceId = decoded.processInstanceId,
                sessionToken = decoded.sessionToken,
                activityRequestCode = requestCode,
            )
            return
        }

        when (
            val consumed = coordinator.consumeActivityResult(
                ownerToken = ownerToken,
                activityRequestCode = requestCode,
                resultCode = resultCode,
                hasIdentityExtras = decoded.hasIdentityExtras,
                processInstanceId = decoded.processInstanceId,
                sessionToken = decoded.sessionToken,
                requestId = decoded.requestId,
            )
        ) {
            CmpNavigationCoordinator.ConsumeResult.StaleOrLate -> return
            is CmpNavigationCoordinator.ConsumeResult.MalformedFailClosed -> {
                if (inFlight[entry.requestId] === entry) {
                    inFlight.remove(entry.requestId)
                }
                entry.cancelFinishGrace()
                entry.invoke(launchFailedError())
            }
            is CmpNavigationCoordinator.ConsumeResult.Matched -> {
                if (inFlight[entry.requestId] === entry) {
                    inFlight.remove(entry.requestId)
                }
                entry.cancelFinishGrace()
                val effectiveOutcome = if (resultCode == Activity.RESULT_OK) {
                    decoded.outcome
                } else {
                    CmpRouteOutcome.DISMISSED
                }
                val dto = CmpRouteResultDto(
                    requestId = consumed.requestId,
                    outcome = effectiveOutcome,
                    url = if (effectiveOutcome == CmpRouteOutcome.OPEN_EXTERNAL_URL) decoded.url else null,
                )
                entry.resultPayload.set(dto)
                entry.invoke(null)
            }
        }
    }

    private fun engineDetached() = FlutterError(
        TypedBridgeContract.CODE_ENGINE_DETACHED,
        TypedBridgeContract.MESSAGE_ENGINE_DETACHED,
        null,
    )

    private fun launchFailedError() = FlutterError(
        TypedBridgeContract.CODE_CMP_NAV_LAUNCH_FAILED,
        TypedBridgeContract.MESSAGE_CMP_NAV_LAUNCH_FAILED,
        null,
    )

    companion object {
        const val DEFAULT_HOST_FINISHED_GRACE_MS = 1_500L
    }
}
