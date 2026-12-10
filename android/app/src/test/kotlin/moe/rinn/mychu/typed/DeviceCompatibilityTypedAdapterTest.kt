package moe.rinn.mychu.typed

import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import moe.rinn.mychu.DeviceCompatProfileSource
import moe.rinn.mychu.HostEngineLifecycle
import moe.rinn.mychu.NativeErrorLog
import moe.rinn.mychu.PendingReplyRegistry
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/**
 * Lifecycle and budget behaviour of the typed device-profile adapter.
 *
 * These tests drive the adapter with a real blocking reader, because the point of
 * the design is that `DeviceCompat` cannot be interrupted: the host must settle
 * its wait while the read is still stuck on a worker thread.
 */
class DeviceCompatibilityTypedAdapterTest {
    private val scopes = mutableListOf<CoroutineScope>()

    @After
    fun tearDown() {
        scopes.forEach { it.cancel() }
        scopes.clear()
    }

    /**
     * Runs main-thread actions inline, so the tests need no Android Looper.
     *
     * Actions are serialized through a lock because the worker threads and the
     * test thread both reach the adapter through `post`; serializing keeps the
     * main-thread-confined `inFlight` map free of concurrent mutation.
     */
    private class ImmediateMainExecutor : MainExecutor {
        private val lock = Any()

        override fun isMain(): Boolean = true

        override fun post(action: () -> Unit) = synchronized(lock) { action() }
    }

    /**
     * Queues main-thread actions so a test can congest the main thread on purpose.
     *
     * Thread-safe: the waiter posts from another thread while the test drains.
     */
    private class ManualMainExecutor : MainExecutor {
        private val lock = Any()
        private val queued = ArrayDeque<() -> Unit>()

        override fun isMain(): Boolean = true

        override fun post(action: () -> Unit) {
            synchronized(lock) { queued.addLast(action) }
        }

        val pending: Int get() = synchronized(lock) { queued.size }

        fun drain() {
            while (true) {
                val next = synchronized(lock) { queued.removeFirstOrNull() } ?: return
                next()
            }
        }
    }

    /** Monotonic clock a test can move without waiting. */
    private class FakeClock(initial: Long = 0L) : MonotonicClock {
        @Volatile
        var nowMs: Long = initial

        override fun nowMs(): Long = nowMs
    }

    private fun newScope(): CoroutineScope =
        CoroutineScope(SupervisorJob() + Dispatchers.IO).also { scopes.add(it) }

    private fun awaitUntil(timeoutMs: Long = 5_000, condition: () -> Boolean) {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            if (condition()) return
            Thread.sleep(5)
        }
        fail("condition not met within ${timeoutMs}ms")
    }

    private fun snapshot(brand: String = "Xiaomi") = DeviceCompatProfileSource.assemble(
        brandName = brand,
        marketName = "Xiaomi Pad 5",
        osName = "HyperOS",
        osVersionName = "2.0",
        osMajorVersion = 2,
        androidSdkInt = 35,
    )

    private fun adapter(
        reader: ProfileReader,
        scope: CoroutineScope,
        replies: PendingReplyRegistry = PendingReplyRegistry(),
        lifecycle: HostEngineLifecycle = HostEngineLifecycle(),
        binding: HostEngineLifecycle.Binding = lifecycle.attach {},
        budgetMs: Long = 30_000,
        worker: ProfileReadWorker = ProfileReadWorker(scope, Dispatchers.IO),
        // JVM monotonic clock: the production default is `SystemClock`, which the
        // unit-test android.jar stubs out.
        clock: MonotonicClock = MonotonicClock { System.nanoTime() / 1_000_000 },
        mainExecutor: MainExecutor = ImmediateMainExecutor(),
    ): DeviceCompatibilityTypedAdapter = DeviceCompatibilityTypedAdapter(
        reader = reader,
        hostEngineLifecycle = lifecycle,
        binding = binding,
        replies = replies,
        worker = worker,
        waiterScope = scope,
        mainExecutor = mainExecutor,
        clock = clock,
        processingBudgetMs = budgetMs,
    )

    /**
     * Waits for the reply at [index] on the live list.
     *
     * The list must be the instance the adapter writes to: a snapshot copy would
     * never observe a later completion.
     */
    private fun awaitReplyAt(
        replies: List<Result<DeviceProfileDto?>>,
        index: Int = 0,
        timeoutMs: Long = 10_000,
    ): Result<DeviceProfileDto?> {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (replies.size <= index && System.currentTimeMillis() < deadline) {
            Thread.sleep(5)
        }
        if (replies.size <= index) fail("no reply at index $index within ${timeoutMs}ms")
        return replies[index]
    }

    private fun awaitReply(
        replies: List<Result<DeviceProfileDto?>>,
    ): Result<DeviceProfileDto?> = awaitReplyAt(replies, 0)

    private fun errorCode(result: Result<DeviceProfileDto?>): String =
        (result.exceptionOrNull() as FlutterError).code

    /**
     * Waits without honouring interruption, which is how a stuck synchronous
     * `DeviceCompat` call behaves: cancelling the wait cannot stop it.
     */
    private fun uninterruptibleAwait(latch: CountDownLatch, timeoutMs: Long): Boolean {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            try {
                // Only a real release ends the wait; a 10ms timeout keeps looping.
                if (latch.await(10, TimeUnit.MILLISECONDS)) return true
            } catch (_: InterruptedException) {
                // Swallowed on purpose: a stuck native call ignores interruption.
            }
        }
        return false
    }

    @Test
    fun `host budget settles while a non-interruptible read is still blocked`() {
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val scope = newScope()
        val replies = CopyOnWriteArrayList<Result<DeviceProfileDto?>>()
        val adapter = adapter(
            reader = {
                started.countDown()
                uninterruptibleAwait(release, 5_000)
                snapshot()
            },
            scope = scope,
            budgetMs = 50,
        )

        try {
            adapter.getProfile(1L, TypedBridgeContract.PROTOCOL_VERSION, replies::add)
            assertTrue("reader never started", started.await(2, TimeUnit.SECONDS))
            // Let the 50ms budget expire while the reader is still blocked.
            Thread.sleep(150)

            // The reader cannot have returned: the latch is still held.
            val result = awaitReply(replies)
            assertEquals(TypedBridgeContract.CODE_PROFILE_TIMEOUT, errorCode(result))
            assertEquals(
                "pending must be cleared after the budget expires",
                0,
                adapter.pendingCount,
            )
        } finally {
            release.countDown()
        }
    }

    @Test
    fun `detach clears pending and a cleared registry suppresses the reply`() {
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val scope = newScope()
        val replies = PendingReplyRegistry()
        val results = CopyOnWriteArrayList<Result<DeviceProfileDto?>>()
        val adapter = adapter(
            reader = {
                started.countDown()
                release.await(5, TimeUnit.SECONDS)
                snapshot()
            },
            scope = scope,
            replies = replies,
        )

        adapter.getProfile(3L, TypedBridgeContract.PROTOCOL_VERSION, results::add)
        assertTrue(started.await(2, TimeUnit.SECONDS))

        replies.clear()
        adapter.dispose()

        assertEquals(0, adapter.pendingCount)
        assertEquals("no reply may be delivered after teardown", 0, results.size)

        release.countDown()
        Thread.sleep(50)
        assertEquals(0, results.size)
    }

    @Test
    fun `cancel settles exactly one cancelled reply and clears pending`() {
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val scope = newScope()
        val results = CopyOnWriteArrayList<Result<DeviceProfileDto?>>()
        val adapter = adapter(
            reader = {
                started.countDown()
                release.await(5, TimeUnit.SECONDS)
                snapshot()
            },
            scope = scope,
        )

        adapter.getProfile(7L, TypedBridgeContract.PROTOCOL_VERSION, results::add)
        assertTrue(started.await(2, TimeUnit.SECONDS))
        adapter.cancelProfile(7L)

        val result = awaitReply(results)
        assertEquals(TypedBridgeContract.CODE_PROFILE_CANCELLED, errorCode(result))
        assertEquals(0, adapter.pendingCount)
        release.countDown()
    }

    @Test
    fun `protocol mismatch is rejected natively before any work starts`() {
        val calls = AtomicInteger()
        val scope = newScope()
        val results = CopyOnWriteArrayList<Result<DeviceProfileDto?>>()
        val adapter = adapter(
            reader = {
                calls.incrementAndGet()
                snapshot()
            },
            scope = scope,
        )

        adapter.getProfile(1L, TypedBridgeContract.PROTOCOL_VERSION + 1, results::add)

        val result = awaitReply(results)
        assertEquals(TypedBridgeContract.CODE_PROTOCOL_MISMATCH, errorCode(result))
        assertEquals(0, calls.get())
        assertEquals(0, adapter.pendingCount)
    }

    @Test
    fun `a duplicate request id is rejected instead of replacing the read`() {
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val scope = newScope()
        val results = CopyOnWriteArrayList<Result<DeviceProfileDto?>>()
        val adapter = adapter(
            reader = {
                started.countDown()
                release.await(5, TimeUnit.SECONDS)
                snapshot()
            },
            scope = scope,
        )

        adapter.getProfile(5L, TypedBridgeContract.PROTOCOL_VERSION, results::add)
        assertTrue(started.await(2, TimeUnit.SECONDS))
        adapter.getProfile(5L, TypedBridgeContract.PROTOCOL_VERSION, results::add)

        val duplicate = awaitReply(results)
        assertEquals(TypedBridgeContract.CODE_PROFILE_DUPLICATE, errorCode(duplicate))
        assertEquals(1, adapter.pendingCount)
        adapter.cancelProfile(5L)
        release.countDown()
    }

    @Test
    fun `a replaced engine can no longer start a read`() {
        val lifecycle = HostEngineLifecycle()
        val binding = lifecycle.attach {}
        val scope = newScope()
        val results = CopyOnWriteArrayList<Result<DeviceProfileDto?>>()
        val adapter = adapter(
            reader = { snapshot() },
            scope = scope,
            lifecycle = lifecycle,
            binding = binding,
        )

        lifecycle.attach { } // newer engine takes over; binding is released
        adapter.getProfile(2L, TypedBridgeContract.PROTOCOL_VERSION, results::add)

        val result = awaitReply(results)
        assertEquals(TypedBridgeContract.CODE_ENGINE_DETACHED, errorCode(result))
        assertEquals(0, adapter.pendingCount)
    }

    @Test
    fun `typed failures stay in the local sink and never reach the dart queue`() {
        val seen = CopyOnWriteArrayList<Throwable>()
        val previousSink = TypedDiagnostics.sink
        TypedDiagnostics.sink = { error, _ -> seen.add(error) }
        NativeErrorLog.clear()
        try {
            val scope = newScope()
            val results = CopyOnWriteArrayList<Result<DeviceProfileDto?>>()
            val adapter = adapter(
                reader = { throw IllegalStateException("vendor read exploded") },
                scope = scope,
            )

            adapter.getProfile(1L, TypedBridgeContract.PROTOCOL_VERSION, results::add)

            val result = awaitReply(results)
            assertEquals(TypedBridgeContract.CODE_PROFILE_UNAVAILABLE, errorCode(result))
            assertEquals("the raw throwable must reach the local sink", 1, seen.size)
            assertTrue(
                "NativeErrorLog.takeErrors() is forwarded to Dart, so it must stay empty",
                NativeErrorLog.takeErrors().isEmpty(),
            )
        } finally {
            TypedDiagnostics.sink = previousSink
        }
    }

    @Test
    fun `a reused request id is not disturbed by the abandoned generation`() {
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val calls = AtomicInteger()
        val scope = newScope()
        val results = CopyOnWriteArrayList<Result<DeviceProfileDto?>>()
        val adapter = adapter(
            reader = {
                if (calls.incrementAndGet() == 1) {
                    started.countDown()
                    release.await(5, TimeUnit.SECONDS)
                    snapshot("first")
                } else {
                    snapshot("second")
                }
            },
            scope = scope,
        )

        adapter.getProfile(9L, TypedBridgeContract.PROTOCOL_VERSION, results::add)
        assertTrue(started.await(2, TimeUnit.SECONDS))
        adapter.cancelProfile(9L)
        assertEquals(TypedBridgeContract.CODE_PROFILE_CANCELLED, errorCode(awaitReply(results)))

        // Same id again, then the abandoned worker finally returns.
        adapter.getProfile(9L, TypedBridgeContract.PROTOCOL_VERSION, results::add)
        release.countDown()

        val success = awaitReplyAt(results, 1)
        assertEquals("second", success.getOrNull()?.brandName)
        assertEquals(2, results.size)
        assertEquals(0, adapter.pendingCount)
    }

    @Test
    fun `a request queued past the reception deadline times out without a read`() {
        val clock = FakeClock()
        val main = ManualMainExecutor()
        val calls = AtomicInteger()
        val results = CopyOnWriteArrayList<Result<DeviceProfileDto?>>()
        val scope = newScope()
        val adapter = adapter(
            reader = {
                calls.incrementAndGet()
                snapshot()
            },
            scope = scope,
            budgetMs = 100,
            clock = clock,
            mainExecutor = main,
        )

        adapter.getProfile(1L, TypedBridgeContract.PROTOCOL_VERSION, results::add)
        // The main thread stays busy past the budget before the entry can run.
        clock.nowMs = 150
        main.drain()

        assertEquals(TypedBridgeContract.CODE_PROFILE_TIMEOUT, errorCode(results.single()))
        assertEquals("a spent budget must not start a read", 0, calls.get())
        assertEquals(0, adapter.activeReads)
    }

    @Test
    fun `a settlement queued past the budget reports timeout instead of success`() {
        val clock = FakeClock()
        val main = ManualMainExecutor()
        val results = CopyOnWriteArrayList<Result<DeviceProfileDto?>>()
        val scope = newScope()
        val adapter = adapter(
            reader = { snapshot() },
            scope = scope,
            budgetMs = 100,
            clock = clock,
            mainExecutor = main,
        )

        adapter.getProfile(1L, TypedBridgeContract.PROTOCOL_VERSION, results::add)
        main.drain() // run the entry: the read is admitted and finishes
        // The waiter has queued a ready success, but the main thread is congested.
        awaitUntil { main.pending == 1 }
        clock.nowMs = 200

        main.drain()

        assertEquals(
            "a ready result must not be published after the budget expired",
            TypedBridgeContract.CODE_PROFILE_TIMEOUT,
            errorCode(results.single()),
        )
    }

    @Test
    fun `a full gate answers busy without starting another read`() {
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val calls = AtomicInteger()
        val scope = newScope()
        val results = CopyOnWriteArrayList<Result<DeviceProfileDto?>>()
        val adapter = adapter(
            reader = {
                calls.incrementAndGet()
                started.countDown()
                release.await(5, TimeUnit.SECONDS)
                snapshot()
            },
            scope = scope,
            worker = ProfileReadWorker(scope, Dispatchers.IO, capacity = 1),
        )

        adapter.getProfile(1L, TypedBridgeContract.PROTOCOL_VERSION, results::add)
        assertTrue(started.await(2, TimeUnit.SECONDS))
        adapter.getProfile(2L, TypedBridgeContract.PROTOCOL_VERSION, results::add)

        assertEquals(TypedBridgeContract.CODE_PROFILE_BUSY, errorCode(results.single()))
        assertEquals("a busy gate must not start a read", 1, calls.get())
        assertEquals(1, adapter.activeReads)

        release.countDown()
        awaitUntil { adapter.activeReads == 0 }

        adapter.getProfile(3L, TypedBridgeContract.PROTOCOL_VERSION, results::add)
        assertEquals("Xiaomi", awaitReplyAt(results, 1).getOrNull()?.brandName)
        // The first read settles after the release; wait for it instead of racing.
        awaitUntil { adapter.pendingCount == 0 }
    }

    @Test
    fun `cancel does not free the slot while the read is still blocked`() {
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val scope = newScope()
        val results = CopyOnWriteArrayList<Result<DeviceProfileDto?>>()
        val adapter = adapter(
            reader = {
                started.countDown()
                release.await(5, TimeUnit.SECONDS)
                snapshot()
            },
            scope = scope,
            worker = ProfileReadWorker(scope, Dispatchers.IO, capacity = 1),
        )

        adapter.getProfile(1L, TypedBridgeContract.PROTOCOL_VERSION, results::add)
        assertTrue(started.await(2, TimeUnit.SECONDS))
        adapter.cancelProfile(1L)
        assertEquals(TypedBridgeContract.CODE_PROFILE_CANCELLED, errorCode(awaitReply(results)))

        // The wait is over, but the native call still owns its thread.
        assertEquals(1, adapter.activeReads)
        adapter.getProfile(2L, TypedBridgeContract.PROTOCOL_VERSION, results::add)
        assertEquals(TypedBridgeContract.CODE_PROFILE_BUSY, errorCode(awaitReplyAt(results, 1)))

        release.countDown()
        awaitUntil { adapter.activeReads == 0 }
        adapter.getProfile(3L, TypedBridgeContract.PROTOCOL_VERSION, results::add)
        assertEquals("Xiaomi", awaitReplyAt(results, 2).getOrNull()?.brandName)
    }

    @Test
    fun `an expired budget keeps the slot until the native read returns`() {
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val scope = newScope()
        val results = CopyOnWriteArrayList<Result<DeviceProfileDto?>>()
        val adapter = adapter(
            reader = {
                started.countDown()
                uninterruptibleAwait(release, 5_000)
                snapshot()
            },
            scope = scope,
            budgetMs = 50,
            worker = ProfileReadWorker(scope, Dispatchers.IO, capacity = 1),
        )

        adapter.getProfile(1L, TypedBridgeContract.PROTOCOL_VERSION, results::add)
        assertTrue(started.await(2, TimeUnit.SECONDS))
        assertEquals(TypedBridgeContract.CODE_PROFILE_TIMEOUT, errorCode(awaitReply(results)))

        assertEquals("the blocked read still owns its slot", 1, adapter.activeReads)
        adapter.getProfile(2L, TypedBridgeContract.PROTOCOL_VERSION, results::add)
        assertEquals(TypedBridgeContract.CODE_PROFILE_BUSY, errorCode(awaitReplyAt(results, 1)))

        release.countDown()
        awaitUntil { adapter.activeReads == 0 }
    }

    @Test
    fun `a rebuilt engine shares the same process gate`() {
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val scope = newScope()
        val shared = ProfileReadWorker(scope, Dispatchers.IO, capacity = 1)

        val firstLifecycle = HostEngineLifecycle()
        val secondLifecycle = HostEngineLifecycle()
        val firstResults = CopyOnWriteArrayList<Result<DeviceProfileDto?>>()
        val secondResults = CopyOnWriteArrayList<Result<DeviceProfileDto?>>()
        val first = adapter(
            reader = {
                started.countDown()
                release.await(5, TimeUnit.SECONDS)
                snapshot()
            },
            scope = scope,
            lifecycle = firstLifecycle,
            binding = firstLifecycle.attach {},
            worker = shared,
        )
        val second = adapter(
            reader = { snapshot("rebuilt") },
            scope = scope,
            lifecycle = secondLifecycle,
            binding = secondLifecycle.attach {},
            worker = shared,
        )

        first.getProfile(1L, TypedBridgeContract.PROTOCOL_VERSION, firstResults::add)
        assertTrue(started.await(2, TimeUnit.SECONDS))

        second.getProfile(1L, TypedBridgeContract.PROTOCOL_VERSION, secondResults::add)

        assertEquals(
            "a rebuilt engine must inherit the occupied slot, not a fresh budget",
            TypedBridgeContract.CODE_PROFILE_BUSY,
            errorCode(secondResults.single()),
        )

        release.countDown()
        awaitUntil { shared.activeCount == 0 }
        second.getProfile(2L, TypedBridgeContract.PROTOCOL_VERSION, secondResults::add)
        assertEquals("rebuilt", awaitReplyAt(secondResults, 1).getOrNull()?.brandName)
    }

    @Test
    fun `a late result settles nothing after the budget expired`() {
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val scope = newScope()
        val results = CopyOnWriteArrayList<Result<DeviceProfileDto?>>()
        val adapter = adapter(
            reader = {
                started.countDown()
                release.await(5, TimeUnit.SECONDS)
                snapshot()
            },
            scope = scope,
            budgetMs = 50,
        )

        adapter.getProfile(1L, TypedBridgeContract.PROTOCOL_VERSION, results::add)
        assertTrue(started.await(2, TimeUnit.SECONDS))
        assertEquals(TypedBridgeContract.CODE_PROFILE_TIMEOUT, errorCode(awaitReply(results)))

        // The abandoned read returns afterwards; it must not settle again.
        release.countDown()
        awaitUntil { adapter.activeReads == 0 }
        Thread.sleep(50)

        assertEquals("exactly one reply per request", 1, results.size)
        assertEquals(0, adapter.pendingCount)
    }
}
