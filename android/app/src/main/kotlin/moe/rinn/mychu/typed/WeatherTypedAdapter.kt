package moe.rinn.mychu.typed

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import moe.rinn.mychu.HostEngineLifecycle
import moe.rinn.mychu.PendingReplyRegistry
import moe.rinn.mychu.shared.weather.CampusWeatherPort
import moe.rinn.mychu.shared.weather.WeatherCampusAuthorization
import moe.rinn.mychu.shared.weather.WeatherCampusGrant
import moe.rinn.mychu.shared.weather.WeatherReadFailure
import moe.rinn.mychu.shared.weather.WeatherReadResult

/**
 * Engine-bound typed adapter for the Debug-only weather pilot.
 *
 * The adapter owns only its per-Engine authorization envelope and waiter jobs.
 * The process container owns the shared service, cache and HttpClient. A new
 * Engine starts with no grant; detaching this Engine revokes its grant without
 * closing the process service. No raw exception or stack is logged or sent.
 */
internal class WeatherTypedAdapter(
    private val service: CampusWeatherPort,
    private val lifecycle: HostEngineLifecycle,
    private val binding: HostEngineLifecycle.Binding,
    private val replies: PendingReplyRegistry,
    private val waiterScope: CoroutineScope,
) : WeatherHostApi {
    private sealed interface AuthCommand

    private data class UpdateAuthorization(
        val sequence: Long,
        val authorization: WeatherCampusGrant?,
        val previous: WeatherCampusAuthorization?,
        val reply: (Boolean) -> Unit,
    ) : AuthCommand

    private data class RevokeOnly(
        val authorization: WeatherCampusAuthorization,
    ) : AuthCommand

    private data class Request(
        val requestId: Long,
        val job: Job,
        var outcome: WeatherReadingDto? = null,
        var complete: ((Throwable?) -> Unit)? = null,
        var completed: Boolean = false,
    )

    private val lock = Any()
    private var closed = false
    private var latestSequence = 0L
    private var activeAuthorization: WeatherCampusAuthorization? = null
    private var activeGrant: WeatherCampusGrant? = null
    private val requests = mutableMapOf<Long, Request>()
    private val authCommands = Channel<AuthCommand>(capacity = 32)
    private val authWorker = waiterScope.launch {
        for (command in authCommands) {
            when (command) {
                is UpdateAuthorization -> processAuthorization(command)
                is RevokeOnly -> service.revoke(command.authorization)
            }
        }
    }

    override fun updateAuthorization(
        sequence: Long,
        protocolVersion: Long,
        authorization: WeatherCampusAuthorizationDto?,
        callback: (Result<Boolean>) -> Unit,
    ) {
        lateinit var completion: (Throwable?) -> Unit
        var outcome = false
        completion = replies.register { failure ->
            if (failure == null) {
                callback(Result.success(outcome))
            } else {
                callback(Result.success(false))
            }
        }
        val pendingCompletions = mutableListOf<(Throwable?) -> Unit>()
        val pendingJobs = mutableListOf<Job>()
        val requestedGrant = authorization?.let {
            WeatherCampusGrant(
                campusId = it.campusId,
                registryReleaseId = it.registryReleaseId,
                latitude = it.latitude,
                longitude = it.longitude,
            )
        }
        var sameGrant = false
        val accepted = synchronized(lock) {
            if (closed || !lifecycle.isCurrent(binding) || protocolVersion != PROTOCOL_VERSION ||
                sequence <= 0L || sequence <= latestSequence
            ) {
                false
            } else if (
                requestedGrant != null &&
                activeAuthorization != null &&
                activeGrant == requestedGrant
            ) {
                // Repeated authorizations for the same trusted registry target
                // are idempotent and must not break its in-flight single-flight.
                latestSequence = sequence
                sameGrant = true
                true
            } else {
                latestSequence = sequence
                val previous = activeAuthorization
                activeAuthorization = null
                activeGrant = null
                // A newer sequence fences old waiters before the actor handles it.
                val pending = requests.values.toList()
                requests.clear()
                for (request in pending) {
                    request.completed = true
                    request.outcome = failureDto(WeatherResultCodeDto.CANCELLED)
                    pendingJobs += request.job
                }
                for (request in pending) {
                    val complete = request.complete
                    request.complete = null
                    if (complete != null) pendingCompletions += complete
                }
                if (authCommands.trySend(
                        UpdateAuthorization(sequence, requestedGrant, previous) { installed ->
                            outcome = installed
                            completion(null)
                        },
                    ).isFailure
                ) {
                    false
                } else {
                    true
                }
            }
        }
        for (job in pendingJobs) job.cancel()
        for (complete in pendingCompletions) complete(null)
        if (sameGrant) {
            outcome = true
            completion(null)
            return
        }
        if (!accepted) {
            outcome = false
            completion(null)
        }
    }

    private suspend fun processAuthorization(command: UpdateAuthorization) {
        command.previous?.let { service.revoke(it) }
        if (!canInstall(command.sequence)) {
            command.reply(false)
            return
        }
        val requested = command.authorization
        if (requested == null) {
            command.reply(true)
            return
        }
        val issued = service.authorize(requested)
        if (issued == null) {
            command.reply(false)
            return
        }
        val installed = synchronized(lock) {
            if (!closed && lifecycle.isCurrent(binding) && command.sequence == latestSequence) {
                activeAuthorization = issued
                activeGrant = command.authorization
                true
            } else {
                false
            }
        }
        if (!installed) {
            service.revoke(issued)
            command.reply(false)
        } else {
            command.reply(true)
        }
    }

    private fun canInstall(sequence: Long): Boolean = synchronized(lock) {
        !closed && lifecycle.isCurrent(binding) && sequence == latestSequence
    }

    override fun loadWeather(
        requestId: Long,
        protocolVersion: Long,
        campusId: String,
        force: Boolean,
        callback: (Result<WeatherReadingDto>) -> Unit,
    ) {
        if (protocolVersion != PROTOCOL_VERSION) {
            callback(Result.success(failureDto(WeatherResultCodeDto.UNAVAILABLE)))
            return
        }
        lateinit var request: Request
        val authorization: WeatherCampusAuthorization
        synchronized(lock) {
            if (closed || !lifecycle.isCurrent(binding)) {
                callback(Result.success(failureDto(WeatherResultCodeDto.CANCELLED)))
                return
            }
            val current = activeAuthorization
            if (current == null || current.campusId != campusId) {
                callback(Result.success(failureDto(WeatherResultCodeDto.AUTHORIZATION_REQUIRED)))
                return
            }
            if (requestId <= 0L || requests.containsKey(requestId) ||
                requests.size >= MAX_PENDING_REQUESTS
            ) {
                callback(Result.success(failureDto(WeatherResultCodeDto.INVALID_REQUEST)))
                return
            }
            authorization = current
            val job = waiterScope.launch(start = CoroutineStart.LAZY) {
                val result = try {
                    service.read(authorization, force).toDto()
                } catch (cancelled: CancellationException) {
                    failureDto(WeatherResultCodeDto.CANCELLED)
                } catch (_: Exception) {
                    failureDto(WeatherResultCodeDto.UNAVAILABLE)
                }
                settleRequest(request, result)
            }
            request = Request(requestId = requestId, job = job)
            request.complete = replies.register { failure ->
                val outcome = request.outcome
                if (failure == null && outcome != null) {
                    callback(Result.success(outcome))
                } else {
                    callback(Result.success(failureDto(WeatherResultCodeDto.UNAVAILABLE)))
                }
            }
            requests[requestId] = request
        }
        request.job.start()
    }

    /**
     * Completes exactly the Request instance that called in. A late job from
     * a cancelled request can never remove or deliver into a newer request
     * that happens to reuse the same numeric id.
     */
    private fun settleRequest(request: Request, result: WeatherReadingDto) {
        val complete = synchronized(lock) {
            if (request.completed) return
            request.completed = true
            request.outcome = result
            if (requests[request.requestId] === request) {
                requests.remove(request.requestId)
            }
            request.complete.also { request.complete = null }
        }
        complete?.invoke(null)
    }

    override fun cancelWeather(requestId: Long) {
        val request = synchronized(lock) { requests[requestId] } ?: return
        request.job.cancel()
        settleRequest(request, failureDto(WeatherResultCodeDto.CANCELLED))
    }

    /** Engine teardown only: revoke this authorization, never close the service. */
    fun close() {
        val pending: List<Request>
        val pendingJobs: List<Job>
        val previous: WeatherCampusAuthorization?
        synchronized(lock) {
            if (closed) return
            closed = true
            latestSequence += 1L
            previous = activeAuthorization
            activeAuthorization = null
            activeGrant = null
            pending = requests.values.toList()
            requests.clear()
            for (request in pending) {
                request.completed = true
                request.outcome = failureDto(WeatherResultCodeDto.CANCELLED)
            }
            pendingJobs = pending.map { it.job }
        }
        for (job in pendingJobs) job.cancel()
        for (request in pending) {
            val complete = request.complete
            request.complete = null
            complete?.invoke(null)
        }
        if (previous != null) authCommands.trySend(RevokeOnly(previous))
        authCommands.close()
    }

    private fun WeatherReadResult.toDto(): WeatherReadingDto = when (this) {
        is WeatherReadResult.Success -> WeatherReadingDto(
            code = WeatherResultCodeDto.OK,
            temperatureC = observation.temperatureC,
            weatherCode = observation.weatherCode.toLong(),
        )

        is WeatherReadResult.Failure -> WeatherReadingDto(
            code = when (reason) {
                WeatherReadFailure.TIMEOUT -> WeatherResultCodeDto.TIMEOUT
                WeatherReadFailure.CONNECTION -> WeatherResultCodeDto.CONNECTION
                WeatherReadFailure.TLS -> WeatherResultCodeDto.TLS
                WeatherReadFailure.HTTP_AUTHENTICATION -> WeatherResultCodeDto.HTTP_AUTHENTICATION
                WeatherReadFailure.HTTP_NOT_FOUND -> WeatherResultCodeDto.HTTP_NOT_FOUND
                WeatherReadFailure.HTTP_RATE_LIMITED -> WeatherResultCodeDto.HTTP_RATE_LIMITED
                WeatherReadFailure.HTTP_CLIENT -> WeatherResultCodeDto.HTTP_CLIENT
                WeatherReadFailure.HTTP_SERVER -> WeatherResultCodeDto.HTTP_SERVER
                WeatherReadFailure.MALFORMED_RESPONSE -> WeatherResultCodeDto.MALFORMED_RESPONSE
                WeatherReadFailure.CANCELLED -> WeatherResultCodeDto.CANCELLED
                WeatherReadFailure.INVALID_REQUEST -> WeatherResultCodeDto.INVALID_REQUEST
                WeatherReadFailure.AUTHORIZATION_REQUIRED -> WeatherResultCodeDto.AUTHORIZATION_REQUIRED
                WeatherReadFailure.UNAVAILABLE -> WeatherResultCodeDto.UNAVAILABLE
            },
            httpStatus = httpStatus?.toLong(),
        )
    }

    private fun failureDto(code: WeatherResultCodeDto) = WeatherReadingDto(code = code)

    private companion object {
        const val PROTOCOL_VERSION = 1L
        const val MAX_PENDING_REQUESTS = 8
    }
}
