package moe.rinn.mychu.shared.session.core

import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout

class SessionAuthFlightAbaHostTest {
    @Test
    fun explicitDetachThenSameIdReuseCannotLetOldJoinCancelNewWaiter() = runBlocking {
        val executor = Executors.newSingleThreadExecutor()
        val dispatcher = executor.asCoroutineDispatcher()
        val provider = sessionTestProvider("synthetic-a")
        val guard = sessionTestGuard(provider)
        val authority = AtomicGuardAuthority(guard)
        val governor = SessionConcurrencyGovernor()
        val registry = SessionAuthFlightRegistry(provider, authority, governor)
        val entered = CompletableDeferred<Unit>()
        val gate = CompletableDeferred<Unit>()
        var executions = 0
        try {
            val oldWaiter = async(dispatcher) {
                registry.join(guard, "aba", "reusable-id") {
                    executions += 1
                    entered.complete(Unit)
                    gate.await()
                    "secret-token"
                }
            }
            withTimeout(5_000L) { entered.await() }
            val liveWaiter = async(dispatcher) {
                registry.join(guard, "aba", "live") { error("must reuse physical flight") }
            }
            Thread.sleep(80)

            val blockerStarted = CountDownLatch(1)
            val blocker = CountDownLatch(1)
            executor.submit {
                blockerStarted.countDown()
                blocker.await()
            }
            assertTrue(blockerStarted.await(5, TimeUnit.SECONDS))
            assertTrue(registry.cancelWaiter(guard, "aba", "reusable-id"))
            // Register a brand-new Waiter under the same reusable window id
            // before the old join's queued cancellation cleanup can run.
            val newWaiter = async(Dispatchers.Default, start = CoroutineStart.UNDISPATCHED) {
                registry.join(guard, "aba", "reusable-id") { error("new waiter must reuse physical flight") }
            }
            oldWaiter.cancel()
            blocker.countDown()
            try {
                oldWaiter.await()
            } catch (_: CancellationException) {
                // expected cancellation from the old waiter
            }
            gate.complete(Unit)
            val newResult = withTimeout(5_000L) { newWaiter.await() }
            assertTrue(newResult is SessionAuthFlightResult.Success)
            assertEquals("secret-token", newResult.value)
            val liveResult = withTimeout(5_000L) { liveWaiter.await() }
            assertTrue(liveResult is SessionAuthFlightResult.Success)
            assertEquals(1, executions)
        } finally {
            gate.complete(Unit)
            registry.close()
            dispatcher.close()
            executor.shutdownNow()
        }
    }
}
