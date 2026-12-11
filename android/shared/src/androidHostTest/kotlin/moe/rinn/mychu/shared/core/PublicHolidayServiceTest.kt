package moe.rinn.mychu.shared.core

import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlin.time.Clock
import kotlin.time.Instant
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.yield
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withTimeout
import kotlinx.datetime.LocalDate
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import moe.rinn.mychu.shared.holidays.HolidayBusyException
import moe.rinn.mychu.shared.holidays.HolidayEndpoint
import moe.rinn.mychu.shared.holidays.HolidayOrigin
import moe.rinn.mychu.shared.holidays.HolidaySource
import moe.rinn.mychu.shared.holidays.PublicHolidayIo
import moe.rinn.mychu.shared.holidays.PublicHolidayService

class PublicHolidayServiceTest {
    private val clock = object : Clock {
        override fun now() = Instant.parse("2026-12-10T12:00:00Z")
    }
    private val fixture = checkNotNull(javaClass.getResource("/mychu_contract.json")).readText()
        .let { Json.parseToJsonElement(it).jsonObject }

    @Test
    fun bundledProductionYearsUseTheActualParserAndHaveNoRemoteMetadata() = exercise { scope ->
        val years = fixture.getValue("productionHolidayYears").jsonArray.map { it.jsonPrimitive.int }
        val assets = generateSequence(File(".").absoluteFile) { it.parentFile }
            .map { File(it, "assets/data/public_holidays") }.first { it.isDirectory }
        val io = TestIo()
        for (year in years) io.assets[year] = File(assets, "$year.json").readText()
        val service = PublicHolidayService(scope, io)
        for (year in years) {
            val record = service.loadYear(year, force = true)
            val raw = Json.parseToJsonElement(io.assets.getValue(year)).jsonObject
            assertEquals(raw.getValue("year").jsonPrimitive.int, record.year.year)
            assertEquals(raw.getValue("papers").jsonArray.map { it.jsonPrimitive.content }, record.year.papers)
            assertEquals(
                raw.getValue("days").jsonArray.map { item ->
                    val day = item.jsonObject
                    HolidayDay(
                        LocalDate.parse(day.getValue("date").jsonPrimitive.content),
                        day.getValue("name").jsonPrimitive.content,
                        day.getValue("isOffDay").jsonPrimitive.content.toBooleanStrict(),
                    )
                },
                record.year.days,
            )
            assertEquals(HolidayYearStatus.AVAILABLE, record.year.status)
            assertEquals(HolidaySource.BUNDLED, record.source)
            assertEquals(null, record.fetchedAt)
            assertEquals(null, record.url)
        }
        assertEquals(0, io.network.size)
        assertEquals(0L, service.revision.value)
    }

    @Test
    fun offlineRangeMergesNewerAnnouncementAndNeverRefreshes() = exercise { scope ->
        val io = TestIo()
        for (item in fixture.getValue("holidayRangeYears").jsonArray.map { it.jsonObject }) {
            io.assets[item.getValue("year").jsonPrimitive.int] = item.getValue("body").jsonPrimitive.content
        }
        val service = PublicHolidayService(scope, io)
        val result = service.loadRange(LocalDate(2026, 12, 30), LocalDate(2026, 12, 31), false, true)
        assertEquals(listOf(2026, 2027), result.years.map { it.year.year })
        assertEquals(HolidayOrigin.BUNDLED, result.origin)
        val expected = fixture.getValue("holidayRangeExpected").jsonArray
        val actual = result.days.map {
            buildJsonObject {
                put("date", it.day.date.toString())
                put("name", it.day.name)
                put("isOffDay", it.day.isOffDay)
                put("sourceYear", it.sourceYear)
            }
        }
        assertEquals(expected.toList(), actual)
        assertTrue(io.network.isEmpty())
    }

    @Test
    fun v1CacheSurvivesServiceRebuildAndKeepsTheNewerSource() = exercise { scope ->
        val io = TestIo()
        io.assets[2026] = published(2026)
        io.cache(HolidayEndpoint.RAW, 2026, "2026-12-09T09:30:00.123456Z", published(2026))
        io.cache(HolidayEndpoint.JSDELIVR, 2026, "2026-12-09T09:00:00.000Z", published(2026))
        val first = PublicHolidayService(scope, io).loadYear(2026)
        val cold = PublicHolidayService(scope, io).loadYear(2026, force = true)
        assertEquals(first, cold)
        assertEquals(HolidaySource.CACHED, first.source)
        assertEquals(HolidayEndpoint.RAW.url(2026), first.url)
        assertEquals(Instant.parse("2026-12-09T09:30:00.123456Z"), first.fetchedAt)
        assertTrue(io.network.isEmpty())
    }

    @Test
    fun freshEmptyWaitsForForceAndStaleCacheRevalidatesAtExactly24Hours() = exercise { scope ->
        val io = TestIo()
        val gate = CompletableDeferred<String>()
        io.remote = { _, _ -> gate.await() }
        io.cache(HolidayEndpoint.RAW, 2030, "2026-12-09T12:00:00.000001Z", empty(2030))
        io.cache(HolidayEndpoint.RAW, 2031, "2026-12-09T12:00:00.000Z", empty(2031))
        val service = PublicHolidayService(scope, io, clock)
        assertEquals(HolidaySource.CACHED, service.loadYear(2030).source)
        assertTrue(io.network.isEmpty())
        assertEquals(HolidaySource.CACHED, service.loadYear(2031).source)
        val forced = async { service.loadYear(2031, force = true) }
        gate.complete(published(2031))
        val refreshed = forced.await()
        assertEquals(HolidayYearStatus.AVAILABLE, refreshed.year.status)
        assertEquals(listOf(HolidayEndpoint.RAW to 2031), io.network)
        assertEquals(1L, service.revision.value)
    }

    @Test
    fun primaryParseFailureUsesCdnAndFailedWriteDoesNotLeakToOfflineProjection() = exercise { scope ->
        val io = TestIo()
        io.remote = { endpoint, year -> if (endpoint == HolidayEndpoint.RAW) "not JSON" else published(year) }
        io.failWrites = true
        val service = PublicHolidayService(scope, io, clock)
        val date = LocalDate(2030, 1, 1)
        assertEquals(HolidaySource.REMOTE, service.loadYear(2030).source)
        assertEquals(2, io.network.size)
        assertEquals(HolidayOrigin.UNAVAILABLE, service.loadRange(date, date, false, true).origin)
        assertEquals(2, io.network.size)
        assertEquals(1L, service.revision.value)
        assertEquals(listOf("unexpected", "unexpected"), io.failures)
    }

    @Test
    fun cancelledWaiterDoesNotCancelSharedFetchAndRevocationStopsFallback() = exercise { scope ->
        val io = TestIo()
        val started = CompletableDeferred<Unit>()
        val gate = CompletableDeferred<Unit>()
        io.remote = { _, _ -> started.complete(Unit); gate.await(); error("network failed") }
        val service = PublicHolidayService(scope, io)
        val abandoned = async { service.loadYear(2030) }
        started.await()
        abandoned.cancel()
        val next = async { service.loadYear(2030) }
        io.allowed = false
        gate.complete(Unit)
        assertEquals(HolidaySource.UNAVAILABLE, next.await().source)
        assertEquals(listOf(HolidayEndpoint.RAW to 2030), io.network)
        assertEquals(0L, service.revision.value)
        assertTrue(service.loadYear(2030, force = true).year.days.isEmpty())
    }

    @Test
    fun cancelledDistinctWaitersCannotGrowTheProcessQueue() = exercise { scope ->
        val io = TestIo()
        val release = CompletableDeferred<Unit>()
        val threeStarted = CompletableDeferred<Unit>()
        val service = PublicHolidayService(scope, io)
        io.remote = { _, year ->
            if (io.network.size == 3) threeStarted.complete(Unit)
            release.await()
            published(year)
        }
        val waiting = (2030..2035).map { year ->
            async(start = CoroutineStart.UNDISPATCHED) { service.loadYear(year) }
        }
        threeStarted.await()
        // Give the other three loads a chance to join the bounded refresh queue.
        repeat(12) { yield() }
        waiting.forEach { it.cancel() }

        repeat(20) { index ->
            assertFailsWith<HolidayBusyException> { service.loadYear(2040 + index) }
        }
        assertEquals(3, io.network.size)
        io.allowed = false
        io.allowed = true
        val held = (2030..2035).map { year ->
            async(start = CoroutineStart.UNDISPATCHED) { service.loadYear(year) }
        }
        release.complete(Unit)
        assertTrue(held.all { it.await().source == HolidaySource.UNAVAILABLE })
        assertEquals(3, io.network.size)
        assertEquals(0L, service.revision.value)
        assertEquals(HolidaySource.REMOTE, service.loadYear(2040).source)
        assertEquals(4, io.network.size)
    }

    @Test
    fun cancelledOfflineReadsCountUntilTheAssetWorkEnds() = exercise { scope ->
        val io = TestIo()
        val release = CompletableDeferred<Unit>()
        val saturated = CompletableDeferred<Unit>()
        var started = 0
        io.asset = { year ->
            if (++started == 12) saturated.complete(Unit)
            release.await()
            published(year)
        }
        val service = PublicHolidayService(scope, io)
        suspend fun offline(year: Int): HolidayOrigin {
            val date = LocalDate(year, 1, 1)
            return service.loadRange(date, date, false, true).origin
        }

        val pending = (2030..2041).map { year -> async { offline(year) } }
        saturated.await()
        pending.forEach { it.cancel() }
        val shared = async(start = CoroutineStart.UNDISPATCHED) { offline(2030) }
        val queued = async(start = CoroutineStart.UNDISPATCHED) { offline(2042) }
        assertFailsWith<HolidayBusyException> { service.loadYear(2042) }
        assertFalse(queued.isCompleted)
        assertEquals(12, started)
        release.complete(Unit)
        assertEquals(HolidayOrigin.BUNDLED, shared.await())
        assertEquals(HolidayOrigin.BUNDLED, queued.await())
        assertTrue(io.network.isEmpty())
    }

    @Test
    fun successfulWriteFencesOldOfflineReadBeforeRevision() = exercise { scope ->
        val io = TestIo()
        val date = LocalDate(2030, 1, 1)
        val remoteStarted = CompletableDeferred<Unit>()
        val remoteBody = CompletableDeferred<String>()
        val oldCacheRead = CompletableDeferred<Unit>()
        val releaseOldAsset = CompletableDeferred<Unit>()
        io.remote = { _, _ -> remoteStarted.complete(Unit); remoteBody.await() }
        val service = PublicHolidayService(scope, io, clock)
        val online = async { service.loadYear(2030) }
        remoteStarted.await()
        io.onCacheRead = { key ->
            if (key.endsWith(".jsdelivr")) oldCacheRead.complete(Unit)
        }
        var assetCalls = 0
        io.asset = {
            if (++assetCalls == 1) releaseOldAsset.await()
            null
        }
        val old = async { service.loadRange(date, date, false, true) }
        oldCacheRead.await()

        remoteBody.complete(published(2030))
        service.revision.first { it == 1L }
        assertEquals(HolidaySource.REMOTE, online.await().source)
        assertEquals(HolidayOrigin.CACHED, service.loadRange(date, date, false, true).origin)
        assertFalse(old.isCompleted)
        releaseOldAsset.complete(Unit)
        assertEquals(HolidayOrigin.UNAVAILABLE, old.await().origin)
        assertEquals(HolidayOrigin.CACHED, service.loadRange(date, date, false, true).origin)
    }

    @Test
    fun saturatedOfflineProjectionWaitsForTheCommittedYearAndKeepsTheOtherYear() = exercise { scope ->
        val io = TestIo()
        val lastDay = LocalDate(2030, 12, 31)
        val firstDay = LocalDate(2031, 1, 1)
        val remoteStarted = CompletableDeferred<Unit>()
        val remoteBody = CompletableDeferred<String>()
        io.remote = { _, _ -> remoteStarted.complete(Unit); remoteBody.await() }
        val service = PublicHolidayService(scope, io, clock)
        val online = async { service.loadYear(2030) }
        remoteStarted.await()

        val allReading = CompletableDeferred<Unit>()
        val oldCacheRead = CompletableDeferred<Unit>()
        val gates = (2030..2041).associateWith { CompletableDeferred<Unit>() }
        io.onCacheRead = { key ->
            if (key == HolidayEndpoint.JSDELIVR.cacheKey(2030)) oldCacheRead.complete(Unit)
        }
        val started = mutableSetOf<Int>()
        io.asset = { year ->
            if (started.add(year)) {
                if (started.size == 12) allReading.complete(Unit)
                gates.getValue(year).await()
            }
            if (year == 2031) published(year) else null
        }
        val old = gates.keys.associateWith { year ->
            async {
                val date = LocalDate(year, 1, 1)
                service.loadRange(date, date, false, true)
            }
        }
        allReading.await()
        oldCacheRead.await()

        remoteBody.complete(published(2030).replace("2030-01-01", "2030-12-31"))
        service.revision.first { it == 1L }
        assertEquals(HolidaySource.REMOTE, online.await().source)

        val crossYear = async(start = CoroutineStart.UNDISPATCHED) {
            service.loadRange(lastDay, firstDay, false, true)
        }
        val revised = async(start = CoroutineStart.UNDISPATCHED) {
            val withinYear = LocalDate(2030, 1, 1)
            service.loadRange(withinYear, withinYear, false, true)
        }
        assertFalse(revised.isCompleted)
        assertFalse(crossYear.isCompleted)
        assertEquals(12, started.size)

        gates.getValue(2032).complete(Unit)
        val committed = revised.await().years.single()
        assertEquals(HolidaySource.CACHED, committed.source)
        assertEquals(lastDay, committed.year.days.single().date)
        assertFalse(old.getValue(2030).isCompleted)
        assertFalse(crossYear.isCompleted)

        gates.getValue(2031).complete(Unit)
        val snapshot = crossYear.await()
        assertEquals(listOf(HolidaySource.CACHED, HolidaySource.BUNDLED), snapshot.years.map { it.source })
        assertEquals(listOf(lastDay, firstDay), snapshot.days.map { it.day.date })
        assertEquals(1L, service.revision.value)
        gates.values.forEach { it.complete(Unit) }
        assertEquals(HolidayOrigin.UNAVAILABLE, old.getValue(2030).await().origin)
        assertEquals(listOf(HolidayEndpoint.RAW to 2030), io.network)
    }

    @Test
    fun failedWriteAndRevisionLeaveOldOfflineReadValid() = exercise { scope ->
        val io = TestIo()
        val date = LocalDate(2030, 1, 1)
        val remoteStarted = CompletableDeferred<Unit>()
        val remoteBody = CompletableDeferred<String>()
        val assetStarted = CompletableDeferred<Unit>()
        val releaseAsset = CompletableDeferred<Unit>()
        io.remote = { _, _ -> remoteStarted.complete(Unit); remoteBody.await() }
        io.failWrites = true
        val service = PublicHolidayService(scope, io, clock)
        val online = async { service.loadYear(2030) }
        remoteStarted.await()
        var assetCalls = 0
        io.asset = {
            assetCalls++
            assetStarted.complete(Unit)
            releaseAsset.await()
            null
        }
        val old = async { service.loadRange(date, date, false, true) }
        assetStarted.await()
        remoteBody.complete(published(2030))
        service.revision.first { it == 1L }
        val after = async(start = CoroutineStart.UNDISPATCHED) { service.loadRange(date, date, false, true) }
        yield()
        assertEquals(1, assetCalls)
        releaseAsset.complete(Unit)
        assertEquals(HolidayOrigin.UNAVAILABLE, old.await().origin)
        assertEquals(HolidayOrigin.UNAVAILABLE, after.await().origin)
        assertEquals(HolidaySource.REMOTE, online.await().source)
    }

    private fun exercise(block: suspend CoroutineScope.(CoroutineScope) -> Unit) = runBlocking {
        val scope = CoroutineScope(coroutineContext + SupervisorJob())
        try {
            withTimeout(5_000) { block(scope) }
        } finally {
            scope.cancel()
        }
    }

    private class TestIo : PublicHolidayIo {
        val assets = mutableMapOf<Int, String>()
        private val cache = mutableMapOf<String, String>()
        val network = mutableListOf<Pair<HolidayEndpoint, Int>>()
        val failures = mutableListOf<String>()
        var failWrites = false
        private var generation = 1L
        var allowed = true
            set(value) {
                if (value != field) generation++
                field = value
            }
        var asset: suspend (Int) -> String? = { assets[it] }
        var onCacheRead: (String) -> Unit = {}
        var remote: suspend (HolidayEndpoint, Int) -> String = { _, _ -> error("offline") }

        override suspend fun readAsset(year: Int) = asset(year)
        override suspend fun readCache(key: String) = cache[key].also { onCacheRead(key) }
        override suspend fun writeCache(key: String, value: String, authorization: Long): Boolean {
            check(!failWrites)
            if (authorization() != authorization) return false
            cache[key] = value
            return true
        }
        override suspend fun fetch(endpoint: HolidayEndpoint, year: Int, authorization: Long): String {
            network.add(endpoint to year)
            return remote(endpoint, year)
        }
        override fun authorization() = generation.takeIf { allowed }
        override fun publishIfAuthorized(authorization: Long, publish: () -> Unit): Boolean {
            if (authorization() != authorization) return false
            publish()
            return true
        }
        override fun reportFailure(reason: String, cause: Exception?) { failures.add(reason) }

        fun cache(endpoint: HolidayEndpoint, year: Int, fetchedAt: String, body: String) {
            cache[endpoint.cacheKey(year)] = buildJsonObject {
                put("url", endpoint.url(year))
                put("fetchedAt", fetchedAt)
                put("body", body)
            }.toString()
        }
    }

    private fun empty(year: Int) = """{"year":$year,"papers":[],"days":[]}"""
    private fun published(year: Int) =
        """{"year":$year,"papers":[],"days":[{"date":"$year-01-01","name":"A","isOffDay":true}]}"""
}
