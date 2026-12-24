package moe.rinn.mychu.shared.core

import kotlinx.datetime.DateTimeUnit
import kotlinx.datetime.FixedOffsetTimeZone
import kotlinx.datetime.LocalDate
import kotlinx.datetime.LocalDateTime
import kotlinx.datetime.TimeZone
import kotlinx.datetime.UtcOffset
import kotlinx.datetime.atTime
import kotlinx.datetime.plus
import kotlinx.datetime.toInstant
import kotlinx.datetime.toLocalDateTime
import kotlin.time.Duration.Companion.microseconds
import kotlin.time.Duration.Companion.hours
import kotlin.time.Duration.Companion.minutes
import kotlin.time.Instant

/** Fixed UTC+08:00 wall clocks and their conversion to absolute instants. */
object East8Time {
    private val east8 = FixedOffsetTimeZone(UtcOffset(hours = 8))
    private val timestamp = Regex(
        """([0-9]{4})-([0-9]{2})-([0-9]{2})(?:[ T]([0-9]{2})(?::?([0-9]{2})(?::?([0-9]{2})(?:[.,]([0-9]+))?)?)?(?: ?([zZ])| ?([-+])([0-9]{2})(?::?([0-9]{2}))?)?)?""",
    )
    private val instantPattern = Regex(
        """([0-9]{4})-([0-9]{2})-([0-9]{2})(?:[T ]([0-9]{2}):([0-9]{2}):([0-9]{2})(?:\.([0-9]+))?(?:(Z|z)|([+-])([0-9]{2})(?::?([0-9]{2}))?)?)?""",
    )

    fun parse(value: String?): LocalDateTime? {
        val fields = timestamp.matchEntire(value?.trimDartWhitespace().orEmpty())?.groupValues ?: return null
        val year = fields[1].toInt()
        val month = fields[2].toInt()
        val day = fields[3].toInt()
        val hour = fields[4].number()
        val minute = fields[5].number()
        val second = fields[6].number()
        val fraction = fields[7]
        val zulu = fields[8]
        val sign = fields[9]
        val offsetHour = fields[10].number()
        val offsetMinute = fields[11]

        // Dart normalizes out-of-range civil components before interpreting the offset.
        val midnight = LocalDate(year, 1, 1)
            .plus(month - 1, DateTimeUnit.MONTH)
            .plus(day - 1, DateTimeUnit.DAY)
            .atTime(0, 0)
            .toInstant(UtcOffset.ZERO)
        val timeSeconds = hour * 3600L + minute * 60 + second
        val fractionMicros = fraction.take(6).padEnd(6, '0').toInt()
        val fieldsAsUtc = midnight + (timeSeconds * 1_000_000 + fractionMicros).microseconds

        if (zulu.isNotEmpty()) return fieldsAsUtc.toLocalDateTime(east8)
        if (sign.isEmpty()) return fieldsAsUtc.toLocalDateTime(TimeZone.UTC)

        val offset = (offsetHour * 60 + offsetMinute.number()).minutes
        val instant = if (sign == "-") fieldsAsUtc + offset else fieldsAsUtc - offset
        // Dart parses a bare ±HH as an offset, then keeps the resulting UTC fields.
        return instant.toLocalDateTime(if (offsetMinute.isEmpty()) TimeZone.UTC else east8)
    }

    fun toUtcInstant(wallClock: LocalDateTime): Instant = wallClock.toInstant(east8)

    fun parseInstant(value: Long): Instant? = epochMillisecondsToInstant(value)

    /**
     * Strict API timestamp parsing shared with Dart `parseEast8Instant`.
     *
     * - Long values and 13-digit strings are epoch milliseconds; 10-digit epoch
     *   seconds are rejected instead of silently becoming 1970.
     * - Strings with `Z` or an explicit offset are absolute instants.
     * - Zone-less date/times are interpreted as UTC+08:00 wall clocks.
     * - Invalid calendar/time values return null instead of normalizing.
     */
    fun parseInstant(value: String?): Instant? {
        val text = value?.trimDartWhitespace().orEmpty()
        if (text.isEmpty()) return null
        if (text.length == 13 && text.all { it in '0'..'9' }) {
            return epochMillisecondsToInstant(text.toLong())
        }
        val fields = instantPattern.matchEntire(text)?.groupValues ?: return null
        val year = fields[1].toInt()
        val month = fields[2].toInt()
        val day = fields[3].toInt()
        val date = runCatching { LocalDate(year, month, day) }.getOrNull() ?: return null
        val hasTime = fields[4].isNotEmpty()
        val wall = runCatching {
            if (hasTime) {
                date.atTime(
                    fields[4].toInt(),
                    fields[5].toInt(),
                    fields[6].toInt(),
                    fields[7].take(9).padEnd(9, '0').toInt(),
                )
            } else {
                date.atTime(0, 0)
            }
        }.getOrNull() ?: return null
        val wallUtc = wall.toInstant(UtcOffset.ZERO)
        if (fields[8].isNotEmpty()) return wallUtc
        val sign = fields[9]
        if (sign.isEmpty()) return wallUtc - 8.hours
        val offsetHour = fields[10].number()
        val offsetMinute = fields[11].number()
        if (offsetHour > 23 || offsetMinute > 59) return null
        val offsetMinutes = (offsetHour * 60 + offsetMinute) * if (sign == "-") -1 else 1
        return wallUtc - offsetMinutes.minutes
    }

    fun epochMillisecondsToInstant(value: Long): Instant? {
        if (value in 1_000_000_000L until 100_000_000_000L) return null
        return Instant.fromEpochMilliseconds(value)
    }

    private fun String.number(): Int = if (isEmpty()) 0 else toInt()
}
