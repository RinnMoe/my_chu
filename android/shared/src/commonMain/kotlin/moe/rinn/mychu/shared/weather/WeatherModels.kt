package moe.rinn.mychu.shared.weather

internal const val WEATHER_REQUEST_TIMEOUT_MS = 8_000L
internal const val WEATHER_CACHE_TTL_MS = 15L * 60L * 1_000L
internal const val WEATHER_MAX_RESPONSE_BYTES = 64L * 1024L

internal val WEATHER_CAMPUS_ID = Regex("^[a-z0-9][a-z0-9_-]{0,63}$")
internal val WEATHER_RELEASE_ID = Regex("^semantic-[a-f0-9]{16,64}$")

/**
 * Trusted-host authorization for one enabled campus center from the existing
 * MapReleaseCoordinator/CampusSettingsService registry. The shared module
 * never reads or duplicates that registry; it only accepts this immutable
 * authorization snapshot and structurally validates the transport envelope.
 */
class WeatherCampusAuthorization(
    internal val token: Long,
    internal val target: WeatherCampusGrant,
) {
    val campusId: String get() = target.campusId

    override fun toString(): String = "WeatherCampusAuthorization(token=$token, campusId=$campusId)"
}

data class WeatherCampusGrant(
    val campusId: String,
    val registryReleaseId: String,
    val latitude: Double,
    val longitude: Double,
) {
    internal fun normalizedOrNull(): WeatherCampusGrant? {
        if (!WEATHER_CAMPUS_ID.matches(campusId)) return null
        if (registryReleaseId != "bundled" && !WEATHER_RELEASE_ID.matches(registryReleaseId)) return null
        if (!latitude.isFinite() || !longitude.isFinite()) return null
        if (latitude !in -90.0..90.0 || longitude !in -180.0..180.0) return null
        // (0, 0) is not a valid campus center; the existing registry rejects it.
        if (latitude == 0.0 && longitude == 0.0) return null
        return copy(
            latitude = if (latitude == 0.0) 0.0 else latitude,
            longitude = if (longitude == 0.0) 0.0 else longitude,
        )
    }

    override fun toString(): String =
        "WeatherCampusGrant(campusId=$campusId, registryReleaseId=$registryReleaseId)"
}

data class WeatherObservation(
    val temperatureC: Double,
    val weatherCode: Int,
)

enum class WeatherReadFailure {
    TIMEOUT,
    CONNECTION,
    TLS,
    HTTP_AUTHENTICATION,
    HTTP_NOT_FOUND,
    HTTP_RATE_LIMITED,
    HTTP_CLIENT,
    HTTP_SERVER,
    MALFORMED_RESPONSE,
    CANCELLED,
    INVALID_REQUEST,
    AUTHORIZATION_REQUIRED,
    UNAVAILABLE,
}

sealed interface WeatherReadResult {
    data class Success(val observation: WeatherObservation) : WeatherReadResult

    data class Failure(
        val reason: WeatherReadFailure,
        val httpStatus: Int? = null,
    ) : WeatherReadResult
}

internal fun weatherFailureForHttpStatus(status: Int): WeatherReadFailure = when (status) {
    200 -> WeatherReadFailure.MALFORMED_RESPONSE
    401, 403 -> WeatherReadFailure.HTTP_AUTHENTICATION
    404 -> WeatherReadFailure.HTTP_NOT_FOUND
    429 -> WeatherReadFailure.HTTP_RATE_LIMITED
    in 500..599 -> WeatherReadFailure.HTTP_SERVER
    in 400..499 -> WeatherReadFailure.HTTP_CLIENT
    else -> WeatherReadFailure.UNAVAILABLE
}

internal sealed interface WeatherTransportResult {
    data class Success(val body: String) : WeatherTransportResult

    data class Failure(
        val reason: WeatherReadFailure,
        val httpStatus: Int? = null,
    ) : WeatherTransportResult
}

/** Narrow transport seam: fixed Open-Meteo GET only; no URL, method or headers. */
internal interface WeatherTransport {
    suspend fun fetchForecast(grant: WeatherCampusGrant): WeatherTransportResult

    fun close()
}

internal expect fun createWeatherTransport(): WeatherTransport

/** Process service contract used by the typed host adapter (and its JVM tests). */
interface CampusWeatherPort {
    suspend fun authorize(grant: WeatherCampusGrant): WeatherCampusAuthorization?
    suspend fun revoke(authorization: WeatherCampusAuthorization)
    suspend fun read(authorization: WeatherCampusAuthorization, force: Boolean = false): WeatherReadResult
}

/** Public factory used by the Android process container. */
fun createCampusWeatherService(): CampusWeatherService = CampusWeatherService(createWeatherTransport())
