package moe.rinn.mychu.shared.chaoxing.transport

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.ConnectException
import java.net.NoRouteToHostException
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.SSLException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import moe.rinn.mychu.shared.session.core.SessionHttpHeader
import moe.rinn.mychu.shared.session.core.SessionHttpMethod
import moe.rinn.mychu.shared.session.core.SessionHttpRequest
import moe.rinn.mychu.shared.session.core.SessionHttpResponse
import moe.rinn.mychu.shared.session.core.SessionHttpTransport
import moe.rinn.mychu.shared.session.core.SessionTransportFailureKind
import moe.rinn.mychu.shared.session.core.SessionTransportOutcome
import okhttp3.CookieJar
import okhttp3.Interceptor
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody

private const val CHAOXING_HTTP_DEFAULT_TIMEOUT_MS: Long = 15_000L

internal class ChaoxingSinglePhysicalSendTag {
    val once = AtomicBoolean(false)
}

/**
 * Dedicated OkHttpClient policy for Chaoxing:
 * - `followRedirects(false)`, `followSslRedirects(false)`, `retryOnConnectionFailure(false)`;
 * - `CookieJar.NO_COOKIES` (cookies are managed explicitly by SessionCookieJar);
 * - platform default trust store only (zero custom TrustManager / hostname verifier);
 * - network interceptor one-shot token aborts any internal OkHttp follow-up
 *   (e.g. 503 Retry-After:0) after one physical send per `execute`.
 */
internal fun createChaoxingOkHttpClient(): OkHttpClient = OkHttpClient.Builder()
    .followRedirects(false)
    .followSslRedirects(false)
    .retryOnConnectionFailure(false)
    .cookieJar(CookieJar.NO_COOKIES)
    .connectTimeout(CHAOXING_HTTP_DEFAULT_TIMEOUT_MS, TimeUnit.MILLISECONDS)
    .readTimeout(CHAOXING_HTTP_DEFAULT_TIMEOUT_MS, TimeUnit.MILLISECONDS)
    .writeTimeout(CHAOXING_HTTP_DEFAULT_TIMEOUT_MS, TimeUnit.MILLISECONDS)
    .addInterceptor(Interceptor { chain ->
        val tag = ChaoxingSinglePhysicalSendTag()
        val tagged = chain.request().newBuilder()
            .tag(ChaoxingSinglePhysicalSendTag::class.java, tag)
            .build()
        chain.proceed(tagged)
    })
    .addNetworkInterceptor(Interceptor { chain ->
        val tag = chain.request().tag(ChaoxingSinglePhysicalSendTag::class.java)
            ?: throw IOException("chaoxing transport missing single-send tag")
        if (!tag.once.compareAndSet(false, true)) {
            throw IOException("chaoxing transport blocked internal physical follow-up")
        }
        chain.proceed(chain.request())
    })
    .build()

/**
 * Android physical Chaoxing transport based directly on OkHttp. Never follows
 * 3xx, never retries, never uses custom trust roots, and never emits URLs or
 * cookie values in failure messages.
 */
internal class AndroidChaoxingHttpTransport(
    private val client: OkHttpClient = createChaoxingOkHttpClient(),
    private val closeClientOnClose: Boolean = true,
) : SessionHttpTransport, AutoCloseable {

    override suspend fun execute(request: SessionHttpRequest): SessionTransportOutcome {
        if (request.url.scheme != "https") {
            return SessionTransportOutcome.Failure(
                SessionTransportFailureKind.PROTOCOL_ERROR,
                definitelyNotSent = true,
            )
        }
        return executePhysical(request)
    }

    /** Physical execution entry; production [execute] gates this on HTTPS + policy. */
    internal suspend fun executePhysical(request: SessionHttpRequest): SessionTransportOutcome {
        return try {
            withContext(Dispatchers.IO) {
                val okRequest = buildOkHttpRequest(request)
                val callClient = if (request.timeoutMs != CHAOXING_HTTP_DEFAULT_TIMEOUT_MS) {
                    client.newBuilder()
                        .callTimeout(request.timeoutMs, TimeUnit.MILLISECONDS)
                        .build()
                } else {
                    client
                }
                callClient.newCall(okRequest).execute().use { response ->
                    val status = response.code
                    val responseHeaders: List<SessionHttpHeader> = response.headers.map { (name, value) ->
                        SessionHttpHeader(name, value)
                    }
                    val body = response.body ?: return@withContext SessionTransportOutcome.Response(
                        SessionHttpResponse(status, responseHeaders, ByteArray(0)),
                    )
                    if (status in 300..399) {
                        // Never follow 3xx; discard body immediately.
                        body.close()
                        return@withContext SessionTransportOutcome.Response(
                            SessionHttpResponse(status, responseHeaders, ByteArray(0)),
                        )
                    }
                    val bytes = readBounded(body.byteStream(), request.maxResponseBodyBytes)
                    if (bytes == null) {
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
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: SSLException) {
            SessionTransportOutcome.Failure(
                SessionTransportFailureKind.TLS_REJECTED,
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
        } catch (_: IOException) {
            SessionTransportOutcome.Failure(
                SessionTransportFailureKind.CONNECTION,
                definitelyNotSent = false,
            )
        } catch (_: IllegalStateException) {
            SessionTransportOutcome.Failure(
                SessionTransportFailureKind.UNAVAILABLE,
                definitelyNotSent = false,
            )
        } catch (_: IllegalArgumentException) {
            SessionTransportOutcome.Failure(
                SessionTransportFailureKind.UNAVAILABLE,
                definitelyNotSent = true,
            )
        }
    }

    private fun buildOkHttpRequest(request: SessionHttpRequest): Request {
        val builder = Request.Builder().url(request.url.toUriString())
        for (header in request.headers) {
            builder.header(header.name, header.value)
        }
        val body = request.body
        when (request.method) {
            SessionHttpMethod.GET -> builder.get()
            SessionHttpMethod.HEAD -> builder.head()
            SessionHttpMethod.POST -> builder.post((body ?: ByteArray(0)).toRequestBody(null))
            SessionHttpMethod.PUT -> builder.put((body ?: ByteArray(0)).toRequestBody(null))
            SessionHttpMethod.PATCH -> builder.patch((body ?: ByteArray(0)).toRequestBody(null))
            SessionHttpMethod.DELETE -> builder.delete((body?.toRequestBody(null)))
        }
        return builder.build()
    }

    private fun readBounded(input: java.io.InputStream, maxBytes: Int): ByteArray? {
        val limit = maxBytes.toLong() + 1L
        val out = ByteArrayOutputStream(minOf(limit, 65_536L).toInt())
        val buffer = ByteArray(8_192)
        var total = 0L
        try {
            while (total < limit) {
                val toRead = minOf(buffer.size.toLong(), limit - total).toInt()
                val read = input.read(buffer, 0, toRead)
                if (read < 0) break
                out.write(buffer, 0, read)
                total += read
            }
        } finally {
            input.close()
        }
        return if (total > maxBytes) null else out.toByteArray()
    }

    override fun close() {
        if (closeClientOnClose) {
            client.dispatcher.cancelAll()
            client.connectionPool.evictAll()
        }
    }
}
