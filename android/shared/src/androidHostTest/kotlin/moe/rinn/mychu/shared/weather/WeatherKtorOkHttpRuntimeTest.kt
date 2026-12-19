package moe.rinn.mychu.shared.weather

import com.sun.net.httpserver.HttpExchange
import com.sun.net.httpserver.HttpServer
import com.sun.net.httpserver.HttpsConfigurator
import com.sun.net.httpserver.HttpsServer
import io.ktor.client.HttpClient
import io.ktor.client.engine.okhttp.OkHttp
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.UnknownHostException
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.Dns
import okhttp3.Interceptor
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate

/**
 * Actual Ktor Client + OkHttp engine runtime evidence on the JVM host.
 *
 * Production still uses the fixed Open-Meteo HTTPS URL and normal TLS trust.
 * Only these test clients add a local route/DNS/engine interceptor; the local
 * server is reached through the real OkHttp socket stack. No production URL
 * override or TLS bypass is introduced.
 */
class WeatherKtorOkHttpRuntimeTest {
    private val grant = WeatherCampusGrant("weishui", "bundled", 34.37162, 108.89754)
    private val validBody = """{"current":{"temperature_2m":26.5,"weather_code":1}}"""

    @Test
    fun realKtorOkHttpNormalRequestUsesTheFixedContractAndParsesResponse() = runBlocking {
        val observed = CopyOnWriteArrayList<ObservedRequest>()
        FixtureServer { exchange -> respond(exchange, 200, validBody) }.use { server ->
            val transport = KtorWeatherTransport(rewritingClient(server.port, observed))
            val service = CampusWeatherService(transport)
            try {
                val authorization = assertNotNull(service.authorize(grant))
                val result = withTimeout(5_000) { service.read(authorization) }
                val success = assertIs<WeatherReadResult.Success>(result)
                assertEquals(26.5, success.observation.temperatureC, 0.0)
                assertEquals(1, success.observation.weatherCode)
                assertEquals(1, server.hits.get())

                val request = observed.single()
                assertEquals("GET", request.method)
                assertEquals("https", request.scheme)
                assertEquals("api.open-meteo.com", request.host)
                assertEquals("/v1/forecast", request.path)
                assertEquals("application/json", request.accept)
                assertEquals("34.37162", request.latitude)
                assertEquals("108.89754", request.longitude)
                assertEquals("temperature_2m,weather_code", request.current)
                assertEquals("Asia/Shanghai", request.timezone)
            } finally {
                service.close()
            }
        }
    }

    @Test
    fun realOkHttpDnsOfflineMapsToConnectionFailure() = runBlocking {
        val client = HttpClient(OkHttp) {
            applyWeatherTransportPolicy()
            engine {
                config {
                    dns(object : Dns {
                        override fun lookup(hostname: String): List<InetAddress> {
                            throw UnknownHostException("offline fixture")
                        }
                    })
                }
            }
        }
        val transport = KtorWeatherTransport(client)
        try {
            assertEquals(
                WeatherTransportResult.Failure(WeatherReadFailure.CONNECTION),
                withTimeout(5_000) { transport.fetchForecast(grant) },
            )
        } finally {
            transport.close()
        }
    }

    @Test
    fun realOkHttpConnectionRefusedMapsToConnectionFailure() = runBlocking {
        val closedPort = ServerSocket(0).use { it.localPort }
        val transport = KtorWeatherTransport(rewritingClient(closedPort))
        try {
            assertEquals(
                WeatherTransportResult.Failure(WeatherReadFailure.CONNECTION),
                withTimeout(5_000) { transport.fetchForecast(grant) },
            )
        } finally {
            transport.close()
        }
    }

    @Test
    fun realKtorOkHttpHttpServerErrorAndMalformedJsonMapToFiniteFailures() = runBlocking {
        FixtureServer { exchange -> respond(exchange, 503, "unavailable") }.use { server ->
            val transport = KtorWeatherTransport(rewritingClient(server.port))
            try {
                assertEquals(
                    WeatherTransportResult.Failure(WeatherReadFailure.HTTP_SERVER, 503),
                    withTimeout(5_000) { transport.fetchForecast(grant) },
                )
            } finally {
                transport.close()
            }
        }
        FixtureServer { exchange -> respond(exchange, 200, """{"current":{"temperature_2m":""") }.use { server ->
            val transport = KtorWeatherTransport(rewritingClient(server.port))
            val service = CampusWeatherService(transport)
            try {
                val authorization = assertNotNull(service.authorize(grant))
                assertEquals(
                    WeatherReadResult.Failure(WeatherReadFailure.MALFORMED_RESPONSE),
                    withTimeout(5_000) { service.read(authorization) },
                )
            } finally {
                service.close()
            }
        }
    }

    @Test
    fun realOkHttpSelfSignedTlsRejectedAsTls() = runBlocking {
        val heldCertificate = HeldCertificate.Builder()
            .addSubjectAlternativeName("127.0.0.1")
            .build()
        val serverCertificates = HandshakeCertificates.Builder()
            .heldCertificate(heldCertificate)
            .build()
        val executor = daemonExecutor("weather-tls-fixture")
        val server = HttpsServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.httpsConfigurator = HttpsConfigurator(serverCertificates.sslContext())
        server.createContext("/") { exchange ->
            try {
                respond(exchange, 200, validBody)
            } finally {
                exchange.close()
            }
        }
        server.executor = executor
        server.start()
        try {
            val port = server.address.port
            val transport = KtorWeatherTransport(rewritingClient(port, scheme = "https"))
            try {
                assertEquals(
                    WeatherTransportResult.Failure(WeatherReadFailure.TLS),
                    withTimeout(5_000) { transport.fetchForecast(grant) },
                )
            } finally {
                transport.close()
            }
        } finally {
            server.stop(0)
            executor.shutdownNow()
        }
    }

    @Test
    fun realOkHttpSlowResponseStillFailsAtTheEightSecondTotalBudget() = runBlocking {
        SlowBodyFixture(chunkBytes = 64, intervalMillis = 100).use { fixture ->
            val service = CampusWeatherService(KtorWeatherTransport(rewritingClient(fixture.port)))
            try {
                val authorization = assertNotNull(service.authorize(grant))
                val startedAt = System.nanoTime()
                val pending = async(start = CoroutineStart.UNDISPATCHED) {
                    service.read(authorization)
                }
                assertTrue(
                    fixture.started.await(3, TimeUnit.SECONDS),
                    "slow fixture did not start: ${fixture.handlerFailure.get()}",
                )
                val result = withTimeout(15_000) { pending.await() } as WeatherReadResult.Failure
                val elapsedMillis = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - startedAt)
                assertEquals(WeatherReadFailure.TIMEOUT, result.reason)
                assertTrue(elapsedMillis >= 7_500, "timeout fired too early: $elapsedMillis ms")
                assertTrue(elapsedMillis < 12_000, "timeout exceeded total budget: $elapsedMillis ms")
                assertTrue(fixture.disconnected.await(3, TimeUnit.SECONDS))
            } finally {
                service.close()
            }
        }
    }

    @Test
    fun cancellingLastWaiterStopsTheRealOkHttpTransport() = runBlocking {
        SlowBodyFixture(chunkBytes = 16 * 1024, intervalMillis = 25).use { fixture ->
            val service = CampusWeatherService(KtorWeatherTransport(rewritingClient(fixture.port)))
            try {
                val authorization = assertNotNull(service.authorize(grant))
                val pending = async(start = CoroutineStart.UNDISPATCHED) {
                    service.read(authorization)
                }
                assertTrue(
                    fixture.started.await(3, TimeUnit.SECONDS),
                    "slow fixture did not start: ${fixture.handlerFailure.get()}",
                )
                pending.cancelAndJoin()
                assertTrue(
                    fixture.disconnected.await(5, TimeUnit.SECONDS),
                    "cancelled OkHttp call did not close its transport",
                )
            } finally {
                service.close()
            }
        }
    }

    @Test
    fun privacyRevocationStopsTheRealOkHttpTransport() = runBlocking {
        SlowBodyFixture(chunkBytes = 16 * 1024, intervalMillis = 25).use { fixture ->
            val service = CampusWeatherService(KtorWeatherTransport(rewritingClient(fixture.port)))
            try {
                val authorization = assertNotNull(service.authorize(grant))
                val pending = async(start = CoroutineStart.UNDISPATCHED) {
                    service.read(authorization)
                }
                assertTrue(
                    fixture.started.await(3, TimeUnit.SECONDS),
                    "slow fixture did not start: ${fixture.handlerFailure.get()}",
                )
                service.revoke(authorization)
                val result = withTimeout(5_000) { pending.await() } as WeatherReadResult.Failure
                assertEquals(WeatherReadFailure.CANCELLED, result.reason)
                assertTrue(
                    fixture.disconnected.await(5, TimeUnit.SECONDS),
                    "revoked OkHttp call did not close its transport",
                )
            } finally {
                service.close()
            }
        }
    }

    private fun rewritingClient(
        port: Int,
        observed: MutableList<ObservedRequest>? = null,
        scheme: String = "http",
    ): HttpClient = HttpClient(OkHttp) {
        applyWeatherTransportPolicy()
        engine {
            addInterceptor(Interceptor { chain ->
                val request = chain.request()
                observed?.add(
                    ObservedRequest(
                        method = request.method,
                        scheme = request.url.scheme,
                        host = request.url.host,
                        path = request.url.encodedPath,
                        accept = request.header("Accept"),
                        latitude = request.url.queryParameter("latitude"),
                        longitude = request.url.queryParameter("longitude"),
                        current = request.url.queryParameter("current"),
                        timezone = request.url.queryParameter("timezone"),
                    ),
                )
                val rewritten = request.url.newBuilder()
                    .scheme(scheme)
                    .host("127.0.0.1")
                    .port(port)
                    .build()
                chain.proceed(request.newBuilder().url(rewritten).build())
            })
        }
    }

    private data class ObservedRequest(
        val method: String,
        val scheme: String,
        val host: String,
        val path: String,
        val accept: String?,
        val latitude: String?,
        val longitude: String?,
        val current: String?,
        val timezone: String?,
    )

    private class FixtureServer(handler: (HttpExchange) -> Unit) : AutoCloseable {
        val hits = AtomicInteger(0)
        private val executor = daemonExecutor("weather-http-fixture")
        private val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)

        init {
            server.createContext("/") { exchange ->
                hits.incrementAndGet()
                try {
                    handler(exchange)
                } finally {
                    exchange.close()
                }
            }
            server.executor = executor
            server.start()
        }

        val port: Int get() = server.address.port

        override fun close() {
            server.stop(0)
            executor.shutdownNow()
        }
    }

    /**
     * Sends a 200 chunked response and keeps sending tiny chunks without EOF.
     * A successful timeout/cancel closes the socket, which surfaces as an
     * IOException on the server's next write and completes [disconnected].
     */
    private class SlowBodyFixture(
        private val chunkBytes: Int,
        private val intervalMillis: Long,
    ) : AutoCloseable {
        val started = CountDownLatch(1)
        val disconnected = CountDownLatch(1)
        val handlerFailure = AtomicReference<Throwable?>(null)
        private val stopped = AtomicBoolean(false)
        private val executor = daemonExecutor("weather-slow-body-fixture")
        private val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)

        init {
            server.createContext("/") { exchange ->
                try {
                    exchange.responseHeaders.add("Content-Type", "application/json")
                    exchange.sendResponseHeaders(200, 0)
                    exchange.responseBody.use { out ->
                        out.write("""{"current":{"temperature_2m":""".toByteArray())
                        out.flush()
                        started.countDown()
                        val chunk = ByteArray(chunkBytes) { ' '.code.toByte() }
                        while (!stopped.get() && !Thread.currentThread().isInterrupted) {
                            out.write(chunk)
                            out.flush()
                            Thread.sleep(intervalMillis)
                        }
                    }
                } catch (_: IOException) {
                    disconnected.countDown()
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                } catch (error: Throwable) {
                    handlerFailure.set(error)
                } finally {
                    exchange.close()
                }
            }
            server.executor = executor
            server.start()
        }

        val port: Int get() = server.address.port

        override fun close() {
            stopped.set(true)
            server.stop(0)
            executor.shutdownNow()
        }
    }

    private companion object {
        fun daemonExecutor(name: String) = Executors.newCachedThreadPool { runnable ->
            Thread(runnable, name).apply { isDaemon = true }
        }

        fun respond(exchange: HttpExchange, status: Int, body: String) {
            val bytes = body.toByteArray(Charsets.UTF_8)
            exchange.responseHeaders.add("Content-Type", "application/json")
            exchange.sendResponseHeaders(status, bytes.size.toLong())
            exchange.responseBody.use { it.write(bytes) }
        }
    }
}
