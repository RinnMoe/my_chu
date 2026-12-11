package moe.rinn.mychu.shared.holidays

import kotlin.time.Clock
import kotlin.time.Duration.Companion.hours
import kotlin.time.Instant
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.sync.withPermit
import kotlinx.datetime.LocalDate
import kotlinx.datetime.Month
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import moe.rinn.mychu.shared.core.HolidayDay
import moe.rinn.mychu.shared.core.HolidayYear
import moe.rinn.mychu.shared.core.HolidayYearStatus
import moe.rinn.mychu.shared.core.PublicHolidayContract

enum class HolidaySource { REMOTE, CACHED, BUNDLED, UNAVAILABLE }
enum class HolidayOrigin { REMOTE, CACHED, BUNDLED, MIXED, UNAVAILABLE }

enum class HolidayEndpoint(val cacheVariant: String) {
    RAW("raw"), JSDELIVR("jsdelivr");

    fun url(year: Int): String = when (this) {
        RAW -> "https://raw.githubusercontent.com/NateScarlet/holiday-cn/master/$year.json"
        JSDELIVR -> "https://cdn.jsdelivr.net/gh/NateScarlet/holiday-cn@master/$year.json"
    }

    fun cacheKey(year: Int): String = "public.holidays.v1.$year.$cacheVariant"
}

data class HolidayRecord(
    val year: HolidayYear,
    val source: HolidaySource,
    val url: String? = null,
    val fetchedAt: Instant? = null,
)

data class AnnouncedHoliday(val day: HolidayDay, val sourceYear: Int)

data class HolidayRange(
    val days: List<AnnouncedHoliday>,
    val years: List<HolidayRecord>,
    val origin: HolidayOrigin,
    val latestFetchedAt: Instant?,
)

interface PublicHolidayIo {
    suspend fun readAsset(year: Int): String?
    suspend fun readCache(key: String): String?
    suspend fun writeCache(key: String, value: String, authorization: Long): Boolean
    suspend fun fetch(endpoint: HolidayEndpoint, year: Int, authorization: Long): String
    fun authorization(): Long?
    fun publishIfAuthorized(authorization: Long, publish: () -> Unit): Boolean
    fun reportFailure(reason: String, cause: Exception? = null)
}

class HolidayBusyException : IllegalStateException("Public holiday work is at capacity")

/** Process-scoped ownership. A cancelled caller only stops waiting for process work. */
class PublicHolidayService(
    private val scope: CoroutineScope,
    private val io: PublicHolidayIo,
    private val clock: Clock = Clock.System,
) {
    private val state = Mutex()
    private val fetchSlots = Semaphore(3)
    private val memory = mutableMapOf<Int, HolidayRecord>()
    private val loads = mutableMapOf<Int, Deferred<HolidayRecord>>()
    private class LocalRead {
        lateinit var result: Deferred<HolidayRecord?>
    }
    private val localLoads = mutableMapOf<Int, LocalRead>()
    // Invalidated reads keep their slot until their own I/O finishes.
    private var activeLocalReads = 0
    private val localAdmissions = MutableStateFlow(0L)
    private val refreshes = mutableMapOf<Int, Deferred<HolidayRecord?>>()
    private val mutableRevision = MutableStateFlow(0L)
    val revision = mutableRevision.asStateFlow()

    fun currentAuthorization(): Long? = io.authorization()

    suspend fun loadRange(
        start: LocalDate,
        end: LocalDate,
        force: Boolean,
        localOnly: Boolean,
        authorization: Long? = if (localOnly) null else io.authorization(),
    ): HolidayRange {
        require(start <= end && start.year in 1..9999 && end.year in 1..9999)
        require(end.year - start.year < MAX_RANGE_YEARS)
        val sourceYears = (start.year..end.year).toMutableList()
        if (end.month == Month.DECEMBER) sourceYears.add(end.year + 1)
        val results = sourceYears.chunked(3).flatMap { group ->
            coroutineScope {
                group.map { year ->
                    async {
                        if (localOnly) {
                            local(year, waitForCapacity = true) ?: unavailable(year)
                        } else {
                            try {
                                loadYear(year, force, authorization)
                            } catch (_: HolidayBusyException) {
                                null
                            }
                        }
                    }
                }.awaitAll()
            }
        }
        if (results.all { it == null }) throw HolidayBusyException()
        val records = results.mapIndexed { index, result -> result ?: unavailable(sourceYears[index]) }
        val byDateAndName = mutableMapOf<Pair<LocalDate, String>, AnnouncedHoliday>()
        for (record in records) {
            for (day in record.year.days) {
                if (day.date !in start..end) continue
                val key = day.date to day.name
                val previous = byDateAndName[key]
                if (previous == null || previous.sourceYear < record.year.year) {
                    byDateAndName[key] = AnnouncedHoliday(day, record.year.year)
                }
            }
        }
        val sources = records.map { it.source }.filter { it != HolidaySource.UNAVAILABLE }.toSet()
        val origin = when (sources.singleOrNull()) {
            HolidaySource.REMOTE -> HolidayOrigin.REMOTE
            HolidaySource.CACHED -> HolidayOrigin.CACHED
            HolidaySource.BUNDLED -> HolidayOrigin.BUNDLED
            else -> if (sources.isEmpty()) HolidayOrigin.UNAVAILABLE else HolidayOrigin.MIXED
        }
        return HolidayRange(
            byDateAndName.values.sortedWith(compareBy({ it.day.date }, { it.day.name })),
            records,
            origin,
            records.mapNotNull { it.fetchedAt }.maxOrNull(),
        )
    }

    suspend fun loadYear(
        year: Int,
        force: Boolean = false,
        authorization: Long? = io.authorization(),
    ): HolidayRecord {
        val pending = state.withLock {
            loads[year]?.let { return@withLock it }
            val cached = memory[year]
            if (cached != null && (cached.published || !force && cached.freshEmpty())) return cached
            if (loads.size >= MAX_LOADS) throw HolidayBusyException()
            scope.async(start = CoroutineStart.LAZY) {
                try {
                    load(year, force, authorization)
                } finally {
                    state.withLock { loads.remove(year) }
                }
            }.also {
                loads[year] = it
                it.start()
            }
        }
        return pending.await()
    }

    private suspend fun load(year: Int, force: Boolean, authorization: Long?): HolidayRecord {
        val current = state.withLock { memory[year] }
        if (current != null && (current.published || !force && current.freshEmpty())) return current
        val local = local(year)
        if (local?.published == true) return rememberLocal(year, local)
        val canRefresh = authorization != null && io.authorization() == authorization
        if (!force && local != null) {
            val result = rememberLocal(year, local)
            if (canRefresh && (local.source != HolidaySource.CACHED || !local.freshEmpty())) {
                refresh(year, checkNotNull(authorization))
            }
            return result
        }
        if (authorization == null || !canRefresh) return local ?: unavailable(year)
        if (force) {
            val inProgress = state.withLock { refreshes[year] }
            val result = inProgress?.await()
            if (io.authorization() != authorization) return local ?: unavailable(year)
            if (result != null) return result
        }
        val pending = refresh(year, authorization)
        if (pending == null) {
            if (local != null) return rememberLocal(year, local)
            throw HolidayBusyException()
        }
        return pending.await() ?: local?.let { rememberLocal(year, it) } ?: unavailable(year)
    }

    // The projection entry point uses this same local I/O path and never reads
    // the online memory map, including fresh remote results that failed to persist.
    private suspend fun local(year: Int, waitForCapacity: Boolean = false): HolidayRecord? {
        while (true) {
            val before = localAdmissions.value
            val pending = state.withLock {
                localLoads[year]?.let { return@withLock it.result }
                if (activeLocalReads >= MAX_LOCAL_READS) return@withLock null
                activeLocalReads++
                val read = LocalRead()
                read.result = scope.async(start = CoroutineStart.LAZY) {
                    try {
                        readLocal(year)
                    } finally {
                        state.withLock {
                            if (localLoads[year] === read) localLoads.remove(year)
                            activeLocalReads--
                            localAdmissions.value++
                        }
                    }
                }
                localLoads[year] = read
                read.result.start()
                localAdmissions.value++
                read.result
            }
            if (pending != null) return pending.await()
            if (!waitForCapacity) throw HolidayBusyException()
            // The caller's scope owns this wait. Only admitted reads enter process scope.
            // The generation wakes callers for a released slot or a newly joinable read.
            localAdmissions.first { it != before }
        }
    }

    private suspend fun readLocal(year: Int): HolidayRecord? = coroutineScope {
        val cached = async {
            attempt {
                HolidayEndpoint.entries.mapNotNull { endpoint ->
                    val raw = io.readCache(endpoint.cacheKey(year)) ?: return@mapNotNull null
                    decodeCache(year, endpoint, raw)
                }.maxByOrNull { checkNotNull(it.fetchedAt) }
            }
        }
        val bundled = async {
            attempt {
                val body = io.readAsset(year) ?: return@attempt null
                val data = PublicHolidayContract.parse(body, year)
                if (data == null) io.reportFailure("unexpected")
                data?.let { HolidayRecord(it, HolidaySource.BUNDLED) }
            }
        }
        val cache = cached.await()
        val bundle = bundled.await()
        when {
            cache == null -> bundle
            bundle?.published == true && (!cache.published || checkNotNull(cache.fetchedAt) < BUNDLE_SNAPSHOT) -> bundle
            else -> cache
        }
    }

    private suspend fun refresh(year: Int, authorization: Long): Deferred<HolidayRecord?>? = state.withLock {
        refreshes[year]?.let { return@withLock it }
        if (refreshes.size >= MAX_REFRESHES) return@withLock null
        scope.async(start = CoroutineStart.LAZY) {
            try {
                fetchSlots.withPermit { fetch(year, authorization) }
            } finally {
                state.withLock { refreshes.remove(year) }
            }
        }.also {
            refreshes[year] = it
            it.start()
        }
    }

    private suspend fun fetch(year: Int, authorization: Long): HolidayRecord? {
        for (endpoint in HolidayEndpoint.entries) {
            if (io.authorization() != authorization) return null
            val body = attempt { io.fetch(endpoint, year, authorization) } ?: continue
            scope.coroutineContext.ensureActive()
            if (io.authorization() != authorization) return null
            val now = clock.now()
            val fetchedAt = Instant.fromEpochSeconds(now.epochSeconds, (now.nanosecondsOfSecond / 1000) * 1000L)
            val data = PublicHolidayContract.parse(body, year)
            if (data == null) {
                io.reportFailure("unexpected")
                continue
            }
            val url = endpoint.url(year)
            val envelope = buildJsonObject {
                put("url", url)
                put("fetchedAt", fetchedAt.toString())
                put("body", body)
            }
            if (io.authorization() != authorization) return null
            val persisted = attempt {
                io.writeCache(endpoint.cacheKey(year), envelope.toString(), authorization)
            } == true
            val remote = HolidayRecord(data, HolidaySource.REMOTE, url, fetchedAt)
            return state.withLock {
                if (persisted) localLoads.remove(year)
                val published = io.publishIfAuthorized(authorization) {
                    memory[year] = remote
                    mutableRevision.value++
                }
                remote.takeIf { published }
            }
        }
        return null
    }

    private suspend fun rememberLocal(year: Int, value: HolidayRecord): HolidayRecord = state.withLock {
        val previous = memory[year]
        if (previous?.published == true ||
            previous?.source == HolidaySource.REMOTE && !value.published &&
            checkNotNull(previous.fetchedAt) >= (value.fetchedAt ?: Instant.DISTANT_PAST)
        ) {
            previous
        } else {
            value.also { memory[year] = it }
        }
    }

    private fun decodeCache(year: Int, endpoint: HolidayEndpoint, raw: String): HolidayRecord? {
        return try {
            val envelope = Json.parseToJsonElement(raw) as? JsonObject ?: return null
            val url = endpoint.url(year)
            if (envelope.text("url") != url) return null
            val fetchedAt = Instant.parse(envelope.text("fetchedAt") ?: return null)
            val data = PublicHolidayContract.parse(envelope.text("body") ?: return null, year) ?: return null
            HolidayRecord(data, HolidaySource.CACHED, url, fetchedAt)
        } catch (error: IllegalArgumentException) {
            io.reportFailure("unexpected", error)
            null
        }
    }

    private fun JsonObject.text(key: String): String? =
        (get(key) as? JsonPrimitive)?.takeIf { it.isString }?.content

    private suspend fun <T> attempt(block: suspend () -> T): T? = try {
        block()
    } catch (error: CancellationException) {
        throw error
    } catch (error: Exception) {
        io.reportFailure("unexpected", error)
        null
    }

    private val HolidayRecord.published get() = year.status == HolidayYearStatus.AVAILABLE

    private fun HolidayRecord.freshEmpty(): Boolean =
        year.status == HolidayYearStatus.EMPTY && fetchedAt?.let {
            val age = clock.now() - it
            !age.isNegative() && age < 24.hours
        } == true

    private fun unavailable(year: Int) = HolidayRecord(
        HolidayYear(year, emptyList(), emptyList(), HolidayYearStatus.UNAVAILABLE),
        HolidaySource.UNAVAILABLE,
    )

    companion object {
        const val MAX_RANGE_YEARS = 16
        private const val MAX_LOADS = 12
        private const val MAX_LOCAL_READS = 12
        private const val MAX_REFRESHES = 6
        private val BUNDLE_SNAPSHOT = Instant.parse("2026-12-07T00:00:00Z")
    }
}
