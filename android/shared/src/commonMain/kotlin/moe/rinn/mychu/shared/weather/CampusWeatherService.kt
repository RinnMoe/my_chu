package moe.rinn.mychu.shared.weather

import kotlin.concurrent.atomics.AtomicBoolean
import kotlin.concurrent.atomics.ExperimentalAtomicApi
import kotlin.time.Clock
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.doubleOrNull

/**
 * Process-scoped owner of the public weather pilot's transient state.
 *
 * Only authorized enabled-campus targets are accepted. The state actor owns
 * the single cache entry and single-flight job; callers own their waits, so a
 * late completion cannot publish into a newer authorization generation.
 * Nothing is persisted and no consent state is stored here.
 */
@OptIn(ExperimentalAtomicApi::class)
class CampusWeatherService internal constructor(
    private val transport: WeatherTransport,
    private val dispatcher: kotlinx.coroutines.CoroutineDispatcher = Dispatchers.Default,
    private val nowMillis: () -> Long = { Clock.System.now().toEpochMilliseconds() },
) : CampusWeatherPort {
    private sealed interface Command

    private data class Authorize(
        val grant: WeatherCampusGrant,
        val reply: CompletableDeferred<WeatherCampusAuthorization?>,
    ) : Command

    private data class Revoke(
        val authorization: WeatherCampusAuthorization,
    ) : Command

    private data class Fetch(
        val authorization: WeatherCampusAuthorization,
        val waiter: Any,
        val force: Boolean,
        val reply: CompletableDeferred<WeatherReadResult>,
    ) : Command

    private data class Leave(val waiter: Any) : Command

    private data class NetworkFinished(
        val flightId: Long,
        val token: Long,
        val result: WeatherReadResult,
    ) : Command

    private data class Flight(
        val id: Long,
        val token: Long,
        val target: WeatherCampusGrant,
        val waiters: MutableMap<Any, CompletableDeferred<WeatherReadResult>>,
    ) {
        var job: Job? = null
    }

    private data class CacheEntry(
        val token: Long,
        val target: WeatherCampusGrant,
        val observation: WeatherObservation,
        val storedAt: Long,
    )

    private val closed = AtomicBoolean(false)
    private val commands = Channel<Command>(capacity = 128)
    private val serviceJob = SupervisorJob()
    private val actorScope = CoroutineScope(serviceJob + dispatcher)
    private val actor = actorScope.launch {
        try {
            // close() closes the channel and sets closed first. Buffered
            // commands are still drained so their deferred replies finish;
            // queued work is rejected instead of starting after close.
            for (command in commands) {
                if (closed.load()) rejectAfterClose(command) else handle(command)
            }
        } finally {
            finishAfterClose()
        }
    }

    // Actor-confined state.
    private var nextToken = 0L
    private var currentAuthorization: WeatherCampusAuthorization? = null
    private var currentFlight: Flight? = null
    private var nextFlightId = 0L
    private var cache: CacheEntry? = null

    private val json = Json

    /**
     * Replaces any prior authorization, cancels its in-flight work and clears
     * its cache. Returns null for a malformed envelope or a closed service.
     */
    override suspend fun authorize(grant: WeatherCampusGrant): WeatherCampusAuthorization? {
        if (closed.load()) return null
        val normalized = grant.normalizedOrNull() ?: return null
        val reply = CompletableDeferred<WeatherCampusAuthorization?>()
        if (!commands.trySend(Authorize(normalized, reply)).isSuccess) return null
        return reply.await()
    }

    /** Revokes only the matching grant; a late revoke cannot disturb a newer one. */
    override suspend fun revoke(authorization: WeatherCampusAuthorization) {
        if (closed.load()) return
        commands.trySend(Revoke(authorization))
    }

    /**
     * Reads weather for [authorization]. Concurrent calls share one flight;
     * caller cancellation removes only that waiter, and the last waiter
     * cancels the network job without touching newer generations.
     */
    override suspend fun read(
        authorization: WeatherCampusAuthorization,
        force: Boolean,
    ): WeatherReadResult {
        if (closed.load()) return WeatherReadResult.Failure(WeatherReadFailure.UNAVAILABLE)
        val waiter = Any()
        val reply = CompletableDeferred<WeatherReadResult>()
        if (!commands.trySend(Fetch(authorization, waiter, force, reply)).isSuccess) {
            return WeatherReadResult.Failure(WeatherReadFailure.UNAVAILABLE)
        }
        return try {
            reply.await()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } finally {
            commands.trySend(Leave(waiter))
        }
    }

    suspend fun read(authorization: WeatherCampusAuthorization): WeatherReadResult =
        read(authorization, false)

    private suspend fun handle(command: Command) {
        when (command) {
            is Authorize -> {
                cancelCurrentFlight(WeatherReadFailure.CANCELLED)
                cache = null
                val token = ++nextToken
                val authorization = WeatherCampusAuthorization(token, command.grant)
                currentAuthorization = authorization
                command.reply.complete(authorization)
            }

            is Revoke -> {
                val current = currentAuthorization ?: return
                if (current !== command.authorization && current.token != command.authorization.token) return
                currentAuthorization = null
                cache = null
                cancelCurrentFlight(WeatherReadFailure.CANCELLED)
            }

            is Fetch -> handleFetch(command)

            is Leave -> {
                val flight = currentFlight ?: return
                flight.waiters.remove(command.waiter)
                if (flight.waiters.isEmpty()) {
                    currentFlight = null
                    flight.job?.cancel()
                }
            }

            is NetworkFinished -> handleNetworkFinished(command)
        }
    }

    private fun rejectAfterClose(command: Command) {
        when (command) {
            is Authorize -> command.reply.complete(null)
            is Fetch -> command.reply.complete(
                WeatherReadResult.Failure(WeatherReadFailure.CANCELLED),
            )
            is Revoke, is Leave, is NetworkFinished -> Unit
        }
    }

    private fun finishAfterClose() {
        currentAuthorization = null
        cache = null
        val flight = currentFlight
        currentFlight = null
        flight?.job?.cancel()
        flight?.waiters?.values?.forEach { reply ->
            reply.complete(WeatherReadResult.Failure(WeatherReadFailure.CANCELLED))
        }
        // All buffered commands and current waiters have finite outcomes now;
        // finish the remaining children without waiting for transport/disk.
        serviceJob.cancel()
    }

    private fun handleFetch(command: Fetch) {
        val current = currentAuthorization
        if (current == null || current.token != command.authorization.token) {
            command.reply.complete(
                WeatherReadResult.Failure(WeatherReadFailure.AUTHORIZATION_REQUIRED),
            )
            return
        }
        val now = nowMillis()
        val cached = cache
        if (!command.force &&
            cached != null &&
            cached.token == current.token &&
            cached.target == current.target
        ) {
            val age = now - cached.storedAt
            if (age in 0 until WEATHER_CACHE_TTL_MS) {
                command.reply.complete(WeatherReadResult.Success(cached.observation))
                return
            }
        }

        val existing = currentFlight
        if (existing != null && existing.token == current.token) {
            existing.waiters[command.waiter] = command.reply
            return
        }

        val flight = Flight(
            id = ++nextFlightId,
            token = current.token,
            target = current.target,
            waiters = mutableMapOf(command.waiter to command.reply),
        )
        currentFlight = flight
        flight.job = actorScope.launch {
            val result = fetchResult(flight.target)
            commands.trySend(NetworkFinished(flight.id, flight.token, result))
        }
    }

    private suspend fun fetchResult(target: WeatherCampusGrant): WeatherReadResult {
        val transportResult = try {
            withTimeout(WEATHER_REQUEST_TIMEOUT_MS) { transport.fetchForecast(target) }
        } catch (timeout: kotlinx.coroutines.TimeoutCancellationException) {
            return WeatherReadResult.Failure(WeatherReadFailure.TIMEOUT)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Throwable) {
            return WeatherReadResult.Failure(WeatherReadFailure.UNAVAILABLE)
        }
        return when (transportResult) {
            is WeatherTransportResult.Failure -> WeatherReadResult.Failure(
                transportResult.reason,
                transportResult.httpStatus,
            )

            is WeatherTransportResult.Success -> {
                val observation = parseObservation(transportResult.body)
                    ?: return WeatherReadResult.Failure(WeatherReadFailure.MALFORMED_RESPONSE)
                WeatherReadResult.Success(observation)
            }
        }
    }

    private fun handleNetworkFinished(command: NetworkFinished) {
        val flight = currentFlight ?: return
        val current = currentAuthorization ?: return
        if (flight.id != command.flightId ||
            flight.token != command.token ||
            current.token != command.token
        ) {
            return
        }
        currentFlight = null
        val result = command.result
        if (result is WeatherReadResult.Success) {
            cache = CacheEntry(
                token = current.token,
                target = current.target,
                observation = result.observation,
                storedAt = nowMillis(),
            )
        }
        for (reply in flight.waiters.values) reply.complete(result)
    }

    private fun cancelCurrentFlight(reason: WeatherReadFailure) {
        val flight = currentFlight ?: return
        currentFlight = null
        flight.job?.cancel()
        for (reply in flight.waiters.values) {
            reply.complete(WeatherReadResult.Failure(reason))
        }
    }

    private fun parseObservation(body: String): WeatherObservation? {
        return try {
            val root = json.parseToJsonElement(body) as? JsonObject ?: return null
            val current = root["current"] as? JsonObject ?: return null
            val temperature = (current["temperature_2m"] as? JsonPrimitive)?.doubleOrNull ?: return null
            val codeValue = (current["weather_code"] as? JsonPrimitive)?.doubleOrNull ?: return null
            if (!temperature.isFinite() || !codeValue.isFinite()) return null
            if (codeValue < Int.MIN_VALUE.toDouble() || codeValue > Int.MAX_VALUE.toDouble()) return null
            WeatherObservation(
                temperatureC = temperature,
                weatherCode = codeValue.toInt(),
            )
        } catch (_: Throwable) {
            null
        }
    }

    /**
     * Idempotent process teardown. The container calls this exactly once;
     * detaching a FlutterEngine only revokes its grant. Never logs and never
     * waits for network or disk. If the container never created this service,
     * no HttpClient exists to close.
     */
    fun close() {
        if (!closed.compareAndSet(expectedValue = false, newValue = true)) return
        commands.close()
        runCatching { transport.close() }
    }
}
