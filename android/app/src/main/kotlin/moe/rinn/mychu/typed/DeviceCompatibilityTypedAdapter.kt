package moe.rinn.mychu.typed

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import io.flutter.embedding.engine.FlutterEngine
import java.util.concurrent.Semaphore
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout
import moe.rinn.mychu.DeviceCompatProfileSource
import moe.rinn.mychu.HostEngineLifecycle
import moe.rinn.mychu.PendingReplyRegistry

/** A pure, engine-independent `DeviceCompat` read. */
internal fun interface ProfileReader {
    fun read(): DeviceCompatProfileSource.Snapshot
}

/**
 * Monotonic clock seam.
 *
 * The processing budget is measured from the instant the request was received, so
 * the deadline must not use wall-clock time (a device time change would move it)
 * and must be runnable on the JVM.
 */
internal fun interface MonotonicClock {
    fun nowMs(): Long

    companion object {
        /** Production clock: monotonic, unaffected by device time changes. */
        fun elapsedRealtime(): MonotonicClock = MonotonicClock { SystemClock.elapsedRealtime() }
    }
}

/**
 * Runs profile reads in a process-owned scope under a process-wide admission gate.
 *
 * `DeviceCompatProfileSource.snapshot` is synchronous and not interruptible, so
 * every in-flight read owns one thread until the native call returns. The gate is
 * a small [Semaphore] with a non-blocking acquire: a request that finds no permit
 * is told so immediately instead of queueing behind a slow read. One worker per
 * process (owned by `AppContainer`) is what makes the budget survive an Engine
 * rebuild — a read still blocked inside the native call keeps its thread and must
 * keep counting against the same budget.
 *
 * The submitted job captures exactly the [ProfileReader] and nothing else: no
 * adapter, no [HostEngineLifecycle.Binding], no reply entry, no Pigeon callback.
 * That is what keeps an abandoned read from pinning an Activity, an engine
 * messenger or a `MethodChannel.Result`.
 */
internal class ProfileReadWorker(
    private val scope: CoroutineScope,
    private val dispatcher: CoroutineDispatcher,
    private val capacity: Int = DEFAULT_CAPACITY,
) {
    private val permits = Semaphore(capacity)

    /** Permits held right now, including reads whose caller already gave up. */
    val activeCount: Int get() = capacity - permits.availablePermits()

    /**
     * Admits and starts one read, or returns `null` when the gate is full.
     *
     * The permit is released from [Deferred.invokeOnCompletion], which fires once
     * the coroutine reaches a terminal state. A body blocked in the native call
     * cannot reach one, so cancelling the wait, detaching the Engine or exceeding
     * the processing budget never frees a slot that is still occupied. The only
     * early release is a coroutine cancelled before its body ran, where nothing
     * was read.
     */
    fun submit(reader: ProfileReader): Deferred<DeviceCompatProfileSource.Snapshot>? {
        if (!permits.tryAcquire()) return null
        val deferred = scope.async(dispatcher) { reader.read() }
        deferred.invokeOnCompletion { permits.release() }
        return deferred
    }

    companion object {
        /**
         * Two concurrent reads.
         *
         * Ordinary use reads one cached profile per isolate, so this is headroom
         * for an Engine rebuild overlapping an abandoned read, not a queue.
         */
        const val DEFAULT_CAPACITY = 2
    }
}

/** Main-thread settlement seam, injectable so the adapter is JVM-testable. */
internal interface MainExecutor {
    fun isMain(): Boolean
    fun post(action: () -> Unit)

    companion object {
        fun android(): MainExecutor = AndroidMainExecutor()
    }
}

private class AndroidMainExecutor : MainExecutor {
    private val handler = Handler(Looper.getMainLooper())

    override fun isMain(): Boolean = Looper.myLooper() == Looper.getMainLooper()

    override fun post(action: () -> Unit) {
        if (isMain()) action() else handler.post(action)
    }
}

/**
 * Typed host adapter for the read-only device compatibility capability
 * (RIN-26 / M1.2).
 *
 * Lifetime contract:
 * - Every entry point settles on the Android main thread through [MainExecutor].
 *   The budget is anchored at the request's reception instant, captured before the
 *   entry is posted, so time spent queued behind other main-thread work is charged
 *   to the budget instead of silently extending it. The settlement itself re-checks
 *   the deadline, so a ready result can never be published as a success after the
 *   budget expired.
 * - The blocking `DeviceCompat` read runs as a [ProfileReadWorker] job on a
 *   dedicated dispatcher through the process-wide gate. A blocked read can neither
 *   starve the wait below nor consume a slot that widget snapshots and update work
 *   need, and no request queues behind a slow read: a full gate answers
 *   [TypedBridgeContract.CODE_PROFILE_BUSY] at once and never triggers a fallback.
 * - The per-request waiter is engine-scoped but runs on a main-thread scope. It
 *   bounds its own wait with `withTimeout` against the absolute deadline; awaiting
 *   is cancellable, so the budget is settled as soon as it expires even while the
 *   worker thread is still blocked. The wait and the slot are separate: the wait
 *   ends, the slot stays taken until the native call really returns.
 * - Completion is published through [PendingReplyRegistry]. The Pigeon callback is
 *   reachable only from that registry slot: clearing the registry on engine
 *   teardown releases it, and every later invocation is a no-op.
 * - Reads are tracked per binding **and** per request id, and completion compares
 *   the exact [Entry] instance, so a late result from an abandoned generation can
 *   never complete or remove a newer request that reused the same id.
 * - Failures cross the bridge only as `FlutterError(code, message, null)`.
 */
internal class DeviceCompatibilityTypedAdapter(
    private val reader: ProfileReader,
    private val hostEngineLifecycle: HostEngineLifecycle,
    private val binding: HostEngineLifecycle.Binding,
    private val replies: PendingReplyRegistry,
    private val worker: ProfileReadWorker,
    private val waiterScope: CoroutineScope,
    private val mainExecutor: MainExecutor = MainExecutor.android(),
    private val clock: MonotonicClock = MonotonicClock.elapsedRealtime(),
    private val processingBudgetMs: Long = TypedBridgeContract.PROFILE_PROCESSING_BUDGET_MS,
) : DeviceCompatibilityHostApi {

    /**
     * One in-flight read.
     *
     * [invoke] is the registry's one-shot invoker: it holds only the registry's
     * clearable slot, never the Pigeon callback directly. [payload] carries the
     * success value without retaining any engine reference.
     */
    private class Entry(
        val invoke: (Throwable?) -> Unit,
        val payload: AtomicReference<DeviceProfileDto?>,
    ) {
        @Volatile
        var job: Job? = null
    }

    /** Main-thread confined: mutated only inside [mainExecutor] actions. */
    private val inFlight = HashMap<Long, Entry>()
    private val disposed = AtomicBoolean(false)

    /** Tracked reads. Diagnostics and tests only; read from the main thread. */
    val pendingCount: Int get() = inFlight.size

    /** Occupied profile read slots. Diagnostics and tests only. */
    val activeReads: Int get() = worker.activeCount

    override fun getProfile(
        requestId: Long,
        protocolVersion: Long,
        callback: (Result<DeviceProfileDto?>) -> Unit,
    ) {
        // Reception instant, sampled on the caller's (main) thread before the
        // entry is posted, so queueing time is charged to the budget.
        val receivedAtMs = clock.nowMs()
        mainExecutor.post { start(requestId, protocolVersion, callback, receivedAtMs) }
    }

    override fun cancelProfile(requestId: Long) {
        mainExecutor.post { cancel(requestId) }
    }

    /**
     * Stops tracking every read and detaches the Pigeon handler.
     *
     * Idempotent. Waiter jobs are cancelled and the tracking map is emptied, so
     * [pendingCount] is zero afterwards whether the engine detached or a read
     * timed out first. Permits of still-blocked reads stay held.
     */
    fun dispose(onDetached: () -> Unit = {}) {
        if (!disposed.compareAndSet(false, true)) return
        mainExecutor.post {
            val entries = inFlight.values.toList()
            inFlight.clear()
            entries.forEach { entry ->
                entry.job?.cancel()
                entry.invoke(engineDetached())
            }
            onDetached()
        }
    }

    private fun start(
        requestId: Long,
        protocolVersion: Long,
        callback: (Result<DeviceProfileDto?>) -> Unit,
        receivedAtMs: Long,
    ) {
        if (disposed.get() || !hostEngineLifecycle.isCurrent(binding)) {
            callback(Result.failure(engineDetached()))
            return
        }
        if (protocolVersion != TypedBridgeContract.PROTOCOL_VERSION) {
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
        if (inFlight.containsKey(requestId)) {
            callback(
                Result.failure(
                    FlutterError(
                        TypedBridgeContract.CODE_PROFILE_DUPLICATE,
                        TypedBridgeContract.MESSAGE_PROFILE_DUPLICATE,
                        null,
                    ),
                ),
            )
            return
        }

        val deadlineMs = receivedAtMs + processingBudgetMs
        if (clock.nowMs() >= deadlineMs) {
            // The budget was already spent before this request could be admitted.
            // No slot is taken, because waiting for one could only overshoot more.
            callback(Result.failure(timeoutError()))
            return
        }

        // A full gate is a business outcome, never a transport fallback.
        val deferred = worker.submit(reader) ?: run {
            callback(Result.failure(busyError()))
            return
        }

        val payload = AtomicReference<DeviceProfileDto?>(null)
        // The callback is captured by this closure only, which the registry owns
        // and nulls on clear().
        val invoke = replies.register { error ->
            if (error == null) {
                callback(Result.success(payload.get()))
            } else {
                callback(Result.failure(error))
            }
        }
        val entry = Entry(invoke, payload)
        inFlight[requestId] = entry

        val main = mainExecutor
        val waiter = waiterScope.launch {
            var profile: DeviceProfileDto? = null
            var failure: FlutterError? = null
            // Recomputed here: the wait may start later than admission, and the
            // budget is anchored to reception, not to this coroutine.
            val remainingMs = deadlineMs - clock.nowMs()
            if (remainingMs <= 0L) {
                deferred.cancel()
                failure = timeoutError()
            } else {
                try {
                    profile = withTimeout(remainingMs) { deferred.await() }.toDto()
                } catch (timeout: TimeoutCancellationException) {
                    // The wait is settled now; the blocked native read is abandoned
                    // but keeps its permit until it really returns.
                    deferred.cancel()
                    TypedDiagnostics.record(timeout, TAG)
                    failure = timeoutError()
                } catch (cancelled: CancellationException) {
                    deferred.cancel()
                    throw cancelled
                } catch (diagnosticError: Throwable) {
                    // Redaction boundary: the throwable stays local.
                    TypedDiagnostics.record(diagnosticError, TAG)
                    failure = unavailableError()
                }
            }
            val error = failure
            val value = profile
            main.post {
                // Identity comparison: a completed older generation must never
                // settle or evict a newer request that reused this id.
                if (inFlight[requestId] !== entry) return@post
                inFlight.remove(requestId)
                if (error != null) {
                    entry.invoke(error)
                    return@post
                }
                // Final deadline check: this settlement can itself queue behind
                // main-thread congestion, so a ready success is only published
                // while it is still inside the budget anchored at reception.
                if (clock.nowMs() >= deadlineMs) {
                    entry.invoke(timeoutError())
                    return@post
                }
                entry.payload.set(value)
                entry.invoke(null)
            }
        }
        entry.job = waiter
        // Covers the path where the waiter is cancelled before its body ever
        // runs (teardown or cancel immediately after submit): no catch block
        // executes then, so the submitted work is cancelled here instead. The
        // worker's own completion handler keeps the permit accounting right.
        waiter.invokeOnCompletion { deferred.cancel() }
    }

    private fun cancel(requestId: Long) {
        val entry = inFlight.remove(requestId) ?: return
        entry.job?.cancel()
        entry.invoke(
            FlutterError(
                TypedBridgeContract.CODE_PROFILE_CANCELLED,
                TypedBridgeContract.MESSAGE_PROFILE_CANCELLED,
                null,
            ),
        )
    }

    private fun engineDetached(): FlutterError = FlutterError(
        TypedBridgeContract.CODE_ENGINE_DETACHED,
        TypedBridgeContract.MESSAGE_ENGINE_DETACHED,
        null,
    )

    private fun timeoutError(): FlutterError = FlutterError(
        TypedBridgeContract.CODE_PROFILE_TIMEOUT,
        TypedBridgeContract.MESSAGE_PROFILE_TIMEOUT,
        null,
    )

    private fun unavailableError(): FlutterError = FlutterError(
        TypedBridgeContract.CODE_PROFILE_UNAVAILABLE,
        TypedBridgeContract.MESSAGE_PROFILE_UNAVAILABLE,
        null,
    )

    private fun busyError(): FlutterError = FlutterError(
        TypedBridgeContract.CODE_PROFILE_BUSY,
        TypedBridgeContract.MESSAGE_PROFILE_BUSY,
        null,
    )

    private fun DeviceCompatProfileSource.Snapshot.toDto(): DeviceProfileDto =
        DeviceProfileDto(
            brandName = brandName,
            marketName = marketName,
            osName = osName,
            osVersionName = osVersionName,
            osMajorVersion = osMajorVersion?.toLong(),
            androidSdkInt = androidSdkInt.toLong(),
        )

    companion object {
        private const val TAG = "DeviceCompatibilityTypedAdapter"

        /**
         * Binds the typed host API for one engine and returns its teardown.
         *
         * [profileReads] and [waiterScope] come from the process-level container,
         * so a rebuilt Engine inherits the same read budget and gate instead of
         * creating another one.
         *
         * Returns a no-op teardown without registering anything unless the build
         * type gate is open. A registration failure detaches the handler before
         * propagating, leaving neither a handler nor tracked work behind.
         */
        fun register(
            context: Context,
            flutterEngine: FlutterEngine,
            hostEngineLifecycle: HostEngineLifecycle,
            binding: HostEngineLifecycle.Binding,
            replies: PendingReplyRegistry,
            profileReads: ProfileReadWorker,
            waiterScope: CoroutineScope,
        ): () -> Unit {
            if (!TypedBridgeBuildGate.isEnabled) return {}
            val appContext = context.applicationContext
            val messenger = flutterEngine.dartExecutor.binaryMessenger
            val adapter = DeviceCompatibilityTypedAdapter(
                // applicationContext only: the reader never pins an Activity.
                reader = ProfileReader {
                    DeviceCompatProfileSource.snapshot(
                        appContext,
                        onError = TypedDiagnostics::record,
                    )
                },
                hostEngineLifecycle = hostEngineLifecycle,
                binding = binding,
                replies = replies,
                worker = profileReads,
                waiterScope = waiterScope,
            )
            try {
                DeviceCompatibilityHostApi.setUp(messenger, adapter)
            } catch (registrationError: Throwable) {
                runCatching {
                    DeviceCompatibilityHostApi.setUp(messenger, null)
                    adapter.dispose()
                }.onFailure { TypedDiagnostics.record(it, TAG) }
                throw registrationError
            }
            return { adapter.dispose { DeviceCompatibilityHostApi.setUp(messenger, null) } }
        }
    }
}
