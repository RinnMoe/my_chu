package moe.rinn.mychu.shared.core

import kotlinx.datetime.LocalDateTime
import kotlinx.datetime.TimeZone
import kotlinx.datetime.toLocalDateTime
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.add
import kotlinx.serialization.json.addJsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.int
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlin.test.Test
import kotlin.test.assertEquals

class SharedCoreContractTest {
    private val fixture = checkNotNull(javaClass.getResourceAsStream("/mychu_contract.json")) {
        "The shared contract fixture must be on the Android host-test classpath."
    }.bufferedReader(Charsets.UTF_8).use { Json.parseToJsonElement(it.readText()).jsonObject }

    @Test
    fun matchesEast8WallClockAndInstant() {
        for (case in cases("time")) {
            val wall = East8Time.parse(case.text("input"))
            assertEquals(case.text("wall"), wall?.let(::timestamp), case.id)
            val utc = wall?.let(East8Time::toUtcInstant)?.toLocalDateTime(TimeZone.UTC)
            assertEquals(case.text("utc"), utc?.let { timestamp(it) + "Z" }, case.id)
        }
    }

    @Test
    fun matchesStrictInstantParsing() {
        for (case in cases("instant")) {
            val raw = case.getValue("raw")
            val instant = if (raw is JsonNull) {
                null
            } else {
                val primitive = raw.jsonPrimitive
                if (primitive.isString) {
                    East8Time.parseInstant(primitive.content)
                } else {
                    East8Time.parseInstant(primitive.long)
                }
            }
            assertEquals(
                case.getValue("epochMillis").jsonPrimitive.longOrNull,
                instant?.toEpochMilliseconds(),
                case.id,
            )
        }
    }

    @Test
    fun matchesAnnualJsonDecoding() {
        for (case in cases("years")) {
            val year = PublicHolidayContract.parse(
                checkNotNull(case.text("body")),
                case.getValue("year").jsonPrimitive.int,
            )
            assertEquals(case.getValue("expected"), year?.let(::yearJson) ?: JsonNull, case.id)
        }
    }

    @Test
    fun matchesOfflineResourceOutcomes() {
        for (case in cases("resources")) {
            val body = when (case.text("load")) {
                "missing", "unreadable" -> null
                "text" -> checkNotNull(case.text("body"))
                else -> error("Unknown fixture resource state")
            }
            val year = PublicHolidayContract.readResource(body, case.getValue("year").jsonPrimitive.int)
            assertEquals(case.getValue("expected"), yearJson(year), case.id)
        }
    }

    @Test
    fun matchesStructuredHttpFailures() {
        for (case in cases("http")) {
            val status = case.getValue("status").jsonPrimitive.intOrNull
            val reason = classifyHttpFailure(status)
            assertEquals(case.getValue("expected"), reason?.let(::reasonJson) ?: JsonNull, "HTTP $status")
        }
    }

    @Test
    fun preservesStableFailureKeysAndKinds() {
        for (case in cases("reasons")) {
            val reason = SharedFailureReason.entries.single { it.key == case.text("key") }
            assertEquals(case, reasonJson(reason), reason.name)
        }
    }

    private fun cases(key: String) = fixture.getValue(key).jsonArray.map { it.jsonObject }

    private val JsonObject.id: String get() = checkNotNull(text("id"))

    private fun JsonObject.text(key: String): String? = getValue(key).jsonPrimitive.contentOrNull

    private fun timestamp(time: LocalDateTime): String =
        time.date.toString() + "T" + listOf(time.hour, time.minute, time.second).joinToString(":") {
            it.toString().padStart(2, '0')
        } + "." + (time.nanosecond / 1000).toString().padStart(6, '0')

    private fun yearJson(year: HolidayYear) = buildJsonObject {
        put("year", year.year)
        put("status", year.status.name.lowercase())
        putJsonArray("papers") { year.papers.forEach { add(it) } }
        putJsonArray("days") {
            for (day in year.days) {
                addJsonObject {
                    put("date", day.date.toString())
                    put("name", day.name)
                    put("isOffDay", day.isOffDay)
                }
            }
        }
    }

    private fun reasonJson(reason: SharedFailureReason) = buildJsonObject {
        put("key", reason.key)
        put("kind", reason.kind)
    }
}
