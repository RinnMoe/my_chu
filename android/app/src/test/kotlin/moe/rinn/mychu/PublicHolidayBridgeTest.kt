package moe.rinn.mychu

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield
import moe.rinn.mychu.shared.holidays.HolidayEndpoint
import moe.rinn.mychu.shared.holidays.PublicHolidayIo
import moe.rinn.mychu.shared.holidays.PublicHolidayService
import moe.rinn.mychu.typed.HolidayNetworkAuthorization
import moe.rinn.mychu.typed.PublicHolidayFlutterApi
import moe.rinn.mychu.typed.PublicHolidayHostApi
import moe.rinn.mychu.typed.PublicHolidayQueryDto
import moe.rinn.mychu.typed.PublicHolidayRangeDto
import moe.rinn.mychu.typed.PublicHolidaySourceDto
import moe.rinn.mychu.typed.PublicHolidayTypedAdapter
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PublicHolidayBridgeTest {
    @Test
    fun oldBindingAndCancelledWaitersCannotConsumeNewBindingReply(): Unit = runBlocking {
        withTimeout(5_000) {
            val scope = CoroutineScope(coroutineContext + SupervisorJob())
            try {
                val io = Io()
                val lifecycle = HostEngineLifecycle()
                val service = PublicHolidayService(scope, io)
                val old = bind(lifecycle, service, scope, io)
                old.send("subscribe", 2L).await()
                old.send("updateAuthorization", 1L, true).await()
                val abandoned = old.range(1)
                io.started.await()
                assertEquals("HOLIDAY_INVALID_REQUEST", old.range(1).await().first())
                old.send("cancelRange", 1L).await()
                assertEquals("HOLIDAY_CANCELLED", abandoned.await().first())
                val detached = old.range(1)
                val next = bind(lifecycle, service, scope, io)
                assertFalse(old.messenger.isRegistered(channel("loadRange")))
                assertEquals(0, old.replies.pendingCount)
                assertEquals(listOf(0L), next.send("subscribe", 2L).await())
                assertEquals(null, io.authorization())
                val lateGrant = runCatching { old.adapter.updateAuthorization(99L, true) }
                assertTrue(lateGrant.isFailure)
                val active = next.range(1)
                io.body.complete("""{"year":2030,"papers":[],"days":[]}""")
                val result = active.await().single() as PublicHolidayRangeDto
                assertEquals(PublicHolidaySourceDto.UNAVAILABLE, result.years.single().source)
                assertFalse(detached.isCompleted)
                assertEquals(1, io.fetches)
                assertEquals(0, next.replies.pendingCount)
                assertEquals(listOf(0L), next.send("subscribe", 2L).await())
                next.send("updateAuthorization", 2L, false).await()
                next.send("updateAuthorization", 1L, true).await()
                assertEquals(null, io.authorization())
                next.send("updateAuthorization", 3L, true).await()
                assertEquals(PublicHolidaySourceDto.REMOTE,
                    (next.range(2).await().single() as PublicHolidayRangeDto).years.single().source)
                assertEquals(2, io.fetches)
                assertTrue(old.messenger.sentChannels.isEmpty())
                lifecycle.detach()
            } finally {
                scope.cancel()
            }
        }
    }

    @Test
    fun offlineModeDoesNotOpenNetworkAndReportsAnUnavailableYear(): Unit = runBlocking {
        val io = Io()
        val lifecycle = HostEngineLifecycle()
        val scope = CoroutineScope(coroutineContext + SupervisorJob())
        try {
            val target = bind(lifecycle, PublicHolidayService(scope, io), scope, io)
            assertEquals("TYPED_PROTOCOL_MISMATCH", target.send("subscribe", 99L).await().first())
            assertEquals(listOf(0L), target.send("subscribe", 2L).await())
            val result = target.range(1, PublicHolidayQueryDto.OFFLINE).await().single() as PublicHolidayRangeDto
            assertEquals(PublicHolidaySourceDto.UNAVAILABLE, result.years.single().source)
            assertEquals(0, io.fetches)
            lifecycle.detach()
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun invalidBindingClosesGrantEvenBeforeTeardownRuns() {
        val lifecycle = HostEngineLifecycle()
        val gate = HolidayNetworkAuthorization()
        val binding = lifecycle.attach {
            assertEquals(null, gate.current())
        }
        gate.setAllowed(true) { lifecycle.isCurrent(binding) }
        val grant = checkNotNull(gate.current())
        lifecycle.attach {}
        assertFalse(gate.publishIfCurrent(grant) { error("stale publication") })
    }

    @Test
    fun timedOutWorkStillCountsAgainstCapacityAcrossEngines(): Unit = runBlocking {
        withTimeout(5_000) {
            val scope = CoroutineScope(coroutineContext + SupervisorJob())
            try {
                val io = Io()
                val lifecycle = HostEngineLifecycle()
                val service = PublicHolidayService(scope, io)
                val old = bind(lifecycle, service, scope, io, responseBudgetMillis = 100)
                old.send("subscribe", 2L).await()
                old.send("updateAuthorization", 1L, true).await()
                val pending = (2030..2035).map { year -> old.range(year.toLong(), year = year) }
                io.threeStarted.await()
                pending.forEach { assertEquals("HOLIDAY_TIMEOUT", it.await().first()) }

                val next = bind(lifecycle, service, scope, io)
                next.send("subscribe", 2L).await()
                next.send("updateAuthorization", 1L, true).await()
                assertEquals("HOLIDAY_BUSY", next.range(1, year = 2036).await().first())
                assertEquals(3, io.fetches)
                io.body.complete("""{"year":2030,"papers":[],"days":[]}""")
                var requestId = 2L
                while (true) {
                    val response = next.range(requestId++, year = 2036).await().first()
                    if (response is PublicHolidayRangeDto) {
                        assertEquals(PublicHolidaySourceDto.REMOTE, response.years.single().source)
                        break
                    }
                    assertEquals("HOLIDAY_BUSY", response)
                    yield()
                }
                assertEquals(4, io.fetches)
                lifecycle.detach()
            } finally {
                scope.cancel()
            }
        }
    }

    private fun bind(
        lifecycle: HostEngineLifecycle,
        service: PublicHolidayService,
        scope: CoroutineScope,
        io: Io,
        responseBudgetMillis: Long = 35_000L,
    ): Engine {
        val engine = Engine()
        lateinit var adapter: PublicHolidayTypedAdapter
        val binding = lifecycle.attach {
            engine.replies.clear()
            PublicHolidayHostApi.setUp(engine.messenger, null)
            adapter.close()
        }
        adapter = PublicHolidayTypedAdapter(
            service, { io.gate.setAllowed(it) { lifecycle.isCurrent(binding) } },
            PublicHolidayFlutterApi(engine.messenger), lifecycle, binding, engine.replies, scope, responseBudgetMillis,
        )
        engine.adapter = adapter
        PublicHolidayHostApi.setUp(engine.messenger, adapter)
        return engine
    }

    private class Engine {
        lateinit var adapter: PublicHolidayTypedAdapter
        val replies = PendingReplyRegistry()
        val messenger = FakeBinaryMessenger().apply {
            sendReply = PublicHolidayFlutterApi.codec.encodeMessage(emptyList<Any?>())
        }

        fun range(id: Long, query: PublicHolidayQueryDto = PublicHolidayQueryDto.ONLINE, year: Int = 2030) =
            send("loadRange", id, "$year-01-01", "$year-01-01", query)

        fun send(method: String, vararg args: Any): CompletableDeferred<List<*>> {
            val response = CompletableDeferred<List<*>>()
            checkNotNull(messenger.handler(channel(method))).onMessage(
                FakeBinaryMessenger.asWire(PublicHolidayHostApi.codec.encodeMessage(args.toList())),
            ) { reply ->
                response.complete(PublicHolidayHostApi.codec.decodeMessage(FakeBinaryMessenger.asWire(reply)) as List<*>)
            }
            return response
        }
    }

    private class Io : PublicHolidayIo {
        val started = CompletableDeferred<Unit>()
        val threeStarted = CompletableDeferred<Unit>()
        val body = CompletableDeferred<String>()
        var fetches = 0
        override suspend fun readAsset(year: Int): String? = null
        override suspend fun readCache(key: String): String? = null
        val gate = HolidayNetworkAuthorization()
        override suspend fun writeCache(key: String, value: String, authorization: Long) = true
        override fun authorization() = gate.current()
        override fun publishIfAuthorized(authorization: Long, publish: () -> Unit) =
            gate.publishIfCurrent(authorization, publish)
        override fun reportFailure(reason: String, cause: Exception?) = Unit

        override suspend fun fetch(endpoint: HolidayEndpoint, year: Int, authorization: Long): String {
            fetches++
            started.complete(Unit)
            if (fetches == 3) threeStarted.complete(Unit)
            return body.await().replace("2030", year.toString())
        }
    }

    private companion object {
        fun channel(method: String) = "dev.flutter.pigeon.mychu.PublicHolidayHostApi.$method"
    }
}
