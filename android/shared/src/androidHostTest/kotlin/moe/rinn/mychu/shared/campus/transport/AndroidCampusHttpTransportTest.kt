package moe.rinn.mychu.shared.campus.transport

import com.sun.net.httpserver.HttpServer
import com.sun.net.httpserver.HttpsConfigurator
import com.sun.net.httpserver.HttpsServer
import java.net.InetSocketAddress
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import moe.rinn.mychu.shared.session.core.SessionHttpMethod
import moe.rinn.mychu.shared.session.core.SessionHttpRequest
import moe.rinn.mychu.shared.session.core.SessionProviderId
import moe.rinn.mychu.shared.session.core.SessionTransportFailureKind
import moe.rinn.mychu.shared.session.core.SessionTransportOutcome
import moe.rinn.mychu.shared.session.core.SessionUrl
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate

/**
 * Host JVM evidence for the Android actual transport's strict defaults. These
 * tests use only loopback synthetic HTTP servers; they never contact a campus
 * or Chaoxing endpoint. They are not Android device/API evidence.
 */
class AndroidCampusHttpTransportTest {
    private fun request(
        url: String,
        maxResponseBodyBytes: Int = 1_048_576,
    ) = SessionHttpRequest(
        providerId = SessionProviderId.trustedHostBinding("synthetic-host"),
        serviceId = "same-service",
        scopeKey = "/",
        method = SessionHttpMethod.GET,
        url = requireNotNull(SessionUrl.parse(url)),
        timeoutMs = 5_000L,
        maxResponseBodyBytes = maxResponseBodyBytes,
    )

    private fun daemonExecutor(name: String) = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, name).apply { isDaemon = true }
    }

    @Test
    fun selfSignedTlsIsRejectedByPlatformTrustAndNeverFallsBack() = runBlocking {
        val heldCertificate = HeldCertificate.Builder()
            .addSubjectAlternativeName("127.0.0.1")
            .build()
        val serverCertificates = HandshakeCertificates.Builder()
            .heldCertificate(heldCertificate)
            .build()
        val executor = daemonExecutor("campus-transport-tls-fixture")
        val server = HttpsServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.httpsConfigurator = HttpsConfigurator(serverCertificates.sslContext())
        server.createContext("/") { exchange ->
            try {
                exchange.sendResponseHeaders(200, -1)
            } finally {
                exchange.close()
            }
        }
        server.executor = executor
        server.start()
        try {
            val transport = AndroidCampusHttpTransport()
            try {
                val outcome = withTimeout(8_000L) {
                    transport.execute(request("https://127.0.0.1:${server.address.port}/v1/data"))
                }
                assertEquals(
                    SessionTransportOutcome.Failure(
                        SessionTransportFailureKind.TLS_REJECTED,
                        definitelyNotSent = false,
                    ),
                    outcome,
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
    fun redirectsAndServerErrorsAreReturnedOnceWithoutFollowingOrRetrying() = runBlocking {
        val hits = AtomicInteger(0)
        val followed = AtomicInteger(0)
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/redirect") { exchange ->
            hits.incrementAndGet()
            exchange.responseHeaders.add("Location", "/followed")
            try {
                exchange.sendResponseHeaders(302, -1)
            } finally {
                exchange.close()
            }
        }
        server.createContext("/followed") { exchange ->
            followed.incrementAndGet()
            try {
                exchange.sendResponseHeaders(200, -1)
            } finally {
                exchange.close()
            }
        }
        server.createContext("/error") { exchange ->
            hits.incrementAndGet()
            try {
                exchange.sendResponseHeaders(500, -1)
            } finally {
                exchange.close()
            }
        }
        server.start()
        try {
            val transport = AndroidCampusHttpTransport()
            try {
                val base = "http://127.0.0.1:${server.address.port}"
                val redirect = withTimeout(8_000L) { transport.execute(request("$base/redirect")) }
                val redirectResponse = (redirect as SessionTransportOutcome.Response).response
                assertEquals(302, redirectResponse.statusCode)
                assertEquals(0, followed.get())
                assertEquals(1, hits.get())

                val error = withTimeout(8_000L) { transport.execute(request("$base/error")) }
                assertEquals(500, (error as SessionTransportOutcome.Response).response.statusCode)
                assertEquals(2, hits.get())
            } finally {
                transport.close()
            }
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun responseBodyLimitIsEnforcedBeforeMaterializingOversizeBytes() = runBlocking {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/large") { exchange ->
            try {
                val body = ByteArray(64) { 'a'.code.toByte() }
                exchange.sendResponseHeaders(200, body.size.toLong())
                exchange.responseBody.use { it.write(body) }
            } finally {
                exchange.close()
            }
        }
        server.start()
        try {
            val transport = AndroidCampusHttpTransport()
            try {
                val outcome = withTimeout(8_000L) {
                    transport.execute(request("http://127.0.0.1:${server.address.port}/large", maxResponseBodyBytes = 16))
                }
                assertEquals(
                    SessionTransportOutcome.Failure(
                        SessionTransportFailureKind.RESPONSE_TOO_LARGE,
                        definitelyNotSent = false,
                    ),
                    outcome,
                )
            } finally {
                transport.close()
            }
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun okHttp503RetryAfterZeroCannotProduceASecondPhysicalRequest() = runBlocking {
        val hits = AtomicInteger(0)
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/retry-after") { exchange ->
            hits.incrementAndGet()
            exchange.responseHeaders.add("Retry-After", "0")
            try {
                exchange.sendResponseHeaders(503, -1)
            } finally {
                exchange.close()
            }
        }
        server.start()
        try {
            val transport = AndroidCampusHttpTransport()
            try {
                val outcome = withTimeout(8_000L) {
                    transport.execute(request("http://127.0.0.1:${server.address.port}/retry-after"))
                }
                // Either the single 503 response is surfaced or the one-shot
                // network interceptor aborts OkHttp's internal follow-up.
                when (outcome) {
                    is SessionTransportOutcome.Response ->
                        assertEquals(503, outcome.response.statusCode)
                    is SessionTransportOutcome.Failure ->
                        assertEquals(SessionTransportFailureKind.CONNECTION, outcome.kind)
                }
                assertEquals(1, hits.get(), "transport.execute caused more than one physical request")
            } finally {
                transport.close()
            }
        } finally {
            server.stop(0)
        }
    }
}
