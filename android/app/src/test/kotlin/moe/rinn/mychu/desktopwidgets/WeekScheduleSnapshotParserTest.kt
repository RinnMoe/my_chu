package moe.rinn.mychu.desktopwidgets

import java.time.Instant
import java.time.LocalDate
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class WeekScheduleSnapshotParserTest {
    private fun snapshot(
        first: String = "2026-09-07",
        max: Int = 20,
        includeWeekend: Boolean = true,
        showWeekend: Boolean = true,
    ) = """
        {"schemaVersion":1,"timezoneOffsetMinutes":480,"generatedAt":"2026-09-07T00:00:00Z",
         "style":{"palette":"classic","showWeekend":$showWeekend,"showTomorrowWhenDone":true,"backgroundOpacity":0.8,"frostedGlass":true},
         "schedule":{"status":"ready","semesterId":"term",
          "firstWeekStartDate":"$first","maxWeek":$max,"periodTimes":[
           {"period":1,"startTime":"08:30","endTime":"09:15"},
           {"period":2,"startTime":"09:20","endTime":"10:05"}
          ],"occurrences":[
           {"id":"a","date":"2026-09-27","courseName":"周日课程","location":"A","startPeriod":9,"endPeriod":11,"periodLabel":"9–11","startTime":"19:00","endTime":"21:25"},
           {"id":"b","date":"2026-09-28","courseName":"数学","location":"B","startPeriod":1,"endPeriod":2,"periodLabel":"1–2","startTime":"08:30","endTime":"10:05"},
           {"id":"c","date":"2026-09-28","courseName":"冲突","location":"C","startPeriod":2,"endPeriod":3,"periodLabel":"2–3"}
           ${if (includeWeekend) """,{"id":"d","date":"2026-10-04","courseName":"周末课程","location":"D","startPeriod":11,"endPeriod":11,"periodLabel":"11"}""" else ""}
          ]}}
    """.trimIndent()

    @Test fun `east eight switches week at Monday midnight and retains completed courses`() {
        val sunday = WeekScheduleSnapshotParser.parse(snapshot(), Instant.parse("2026-09-27T15:59:59Z"))
        assertEquals(LocalDate.parse("2026-09-21"), sunday.weekStart)
        assertEquals(3, sunday.currentWeek)
        assertEquals("周日课程", sunday.days[6].single().courses.single().courseName)
        val monday = WeekScheduleSnapshotParser.parse(snapshot(), Instant.parse("2026-09-27T16:00:00Z"))
        assertEquals(LocalDate.parse("2026-09-28"), monday.weekStart)
        assertEquals(4, monday.currentWeek)
        assertEquals(2, monday.days[0].single().courses.size)
        assertEquals(3, monday.days[0].single().endPeriod)
        assertEquals(11, monday.days[6].single().startPeriod)
        val evening = WeekScheduleSnapshotParser.parse(snapshot(), Instant.parse("2026-09-28T15:00:00Z"))
        assertEquals(monday.days, evening.days)
    }

    @Test fun `showWeekend controls weekend columns unconditionally and defaults true for legacy snapshots`() {
        val emptyShown = WeekScheduleSnapshotParser.parse(
            snapshot(includeWeekend = false, showWeekend = true),
            Instant.parse("2026-09-28T00:00:00Z"),
        )
        assertTrue(emptyShown.showWeekend)

        val weekendHidden = WeekScheduleSnapshotParser.parse(
            snapshot(includeWeekend = true, showWeekend = false),
            Instant.parse("2026-09-28T00:00:00Z"),
        )
        assertFalse(weekendHidden.showWeekend)

        val legacyRoot = JSONObject(snapshot(includeWeekend = false))
        legacyRoot.remove("style")
        legacyRoot.getJSONObject("schedule").remove("periodTimes")
        val legacy = WeekScheduleSnapshotParser.parse(
            legacyRoot.toString(),
            Instant.parse("2026-09-28T00:00:00Z"),
        )
        assertTrue(legacy.showWeekend)
        assertEquals(1f, legacy.style.backgroundOpacity, 0.001f)
        assertTrue(legacy.periodTimes.isEmpty())

        assertEquals(listOf(1, 2), emptyShown.periodTimes.map { it.period })
        assertEquals("08:30", emptyShown.periodTimes.first().startTime)
    }

    @Test fun `old metadata remains valid for today and unavailable for week`() {
        val root = JSONObject(snapshot())
        root.getJSONObject("schedule").remove("firstWeekStartDate")
        root.getJSONObject("schedule").remove("maxWeek")
        val now = Instant.parse("2026-09-28T00:00:00Z")
        assertEquals(TodayScheduleStatus.READY, TodayScheduleSnapshotParser.parseForNow(root.toString(), now).status)
        assertEquals(WeekScheduleStatus.UNAVAILABLE, WeekScheduleSnapshotParser.parse(root.toString(), now).status)
    }

    @Test fun `empty teaching week and outside term are distinct`() {
        val before = WeekScheduleSnapshotParser.parse(snapshot(), Instant.parse("2026-09-06T00:00:00Z"))
        assertEquals(WeekScheduleStatus.OUTSIDE_TERM, before.status)
        assertTrue(before.termPhase is TermPhase.BeforeTerm)

        val after = WeekScheduleSnapshotParser.parse(snapshot(max = 1), Instant.parse("2026-09-14T00:00:00Z"))
        assertEquals(WeekScheduleStatus.OUTSIDE_TERM, after.status)
        assertEquals(TermPhase.AfterTerm, after.termPhase)

        val empty = WeekScheduleSnapshotParser.parse(snapshot(), Instant.parse("2026-09-14T00:00:00Z"))
        assertEquals(WeekScheduleStatus.READY, empty.status)
        assertTrue(empty.days.all { it.isEmpty() })
    }

    @Test fun `year boundary advances academic week independently from generated label`() {
        val result = WeekScheduleSnapshotParser.parse(snapshot(first = "2026-12-28"), Instant.parse("2027-01-03T16:00:00Z"))
        assertEquals(LocalDate.parse("2027-01-04"), result.weekStart)
        assertEquals(2, result.currentWeek)
    }

    @Test fun `signed out ignores cached calendar and courses`() {
        val root = JSONObject(snapshot())
        root.getJSONObject("schedule").put("status", "signedOut")
        val result = WeekScheduleSnapshotParser.parse(root.toString(), Instant.parse("2026-09-28T00:00:00Z"))
        assertEquals(WeekScheduleStatus.SIGNED_OUT, result.status)
        assertTrue(result.days.all { it.isEmpty() })
        assertNull(result.currentWeek)
    }

    @Test fun `malformed calendar and unsupported snapshot are rejected`() {
        assertThrows(Exception::class.java) { WeekScheduleSnapshotParser.parse(snapshot(first = "2026-09-08"), Instant.now()) }
        assertThrows(Exception::class.java) { WeekScheduleSnapshotParser.parse(snapshot().replace("\"schemaVersion\":1", "\"schemaVersion\":9"), Instant.now()) }
    }

    @Test fun `refresh uses future course start or end boundary or midnight`() {
        val now = Instant.parse("2026-09-28T01:00:00Z")
        val start = now.plusSeconds(30)
        val end = now.plusSeconds(60)
        val midnight = Instant.parse("2026-09-28T16:00:00Z")
        assertEquals(start, DesktopWidgetScheduler.nextRefresh(now, midnight, listOf(now.minusSeconds(1), end, start)))
        assertEquals(midnight, DesktopWidgetScheduler.nextRefresh(now, midnight, emptyList()))
    }

    @Test fun `course colors use the same UTF sixteen hash as Harmony across 12 slots`() {
        assertEquals(10, DesktopWidgetPalette.colorIndex("数学"))
        assertEquals(3, DesktopWidgetPalette.colorIndex("高等数学"))
        assertEquals(10, DesktopWidgetPalette.colorIndex("🧪实验"))
    }

    @Test fun `buildSections splits morning afternoon evening cleanly and merges only when a course crosses a break`() {
        fun course(name: String, start: Int, end: Int) = TodayScheduleCourse(
            courseName = name,
            location = "Loc",
            displayTime = "",
            startPeriod = start,
            endPeriod = end,
            endAt = null,
        )

        val normalDays = List(5) { day ->
            if (day == 0) {
                listOf(
                    WeekCourseBlock(1, 2, listOf(course("高数", 1, 2))),
                    WeekCourseBlock(6, 7, listOf(course("大物", 6, 7))),
                    WeekCourseBlock(10, 11, listOf(course("选修", 10, 11))),
                )
            } else {
                emptyList()
            }
        }
        val normalSections = WeekScheduleSnapshotParser.buildSections(normalDays)
        assertEquals(listOf(1..4, 5..8, 9..11), normalSections.map { it.startPeriod..it.endPeriod })
        assertEquals(listOf(1..2, 3..4), normalSections[0].days[0].map { it.startPeriod..it.endPeriod })
        assertFalse(normalSections[0].days[0][0].isEmpty)
        assertTrue(normalSections[0].days[0][1].isEmpty)
        assertEquals(listOf(5..5, 6..7, 8..8), normalSections[1].days[0].map { it.startPeriod..it.endPeriod })
        assertEquals(listOf(9..9, 10..11), normalSections[2].days[0].map { it.startPeriod..it.endPeriod })
        for (section in normalSections) {
            val expectedSpan = section.endPeriod - section.startPeriod + 1
            for (daySlots in section.days) {
                assertEquals(expectedSpan, daySlots.sumOf { it.span })
            }
        }

        val crossNoon = List(5) { day ->
            if (day == 1) listOf(WeekCourseBlock(4, 5, listOf(course("实验", 4, 5)))) else emptyList()
        }
        assertEquals(
            listOf(1..8, 9..11),
            WeekScheduleSnapshotParser.buildSections(crossNoon).map { it.startPeriod..it.endPeriod },
        )

        val crossDinner = List(5) { day ->
            if (day == 2) listOf(WeekCourseBlock(8, 9, listOf(course("实训", 8, 9)))) else emptyList()
        }
        assertEquals(
            listOf(1..4, 5..11),
            WeekScheduleSnapshotParser.buildSections(crossDinner).map { it.startPeriod..it.endPeriod },
        )
    }

    @Test fun `widget targets define distinct stable ids for schedule and each settings tab`() {
        val ids = listOf(
            DesktopWidgetTargets.SCHEDULE,
            DesktopWidgetTargets.SETTINGS_TODAY,
            DesktopWidgetTargets.SETTINGS_UPCOMING,
            DesktopWidgetTargets.SETTINGS_WEEK,
        )
        assertEquals(4, ids.toSet().size)
        assertEquals("settings.desktop_widgets.today", DesktopWidgetTargets.SETTINGS_TODAY)
        assertEquals("settings.desktop_widgets.upcoming", DesktopWidgetTargets.SETTINGS_UPCOMING)
        assertEquals("settings.desktop_widgets.week", DesktopWidgetTargets.SETTINGS_WEEK)
    }

    @Test fun `formatCellText enforces 3 CJK or 6 ASCII per line and 2 lines max`() {
        assertEquals("", WeekScheduleSnapshotParser.formatCellText("   "))
        assertEquals("高等数\n学", WeekScheduleSnapshotParser.formatCellText("高等数学"))
        assertEquals("程序设\n计基础", WeekScheduleSnapshotParser.formatCellText("程序设计基础"))
        assertEquals("马克思\n主义…", WeekScheduleSnapshotParser.formatCellText("马克思主义基本原理"))
        assertEquals("WM1403", WeekScheduleSnapshotParser.formatCellText("WM1403"))
        assertEquals("修远楼\n3302", WeekScheduleSnapshotParser.formatCellText("  修远楼   3302 "))
        assertEquals("ABCDEF\n12345…", WeekScheduleSnapshotParser.formatCellText("ABCDEF1234567"))
    }
}
