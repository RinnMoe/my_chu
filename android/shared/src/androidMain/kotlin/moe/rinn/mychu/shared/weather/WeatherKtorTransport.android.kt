package moe.rinn.mychu.shared.weather

import io.ktor.client.HttpClient
import io.ktor.client.HttpClientConfig
import io.ktor.client.engine.okhttp.OkHttp
import io.ktor.client.engine.okhttp.OkHttpConfig
import io.ktor.client.plugins.HttpRequestTimeoutException
import io.ktor.client.plugins.HttpTimeout
import io.ktor.client.network.sockets.ConnectTimeoutException
import io.ktor.client.request.header
import io.ktor.client.request.parameter
import io.ktor.client.request.prepareGet
import io.ktor.client.statement.bodyAsChannel
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.utils.io.readRemaining
import java.io.IOException
import java.net.ConnectException
import java.net.NoRouteToHostException
import java.net.SocketException
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import javax.net.ssl.SSLException
import kotlinx.coroutines.CancellationException
import kotlinx.io.readByteArray

/**
 * Ktor Client + explicit OkHttp engine for the single fixed Open-Meteo GET.
 *
 * No logging, auth, cookies, cache, content negotiation or retry plugin is
 * installed. Redirects and OkHttp connection retries are disabled. The 8s
 * total deadline is enforced by the caller around this entire call including
 * body streaming; HttpTimeout bounds each transport phase as well.
 */
internal actual fun createWeatherTransport(): WeatherTransport =
    KtorWeatherTransport(createProductionWeatherClient())

/**
 * Production transport policy, shared with build-time host tests so they
 * exercise the exact same timeout/redirect/retry configuration.
 */
internal fun HttpClientConfig<OkHttpConfig>.applyWeatherTransportPolicy() {
    expectSuccess = false
    followRedirects = false
    install(HttpTimeout) {
        requestTimeoutMillis = WEATHER_REQUEST_TIMEOUT_MS
        connectTimeoutMillis = WEATHER_REQUEST_TIMEOUT_MS
        socketTimeoutMillis = WEATHER_REQUEST_TIMEOUT_MS
    }
    engine {
        config {
            retryOnConnectionFailure(false)
            followRedirects(false)
            followSslRedirects(false)
            connectTimeout(WEATHER_REQUEST_TIMEOUT_MS, java.util.concurrent.TimeUnit.MILLISECONDS)
            readTimeout(WEATHER_REQUEST_TIMEOUT_MS, java.util.concurrent.TimeUnit.MILLISECONDS)
        }
    }
}

private fun createProductionWeatherClient(): HttpClient = HttpClient(OkHttp) {
    applyWeatherTransportPolicy()
}

internal class KtorWeatherTransport(
    private val client: HttpClient,
) : WeatherTransport {

    override suspend fun fetchForecast(grant: WeatherCampusGrant): WeatherTransportResult {
        return try {
            val statement = client.prepareGet("https://api.open-meteo.com/v1/forecast") {
                header(HttpHeaders.Accept, "application/json")
                parameter("latitude", grant.latitude.toString())
                parameter("longitude", grant.longitude.toString())
                parameter("current", "temperature_2m,weather_code")
                parameter("timezone", "Asia/Shanghai")
            }
            // execute(block) skips SaveBody and keeps the connection streaming
            // only inside this scope. Reading is therefore capped before any
            // oversized body can be materialized; cleanup releases the call.
            return statement.execute { response ->
                val status = response.status.value
                if (response.status != HttpStatusCode.OK) {
                    response.bodyAsChannel().cancel(null)
                    return@execute WeatherTransportResult.Failure(
                        weatherFailureForHttpStatus(status),
                        status,
                    )
                }
                val channel = response.bodyAsChannel()
                val bytes = try {
                    val source = channel.readRemaining(WEATHER_MAX_RESPONSE_BYTES + 1L)
                    try {
                        source.readByteArray()
                    } finally {
                        source.close()
                    }
                } finally {
                    channel.cancel(null)
                }
                if (bytes.size.toLong() > WEATHER_MAX_RESPONSE_BYTES) {
                    return@execute WeatherTransportResult.Failure(
                        WeatherReadFailure.MALFORMED_RESPONSE,
                    )
                }
                val body = try {
                    bytes.decodeToString(throwOnInvalidSequence = true)
                } catch (_: CharacterCodingException) {
                    return@execute WeatherTransportResult.Failure(
                        WeatherReadFailure.MALFORMED_RESPONSE,
                    )
                }
                WeatherTransportResult.Success(body)
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (timeout: HttpRequestTimeoutException) {
            WeatherTransportResult.Failure(WeatherReadFailure.TIMEOUT)
        } catch (timeout: ConnectTimeoutException) {
            WeatherTransportResult.Failure(WeatherReadFailure.TIMEOUT)
        } catch (timeout: io.ktor.client.network.sockets.SocketTimeoutException) {
            WeatherTransportResult.Failure(WeatherReadFailure.TIMEOUT)
        } catch (timeout: SocketTimeoutException) {
            WeatherTransportResult.Failure(WeatherReadFailure.TIMEOUT)
        } catch (tls: SSLException) {
            WeatherTransportResult.Failure(WeatherReadFailure.TLS)
        } catch (unreachable: UnknownHostException) {
            WeatherTransportResult.Failure(WeatherReadFailure.CONNECTION)
        } catch (unreachable: ConnectException) {
            WeatherTransportResult.Failure(WeatherReadFailure.CONNECTION)
        } catch (unreachable: NoRouteToHostException) {
            WeatherTransportResult.Failure(WeatherReadFailure.CONNECTION)
        } catch (unreachable: SocketException) {
            WeatherTransportResult.Failure(WeatherReadFailure.CONNECTION)
        } catch (_: IOException) {
            WeatherTransportResult.Failure(WeatherReadFailure.CONNECTION)
        } catch (_: Throwable) {
            WeatherTransportResult.Failure(WeatherReadFailure.UNAVAILABLE)
        }
    }

    override fun close() {
        client.close()
    }
}
