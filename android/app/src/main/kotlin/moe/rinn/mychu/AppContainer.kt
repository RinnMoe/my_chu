package moe.rinn.mychu

import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import moe.rinn.mychu.cmp.CmpNavigationCoordinator
import moe.rinn.mychu.shared.SharedAppContainer
import moe.rinn.mychu.shared.weather.CampusWeatherService
import moe.rinn.mychu.shared.storage.CourseRecordPilotService
import moe.rinn.mychu.typed.ProfileReadWorker
import moe.rinn.mychu.typed.AndroidPublicHolidayIo
import moe.rinn.mychu.shared.holidays.PublicHolidayService

/**
 * Process-level composition root (RIN-25 / M1.1).
 *
 * Everything reachable from here outlives an Activity and a FlutterEngine, so the
 * host can rebuild either without rebuilding process state. [AppContainer] stores
 * no direct Activity or FlutterEngine fields; while an engine binding is active,
 * [HostEngineLifecycle] temporarily holds its teardown closure and drops it
 * immediately upon [HostEngineLifecycle.detach] or replacement by a newer
 * [HostEngineLifecycle.attach].
 *
 * Dependencies are constructor-injected so the graph stays unit-testable on the
 * JVM without introducing a DI framework.
 *
 * The blocking device-profile read is bounded here as well ([profileReadWorker]
 * plus [profileWaiterScope] for its wait): the budget is process state, so
 * rebuilding an Engine cannot reset it.
 *
 * Production Android processes do not rely on `Application.onTerminate()`; [close]
 * provides an explicit, idempotent teardown boundary for tests and controlled
 * shutdown.
 */
class AppContainer(
    val appUpdateEngine: AppUpdateEngine,
    publishDesktopWidgetSnapshot: suspend (String) -> Unit,
    sharedContainer: SharedAppContainer? = null,
    dispatcher: CoroutineDispatcher = Dispatchers.IO,
    val hostEngineLifecycle: HostEngineLifecycle = HostEngineLifecycle(),
    profileWaiterDispatcher: CoroutineDispatcher = Dispatchers.Main.immediate,
    internal val publicHolidayIo: AndroidPublicHolidayIo? = null,
    courseRecordPilotFactory: (() -> CourseRecordPilotService)? = null,
    weatherFactory: (() -> CampusWeatherService)? = null,
) {
    /** Process scope. Engine and Activity teardown must never cancel it. */
    val applicationScope: CoroutineScope = CoroutineScope(SupervisorJob() + dispatcher)
    val sharedContainer = sharedContainer ?: SharedAppContainer(
        publicHolidayFactory = publicHolidayIo?.let { io ->
            { PublicHolidayService(applicationScope, io) }
        },
        courseRecordPilotFactory = courseRecordPilotFactory,
        weatherFactory = weatherFactory,
    )

    /**
     * Dispatch for the blocking profile read only.
     *
     * Exactly as many threads as the worker admits, so an admitted read starts
     * immediately and a read blocked in the native call never occupies a slot that
     * widget snapshots or update work need from [applicationScope].
     */
    private val profileReadExecutor: ExecutorService = Executors.newFixedThreadPool(
        ProfileReadWorker.DEFAULT_CAPACITY,
    ) { runnable -> Thread(runnable, PROFILE_READ_THREAD_NAME).apply { isDaemon = true } }

    /**
     * Process-wide reader for the blocking `DeviceCompat` profile read.
     *
     * Deliberately owned here and not by one Engine: a read that is still blocked
     * inside the synchronous native call keeps its thread after the Engine that
     * asked for it is gone, so a rebuilt Engine must inherit the same budget
     * instead of starting with a fresh one.
     */
    internal val profileReadWorker: ProfileReadWorker = ProfileReadWorker(
        scope = applicationScope,
        dispatcher = profileReadExecutor.asCoroutineDispatcher(),
    )

    /**
     * Main-thread scope for the wait and settlement of one profile read.
     *
     * The blocking read never runs here: the wait is suspend-only, so no blocked
     * reader can starve it. The budget itself is anchored to the request's
     * reception instant, not to this scope's scheduling.
     */
    val profileWaiterScope: CoroutineScope =
        CoroutineScope(SupervisorJob() + profileWaiterDispatcher)

    /** Single-consumer FIFO coordinator for desktop widget snapshot writes. */
    val desktopWidgetPublisher: DesktopWidgetPublishCoordinator =
        DesktopWidgetPublishCoordinator(
            scope = applicationScope,
            hostEngineLifecycle = hostEngineLifecycle,
            write = publishDesktopWidgetSnapshot,
        )

    /** Process-scoped session coordinator for Flutter <-> CMP hybrid navigation. */
    val cmpNavigationCoordinator: CmpNavigationCoordinator = CmpNavigationCoordinator()

    private val closeLock = Any()
    private var closed = false

    /** True once [close] completed; further calls are no-ops. */
    val isClosed: Boolean get() = synchronized(closeLock) { closed }

    /**
     * Releases any active host binding first, then stops the widget queue, cancels
     * [profileWaiterScope], refuses new profile reads, cancels [applicationScope],
     * and closes [sharedContainer].
     *
     * Idempotent: only the first call performs teardown and returns `true`.
     */
    fun close(): Boolean {
        val first = synchronized(closeLock) {
            if (closed) {
                false
            } else {
                closed = true
                true
            }
        }
        if (!first) return false
        hostEngineLifecycle.detach()
        desktopWidgetPublisher.close()
        // A shut-down dispatcher refuses new reads without pretending that a
        // still-blocked native call was interrupted; its thread keeps running
        // until `DeviceCompat` returns.
        profileWaiterScope.cancel()
        profileReadExecutor.shutdown()
        applicationScope.cancel()
        cmpNavigationCoordinator.clear()
        sharedContainer.close()
        return true
    }

    private companion object {
        const val PROFILE_READ_THREAD_NAME = "mychu-profile-read"
    }
}

/**
 * Single-consumer FIFO coordinator for desktop schedule snapshot writes.
 *
 * Admission happens synchronously at the caller entry point (Android main thread
 * in production) under [admissionLock]:
 * 1. A request bound to a stale [HostEngineLifecycle.Binding] (or arriving after
 *    [close]) is rejected synchronously before entering the queue.
 * 2. Accepted requests are enqueued in exact reception order into an unbounded
 *    single-consumer [Channel], so an earlier snapshot can never overtake and
 *    overwrite a later `signedOut` clear or a newer Engine's snapshot.
 * 3. Already-accepted requests remain ordered and complete even if their
 *    originating Engine detaches while they are queued or in flight.
 */
class DesktopWidgetPublishCoordinator(
    scope: CoroutineScope,
    private val hostEngineLifecycle: HostEngineLifecycle,
    private val write: suspend (snapshot: String) -> Unit,
) {
    private data class Request(
        val snapshot: String,
        val completion: CompletableDeferred<Unit>,
    )

    sealed class EnqueueResult {
        data class Accepted(val completion: CompletableDeferred<Unit>) : EnqueueResult()
        data object Rejected : EnqueueResult()
    }

    private val admissionLock = Any()
    private var closed = false
    private val queue = Channel<Request>(Channel.UNLIMITED)

    init {
        scope.launch {
            for (request in queue) {
                try {
                    write(request.snapshot)
                    request.completion.complete(Unit)
                } catch (ce: CancellationException) {
                    request.completion.cancel(ce)
                    throw ce
                } catch (error: Throwable) {
                    request.completion.completeExceptionally(error)
                }
            }
        }
    }

    /**
     * Synchronously validates [binding] ownership and enqueues [snapshot] in
     * strict FIFO reception order.
     *
     * Returns [EnqueueResult.Rejected] if [binding] is no longer the active
     * binding or this coordinator is closed.
     */
    fun enqueue(
        binding: HostEngineLifecycle.Binding,
        snapshot: String,
    ): EnqueueResult = synchronized(admissionLock) {
        if (closed || !hostEngineLifecycle.isCurrent(binding)) {
            return EnqueueResult.Rejected
        }
        val completion = CompletableDeferred<Unit>()
        val sent = queue.trySend(Request(snapshot, completion))
        if (sent.isSuccess) {
            EnqueueResult.Accepted(completion)
        } else {
            EnqueueResult.Rejected
        }
    }

    /** Stops accepting new requests and closes the FIFO queue. Idempotent. */
    fun close() {
        synchronized(admissionLock) {
            if (closed) return
            closed = true
            queue.close()
        }
    }
}

/**
 * Tracks engine-scoped async completion callbacks so that detaching an Engine
 * immediately drops all references to `MethodChannel.Result` (and its
 * `BinaryMessenger`) instead of retaining them until process-scoped work finishes.
 *
 * Each request registers exactly one one-shot completion callback (`Throwable?`
 * where `null` means success and non-null means failure), so completing via
 * either path atomically consumes and removes the sole slot without leaving an
 * unused sibling closure behind.
 */
class PendingReplyRegistry {
    private val lock = Any()
    private var cleared = false
    private val slots = mutableListOf<AtomicReference<((Throwable?) -> Unit)?>>()

    /** Number of currently pending reply slots. Diagnostics and tests only. */
    val pendingCount: Int get() = synchronized(lock) { slots.size }

    /**
     * Registers a single one-shot [callback] (`null` = success, non-null = error)
     * and returns its invoker. Completing via either outcome removes the slot
     * immediately; if this registry is already cleared (or cleared before
     * invocation), invoking the returned lambda is a no-op.
     */
    fun register(callback: (Throwable?) -> Unit): (Throwable?) -> Unit {
        val ref = AtomicReference<((Throwable?) -> Unit)?>(callback)
        val accepted = synchronized(lock) {
            if (cleared) {
                false
            } else {
                slots.add(ref)
                true
            }
        }
        if (!accepted) {
            ref.set(null)
            return {}
        }
        return { error ->
            val action = ref.getAndSet(null)
            if (action != null) {
                synchronized(lock) { slots.remove(ref) }
                action.invoke(error)
            }
        }
    }

    /** Clears and drops every pending reply reference. Idempotent. */
    fun clear() {
        val toClear = synchronized(lock) {
            cleared = true
            val copy = slots.toList()
            slots.clear()
            copy
        }
        toClear.forEach { it.set(null) }
    }
}

/**
 * Tracks the single active engine binding owned by the host Activity.
 *
 * Threading contract: in Android production, [attach] and [detach] are invoked
 * on the Android main thread (from `configureFlutterEngine`,
 * `cleanUpFlutterEngine`, and `onDestroy`). Internal synchronization ensures
 * cross-thread visibility for queries such as [isCurrent], while teardown
 * callbacks execute outside the lock to prevent re-entrant deadlocks on the
 * main thread.
 *
 * While a binding is active, [current] retains its teardown closure (which may
 * reference the host Activity); the reference is dropped immediately when that
 * binding is detached or replaced by a newer [attach]. Releasing a binding never
 * cancels [AppContainer.applicationScope].
 */
class HostEngineLifecycle {
    /**
     * Opaque handle returned by [attach] so a stale Activity tearing down after
     * a newer Activity already attached can never detach the newer binding.
     */
    class Binding internal constructor(
        private val release: () -> Unit,
    ) {
        internal fun invokeRelease() {
            release()
        }
    }

    private val lock = Any()
    private var current: Binding? = null
    private var attachCountState = 0
    private var releaseCountState = 0

    /** True while a host binding is registered. */
    val isAttached: Boolean get() = synchronized(lock) { current != null }

    /** True iff [binding] is currently the active binding. */
    fun isCurrent(binding: Binding): Boolean = synchronized(lock) { current === binding }

    /** Completed [attach] calls. Diagnostics and tests only. */
    val attachCount: Int get() = synchronized(lock) { attachCountState }

    /** Released bindings, including those replaced by a newer [attach]. */
    val releaseCount: Int get() = synchronized(lock) { releaseCountState }

    /**
     * Registers [release] as the current binding and returns its [Binding] handle.
     *
     * Any previous binding is released immediately so an older Engine cannot
     * continue handling host calls after a newer Engine attaches.
     */
    fun attach(release: () -> Unit): Binding {
        val next = Binding(release)
        val previous = synchronized(lock) {
            val replaced = current
            current = next
            attachCountState += 1
            if (replaced != null) releaseCountState += 1
            replaced
        }
        previous?.invokeRelease()
        return next
    }

    /**
     * Releases [binding] only if it is still the active binding.
     *
     * Idempotent and ownership-safe: if [binding] was already detached or
     * replaced by a newer [attach], this returns `false` without touching the
     * active binding.
     */
    fun detach(binding: Binding): Boolean {
        val released = synchronized(lock) {
            if (current !== binding) {
                null
            } else {
                current = null
                releaseCountState += 1
                binding
            }
        }
        released?.invokeRelease()
        return released != null
    }

    /**
     * Releases whichever binding is currently active, if any, and forgets it.
     *
     * Idempotent: a second call finds nothing and returns `false`.
     */
    fun detach(): Boolean {
        val released = synchronized(lock) {
            val binding = current
            current = null
            if (binding != null) releaseCountState += 1
            binding
        }
        released?.invokeRelease()
        return released != null
    }
}
