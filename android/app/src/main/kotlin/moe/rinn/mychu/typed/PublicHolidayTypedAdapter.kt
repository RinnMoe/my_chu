package moe.rinn.mychu.typed

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout
import kotlinx.datetime.LocalDate
import moe.rinn.mychu.HostEngineLifecycle
import moe.rinn.mychu.PendingReplyRegistry
import moe.rinn.mychu.shared.core.HolidayDay
import moe.rinn.mychu.shared.holidays.HolidayBusyException
import moe.rinn.mychu.shared.holidays.HolidayRange
import moe.rinn.mychu.shared.holidays.PublicHolidayService

/** Main-thread binding. Waiting jobs never own process-scoped holiday work. */
internal class PublicHolidayTypedAdapter(
    private val service: PublicHolidayService,
    private val setNetworkAllowed: (Boolean) -> Unit,
    private val notifications: PublicHolidayFlutterApi,
    private val lifecycle: HostEngineLifecycle,
    private val binding: HostEngineLifecycle.Binding,
    private val replies: PendingReplyRegistry,
    private val waiterScope: CoroutineScope,
    private val responseBudgetMillis: Long = 35_000L,
) : PublicHolidayHostApi {
    private data class Request(val job: Job, val complete: (Throwable?) -> Unit)

    private val requests = mutableMapOf<Long, Request>()
    private var subscription: Job? = null
    private var closed = false
    private var authorizationSequence = 0L

    private fun isCurrent() = !closed && lifecycle.isCurrent(binding)

    override fun subscribe(protocolVersion: Long): Long {
        if (!isCurrent()) throw error("TYPED_ENGINE_DETACHED")
        if (protocolVersion != HOLIDAY_PROTOCOL_VERSION) {
            throw error("TYPED_PROTOCOL_MISMATCH")
        }
        val initial = service.revision.value
        if (subscription == null) {
            subscription = waiterScope.launch {
                var lastSent = initial
                service.revision.collect { revision ->
                    if (isCurrent() && revision > lastSent) {
                        lastSent = revision
                        notifications.onPublicHolidayRevision(revision, ::ignoreRevisionReply)
                    }
                }
            }
        }
        return initial
    }

    override fun updateAuthorization(sequence: Long, allowed: Boolean) {
        if (!isCurrent()) throw error("TYPED_ENGINE_DETACHED")
        if (subscription == null) throw error("HOLIDAY_NOT_SUBSCRIBED")
        if (sequence <= authorizationSequence) return
        authorizationSequence = sequence
        setNetworkAllowed(allowed)
    }

    override fun loadRange(
        requestId: Long,
        startDate: String,
        endDate: String,
        query: PublicHolidayQueryDto,
        callback: (Result<PublicHolidayRangeDto>) -> Unit,
    ) {
        val rejected = when {
            !isCurrent() -> "TYPED_ENGINE_DETACHED"
            subscription == null -> "HOLIDAY_NOT_SUBSCRIBED"
            requestId <= 0L || requests.containsKey(requestId) -> "HOLIDAY_INVALID_REQUEST"
            requests.size >= 12 -> "HOLIDAY_BUSY"
            else -> null
        }
        if (rejected != null) {
            callback(Result.failure(error(rejected)))
            return
        }
        val online = query != PublicHolidayQueryDto.OFFLINE
        val authorization = if (online) service.currentAuthorization() else null
        var snapshot: PublicHolidayRangeDto? = null
        val complete = replies.register { failure ->
            if (isCurrent()) {
                callback(if (failure == null) Result.success(checkNotNull(snapshot)) else Result.failure(failure))
            }
        }
        val job = waiterScope.launch(start = CoroutineStart.LAZY) {
            try {
                withTimeout(responseBudgetMillis) {
                    require(DATE_FORMAT.matches(startDate) && DATE_FORMAT.matches(endDate))
                    snapshot = service.loadRange(
                        LocalDate.parse(startDate),
                        LocalDate.parse(endDate),
                        force = query == PublicHolidayQueryDto.FORCE,
                        localOnly = !online,
                        authorization = authorization,
                    ).toDto()
                }
                if (online && authorization != null && authorization != service.currentAuthorization()) {
                    complete(error("HOLIDAY_CANCELLED"))
                } else {
                    complete(null)
                }
            } catch (_: TimeoutCancellationException) {
                complete(error("HOLIDAY_TIMEOUT"))
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: HolidayBusyException) {
                complete(error("HOLIDAY_BUSY"))
            } catch (_: IllegalArgumentException) {
                complete(error("HOLIDAY_INVALID_RANGE"))
            } catch (failure: Exception) {
                TypedDiagnostics.record(failure, "publicHoliday.loadRange")
                complete(error("HOLIDAY_UNEXPECTED"))
            } finally {
                if (requests[requestId]?.complete === complete) requests.remove(requestId)
            }
        }
        requests[requestId] = Request(job, complete)
        job.start()
    }

    override fun cancelRange(requestId: Long) {
        if (!isCurrent()) return
        val request = requests.remove(requestId) ?: return
        request.complete(error("HOLIDAY_CANCELLED"))
        request.job.cancel()
    }

    fun close() {
        if (closed) return
        closed = true
        setNetworkAllowed(false)
        subscription?.cancel()
        subscription = null
        for (request in requests.values.toList()) {
            request.complete(error("TYPED_ENGINE_DETACHED"))
            request.job.cancel()
        }
        requests.clear()
    }

    private fun error(code: String) = FlutterError(code, null, null)

    private fun HolidayRange.toDto() = PublicHolidayRangeDto(
        years.map { record ->
            PublicHolidayYearDto(
                record.year.year.toLong(),
                record.year.papers,
                record.year.days.map { it.toDto(record.year.year) },
                PublicHolidayStatusDto.valueOf(record.year.status.name),
                PublicHolidaySourceDto.valueOf(record.source.name),
                record.url,
                record.fetchedAt?.let { it.epochSeconds * 1_000_000 + it.nanosecondsOfSecond / 1000 },
            )
        },
        days.map { it.day.toDto(it.sourceYear) },
        PublicHolidayOriginDto.valueOf(origin.name),
        latestFetchedAt?.let { it.epochSeconds * 1_000_000 + it.nanosecondsOfSecond / 1000 },
    )

    private fun HolidayDay.toDto(sourceYear: Int) =
        PublicHolidayDayDto(date.toString(), name, isOffDay, sourceYear.toLong())

    private companion object {
        const val HOLIDAY_PROTOCOL_VERSION = 2L
        val DATE_FORMAT = Regex("[0-9]{4}-[0-9]{2}-[0-9]{2}")
    }
}

private fun ignoreRevisionReply(result: Result<Unit>) {
    result.exceptionOrNull()?.let { TypedDiagnostics.record(it, "publicHoliday.revision") }
}
