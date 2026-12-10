package moe.rinn.mychu.desktopwidgets

import java.time.Instant
import java.time.LocalDate
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.json.JSONException

class TodayScheduleSnapshotParserTest {
    @Test
    fun `today is selected in east eight regardless of device timezone`() {
        val snapshot = snapshot(
            status = "ready",
            semesterId = "term-1",
            occurrences = listOf(
                occurrence("2026-09-27", "昨天的课程", 1, 1),
                occurrence("2026-09-28", "高等数学", 1, 2),
            ),
        )

        val result = TodayScheduleSnapshotParser.parseForNow(
            snapshot,
            Instant.parse("2026-09-27T16:30:00Z"),
        )

        assertEquals(LocalDate.parse("2026-09-28"), result.businessDate)
        assertEquals(listOf("高等数学"), result.courses.map { it.courseName })
        assertNotNull(result.courses.single().startAt)
        assertEquals("10:00", result.courses.single().startTimeText)
        assertEquals("11:40", result.courses.single().endTimeText)
    }

    @Test
    fun `courses sort by period and keep period fallback when time is absent`() {
        val result = TodayScheduleSnapshotParser.parse(
            snapshot(
                status = "ready",
                semesterId = "term-1",
                occurrences = listOf(
                    occurrence("2026-09-28", "英语", 3, 4),
                    occurrence("2026-09-28", "数学", 1, 2, startTime = null, endTime = null),
                ),
            ),
            LocalDate.parse("2026-09-28"),
        )

        assertEquals(listOf("数学", "英语"), result.courses.map { it.courseName })
        assertEquals("第1–2节", result.courses.first().displayTime)
        assertEquals("10:00–11:40", result.courses.last().displayTime)
    }

    @Test
    fun `unavailable schedule states never show occurrences`() {
        val cases = mapOf(
            "signedOut" to TodayScheduleStatus.SIGNED_OUT,
            "noSchedule" to TodayScheduleStatus.NO_SCHEDULE,
            "calendarUnavailable" to TodayScheduleStatus.CALENDAR_UNAVAILABLE,
        )
        for ((status, expected) in cases) {
            val result = TodayScheduleSnapshotParser.parse(
                snapshot(status = status, semesterId = null, occurrences = emptyList()),
                LocalDate.parse("2026-09-28"),
            )
            assertEquals(expected, result.status)
            assertEquals(emptyList<TodayScheduleCourse>(), result.courses)
        }
    }

    @Test
    fun `unsupported schema is rejected`() {
        val snapshot = snapshot(
            status = "ready",
            semesterId = "term-1",
            occurrences = emptyList(),
        ).replace("\"schemaVersion\": 1", "\"schemaVersion\": 2")

        assertThrows(JSONException::class.java) {
            TodayScheduleSnapshotParser.parse(snapshot, LocalDate.parse("2026-09-28"))
        }
    }

    @Test
    fun `all ended today carries tomorrow preview and term phase`() {
        val source = """
            {
              "schemaVersion": 1,
              "generatedAt": "2026-09-28T00:00:00.000Z",
              "timezoneOffsetMinutes": 480,
              "style": {
                "palette": "ocean",
                "showWeekend": false,
                "showTomorrowWhenDone": true,
                "backgroundOpacity": 0.6,
                "frostedGlass": true
              },
              "schedule": {
                "status": "ready",
                "semesterId": "term-1",
                "firstWeekStartDate": "2026-09-07",
                "maxWeek": 20,
                "occurrences": [
                  ${occurrence("2026-09-28", "早八高数", 1, 2, "08:30", "10:05")},
                  ${occurrence("2026-09-29", "大学物理", 3, 4, "10:25", "12:00")}
                ]
              }
            }
        """.trimIndent()

        val morning = TodayScheduleSnapshotParser.parseForNow(
            source,
            Instant.parse("2026-09-28T01:00:00Z"),
        )
        assertFalse(morning.allEndedToday)
        assertTrue(morning.courses.single().isOngoing(Instant.parse("2026-09-28T01:00:00Z")))
        assertEquals(TermPhase.InTerm(4), morning.termPhase)
        assertEquals("ocean", morning.style.palette)
        assertFalse(morning.style.showWeekend)
        assertEquals(0.6f, morning.style.backgroundOpacity, 0.001f)

        val evening = TodayScheduleSnapshotParser.parseForNow(
            source,
            Instant.parse("2026-09-28T04:00:00Z"),
        )
        assertTrue(evening.courses.isEmpty())
        assertTrue(evening.allEndedToday)
        assertEquals(listOf("大学物理"), evening.tomorrowCourses.map { it.courseName })

        val upcoming = TodayScheduleSnapshotParser.parseUpcoming(
            source,
            Instant.parse("2026-09-28T04:00:00Z"),
        )
        assertTrue(upcoming.allEndedToday)
        assertTrue(upcoming.todayCourses.isEmpty())
        assertEquals(listOf("大学物理"), upcoming.tomorrowCourses.map { it.courseName })
    }

    @Test
    fun `recentSchedule controls freshness hints and authoritative empty days`() {
        fun withRecent(fresh: Boolean, fetchedAt: String, coursesJson: String): String = """
            {
              "schemaVersion": 1,
              "generatedAt": "2026-09-28T00:00:00.000Z",
              "timezoneOffsetMinutes": 480,
              "schedule": {
                "status": "ready",
                "semesterId": "term-1",
                "firstWeekStartDate": "2026-09-07",
                "maxWeek": 20,
                "occurrences": [
                  ${occurrence("2026-09-28", "教务课程", 1, 2, "08:30", "10:05")},
                  ${occurrence("2026-10-06", "窗口外教务课程", 3, 4, "10:25", "12:00")}
                ]
              },
              "recentSchedule": {
                "startDate": "2026-09-28",
                "endDate": "2026-10-04",
                "fetchedAt": "$fetchedAt",
                "fresh": $fresh,
                "courses": [$coursesJson]
              }
            }
        """.trimIndent()

        val freshCourse = """{"id":"roomis:1","name":"调休实训","location":"B201","start":"2026-09-28T00:30:00Z","end":"2026-09-28T02:05:00Z","startPeriod":1,"endPeriod":2}"""
        val freshToday = TodayScheduleSnapshotParser.parseForNow(
            withRecent(true, "2026-09-28T00:00:00Z", freshCourse),
            Instant.parse("2026-09-28T00:00:00Z"),
        )
        assertEquals(listOf("调休实训"), freshToday.courses.map { it.courseName })
        assertEquals(null, freshToday.sourceLabel)

        val staleToday = TodayScheduleSnapshotParser.parseForNow(
            withRecent(false, "2026-09-28T00:00:00Z", freshCourse),
            Instant.parse("2026-09-28T00:00:00Z"),
        )
        assertEquals("待更新", staleToday.sourceLabel)

        val emptyCoveredToday = TodayScheduleSnapshotParser.parseForNow(
            withRecent(true, "2026-09-28T00:00:00Z", ""),
            Instant.parse("2026-09-28T00:00:00Z"),
        )
        assertTrue(emptyCoveredToday.courses.isEmpty())

        val uncoveredFuture = TodayScheduleSnapshotParser.parseForNow(
            withRecent(true, "2026-09-28T00:00:00Z", freshCourse),
            Instant.parse("2026-10-06T00:00:00Z"),
        )
        assertEquals(listOf("窗口外教务课程"), uncoveredFuture.courses.map { it.courseName })
        assertEquals("静态课表", uncoveredFuture.sourceLabel)
    }

    @Test
    fun `before term, after term, live bus pulse and tomorrow preview copy`() {
        val beforeSource = """
            {
              "schemaVersion": 1,
              "generatedAt": "2026-09-04T00:00:00.000Z",
              "timezoneOffsetMinutes": 480,
              "schedule": {
                "status": "ready",
                "semesterId": "term-1",
                "firstWeekStartDate": "2026-09-07",
                "maxWeek": 1,
                "occurrences": []
              }
            }
        """.trimIndent()
        val before = TodayScheduleSnapshotParser.parseForNow(beforeSource, Instant.parse("2026-09-04T02:00:00Z"))
        assertEquals(TermPhase.BeforeTerm(3), before.termPhase)

        val after = TodayScheduleSnapshotParser.parseForNow(beforeSource, Instant.parse("2026-09-14T02:00:00Z"))
        assertEquals(TermPhase.AfterTerm, after.termPhase)

        val prevVersion = DesktopWidgetSnapshotBus.state.value.version
        val pulseNow = Instant.parse("2026-09-04T03:00:00Z")
        DesktopWidgetSnapshotBus.publish(pulseNow, beforeSource)
        val published = DesktopWidgetSnapshotBus.state.value
        assertTrue(published.version > prevVersion)
        assertEquals(pulseNow, published.now)
        assertEquals(beforeSource, published.raw)

        val morning = TodayScheduleCourse("高数", "A1", "08:30–10:05", 1, 2, null, startTimeText = "08:30")
        val afternoon = TodayScheduleCourse("大物", "B2", "14:00–15:35", 5, 6, null, startTimeText = "14:00")
        val noClock = TodayScheduleCourse("实验", "C3", "第3–4节", 3, 4, null, periodLabel = "第3–4节")
        assertEquals("明早 08:30 高数", formatTomorrowPreview(morning))
        assertEquals("明天 14:00 大物", formatTomorrowPreview(afternoon))
        assertEquals("明天 第3–4节 实验", formatTomorrowPreview(noClock))
    }

    @Test
    fun `style parses compatibilityMode defaulting to false`() {
        val defaultParsed = TodayScheduleSnapshotParser.parseForNow(
            snapshot("ready", "term-1", emptyList()),
            Instant.parse("2026-09-28T00:00:00Z"),
        )
        assertEquals(false, defaultParsed.style.compatibilityMode)

        val enabledSource = """
            {
              "schemaVersion": 1,
              "generatedAt": "2026-09-27T16:30:00.000Z",
              "timezoneOffsetMinutes": 480,
              "style": {
                "palette": "ocean",
                "showWeekend": false,
                "showTomorrowWhenDone": false,
                "backgroundOpacity": 0.75,
                "compatibilityMode": true
              },
              "schedule": {
                "status": "ready",
                "semesterId": "term-1",
                "occurrences": []
              }
            }
        """.trimIndent()
        val enabledParsed = TodayScheduleSnapshotParser.parseForNow(
            enabledSource,
            Instant.parse("2026-09-28T00:00:00Z"),
        )
        assertTrue(enabledParsed.style.compatibilityMode)
        assertEquals("ocean", enabledParsed.style.palette)
        assertEquals(false, enabledParsed.style.showWeekend)
        assertEquals(false, enabledParsed.style.showTomorrowWhenDone)
        assertEquals(0.75f, enabledParsed.style.backgroundOpacity)
    }

    private fun snapshot(
        status: String,
        semesterId: String?,
        occurrences: List<String>,
    ): String = """
        {
          "schemaVersion": 1,
          "generatedAt": "2026-09-27T16:30:00.000Z",
          "timezoneOffsetMinutes": 480,
          "schedule": {
            "status": "$status",
            ${semesterId?.let { "\"semesterId\": \"$it\"," } ?: ""}
            "occurrences": [${occurrences.joinToString(",")}]
          }
        }
    """.trimIndent()

    private fun occurrence(
        date: String,
        name: String,
        startPeriod: Int,
        endPeriod: Int,
        startTime: String? = "10:00",
        endTime: String? = "11:40",
    ): String = """
        {
          "id": "$date|0",
          "date": "$date",
          "courseName": "$name",
          "location": "教学楼A101",
          "startPeriod": $startPeriod,
          "endPeriod": $endPeriod,
          "periodLabel": "第${startPeriod}–${endPeriod}节",
          "startTime": ${startTime?.let { "\"$it\"" } ?: "null"},
          "endTime": ${endTime?.let { "\"$it\"" } ?: "null"}
        }
    """.trimIndent()
}
