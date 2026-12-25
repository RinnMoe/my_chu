package moe.rinn.mychu.shared.campus.transport

import io.ktor.client.HttpClient
import io.ktor.client.HttpClientConfig
import io.ktor.client.engine.okhttp.OkHttp
import io.ktor.client.engine.okhttp.OkHttpConfig
import io.ktor.client.plugins.HttpRequestTimeoutException
import io.ktor.client.plugins.HttpTimeout
import io.ktor.client.plugins.timeout
import io.ktor.client.request.prepareRequest
import io.ktor.client.request.setBody
import io.ktor.client.request.url
import io.ktor.client.statement.bodyAsChannel
import io.ktor.http.HttpMethod
import io.ktor.utils.io.cancel
import io.ktor.utils.io.readRemaining
import java.io.IOException
import java.net.ConnectException
import java.net.NoRouteToHostException
import java.net.SocketException
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.SSLException
import kotlinx.coroutines.CancellationException
import kotlinx.io.readByteArray
import moe.rinn.mychu.shared.session.core.SessionHttpHeader
import moe.rinn.mychu.shared.session.core.SessionHttpRequest
import moe.rinn.mychu.shared.session.core.SessionHttpResponse
import moe.rinn.mychu.shared.session.core.SessionHttpTransport
import moe.rinn.mychu.shared.session.core.SessionTransportFailureKind
import moe.rinn.mychu.shared.session.core.SessionTransportOutcome
import io.ktor.client.network.sockets.ConnectTimeoutException
import io.ktor.client.network.sockets.SocketTimeoutException as KtorSocketTimeoutException
import okhttp3.Interceptor

private const val CAMPUS_HTTP_DEFAULT_TIMEOUT_MS: Long = 15_000L

/**
 * Android actual physical transport for S2. It is independent of the RIN-31
 * weather client and installs no cookies, auth, logging, content-negotiation,
 * retry, or redirect-following plugin. OkHttp connection retry and both
 * redirect flags are explicitly disabled; a network-interceptor one-shot
 * token additionally aborts any internal OkHttp follow-up (for example a 503
 * Retry-After:0 proxy retry) after one physical send per execute. The platform
 * TLS trust store is the only trust source and there is no bad-certificate
 * override.
 */
private class CampusSinglePhysicalSendTag {
    val once = AtomicBoolean(false)
}

internal fun HttpClientConfig<OkHttpConfig>.applyCampusHttpTransportPolicy() {
    expectSuccess = false
    followRedirects = false
    install(HttpTimeout) {
        requestTimeoutMillis = CAMPUS_HTTP_DEFAULT_TIMEOUT_MS
        connectTimeoutMillis = CAMPUS_HTTP_DEFAULT_TIMEOUT_MS
        socketTimeoutMillis = CAMPUS_HTTP_DEFAULT_TIMEOUT_MS
    }
    engine {
        config {
            retryOnConnectionFailure(false)
            followRedirects(false)
            followSslRedirects(false)
            connectTimeout(CAMPUS_HTTP_DEFAULT_TIMEOUT_MS, TimeUnit.MILLISECONDS)
            readTimeout(CAMPUS_HTTP_DEFAULT_TIMEOUT_MS, TimeUnit.MILLISECONDS)
        }
        addInterceptor(Interceptor { chain ->
            val guardTag = CampusSinglePhysicalSendTag()
            val tagged = chain.request().newBuilder()
                .tag(CampusSinglePhysicalSendTag::class.java, guardTag)
                .build()
            chain.proceed(tagged)
        })
        addNetworkInterceptor(Interceptor { chain ->
            val guardTag = chain.request().tag(CampusSinglePhysicalSendTag::class.java)
                ?: throw IOException("campus transport missing single-send guard tag")
            if (!guardTag.once.compareAndSet(false, true)) {
                throw IOException("campus transport blocked internal physical follow-up")
            }
            chain.proceed(chain.request())
        })
    }
}

internal fun createCampusHttpClient(): HttpClient = HttpClient(OkHttp) {
    applyCampusHttpTransportPolicy()
}

/**
 * Sends one already-policy-checked request once. No request data can enable
 * redirects, retries, cookies, proxy overrides, or custom TLS trust.
 */
internal class AndroidCampusHttpTransport(
    private val client: HttpClient = createCampusHttpClient(),
    private val closeClientOnClose: Boolean = true,
) : SessionHttpTransport, AutoCloseable {

    override suspend fun execute(request: SessionHttpRequest): SessionTransportOutcome {
        return try {
            val statement = client.prepareRequest {
                url(request.url.toUriString())
                method = HttpMethod.parse(request.method.name)
                for (header in request.headers) {
                    headers.append(header.name, header.value)
                }
                if (request.body != null) setBody(request.body)
                timeout {
                    requestTimeoutMillis = request.timeoutMs
                    connectTimeoutMillis = minOf(request.timeoutMs, CAMPUS_HTTP_DEFAULT_TIMEOUT_MS)
                    socketTimeoutMillis = request.timeoutMs
                }
            }
            statement.execute { response ->
                val status = response.status.value
                val responseHeaders: List<SessionHttpHeader> = response.headers.entries().flatMap { entry ->
                    entry.value.map { value -> SessionHttpHeader(entry.key, value) }
                }
                if (status in 300..399) {
                    // Redirects are surfaced, never followed. Drop the body
                    // so a hostile redirect cannot keep a socket open.
                    response.bodyAsChannel().cancel(null)
                    return@execute SessionTransportOutcome.Response(
                        SessionHttpResponse(status, responseHeaders, ByteArray(0)),
                    )
                }
                val channel = response.bodyAsChannel()
                val bytes = try {
                    val source = channel.readRemaining(request.maxResponseBodyBytes.toLong() + 1L)
                    try {
                        source.readByteArray()
                    } finally {
                        source.close()
                    }
                } finally {
                    channel.cancel(null)
                }
                if (bytes.size > request.maxResponseBodyBytes) {
                    SessionTransportOutcome.Failure(
                        SessionTransportFailureKind.RESPONSE_TOO_LARGE,
                        definitelyNotSent = false,
                    )
                } else {
                    SessionTransportOutcome.Response(
                        SessionHttpResponse(status, responseHeaders, bytes),
                    )
                }
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: SSLException) {
            SessionTransportOutcome.Failure(
                SessionTransportFailureKind.TLS_REJECTED,
                // A TLS alert can occur after request bytes were handed to a
                // connection; only classify a write as definitely not sent
                // when the failure is structurally pre-connect.
                definitelyNotSent = false,
            )
        } catch (_: ConnectTimeoutException) {
            SessionTransportOutcome.Failure(
                SessionTransportFailureKind.TIMEOUT,
                definitelyNotSent = true,
            )
        } catch (_: HttpRequestTimeoutException) {
            SessionTransportOutcome.Failure(
                SessionTransportFailureKind.TIMEOUT,
                definitelyNotSent = false,
            )
        } catch (_: KtorSocketTimeoutException) {
            SessionTransportOutcome.Failure(
                SessionTransportFailureKind.TIMEOUT,
                definitelyNotSent = false,
            )
        } catch (_: SocketTimeoutException) {
            SessionTransportOutcome.Failure(
                SessionTransportFailureKind.TIMEOUT,
                definitelyNotSent = false,
            )
        } catch (_: UnknownHostException) {
            SessionTransportOutcome.Failure(
                SessionTransportFailureKind.CONNECTION,
                definitelyNotSent = true,
            )
        } catch (_: ConnectException) {
            SessionTransportOutcome.Failure(
                SessionTransportFailureKind.CONNECTION,
                definitelyNotSent = true,
            )
        } catch (_: NoRouteToHostException) {
            SessionTransportOutcome.Failure(
                SessionTransportFailureKind.CONNECTION,
                definitelyNotSent = true,
            )
        } catch (_: SocketException) {
            SessionTransportOutcome.Failure(
                SessionTransportFailureKind.CONNECTION,
                definitelyNotSent = false,
            )
        } catch (_: IOException) {
            SessionTransportOutcome.Failure(
                SessionTransportFailureKind.CONNECTION,
                definitelyNotSent = false,
            )
        } catch (_: Exception) {
            SessionTransportOutcome.Failure(
                SessionTransportFailureKind.UNAVAILABLE,
                definitelyNotSent = false,
            )
        }
    }

    override fun close() {
        if (closeClientOnClose) client.close()
    }
}
