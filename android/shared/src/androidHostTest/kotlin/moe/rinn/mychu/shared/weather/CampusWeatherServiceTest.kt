package moe.rinn.mychu.shared.weather

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertSame
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import moe.rinn.mychu.shared.SharedAppContainer
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class CampusWeatherServiceTest {
    private val grant = WeatherCampusGrant("weishui", "bundled", 34.37162, 108.89754)
    private val otherGrant = WeatherCampusGrant("beiyuan", "bundled", 34.23445, 108.95288)
    private val successBody = """{"current":{"temperature_2m":28.5,"weather_code":2}}"""

    @Test
    fun authorizedReadsShareOneFlightAndUseTheBoundedCache() = runBlocking {
        val transport = GatedTransport()
        val service = CampusWeatherService(transport)
        try {
            val authorization = assertNotNull(service.authorize(grant))
            val first = async { service.read(authorization) }
            val firstGate = withTimeout(2_000) { transport.started.receive() }
            val second = async { service.read(authorization) }
            // Both waiters must observe the same in-flight job.
            delay(50)
            assertEquals(1, transport.calls)
            firstGate.complete(WeatherTransportResult.Success(successBody))
            val firstResult = first.await() as WeatherReadResult.Success
            val secondResult = second.await() as WeatherReadResult.Success
            assertEquals(28.5, firstResult.observation.temperatureC)
            assertEquals(2, firstResult.observation.weatherCode)
            assertEquals(firstResult, secondResult)
            assertEquals(1, transport.calls)

            val cached = service.read(authorization) as WeatherReadResult.Success
            assertEquals(28.5, cached.observation.temperatureC)
            assertEquals(1, transport.calls)

            val forced = async { service.read(authorization, force = true) }
            val forceGate = withTimeout(2_000) { transport.started.receive() }
            forceGate.complete(WeatherTransportResult.Success(successBody.replace("28.5", "30.0")))
            assertEquals(30.0, (forced.await() as WeatherReadResult.Success).observation.temperatureC)
            assertEquals(2, transport.calls)
        } finally {
            service.close()
        }
        assertTrue(transport.closed)
    }

    @Test
    fun revokeCancelsWaitersAndNewAuthorizationCannotConsumeOldFlight() = runBlocking {
        val transport = GatedTransport()
        val service = CampusWeatherService(transport)
        try {
            val oldAuthorization = assertNotNull(service.authorize(grant))
            val oldRead = async { service.read(oldAuthorization) }
            val oldGate = withTimeout(2_000) { transport.started.receive() }

            service.revoke(oldAuthorization)
            assertEquals(
                WeatherReadFailure.CANCELLED,
                (oldRead.await() as WeatherReadResult.Failure).reason,
            )
            withTimeout(2_000) { transport.cancelled.receive() }

            val newAuthorization = assertNotNull(service.authorize(otherGrant))
            val newRead = async { service.read(newAuthorization) }
            val newGate = withTimeout(2_000) { transport.started.receive() }
            // Completing the retired flight must not install its result or clear the new flight.
            oldGate.complete(WeatherTransportResult.Success(successBody.replace("28.5", "99.0")))
            newGate.complete(WeatherTransportResult.Success(successBody.replace("28.5", "17.0")))
            val result = newRead.await() as WeatherReadResult.Success
            assertEquals(17.0, result.observation.temperatureC)
            assertEquals(
                WeatherReadFailure.AUTHORIZATION_REQUIRED,
                (service.read(oldAuthorization) as WeatherReadResult.Failure).reason,
            )
        } finally {
            service.close()
        }
    }

    @Test
    fun lastWaiterCancellationCancelsOnlyItsFlight() = runBlocking {
        val transport = GatedTransport()
        val service = CampusWeatherService(transport)
        try {
            val authorization = assertNotNull(service.authorize(grant))
            val read = async { service.read(authorization) }
            val retiedGate = withTimeout(2_000) { transport.started.receive() }
            read.cancelAndJoin()
            withTimeout(2_000) { transport.cancelled.receive() }
            val retry = async { service.read(authorization) }
            val retryGate = withTimeout(2_000) { transport.started.receive() }
            retiedGate.complete(WeatherTransportResult.Success(successBody.replace("28.5", "99.0")))
            delay(50)
            assertTrue(!retry.isCompleted)
            retryGate.complete(WeatherTransportResult.Success(successBody.replace("28.5", "16.0")))
            assertEquals(16.0, (retry.await() as WeatherReadResult.Success).observation.temperatureC)
            assertEquals(2, transport.calls)
        } finally {
            service.close()
        }
    }

    @Test
    fun invalidAuthorizationIsRejectedWithoutNetworkAndContainerClosesOnlyCreatedService() = runBlocking {
        val transport = GatedTransport()
        var created = 0
        val container = SharedAppContainer(
            weatherFactory = {
                created++
                CampusWeatherService(transport)
            },
        )
        val first = assertNotNull(container.weather)
        assertEquals(1, created)
        assertSame(first, container.weather)
        assertEquals(1, created)
        val invalid = grant.copy(latitude = Double.NaN)
        assertNull(container.weather?.authorize(invalid))
        assertEquals(0, transport.calls)
        assertTrue(container.close())
        assertEquals(true, transport.closed)
        assertNull(container.weather)
        assertEquals(1, created)

        var neverCreated = 0
        val unused = SharedAppContainer(
            weatherFactory = {
                neverCreated++
                error("close must not initialize the disabled pilot")
            },
        )
        assertTrue(unused.close())
        assertEquals(0, neverCreated)
    }

    @Test
    fun closeCompletesQueuedAndInflightWaitsWithoutNetworkCompletion() = runBlocking {
        val transport = GatedTransport()
        val service = CampusWeatherService(transport)
        try {
            val authorization = assertNotNull(service.authorize(grant))
            val first = async { service.read(authorization) }
            withTimeout(2_000) { transport.started.receive() }
            val second = async { service.read(authorization) }
            delay(50)
            assertEquals(1, transport.calls)

            service.close()

            assertEquals(
                WeatherReadFailure.CANCELLED,
                (withTimeout(2_000) { first.await() } as WeatherReadResult.Failure).reason,
            )
            assertEquals(
                WeatherReadFailure.CANCELLED,
                (withTimeout(2_000) { second.await() } as WeatherReadResult.Failure).reason,
            )
            withTimeout(2_000) { transport.cancelled.receive() }
            assertTrue(transport.closed)
            assertNull(service.authorize(grant))
        } finally {
            service.close()
        }
    }

    @Test
    fun closeDuringMaterializationReturnsImmediatelyAndReleasesCreatedServiceOnce() {
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)
        val executor = Executors.newSingleThreadExecutor()
        val transport = GatedTransport()
        val container = SharedAppContainer(
            weatherFactory = {
                entered.countDown()
                check(release.await(5, TimeUnit.SECONDS))
                CampusWeatherService(transport)
            },
        )
        val creator = executor.submit<CampusWeatherService?> { container.weather }
        try {
            assertTrue(entered.await(2, TimeUnit.SECONDS))
            val started = System.nanoTime()
            assertTrue(container.close())
            val elapsedMillis = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - started)
            assertTrue(elapsedMillis < 1_000, "close blocked on the in-progress factory")

            release.countDown()
            assertNull(creator.get(2, TimeUnit.SECONDS))
            assertEquals(1, transport.closeCalls)
            assertNull(container.weather)
            assertFalse(container.close())
            assertEquals(1, transport.closeCalls)
        } finally {
            release.countDown()
            executor.shutdownNow()
        }
    }

    private class GatedTransport : WeatherTransport {
        val started = Channel<CompletableDeferred<WeatherTransportResult>>(Channel.UNLIMITED)
        val cancelled = Channel<Unit>(Channel.UNLIMITED)
        var calls = 0
        var closed = false
        var closeCalls = 0

        override suspend fun fetchForecast(grant: WeatherCampusGrant): WeatherTransportResult {
            calls++
            val gate = CompletableDeferred<WeatherTransportResult>()
            started.trySend(gate)
            return try {
                gate.await()
            } catch (error: kotlinx.coroutines.CancellationException) {
                cancelled.trySend(Unit)
                throw error
            }
        }

        override fun close() {
            closed = true
            closeCalls++
        }
    }
}
