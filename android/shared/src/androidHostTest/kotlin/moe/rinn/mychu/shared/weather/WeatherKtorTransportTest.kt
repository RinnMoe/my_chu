package moe.rinn.mychu.shared.weather

import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import io.ktor.utils.io.ByteChannel
import io.ktor.utils.io.writeByteArray
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout

class WeatherKtorTransportTest {
    private val grant = WeatherCampusGrant("weishui", "bundled", 34.37162, 108.89754)
    private val oversized = ByteArray((WEATHER_MAX_RESPONSE_BYTES + 128L).toInt()) { 'a'.code.toByte() }

    @Test
    fun oversizedStreamingBodyStopsAtTheBoundedReadLimit() = runBlocking {
        // The channel never closes on its own: a non-streaming/save-body path
        // would wait for EOF forever. Scoped streaming must return at 64 KiB+1.
        val channel = ByteChannel(autoFlush = true)
        val producer = launch {
            try {
                channel.writeByteArray(oversized)
                awaitCancellation()
            } catch (_: CancellationException) {
            } catch (_: Throwable) {
            }
        }
        val engine = MockEngine {
            respond(channel, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
        }
        val transport = KtorWeatherTransport(
            HttpClient(engine) {
                expectSuccess = false
                followRedirects = false
            },
        )
        try {
            assertEquals(
                WeatherTransportResult.Failure(WeatherReadFailure.MALFORMED_RESPONSE),
                withTimeout(2_000) { transport.fetchForecast(grant) },
            )
            assertTrue(channel.isClosedForRead)
            assertEquals(1, engine.requestHistory.size)
            assertTrue(engine.requestHistory.single().url.host == "api.open-meteo.com")
        } finally {
            transport.close()
            engine.close()
            producer.cancel()
        }
    }

    @Test
    fun nonOkStreamingResponseIsCancelledWithoutReadingItsBody() = runBlocking {
        val channel = ByteChannel(autoFlush = true)
        val producer = launch {
            try {
                channel.writeByteArray(oversized)
                awaitCancellation()
            } catch (_: CancellationException) {
            } catch (_: Throwable) {
            }
        }
        val engine = MockEngine {
            respond(channel, HttpStatusCode.TooManyRequests)
        }
        val transport = KtorWeatherTransport(
            HttpClient(engine) {
                expectSuccess = false
                followRedirects = false
            },
        )
        try {
            assertEquals(
                WeatherTransportResult.Failure(WeatherReadFailure.HTTP_RATE_LIMITED, 429),
                withTimeout(2_000) { transport.fetchForecast(grant) },
            )
            assertTrue(channel.isClosedForRead)
        } finally {
            transport.close()
            engine.close()
            producer.cancel()
        }
    }
}
