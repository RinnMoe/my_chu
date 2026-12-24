package moe.rinn.mychu.shared.session.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield

class SessionConcurrencyGovernorTest {
    private suspend fun awaitSnapshot(
        governor: SessionConcurrencyGovernor,
        scope: SessionPermitScope,
        predicate: (SessionGovernorSnapshot) -> Boolean,
    ): SessionGovernorSnapshot = withTimeout(5_000L) {
        while (true) {
            val snapshot = governor.snapshot(scope)
            if (predicate(snapshot)) return@withTimeout snapshot
            yield()
        }
        error("unreachable")
    }

    @Test
    fun businessIsFourAuthIsTwoAndTheyUseSeparatePermits() = runBlocking {
        val governor = SessionConcurrencyGovernor()
        val scope = sessionTestGuard(sessionTestProvider("synthetic-a")).permitScope
        val businessGates = List(4) { CompletableDeferred<Unit>() }
        val businessStarted = List(4) { CompletableDeferred<Unit>() }
        val businessJobs = businessGates.mapIndexed { index, gate ->
            async(Dispatchers.Default) {
                governor.withBusinessPermit(scope) {
                    businessStarted[index].complete(Unit)
                    gate.await()
                }
            }
        }
        for (started in businessStarted) withTimeout(5_000L) { started.await() }
        awaitSnapshot(governor, scope) { it.businessActive == 4 && it.businessWaiting == 0 }

        val fifthStarted = CompletableDeferred<Unit>()
        val fifth = async(Dispatchers.Default) {
            governor.withBusinessPermit(scope) { fifthStarted.complete(Unit) }
        }
        delay(50)
        assertFalse(fifthStarted.isCompleted)
        awaitSnapshot(governor, scope) { it.businessActive == 4 && it.businessWaiting == 1 }

        // Authentication uses a separate two-permit pool; the full business
        // pool never blocks auth permits.
        val authGates = List(2) { CompletableDeferred<Unit>() }
        val authStarted = List(2) { CompletableDeferred<Unit>() }
        val authJobs = authGates.mapIndexed { index, gate ->
            async(Dispatchers.Default) {
                governor.withAuthenticationPermit(scope) {
                    authStarted[index].complete(Unit)
                    gate.await()
                }
            }
        }
        for (started in authStarted) withTimeout(5_000L) { started.await() }
        awaitSnapshot(governor, scope) { it.authActive == 2 && it.businessActive == 4 }
        val thirdAuthStarted = CompletableDeferred<Unit>()
        val thirdAuth = async(Dispatchers.Default) {
            governor.withAuthenticationPermit(scope) { thirdAuthStarted.complete(Unit) }
        }
        delay(50)
        assertFalse(thirdAuthStarted.isCompleted)
        awaitSnapshot(governor, scope) { it.authActive == 2 && it.authWaiting == 1 }

        authGates[0].complete(Unit)
        withTimeout(5_000L) { thirdAuthStarted.await() }
        thirdAuth.await()
        authGates[1].complete(Unit)
        authJobs.forEach { it.await() }

        businessGates[0].complete(Unit)
        withTimeout(5_000L) { fifthStarted.await() }
        awaitSnapshot(governor, scope) { it.businessActive in 3..4 && it.businessWaiting == 0 }
        for (gate in businessGates.drop(1)) gate.complete(Unit)
        fifth.await()
        businessJobs.forEach { it.await() }
        awaitSnapshot(governor, scope) { it.businessActive == 0 && it.authActive == 0 }
        Unit
    }

    @Test
    fun waitersAreFifoAndCancelledWaitersReleaseTheirQueueSlot() = runBlocking {
        val governor = SessionConcurrencyGovernor()
        val scope = sessionTestGuard(sessionTestProvider("synthetic-a"), accountKey = "fifo-account").permitScope
        val gates = List(4) { CompletableDeferred<Unit>() }
        val started = List(4) { CompletableDeferred<Unit>() }
        val holders = gates.mapIndexed { index, gate ->
            async(Dispatchers.Default) {
                governor.withBusinessPermit(scope) {
                    started[index].complete(Unit)
                    gate.await()
                }
            }
        }
        for (s in started) withTimeout(5_000L) { s.await() }
        val order = Channel<String>(Channel.UNLIMITED)
        val waiters = listOf("one", "two", "three").map { label ->
            async(Dispatchers.Default, start = CoroutineStart.UNDISPATCHED) {
                governor.withBusinessPermit(scope) { order.send(label) }
            }
        }
        awaitSnapshot(governor, scope) { it.businessWaiting == 3 }
        gates[0].complete(Unit)
        assertEquals("one", withTimeout(5_000L) { order.receive() })
        gates[1].complete(Unit)
        assertEquals("two", withTimeout(5_000L) { order.receive() })
        gates[2].complete(Unit)
        assertEquals("three", withTimeout(5_000L) { order.receive() })
        gates[3].complete(Unit)
        holders.forEach { it.await() }
        waiters.forEach { it.await() }

        // Queue cancellation: a cancelled waiter disappears without consuming
        // a permit or blocking the next waiter.
        val cancelScope = sessionTestGuard(sessionTestProvider("synthetic-a"), accountKey = "cancel-account").permitScope
        val cancelGates = List(4) { CompletableDeferred<Unit>() }
        val cancelStarted = List(4) { CompletableDeferred<Unit>() }
        val cancelHolders = cancelGates.mapIndexed { index, gate ->
            async(Dispatchers.Default) {
                governor.withBusinessPermit(cancelScope) {
                    cancelStarted[index].complete(Unit)
                    gate.await()
                }
            }
        }
        for (s in cancelStarted) withTimeout(5_000L) { s.await() }
        val cancelled = async(Dispatchers.Default, start = CoroutineStart.UNDISPATCHED) {
            governor.withBusinessPermit(cancelScope) { error("cancelled waiter must never acquire") }
        }
        val next = async(Dispatchers.Default, start = CoroutineStart.UNDISPATCHED) {
            governor.withBusinessPermit(cancelScope) { order.send("next") }
        }
        awaitSnapshot(governor, cancelScope) { it.businessWaiting == 2 }
        cancelled.cancelAndJoin()
        awaitSnapshot(governor, cancelScope) { it.businessWaiting == 1 }
        cancelGates[0].complete(Unit)
        assertEquals("next", withTimeout(5_000L) { order.receive() })
        next.await()
        for (gate in cancelGates.drop(1)) gate.complete(Unit)
        cancelHolders.forEach { it.await() }
        awaitSnapshot(governor, cancelScope) { it.businessActive == 0 && it.businessWaiting == 0 }
        Unit
    }

    @Test
    fun sharedGovernorKeepsProviderBudgetsSeparateAndSerialRunsBeforeSlots() = runBlocking {
        val governor = SessionConcurrencyGovernor()
        val providerA = sessionTestProvider("synthetic-a")
        val providerB = sessionTestProvider("synthetic-b")
        val scopeA = sessionTestGuard(providerA).permitScope
        val scopeB = sessionTestGuard(providerB).permitScope
        val gatesA = List(4) { CompletableDeferred<Unit>() }
        val startedA = List(4) { CompletableDeferred<Unit>() }
        val jobsA = gatesA.mapIndexed { index, gate ->
            async(Dispatchers.Default) {
                governor.withBusinessPermit(scopeA) {
                    startedA[index].complete(Unit)
                    gate.await()
                }
            }
        }
        for (s in startedA) withTimeout(5_000L) { s.await() }
        // Same accountKey on provider B still has its own 4 business and 2 auth permits.
        val bAuth = (0 until 2).map {
            async(Dispatchers.Default) {
                governor.withAuthenticationPermit(scopeB) { delay(20) }
            }
        }
        val bBusiness = async(Dispatchers.Default) {
            governor.withBusinessPermit(scopeB) { delay(20) }
        }
        withTimeout(5_000L) {
            bAuth.forEach { it.await() }
            bBusiness.await()
        }
        assertTrue(governor.snapshot(scopeB).businessActive == 0)
        assertTrue(governor.snapshot(scopeB).authActive == 0)

        val serialScope = sessionTestGuard(providerA, accountKey = "serial-account").permitScope
        val serialGate = CompletableDeferred<Unit>()
        val serialEntered = CompletableDeferred<Unit>()
        val first = async(Dispatchers.Default) {
            governor.withBusinessPermit(serialScope, serializationKey = "academic") {
                serialEntered.complete(Unit)
                serialGate.await()
            }
        }
        withTimeout(5_000L) { serialEntered.await() }
        val secondStarted = CompletableDeferred<Unit>()
        val second = async(Dispatchers.Default) {
            governor.withBusinessPermit(serialScope, serializationKey = "academic") {
                secondStarted.complete(Unit)
            }
        }
        delay(50)
        assertFalse(secondStarted.isCompleted)
        awaitSnapshot(governor, serialScope) {
            it.businessActive == 1 && it.serialActive == 1 && it.serialWaiting == 1
        }
        serialGate.complete(Unit)
        withTimeout(5_000L) { secondStarted.await() }
        first.await()
        second.await()
        for (gate in gatesA) gate.complete(Unit)
        jobsA.forEach { it.await() }
    }
}
