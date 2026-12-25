package moe.rinn.mychu.shared.chaoxing.transport

import com.sun.net.httpserver.HttpServer
import java.io.File
import java.net.InetSocketAddress
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import kotlinx.coroutines.runBlocking
import moe.rinn.mychu.shared.session.core.SessionHttpMethod
import moe.rinn.mychu.shared.session.core.SessionHttpRequest
import moe.rinn.mychu.shared.session.core.SessionNetworkDecision
import moe.rinn.mychu.shared.session.core.SessionNetworkRejectReason
import moe.rinn.mychu.shared.session.core.SessionTransportFailureKind
import moe.rinn.mychu.shared.session.core.SessionTransportOutcome
import moe.rinn.mychu.shared.session.core.SessionUrl
import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingSessionProvider

class AndroidChaoxingHttpTransportTest {
    private fun request(
        url: String,
        maxBytes: Int = 1_048_576,
        method: SessionHttpMethod = SessionHttpMethod.GET,
    ) = SessionHttpRequest(
        providerId = ChaoxingSessionProvider.id,
        serviceId = ChaoxingServiceId.COURSES.value,
        scopeKey = "/",
        method = method,
        url = SessionUrl.parse(url)!!,
        timeoutMs = 5_000L,
        maxResponseBodyBytes = maxBytes,
    )

    private fun daemonExecutor() = Executors.newSingleThreadExecutor { r ->
        Thread(r, "chaoxing-http-test").apply { isDaemon = true }
    }

    @Test
    fun okHttpClientConfigurationDisablesRedirectsAndRetriesAndUsesPlatformTrust() {
        val client = createChaoxingOkHttpClient()
        assertFalse(client.followRedirects)
        assertFalse(client.followSslRedirects)
        assertFalse(client.retryOnConnectionFailure)
        assertEquals(okhttp3.CookieJar.NO_COOKIES, client.cookieJar)
        assertTrue(client.networkInterceptors.size >= 1)
    }

    @Test
    fun loopbackRedirectIsNotFollowedAndBodyLimitAndPlaintextPolicyAreEnforced() = runBlocking {
        val hits = AtomicInteger(0)
        val executor = daemonExecutor()
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/redirect") { exchange ->
            hits.incrementAndGet()
            exchange.responseHeaders.add("Location", "https://mooc1-api.chaoxing.com/mycourse/backclazzdata")
            exchange.sendResponseHeaders(302, 0)
            exchange.responseBody.write("redirect-body".encodeToByteArray())
            exchange.close()
        }
        server.createContext("/big") { exchange ->
            hits.incrementAndGet()
            val payload = ByteArray(64 * 1024) { 'x'.code.toByte() }
            exchange.sendResponseHeaders(200, payload.size.toLong())
            exchange.responseBody.write(payload)
            exchange.close()
        }
        server.executor = executor
        server.start()
        try {
            val transport = AndroidChaoxingHttpTransport()
            try {
                // Loopback HTTP directly against physical client: 3xx is returned with empty body, never followed.
                val redirectOutcome = transport.execute(request("http://127.0.0.1:${server.address.port}/redirect"))
                // Plaintext is rejected by transport itself for non-https.
                assertEquals(
                    SessionTransportOutcome.Failure(SessionTransportFailureKind.PROTOCOL_ERROR, true),
                    redirectOutcome,
                )
                assertEquals(0, hits.get())

                // Physical layer: 3xx is returned once with empty body (never followed), body limit enforced.
                val raw302 = transport.executePhysical(request("http://127.0.0.1:${server.address.port}/redirect"))
                val resp302 = assertIs<SessionTransportOutcome.Response>(raw302)
                assertEquals(302, resp302.response.statusCode)
                assertEquals(0, resp302.response.body.size)
                assertEquals(1, hits.get(), "3xx must never be followed to Location")

                val tooLarge = transport.executePhysical(request("http://127.0.0.1:${server.address.port}/big", maxBytes = 1024))
                assertEquals(
                    SessionTransportOutcome.Failure(SessionTransportFailureKind.RESPONSE_TOO_LARGE, false),
                    tooLarge,
                )

                // Policy also rejects plaintext HTTP for Chaoxing with HTTPS_REQUIRED.
                val policy = ChaoxingServiceCatalog.networkPolicy()
                assertEquals(
                    SessionNetworkDecision.Rejected(SessionNetworkRejectReason.HTTPS_REQUIRED),
                    policy.evaluate(
                        SessionUrl.parse("http://mooc1-api.chaoxing.com/mycourse/backclazzdata")!!,
                        SessionHttpMethod.GET,
                        ChaoxingServiceId.COURSES.value,
                    ),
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
    fun commonMainChaoxingHasZeroPlatformImports() {
        val start = File(System.getProperty("user.dir")).canonicalFile
        var dir: File? = start
        var repoRoot: File? = null
        while (dir != null) {
            if (File(dir, "android/shared/src/commonMain/kotlin/moe/rinn/mychu/shared/chaoxing").isDirectory) {
                repoRoot = dir
                break
            }
            dir = dir.parentFile
        }
        val root = assertNotNull(repoRoot, "could not locate repo root")
        val base = File(root, "android/shared/src/commonMain/kotlin/moe/rinn/mychu/shared/chaoxing")
        val files = base.walkTopDown().filter { it.isFile && it.extension == "kt" }.toList()
        assertTrue(files.size >= 10)
        val forbidden = listOf(
            "import android.",
            "import androidx.",
            "import java.",
            "import javax.",
            "import io.flutter.",
        )
        for (file in files) {
            val text = file.readText(Charsets.UTF_8)
            for (line in text.lineSequence()) {
                val trimmed = line.trimStart()
                for (prefix in forbidden) {
                    assertFalse(trimmed.startsWith(prefix), "forbidden import '$prefix' in ${file.name}: $line")
                }
            }
            assertFalse(text.contains("java.io.File"))
        }
    }
}
