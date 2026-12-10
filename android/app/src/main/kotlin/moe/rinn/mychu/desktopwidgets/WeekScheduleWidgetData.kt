package moe.rinn.mychu.desktopwidgets

import java.time.Instant
import java.time.LocalDate
import java.time.temporal.ChronoUnit
import moe.rinn.mychu.NativeErrorLog
import org.json.JSONException

internal enum class WeekScheduleStatus {
    SIGNED_OUT, NO_SCHEDULE, CALENDAR_UNAVAILABLE, READY, UNAVAILABLE, OUTSIDE_TERM,
}

internal data class WeekCourseBlock(
    val startPeriod: Int,
    val endPeriod: Int,
    val courses: List<TodayScheduleCourse>,
)

internal data class WeekPeriodTime(
    val period: Int,
    val startTime: String,
    val endTime: String,
)

internal data class WeekGridSlot(
    val startPeriod: Int,
    val endPeriod: Int,
    val courses: List<TodayScheduleCourse>,
) {
    val span: Int get() = endPeriod - startPeriod + 1
    val isEmpty: Boolean get() = courses.isEmpty()
}

internal data class WeekPeriodSection(
    val startPeriod: Int,
    val endPeriod: Int,
    val days: List<List<WeekGridSlot>>,
)

internal data class WeekScheduleWidgetData(
    val businessDate: LocalDate,
    val weekStart: LocalDate,
    val status: WeekScheduleStatus,
    val currentWeek: Int? = null,
    val days: List<List<WeekCourseBlock>> = List(7) { emptyList() },
    val style: DesktopWidgetStyle = DesktopWidgetStyle(),
    val termPhase: TermPhase = TermPhase.Unknown,
    val showWeekend: Boolean = true,
    val periodTimes: List<WeekPeriodTime> = emptyList(),
)

internal object WeekScheduleSnapshotParser {
    fun unavailable(now: Instant): WeekScheduleWidgetData {
        val date = TodayScheduleSnapshotParser.businessDate(now)
        val monday = date.minusDays(date.dayOfWeek.value - 1L)
        return WeekScheduleWidgetData(
            businessDate = date,
            weekStart = monday,
            status = WeekScheduleStatus.UNAVAILABLE,
        )
    }

    fun parse(source: String, now: Instant): WeekScheduleWidgetData {
        val initial = unavailable(now)
        val root = TodayScheduleSnapshotParser.parseValidatedRoot(source)
        val style = TodayScheduleSnapshotParser.parseStyle(root)
        val schedule = root.optJSONObject("schedule")
            ?: throw JSONException("Missing schedule")

        val todayStatus = TodayScheduleSnapshotParser.parseScheduleStatus(schedule)
        val status = when (todayStatus) {
            TodayScheduleStatus.SIGNED_OUT -> WeekScheduleStatus.SIGNED_OUT
            TodayScheduleStatus.NO_SCHEDULE -> WeekScheduleStatus.NO_SCHEDULE
            TodayScheduleStatus.CALENDAR_UNAVAILABLE -> WeekScheduleStatus.CALENDAR_UNAVAILABLE
            TodayScheduleStatus.READY -> WeekScheduleStatus.READY
            TodayScheduleStatus.UNAVAILABLE -> WeekScheduleStatus.UNAVAILABLE
        }
        if (status != WeekScheduleStatus.READY) {
            return initial.copy(status = status, style = style)
        }
        if (!schedule.has("firstWeekStartDate") || !schedule.has("maxWeek") ||
            schedule.isNull("firstWeekStartDate") || schedule.isNull("maxWeek")
        ) {
            return initial.copy(style = style)
        }

        val firstWeek = try {
            LocalDate.parse(schedule.getString("firstWeekStartDate"))
        } catch (diagnosticError: RuntimeException) {
            NativeErrorLog.record(diagnosticError, "WeekScheduleWidgetData")
            throw JSONException("Invalid first week date")
        }
        val maxWeek = schedule.getInt("maxWeek")
        if (firstWeek.dayOfWeek.value != 1 || maxWeek < 1) {
            throw JSONException("Invalid week calendar")
        }

        val targetMonday = initial.weekStart
        val daysToTargetMonday = ChronoUnit.DAYS.between(firstWeek, targetMonday)
        val daysToBusiness = ChronoUnit.DAYS.between(firstWeek, initial.businessDate)
        val termPhase = when {
            daysToBusiness < 0 -> TermPhase.BeforeTerm((-daysToBusiness).toInt())
            daysToBusiness >= maxWeek.toLong() * 7L -> TermPhase.AfterTerm
            else -> TermPhase.InTerm((daysToBusiness / 7L + 1L).toInt())
        }

        val targetWeek = (daysToTargetMonday / 7L + 1L).toInt()
        if (daysToTargetMonday < 0 || targetWeek > maxWeek) {
            return initial.copy(
                status = WeekScheduleStatus.OUTSIDE_TERM,
                style = style,
                termPhase = termPhase,
            )
        }

        val weekDates = (0L..6L).map { initial.weekStart.plusDays(it) }
        val grouped = TodayScheduleSnapshotParser.extractAcademicCoursesForDates(
            schedule,
            weekDates.toSet(),
        )
        val days = weekDates.map { date ->
            val courses = grouped[date].orEmpty()
            if (courses.any { it.endPeriod > 11 }) {
                throw JSONException("Invalid week course periods")
            }
            mergeOverlapping(courses)
        }
        val periodTimes = parsePeriodTimes(schedule)
        return initial.copy(
            status = WeekScheduleStatus.READY,
            currentWeek = targetWeek,
            days = days,
            style = style,
            termPhase = termPhase,
            showWeekend = style.showWeekend,
            periodTimes = periodTimes,
        )
    }

    private fun parsePeriodTimes(schedule: org.json.JSONObject): List<WeekPeriodTime> {
        val raw = schedule.optJSONArray("periodTimes") ?: return emptyList()
        val timePattern = Regex("^\\d{2}:\\d{2}$")
        val byPeriod = linkedMapOf<Int, WeekPeriodTime>()
        for (index in 0 until raw.length()) {
            val item = raw.optJSONObject(index) ?: continue
            val period = item.optInt("period", -1)
            val startTime = item.optString("startTime")
            val endTime = item.optString("endTime")
            if (period in 1..11 && timePattern.matches(startTime) && timePattern.matches(endTime)) {
                byPeriod[period] = WeekPeriodTime(period, startTime, endTime)
            }
        }
        return byPeriod.values.sortedBy { it.period }
    }

    fun mergeOverlapping(courses: List<TodayScheduleCourse>): List<WeekCourseBlock> {
        val result = mutableListOf<WeekCourseBlock>()
        for (course in courses.sortedWith(
            compareBy<TodayScheduleCourse> { it.startPeriod }
                .thenBy { it.endPeriod }
                .thenBy { it.courseName },
        )) {
            val previous = result.lastOrNull()
            if (previous != null && course.startPeriod <= previous.endPeriod) {
                result[result.lastIndex] = previous.copy(
                    endPeriod = maxOf(previous.endPeriod, course.endPeriod),
                    courses = previous.courses + course,
                )
            } else {
                result.add(WeekCourseBlock(course.startPeriod, course.endPeriod, listOf(course)))
            }
        }
        return result
    }

    fun buildSections(days: List<List<WeekCourseBlock>>): List<WeekPeriodSection> {
        val splitAfter4 = days.none { day -> day.any { it.startPeriod <= 4 && it.endPeriod > 4 } }
        val splitAfter8 = days.none { day -> day.any { it.startPeriod <= 8 && it.endPeriod > 8 } }
        val ranges = when {
            splitAfter4 && splitAfter8 -> listOf(1..4, 5..8, 9..11)
            !splitAfter4 && splitAfter8 -> listOf(1..8, 9..11)
            splitAfter4 && !splitAfter8 -> listOf(1..4, 5..11)
            else -> listOf(1..11)
        }
        return ranges.map { range ->
            val sectionDays = days.map { blocks ->
                val inRange = blocks
                    .filter { it.startPeriod >= range.first && it.endPeriod <= range.last }
                    .sortedBy { it.startPeriod }
                val slots = mutableListOf<WeekGridSlot>()
                var cursor = range.first
                for (block in inRange) {
                    if (block.startPeriod > cursor) {
                        slots.add(WeekGridSlot(cursor, block.startPeriod - 1, emptyList()))
                    }
                    slots.add(WeekGridSlot(block.startPeriod, block.endPeriod, block.courses))
                    cursor = block.endPeriod + 1
                }
                if (cursor <= range.last) {
                    slots.add(WeekGridSlot(cursor, range.last, emptyList()))
                }
                slots
            }
            WeekPeriodSection(range.first, range.last, sectionDays)
        }
    }

    /**
     * Omits a standalone trailing evening section (periods 9+) when every visible day is empty.
     */
    fun trimEmptyTrailingEveningSection(
        sections: List<WeekPeriodSection>,
    ): List<WeekPeriodSection> {
        if (sections.size <= 1) return sections
        val last = sections.last()
        val isEmptyTrailingEvening = last.startPeriod >= 9 &&
            last.days.all { daySlots -> daySlots.all { it.isEmpty } }
        return if (isEmptyTrailingEvening) sections.dropLast(1) else sections
    }

    fun formatCellText(raw: String, maxUnitsPerLine: Int = 6, maxLines: Int = 2): String {
        val normalized = raw.trim().replace(Regex("\\s+"), " ")
        if (normalized.isEmpty() || maxUnitsPerLine <= 0 || maxLines <= 0) return ""

        val cps = normalized.codePoints().toArray()
        fun unitsOf(cp: Int): Int = if (cp <= 0x7F) 1 else 2
        fun appendCp(sb: StringBuilder, cp: Int) {
            sb.append(String(intArrayOf(cp), 0, 1))
        }

        val lines = mutableListOf<String>()
        var index = 0
        for (lineIndex in 0 until maxLines) {
            while (index < cps.size && cps[index] == ' '.code) {
                index++
            }
            if (index >= cps.size) break

            val isLast = lineIndex == maxLines - 1
            if (isLast) {
                var remainingUnits = 0
                for (j in index until cps.size) {
                    remainingUnits += unitsOf(cps[j])
                }
                if (remainingUnits <= maxUnitsPerLine) {
                    val tail = StringBuilder()
                    for (j in index until cps.size) {
                        appendCp(tail, cps[j])
                    }
                    lines.add(tail.toString().trimEnd())
                    index = cps.size
                    break
                }
                val limit = (maxUnitsPerLine - 1).coerceAtLeast(1)
                val line = StringBuilder()
                var used = 0
                while (index < cps.size) {
                    val w = unitsOf(cps[index])
                    if (used > 0 && used + w > limit) break
                    appendCp(line, cps[index])
                    used += w
                    index++
                }
                lines.add("${line.toString().trimEnd()}…")
                break
            }

            val line = StringBuilder()
            var used = 0
            while (index < cps.size) {
                val w = unitsOf(cps[index])
                if (used > 0 && used + w > maxUnitsPerLine) break
                appendCp(line, cps[index])
                used += w
                index++
            }
            lines.add(line.toString().trimEnd())
            if (index >= cps.size) break
        }
        return lines.joinToString("\n")
    }
}
