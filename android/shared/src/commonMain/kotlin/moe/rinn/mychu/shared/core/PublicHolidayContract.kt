package moe.rinn.mychu.shared.core

import kotlinx.datetime.LocalDate
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.intOrNull

enum class HolidayYearStatus { AVAILABLE, EMPTY, UNAVAILABLE }

data class HolidayDay(val date: LocalDate, val name: String, val isOffDay: Boolean)

/** The announcement year can differ from the calendar year of its dates. */
data class HolidayYear(
    val year: Int,
    val papers: List<String>,
    val days: List<HolidayDay>,
    val status: HolidayYearStatus,
)

object PublicHolidayContract {
    private val dateFormat = Regex("""[0-9]{4}-[0-9]{2}-[0-9]{2}""")
    private val integerFormat = Regex("""-?(?:0|[1-9][0-9]*)""")
    private val numberFormat = Regex("""-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?""")

    fun parse(body: String, expectedYear: Int): HolidayYear? {
        if (!body.hasStrictJsonTokens()) return null
        val decoded = try {
            Json.parseToJsonElement(body)
        } catch (_: SerializationException) {
            return null
        }
        val yearData = decoded as? JsonObject ?: return null

        val year = (yearData["year"] as? JsonPrimitive)
            ?.takeUnless { it.isString }
            ?.takeIf { integerFormat.matches(it.content) }
            ?.intOrNull
        if (year != expectedYear) return null

        val rawPapers = yearData["papers"] as? JsonArray ?: return null
        val papers = rawPapers.map { it.stringValue() ?: return null }
        val rawDays = yearData["days"] as? JsonArray ?: return null
        val days = rawDays.map { parseDay(it) ?: return null }
        val status = if (days.isEmpty()) HolidayYearStatus.EMPTY else HolidayYearStatus.AVAILABLE
        return HolidayYear(expectedYear, papers, days, status)
    }

    /** The caller supplies null when the resource is absent or unreadable. */
    fun readResource(body: String?, expectedYear: Int): HolidayYear =
        body?.let { parse(it, expectedYear) }
            ?: HolidayYear(expectedYear, emptyList(), emptyList(), HolidayYearStatus.UNAVAILABLE)

    private fun parseDay(element: JsonElement): HolidayDay? {
        val day = element as? JsonObject ?: return null
        val name = day["name"]?.stringValue()?.trimDartWhitespace()?.takeIf { it.isNotEmpty() } ?: return null
        val dateText = day["date"]?.stringValue()?.takeIf(dateFormat::matches) ?: return null
        val date = try {
            LocalDate.parse(dateText)
        } catch (_: IllegalArgumentException) {
            return null
        }
        val isOffDay = (day["isOffDay"] as? JsonPrimitive)
            ?.takeUnless { it.isString }
            ?.takeIf { it.content == "true" || it.content == "false" }
            ?.booleanOrNull ?: return null
        return HolidayDay(date, name, isOffDay)
    }

    private fun JsonElement.stringValue(): String? =
        (this as? JsonPrimitive)?.takeIf { it.isString }?.content

    // The tree reader is lenient about bare literals and raw control chars,
    // and duplicate keys can hide an invalid token in the resulting tree.
    // Validate those lexical rules here and leave JSON structure to the reader.
    private fun String.hasStrictJsonTokens(): Boolean {
        val separators = " \t\r\n{}[]:,"
        var index = 0
        while (index < length) {
            when (this[index]) {
                '"' -> {
                    index++
                    while (index < length && this[index] != '"') {
                        if (this[index] == '\\') index++
                        if (index == length || this[index] < ' ') return false
                        index++
                    }
                    if (index == length) return false
                    index++
                }
                in separators -> index++
                else -> {
                    val start = index++
                    while (index < length && this[index] != '"' && this[index] !in separators) index++
                    val token = substring(start, index)
                    if (token != "true" && token != "false" && token != "null" && !numberFormat.matches(token)) {
                        return false
                    }
                }
            }
        }
        return true
    }
}
