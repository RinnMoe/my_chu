package moe.rinn.mychu.typed

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.async
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import moe.rinn.mychu.HostEngineLifecycle
import moe.rinn.mychu.PendingReplyRegistry
import moe.rinn.mychu.shared.weather.CampusWeatherPort
import moe.rinn.mychu.shared.weather.WeatherCampusAuthorization
import moe.rinn.mychu.shared.weather.WeatherCampusGrant
import moe.rinn.mychu.shared.weather.WeatherObservation
import moe.rinn.mychu.shared.weather.WeatherReadFailure
import moe.rinn.mychu.shared.weather.WeatherReadResult
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class WeatherTypedAdapterTest {
    private val authorization = WeatherCampusAuthorizationDto(
        campusId = "weishui",
        registryReleaseId = "bundled",
        latitude = 34.37162,
        longitude = 108.89754,
    )

    @Test
    fun authorizationIsSequenceFencedAndNewEngineDoesNotInheritGrant(): Unit = runBlocking {
        val lifecycle = HostEngineLifecycle()
        val binding = lifecycle.attach {}
        val replies = PendingReplyRegistry()
        val port = FakePort()
        val adapter = WeatherTypedAdapter(port, lifecycle, binding, replies, this)

        assertEquals(
            WeatherResultCodeDto.AUTHORIZATION_REQUIRED,
            load(adapter, requestId = 1, campusId = "weishui").code,
        )
        assertEquals(0, port.reads)
        assertTrue(update(adapter, sequence = 1, protocolVersion = 1, authorization))
        assertEquals(WeatherResultCodeDto.OK, load(adapter, requestId = 2, campusId = "weishui").code)
        assertEquals(1, port.reads)

        assertFalse(update(adapter, sequence = 1, protocolVersion = 1, authorization))
        assertTrue(update(adapter, sequence = 2, protocolVersion = 1, authorization = null))
        // A stale allow after the newer deny cannot revive authorization.
        assertFalse(update(adapter, sequence = 1, protocolVersion = 1, authorization))
        assertEquals(
            WeatherResultCodeDto.AUTHORIZATION_REQUIRED,
            load(adapter, requestId = 3, campusId = "weishui").code,
        )

        assertTrue(update(adapter, sequence = 3, protocolVersion = 1, authorization))
        assertEquals(WeatherResultCodeDto.OK, load(adapter, requestId = 4, campusId = "weishui").code)
        adapter.close()
        waitUntil { port.active == null }

        val newBinding = lifecycle.attach {}
        val newAdapter = WeatherTypedAdapter(
            port,
            lifecycle,
            newBinding,
            PendingReplyRegistry(),
            this,
        )
        assertEquals(
            WeatherResultCodeDto.AUTHORIZATION_REQUIRED,
            load(newAdapter, requestId = 1, campusId = "weishui").code,
        )
        newAdapter.close()
        lifecycle.detach()
    }

    @Test
    fun invalidProtocolAndMalformedGrantCannotCreateAuthorization(): Unit = runBlocking {
        val lifecycle = HostEngineLifecycle()
        val binding = lifecycle.attach {}
        val port = FakePort()
        val adapter = WeatherTypedAdapter(
            port,
            lifecycle,
            binding,
            PendingReplyRegistry(),
            this,
        )
        val malformed = WeatherCampusAuthorizationDto(
            campusId = "weishui",
            registryReleaseId = "bundled",
            latitude = Double.NaN,
            longitude = 108.89754,
        )
        assertFalse(update(adapter, 1, 1, malformed))
        assertEquals(
            WeatherResultCodeDto.AUTHORIZATION_REQUIRED,
            load(adapter, requestId = 1, campusId = "weishui").code,
        )
        assertFalse(update(adapter, 2, 99, authorization))
        adapter.close()
        lifecycle.detach()
    }

    @Test
    fun repeatedGrantForSameTargetDoesNotCancelItsInFlightWaiters(): Unit = runBlocking {
        val lifecycle = HostEngineLifecycle()
        val binding = lifecycle.attach {}
        val port = FakePort().apply { gate = CompletableDeferred() }
        val adapter = WeatherTypedAdapter(
            port,
            lifecycle,
            binding,
            PendingReplyRegistry(),
            this,
        )
        assertTrue(update(adapter, 1, 1, authorization))
        val first = async { load(adapter, requestId = 1, campusId = "weishui") }
        withTimeout(2_000) { port.started.receive() }
        assertTrue(update(adapter, 2, 1, authorization))
        val second = async { load(adapter, requestId = 2, campusId = "weishui") }
        withTimeout(2_000) { port.started.receive() }
        assertEquals(1, port.authorizations)
        port.gate?.complete(WeatherReadResult.Success(WeatherObservation(20.0, 1)))
        assertEquals(WeatherResultCodeDto.OK, first.await().code)
        assertEquals(WeatherResultCodeDto.OK, second.await().code)
        assertEquals(0, port.cancelled)
        adapter.close()
        lifecycle.detach()
    }

    @Test
    fun lateOldJobCannotCompleteOrRemoveAReusedRequestId(): Unit = runBlocking {
        val lifecycle = HostEngineLifecycle()
        val binding = lifecycle.attach {}
        val port = NonCancellableGatedPort()
        val adapter = WeatherTypedAdapter(
            port,
            lifecycle,
            binding,
            PendingReplyRegistry(),
            this,
        )
        assertTrue(update(adapter, 1, 1, authorization))
        val first = async { load(adapter, requestId = 1, campusId = "weishui") }
        val oldGate = withTimeout(2_000) { port.started.receive() }
        adapter.cancelWeather(1L)
        assertEquals(WeatherResultCodeDto.CANCELLED, first.await().code)

        val second = async { load(adapter, requestId = 1, campusId = "weishui") }
        val newGate = withTimeout(2_000) { port.started.receive() }
        // Make the cancelled old job finish after a new request has reused id 1.
        oldGate.complete(WeatherReadResult.Success(WeatherObservation(99.0, 0)))
        delay(50)
        assertFalse(second.isCompleted)
        newGate.complete(WeatherReadResult.Success(WeatherObservation(33.0, 1)))
        val result = withTimeout(2_000) { second.await() }
        assertEquals(WeatherResultCodeDto.OK, result.code)
        assertEquals(33.0, result.temperatureC ?: Double.NaN, 0.0)
        adapter.close()
        lifecycle.detach()
    }

    private suspend fun update(
        adapter: WeatherTypedAdapter,
        sequence: Int,
        protocolVersion: Int,
        authorization: WeatherCampusAuthorizationDto?,
    ): Boolean {
        val reply = CompletableDeferred<Result<Boolean>>()
        adapter.updateAuthorization(sequence.toLong(), protocolVersion.toLong(), authorization) {
            reply.complete(it)
        }
        return withTimeout(2_000) { reply.await() }.getOrThrow()
    }

    private suspend fun load(
        adapter: WeatherTypedAdapter,
        requestId: Int,
        campusId: String,
    ): WeatherReadingDto {
        val reply = CompletableDeferred<Result<WeatherReadingDto>>()
        adapter.loadWeather(requestId.toLong(), 1L, campusId, false) { reply.complete(it) }
        return withTimeout(2_000) { reply.await() }.getOrThrow()
    }

    private suspend fun waitUntil(condition: () -> Boolean) {
        withTimeout(2_000) {
            while (!condition()) delay(10)
        }
    }

    private class FakePort : CampusWeatherPort {
        var active: WeatherCampusAuthorization? = null
        var reads = 0
        var authorizations = 0
        var cancelled = 0
        var gate: CompletableDeferred<WeatherReadResult>? = null
        val started = Channel<Unit>(Channel.UNLIMITED)
        private var token = 0L

        override suspend fun authorize(grant: WeatherCampusGrant): WeatherCampusAuthorization? {
            if (!grant.latitude.isFinite() || !grant.longitude.isFinite()) return null
            val next = WeatherCampusAuthorization(++token, grant)
            active = next
            authorizations++
            return next
        }

        override suspend fun revoke(authorization: WeatherCampusAuthorization) {
            if (active === authorization) active = null
        }

        override suspend fun read(
            authorization: WeatherCampusAuthorization,
            force: Boolean,
        ): WeatherReadResult {
            reads++
            if (active !== authorization) {
                return WeatherReadResult.Failure(WeatherReadFailure.AUTHORIZATION_REQUIRED)
            }
            val pendingGate = gate
            if (pendingGate != null) {
                started.trySend(Unit)
                return try {
                    pendingGate.await()
                } catch (cancelled: kotlinx.coroutines.CancellationException) {
                    this.cancelled++
                    throw cancelled
                }
            }
            return WeatherReadResult.Success(WeatherObservation(21.5, 2))
        }
    }

    private class NonCancellableGatedPort : CampusWeatherPort {
        val started = Channel<CompletableDeferred<WeatherReadResult>>(Channel.UNLIMITED)
        private var token = 0L
        private var active: WeatherCampusAuthorization? = null

        override suspend fun authorize(grant: WeatherCampusGrant): WeatherCampusAuthorization? {
            val next = WeatherCampusAuthorization(++token, grant)
            active = next
            return next
        }

        override suspend fun revoke(authorization: WeatherCampusAuthorization) {
            if (active === authorization) active = null
        }

        override suspend fun read(
            authorization: WeatherCampusAuthorization,
            force: Boolean,
        ): WeatherReadResult {
            if (active !== authorization) {
                return WeatherReadResult.Failure(WeatherReadFailure.AUTHORIZATION_REQUIRED)
            }
            val gate = CompletableDeferred<WeatherReadResult>()
            started.trySend(gate)
            return withContext(NonCancellable) { gate.await() }
        }
    }
}
