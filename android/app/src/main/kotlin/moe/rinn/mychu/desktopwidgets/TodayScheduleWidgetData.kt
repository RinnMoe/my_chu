package moe.rinn.mychu.desktopwidgets

import java.time.Instant
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZoneOffset
import java.time.temporal.ChronoUnit
import moe.rinn.mychu.NativeErrorLog
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

internal enum class TodayScheduleStatus {
    SIGNED_OUT,
    NO_SCHEDULE,
    CALENDAR_UNAVAILABLE,
    READY,
    UNAVAILABLE,
}

internal data class DesktopWidgetStyle(
    val palette: String = "classic",
    val showWeekend: Boolean = true,
    val showTomorrowWhenDone: Boolean = true,
    val backgroundOpacity: Float = 1f,
    val compatibilityMode: Boolean = false,
)

internal sealed interface TermPhase {
    data class BeforeTerm(val daysUntilStart: Int) : TermPhase
    data class InTerm(val currentWeek: Int) : TermPhase
    data object AfterTerm : TermPhase
    data object Unknown : TermPhase
}

internal data class TodayScheduleCourse(
    val courseName: String,
    val location: String,
    val displayTime: String,
    val startPeriod: Int,
    val endPeriod: Int,
    val endAt: Instant?,
    val startAt: Instant? = null,
    val startTimeText: String? = null,
    val endTimeText: String? = null,
    val periodLabel: String = "",
) {
    fun isOngoing(now: Instant): Boolean =
        startAt != null && endAt != null && !now.isBefore(startAt) && endAt.isAfter(now)
}

internal data class TodayScheduleWidgetData(
    val businessDate: LocalDate,
    val status: TodayScheduleStatus,
    val tomorrowStatus: TodayScheduleStatus = status,
    val courses: List<TodayScheduleCourse> = emptyList(),
    val sourceLabel: String? = null,
    val style: DesktopWidgetStyle = DesktopWidgetStyle(),
    val termPhase: TermPhase = TermPhase.Unknown,
    val allEndedToday: Boolean = false,
    val tomorrowDate: LocalDate = businessDate.plusDays(1),
    val tomorrowCourses: List<TodayScheduleCourse> = emptyList(),
    val tomorrowSourceLabel: String? = null,
)

internal fun formatTomorrowPreview(course: TodayScheduleCourse): String {
    val startHour = course.startTimeText?.split(':')?.firstOrNull()?.toIntOrNull()
    val time = course.startTimeText ?: course.periodLabel
    val prefix = if (startHour != null && startHour < 12) "明早" else "明天"
    return if (time.isNotBlank()) "$prefix $time ${course.courseName}" else "明天 ${course.courseName}"
}

internal data class UpcomingScheduleWidgetData(
    val businessDate: LocalDate,
    val tomorrowDate: LocalDate,
    val todayStatus: TodayScheduleStatus,
    val tomorrowStatus: TodayScheduleStatus,
    val todayCourses: List<TodayScheduleCourse> = emptyList(),
    val allEndedToday: Boolean = false,
    val tomorrowCourses: List<TodayScheduleCourse> = emptyList(),
    val termPhase: TermPhase = TermPhase.Unknown,
    val sourceLabel: String? = null,
    val style: DesktopWidgetStyle = DesktopWidgetStyle(),
)

internal object TodayScheduleSnapshotParser {
    val east8: ZoneOffset = ZoneOffset.ofHours(8)
    private val datePattern = Regex("^\\d{4}-\\d{2}-\\d{2}$")
    private val timePattern = Regex("^\\d{2}:\\d{2}$")

    fun businessDate(now: Instant = Instant.now()): LocalDate =
        now.atOffset(east8).toLocalDate()

    fun parseForNow(source: String, now: Instant = Instant.now()): TodayScheduleWidgetData =
        parse(source, businessDate(now), now)

    fun parse(
        source: String,
        businessDate: LocalDate,
        now: Instant? = null,
        academicOnly: Boolean = false,
    ): TodayScheduleWidgetData {
        val root = parseValidatedRoot(source)
        val style = parseStyle(root)
        val schedule = root.optJSONObject("schedule")
            ?: throw JSONException("Missing schedule")
        val status = parseScheduleStatus(schedule)
        val termPhase = if (status == TodayScheduleStatus.READY) {
            parseTermPhase(schedule, businessDate)
        } else {
            TermPhase.Unknown
        }

        val tomorrowDate = businessDate.plusDays(1)
        val recent = if (!academicOnly && status != TodayScheduleStatus.SIGNED_OUT) {
            parseValidatedRecentWindow(root)
        } else {
            null
        }
        val todayRecent = recent?.takeIf { businessDate >= it.first && businessDate <= it.last }
        val tomorrowRecent = recent?.takeIf { tomorrowDate >= it.first && tomorrowDate <= it.last }

        val academicByDay = if (status == TodayScheduleStatus.READY &&
            (todayRecent == null || tomorrowRecent == null)
        ) {
            extractAcademicCoursesForDates(schedule, setOf(businessDate, tomorrowDate))
        } else {
            if (status == TodayScheduleStatus.READY) {
                validateAcademicHeaderAndOccurrences(schedule)
            }
            emptyMap()
        }

        val todayRaw = if (todayRecent != null) {
            todayRecent.coursesFor(businessDate)
        } else {
            academicByDay[businessDate].orEmpty()
        }
        val tomorrowRaw = if (tomorrowRecent != null) {
            tomorrowRecent.coursesFor(tomorrowDate)
        } else {
            academicByDay[tomorrowDate].orEmpty()
        }

        val activeToday = if (now != null) {
            todayRaw.filter { it.endAt == null || it.endAt.isAfter(now) }
        } else {
            todayRaw
        }
        val resolvedStatus = if (todayRecent != null) TodayScheduleStatus.READY else status
        val sourceLabel = when {
            todayRecent != null -> if (todayRecent.freshOn(businessDate)) null else "待更新"
            resolvedStatus == TodayScheduleStatus.READY && !academicOnly && root.has("recentSchedule") -> "静态课表"
            else -> null
        }
        val tomorrowSourceLabel = when {
            tomorrowRecent != null -> if (tomorrowRecent.freshOn(businessDate)) null else "待更新"
            status == TodayScheduleStatus.READY && !academicOnly && root.has("recentSchedule") -> "静态课表"
            else -> null
        }

        val resolvedTomorrowStatus = if (tomorrowRecent != null) TodayScheduleStatus.READY else status

        return TodayScheduleWidgetData(
            businessDate = businessDate,
            status = resolvedStatus,
            tomorrowStatus = resolvedTomorrowStatus,
            courses = if (resolvedStatus == TodayScheduleStatus.READY) activeToday else emptyList(),
            sourceLabel = sourceLabel,
            style = style,
            termPhase = termPhase,
            allEndedToday = resolvedStatus == TodayScheduleStatus.READY && todayRaw.isNotEmpty() && activeToday.isEmpty(),
            tomorrowDate = tomorrowDate,
            tomorrowCourses = if (resolvedTomorrowStatus == TodayScheduleStatus.READY) tomorrowRaw else emptyList(),
            tomorrowSourceLabel = tomorrowSourceLabel,
        )
    }

    fun parseUpcoming(source: String, now: Instant = Instant.now()): UpcomingScheduleWidgetData {
        val todayData = parse(source, businessDate(now), now)
        return UpcomingScheduleWidgetData(
            businessDate = todayData.businessDate,
            tomorrowDate = todayData.tomorrowDate,
            todayStatus = todayData.status,
            tomorrowStatus = todayData.tomorrowStatus,
            todayCourses = todayData.courses,
            allEndedToday = todayData.allEndedToday,
            tomorrowCourses = todayData.tomorrowCourses,
            termPhase = todayData.termPhase,
            sourceLabel = todayData.sourceLabel ?: todayData.tomorrowSourceLabel,
            style = todayData.style,
        )
    }

    fun parseValidatedRoot(source: String): JSONObject {
        val root = JSONObject(source)
        if (root.optInt("schemaVersion", -1) != 1 ||
            root.optInt("timezoneOffsetMinutes", -1) != 480
        ) {
            throw JSONException("Unsupported desktop widget snapshot")
        }
        return root
    }

    fun parseStyle(root: JSONObject): DesktopWidgetStyle {
        val raw = root.optJSONObject("style") ?: return DesktopWidgetStyle()
        val palette = raw.optString("palette", "classic").let {
            if (it in setOf("classic", "ocean", "sunset")) it else "classic"
        }
        val rawOpacity = raw.optDouble("backgroundOpacity", 1.0)
        val backgroundOpacity = if (rawOpacity.isFinite()) {
            rawOpacity.toFloat().coerceIn(0f, 1f)
        } else {
            1f
        }
        return DesktopWidgetStyle(
            palette = palette,
            showWeekend = raw.optBoolean("showWeekend", true),
            showTomorrowWhenDone = raw.optBoolean("showTomorrowWhenDone", true),
            backgroundOpacity = backgroundOpacity,
            compatibilityMode = raw.optBoolean("compatibilityMode", false),
        )
    }

    fun parseScheduleStatus(schedule: JSONObject): TodayScheduleStatus =
        when (schedule.optString("status")) {
            "signedOut" -> TodayScheduleStatus.SIGNED_OUT
            "noSchedule" -> TodayScheduleStatus.NO_SCHEDULE
            "calendarUnavailable" -> TodayScheduleStatus.CALENDAR_UNAVAILABLE
            "ready" -> TodayScheduleStatus.READY
            else -> throw JSONException("Invalid schedule status")
        }

    fun parseTermPhase(schedule: JSONObject, businessDate: LocalDate): TermPhase {
        if (!schedule.has("firstWeekStartDate") || !schedule.has("maxWeek") ||
            schedule.isNull("firstWeekStartDate") || schedule.isNull("maxWeek")
        ) {
            return TermPhase.Unknown
        }
        val firstWeek = try {
            LocalDate.parse(schedule.getString("firstWeekStartDate"))
        } catch (diagnosticError: RuntimeException) {
            NativeErrorLog.record(diagnosticError, "TodayScheduleWidgetData")
            throw JSONException("Invalid first week date")
        }
        val maxWeek = schedule.getInt("maxWeek")
        if (firstWeek.dayOfWeek.value != 1 || maxWeek < 1) {
            throw JSONException("Invalid week calendar")
        }
        val daysSinceStart = ChronoUnit.DAYS.between(firstWeek, businessDate)
        return when {
            daysSinceStart < 0 -> TermPhase.BeforeTerm((-daysSinceStart).toInt())
            daysSinceStart >= maxWeek.toLong() * 7L -> TermPhase.AfterTerm
            else -> TermPhase.InTerm((daysSinceStart / 7L + 1L).toInt())
        }
    }

    private fun validateAcademicHeaderAndOccurrences(schedule: JSONObject) {
        extractAcademicCoursesForDates(schedule, emptySet())
    }

    fun extractAcademicCoursesForDates(
        schedule: JSONObject,
        targetDates: Set<LocalDate>,
    ): Map<LocalDate, List<TodayScheduleCourse>> {
        if (schedule.optString("semesterId").isBlank()) {
            throw JSONException("Missing semester ID")
        }
        val occurrences = schedule.optJSONArray("occurrences")
            ?: throw JSONException("Missing occurrences")
        val grouped = HashMap<LocalDate, MutableList<TodayScheduleCourse>>()
        for (index in 0 until occurrences.length()) {
            val occurrence = occurrences.optJSONObject(index)
                ?: throw JSONException("Invalid occurrence")
            val dateText = occurrence.optString("date")
            if (!datePattern.matches(dateText)) {
                throw JSONException("Invalid occurrence date")
            }
            val date = try {
                LocalDate.parse(dateText)
            } catch (diagnosticError: RuntimeException) {
                NativeErrorLog.record(diagnosticError, "TodayScheduleWidgetData")
                throw JSONException("Invalid occurrence date")
            }
            val name = occurrence.optString("courseName").trim()
            if (name.isEmpty()) throw JSONException("Missing course name")
            val startPeriod = occurrence.optInt("startPeriod", -1)
            val endPeriod = occurrence.optInt("endPeriod", -1)
            if (startPeriod < 1 || endPeriod < startPeriod) {
                throw JSONException("Invalid course periods")
            }
            if (date !in targetDates) continue

            val startTime = occurrence.optString("startTime").takeIf {
                it.isNotEmpty() && timePattern.matches(it)
            }
            val endTime = occurrence.optString("endTime").takeIf {
                it.isNotEmpty() && timePattern.matches(it)
            }
            val startAt = startTime?.let {
                try {
                    date.atTime(LocalTime.parse(it)).toInstant(east8)
                } catch (diagnosticError: RuntimeException) {
                    NativeErrorLog.record(diagnosticError, "TodayScheduleWidgetData")
                    null
                }
            }
            val endAt = endTime?.let {
                try {
                    date.atTime(LocalTime.parse(it)).toInstant(east8)
                } catch (diagnosticError: RuntimeException) {
                    NativeErrorLog.record(diagnosticError, "TodayScheduleWidgetData")
                    null
                }
            }
            val pLabel = occurrence.optString("periodLabel")
                .ifBlank { periodLabel(startPeriod, endPeriod) }
            val course = TodayScheduleCourse(
                courseName = name,
                location = occurrence.optString("location").trim(),
                displayTime = if (startTime != null && endTime != null) {
                    "$startTime–$endTime"
                } else {
                    pLabel
                },
                startPeriod = startPeriod,
                endPeriod = endPeriod,
                endAt = endAt,
                startAt = startAt,
                startTimeText = startTime,
                endTimeText = endTime,
                periodLabel = pLabel,
            )
            grouped.getOrPut(date) { ArrayList() }.add(course)
        }
        val comparator = compareBy<TodayScheduleCourse> { it.startPeriod }
            .thenBy { it.endPeriod }
            .thenBy { it.courseName }
        for (list in grouped.values) {
            list.sortWith(comparator)
        }
        return grouped
    }

    private data class DatedRecentCourse(
        val date: LocalDate,
        val course: TodayScheduleCourse,
    )

    private class ValidatedRecentWindow(
        val first: LocalDate,
        val last: LocalDate,
        val fetched: Instant,
        val freshFlag: Boolean,
        val datedCourses: List<DatedRecentCourse>,
    ) {
        fun coursesFor(date: LocalDate): List<TodayScheduleCourse> =
            datedCourses.filter { it.date == date }.map { it.course }
        fun freshOn(date: LocalDate): Boolean =
            freshFlag && fetched.atOffset(east8).toLocalDate() == date
    }

    private fun parseValidatedRecentWindow(root: JSONObject): ValidatedRecentWindow? {
        val recent = root.optJSONObject("recentSchedule") ?: return null
        val first = LocalDate.parse(recent.getString("startDate"))
        val last = LocalDate.parse(recent.getString("endDate"))
        if (last != first.plusDays(6)) throw JSONException("Invalid recent range")
        val fetched = Instant.parse(recent.getString("fetchedAt"))
        val raw = recent.getJSONArray("courses")
        val list = ArrayList<DatedRecentCourse>(raw.length())
        for (index in 0 until raw.length()) {
            val item = raw.getJSONObject(index)
            val start = Instant.parse(item.getString("start"))
            val end = Instant.parse(item.getString("end"))
            val startEast8 = start.atOffset(east8)
            val endEast8 = end.atOffset(east8)
            val day = startEast8.toLocalDate()
            if (!end.isAfter(start) || day < first || day > last) {
                throw JSONException("Invalid recent course time")
            }
            val name = item.getString("name").trim()
            if (name.isEmpty() || item.getString("id").isBlank()) {
                throw JSONException("Invalid recent course")
            }
            val startText = startEast8.toLocalTime().toString().take(5)
            val endText = endEast8.toLocalTime().toString().take(5)
            val startPeriod = item.optInt("startPeriod", 0)
            val endPeriod = item.optInt("endPeriod", 0)
            val pLabel = if (startPeriod > 0 && endPeriod >= startPeriod) {
                periodLabel(startPeriod, endPeriod)
            } else {
                ""
            }
            list.add(
                DatedRecentCourse(
                    date = day,
                    course = TodayScheduleCourse(
                        courseName = name,
                        location = item.getString("location").trim(),
                        displayTime = "$startText–$endText",
                        startPeriod = startPeriod,
                        endPeriod = endPeriod,
                        endAt = end,
                        startAt = start,
                        startTimeText = startText,
                        endTimeText = endText,
                        periodLabel = pLabel,
                    ),
                ),
            )
        }
        list.sortBy { it.course.startAt }
        return ValidatedRecentWindow(
            first = first,
            last = last,
            fetched = fetched,
            freshFlag = recent.optBoolean("fresh", false),
            datedCourses = list,
        )
    }

    private fun periodLabel(start: Int, end: Int): String =
        if (start == end) "第${start}节" else "第${start}–${end}节"
}
