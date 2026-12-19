package moe.rinn.mychu.shared.storage

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject

sealed interface LegacyDecodeResult {
    data object Absent : LegacyDecodeResult
    data class Converted(
        val notes: List<CourseRecordNoteRecord>,
        val empty: Boolean,
    ) : LegacyDecodeResult
    data class Rejected(
        val code: String,
        val validCount: Int = 0,
        val invalidCount: Int = 0,
    ) : LegacyDecodeResult
}

object CourseRecordLegacyDecoder {
    private val knownFields = setOf(
        "id", "courseKey", "dayKey", "text", "createdAt",
        "tags", "lessonId", "positionMs",
    )
    private val datePattern = Regex(
        "^(\\d{4})-(\\d{2})-(\\d{2})" +
            "(?:[T ](\\d{2}):(\\d{2})(?::(\\d{2})(?:\\.(\\d{1,12}))?)?)?" +
            "(Z|[+-]\\d{2}:?\\d{2})?$",
    )
    private val intPattern = Regex("^-?(?:0|[1-9][0-9]*)$")

    /** Decodes the legacy loose JSON without using the old Dart decoder. */
    fun decode(raw: String?, localOffsetMinutes: Int): LegacyDecodeResult {
        if (raw == null) return LegacyDecodeResult.Absent
        if (raw.isBlank()) {
            return LegacyDecodeResult.Rejected(CourseRecordCodes.LEGACY_CORRUPT)
        }
        val root = try {
            StorageJson.parseToJsonElement(raw)
        } catch (_: Exception) {
            return LegacyDecodeResult.Rejected(CourseRecordCodes.LEGACY_CORRUPT)
        }
        if (root !is JsonArray) {
            return LegacyDecodeResult.Rejected(CourseRecordCodes.LEGACY_CORRUPT)
        }
        if (root.isEmpty()) {
            return LegacyDecodeResult.Converted(emptyList(), empty = true)
        }
        val notes = ArrayList<CourseRecordNoteRecord>(root.size)
        val seenIds = HashSet<String>()
        var invalidCount = 0
        var unsupportedShape = false
        for (element in root) {
            if (element !is JsonObject) {
                invalidCount++
                continue
            }
            val parsed = parseRecord(element, localOffsetMinutes)
            if (parsed is ParsedRecord.Invalid) {
                invalidCount++
                continue
            }
            if (parsed is ParsedRecord.UnsupportedShape) {
                unsupportedShape = true
                invalidCount++
                continue
            }
            val note = (parsed as ParsedRecord.Valid).note
            if (!seenIds.add(note.id)) {
                return LegacyDecodeResult.Rejected(
                    CourseRecordCodes.LEGACY_AMBIGUOUS_DUPLICATE_IDS,
                    validCount = notes.size,
                    invalidCount = invalidCount,
                )
            }
            notes.add(note)
        }
        if (unsupportedShape) {
            return LegacyDecodeResult.Rejected(
                CourseRecordCodes.LEGACY_UNSUPPORTED_SHAPE,
                validCount = notes.size,
                invalidCount = invalidCount,
            )
        }
        if (invalidCount > 0) {
            return LegacyDecodeResult.Rejected(
                CourseRecordCodes.LEGACY_PARTIAL_INVALID,
                validCount = notes.size,
                invalidCount = invalidCount,
            )
        }
        return LegacyDecodeResult.Converted(notes, empty = false)
    }

    private sealed interface ParsedRecord {
        data class Valid(val note: CourseRecordNoteRecord) : ParsedRecord
        data object Invalid : ParsedRecord
        data object UnsupportedShape : ParsedRecord
    }

    private fun parseRecord(
        map: JsonObject,
        localOffsetMinutes: Int,
    ): ParsedRecord {
        val id = requiredText(map["id"]) ?: return requiredFailure(map["id"])
        val courseKey = requiredText(map["courseKey"]) ?: return requiredFailure(map["courseKey"])
        val dayKey = requiredText(map["dayKey"]) ?: return requiredFailure(map["dayKey"])
        val text = requiredText(map["text"]) ?: return requiredFailure(map["text"])
        val createdAtRaw = map["createdAt"]
        if (createdAtRaw == null || createdAtRaw is JsonNull || createdAtRaw !is JsonPrimitive) {
            return ParsedRecord.Invalid
        }
        val createdAtText = createdAtRaw.content
        val createdAtMicros = parseDateTimeMicros(createdAtText, localOffsetMinutes)
            ?: return ParsedRecord.Invalid
        val tags = parseTags(map["tags"])
        val lessonId = map["lessonId"].let { value ->
            if (value is JsonPrimitive && value !is JsonNull && value.isString) value.content else null
        }
        val positionMs = map["positionMs"].let { value ->
            if (value is JsonPrimitive && value !is JsonNull && !value.isString &&
                intPattern.matches(value.content)
            ) {
                value.content.toLongOrNull()
            } else {
                null
            }
        }
        val extensions = LinkedHashMap<String, JsonElement>()
        for ((key, value) in map) {
            if (key !in knownFields) extensions[key] = value
        }
        return ParsedRecord.Valid(
            CourseRecordNoteRecord(
                id = id,
                courseKey = courseKey,
                dayKey = dayKey,
                text = text,
                createdAtUtcMicros = createdAtMicros,
                legacyCreatedAtText = createdAtText,
                tags = tags,
                lessonId = lessonId,
                positionMs = positionMs,
                legacyExtensions = if (extensions.isEmpty()) null else JsonObject(extensions).toString(),
            ),
        )
    }

    private fun requiredFailure(value: JsonElement?): ParsedRecord {
        return if (value is JsonObject || value is JsonArray) {
            ParsedRecord.UnsupportedShape
        } else {
            ParsedRecord.Invalid
        }
    }

    private fun requiredText(value: JsonElement?): String? {
        if (value !is JsonPrimitive || value is JsonNull) return null
        return value.content.trim().takeIf { it.isNotEmpty() }
    }

    private fun parseTags(value: JsonElement?): List<String> {
        if (value !is JsonArray) return emptyList()
        val result = ArrayList<String>()
        val seen = HashSet<String>()
        for (item in value) {
            if (item is JsonPrimitive && item !is JsonNull && item.isString) {
                val tag = item.content.trim()
                if (tag.isNotEmpty() && seen.add(tag)) result.add(tag)
            }
        }
        return result
    }

    internal fun parseDateTimeMicros(raw: String, localOffsetMinutes: Int): Long? {
        val match = datePattern.matchEntire(raw) ?: return null
        val year = match.groupValues[1].toIntOrNull() ?: return null
        val month = match.groupValues[2].toIntOrNull() ?: return null
        val day = match.groupValues[3].toIntOrNull() ?: return null
        val hour = match.groupValues[4].ifEmpty { "0" }.toIntOrNull() ?: return null
        val minute = match.groupValues[5].ifEmpty { "0" }.toIntOrNull() ?: return null
        val second = match.groupValues[6].ifEmpty { "0" }.toIntOrNull() ?: return null
        val fraction = match.groupValues[7]
        val zone = match.groupValues[8]
        if (month !in 1..12 || day !in 1..daysInMonth(year, month)) return null
        if (hour !in 0..23 || minute !in 0..59 || second !in 0..59) return null
        val micros = if (fraction.isEmpty()) {
            0L
        } else {
            fraction.take(6).padEnd(6, '0').toLongOrNull() ?: return null
        }
        val offsetMinutes = when {
            zone.isEmpty() || zone == "Z" -> if (zone == "Z") 0 else localOffsetMinutes
            else -> {
                val sign = if (zone[0] == '-') -1 else 1
                val digits = zone.substring(1).replace(":", "")
                val zoneHour = digits.substring(0, 2).toIntOrNull() ?: return null
                val zoneMinute = digits.substring(2, 4).toIntOrNull() ?: return null
                if (zoneHour !in 0..23 || zoneMinute !in 0..59) return null
                sign * (zoneHour * 60 + zoneMinute)
            }
        }
        val days = daysFromCivil(year, month, day)
        val seconds = days * 86_400L + hour * 3_600L + minute * 60L + second
        return (seconds - offsetMinutes * 60L) * 1_000_000L + micros
    }

    private fun daysInMonth(year: Int, month: Int): Int = when (month) {
        1, 3, 5, 7, 8, 10, 12 -> 31
        4, 6, 9, 11 -> 30
        else -> if ((year % 4 == 0 && year % 100 != 0) || year % 400 == 0) 29 else 28
    }

    private fun daysFromCivil(year: Int, month: Int, day: Int): Long {
        var y = year
        if (month <= 2) y -= 1
        val era = (if (y >= 0) y else y - 399) / 400
        val yoe = y - era * 400
        val adjustedMonth = month + if (month > 2) -3 else 9
        val doy = (153 * adjustedMonth + 2) / 5 + day - 1
        val doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era.toLong() * 146_097L + doe.toLong() - 719_468L
    }
}
