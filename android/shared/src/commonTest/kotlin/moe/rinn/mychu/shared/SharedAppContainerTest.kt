package moe.rinn.mychu.shared

import kotlin.concurrent.atomics.AtomicInt
import kotlin.concurrent.atomics.ExperimentalAtomicApi
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.runBlocking
import moe.rinn.mychu.shared.weather.CampusWeatherService
import moe.rinn.mychu.shared.weather.WeatherCampusGrant
import moe.rinn.mychu.shared.weather.WeatherReadFailure
import moe.rinn.mychu.shared.weather.WeatherTransport
import moe.rinn.mychu.shared.weather.WeatherTransportResult

/**
 * M1.1 acceptance for the shared container: it must keep the M0.1 bootstrap
 * contract, expose deterministic identity and close exactly once.
 */
class SharedAppContainerTest {
    @Test
    fun defaultContainerMirrorsTheBootstrapContract() {
        val container = SharedAppContainer()
        assertEquals(SharedBootstrap.MODULE_ID, container.moduleId)
        assertEquals(SharedBootstrap.MIGRATION_STAGE, container.migrationStage)
        assertEquals(SharedBootstrap.describe(), container.bootstrapIdentity)
        assertEquals(SharedBootstrap.describe(), container.describe())
        assertEquals(sharedPlatformName(), container.platformName)
    }

    @Test
    fun describeIsDeterministicAndHonoursTheInjectedPlatform() {
        val container = SharedAppContainer(platformName = "JvmHost")
        assertEquals("mychu-shared/M0.1@JvmHost", container.describe())
        assertEquals(container.describe(), container.describe())
        assertTrue(container.describe().endsWith("@JvmHost"))
        // Injecting a platform never rewrites the M0.1 bootstrap identity.
        assertEquals(SharedBootstrap.describe(), container.bootstrapIdentity)
    }

    @Test
    fun closeIsIdempotent() {
        val container = SharedAppContainer()
        assertFalse(container.isClosed)

        assertTrue(container.close())
        assertTrue(container.isClosed)

        assertFalse(container.close())
        assertFalse(container.close())
        assertTrue(container.isClosed)

        // Closing never changes the identity the container reports.
        assertEquals(SharedBootstrap.describe(), container.describe())
    }

    @Test
    fun containersDoNotShareLifecycleState() {
        val first = SharedAppContainer()
        val second = SharedAppContainer()
        assertTrue(first !== second)

        assertTrue(first.close())
        assertFalse(second.isClosed)
        assertTrue(second.close())
    }

    @OptIn(ExperimentalAtomicApi::class)
    @Test
    fun concurrentWeatherInitAndCloseCreatesAtMostOnceAndClosesEveryInstanceOnce() = runBlocking {
        repeat(50) {
            val createdCount = AtomicInt(0)
            val closedCount = AtomicInt(0)
            val container = SharedAppContainer(
                weatherFactory = {
                    createdCount.addAndFetch(1)
                    CampusWeatherService(
                        object : WeatherTransport {
                            override suspend fun fetchForecast(grant: WeatherCampusGrant): WeatherTransportResult =
                                WeatherTransportResult.Failure(WeatherReadFailure.UNAVAILABLE)

                            override fun close() {
                                closedCount.addAndFetch(1)
                            }
                        },
                    )
                },
            )
            val jobs = (0 until 8).map { index ->
                async(Dispatchers.Default) {
                    if (index == 4) {
                        container.close()
                    } else {
                        container.weather
                    }
                }
            }
            jobs.awaitAll()
            container.close()
            val created = createdCount.load()
            assertTrue(created <= 1, "expected factory called at most once, got $created")
            assertEquals(created, closedCount.load(), "expected every created instance closed exactly once")
        }
    }
}
