package moe.rinn.mychu.desktopwidgets

import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class WeekScheduleWidgetLayoutTest {
    @Test
    fun `responsive size set matches week buckets`() {
        assertEquals(
            setOf(
                DpSize(250.dp, 220.dp),
                DpSize(280.dp, 280.dp),
                DpSize(340.dp, 340.dp),
                DpSize(400.dp, 420.dp),
            ),
            WEEK_SCHEDULE_RESPONSIVE_SIZES,
        )
    }

    @Test
    fun `trimEmptyTrailingEveningSection drops empty 9 to 11 section and preserves evening or cross-span courses`() {
        val daytimeOnly = List(5) {
            listOf(WeekCourseBlock(1, 2, listOf(sampleCourse("高数", 1, 2))))
        }
        val daySections = WeekScheduleSnapshotParser.buildSections(daytimeOnly)
        assertEquals(listOf(1..4, 5..8, 9..11), daySections.map { it.startPeriod..it.endPeriod })
        val trimmed = WeekScheduleSnapshotParser.trimEmptyTrailingEveningSection(daySections)
        assertEquals(listOf(1..4, 5..8), trimmed.map { it.startPeriod..it.endPeriod })

        val withEvening = daytimeOnly.toMutableList()
        withEvening[2] = withEvening[2] + WeekCourseBlock(9, 10, listOf(sampleCourse("夜课", 9, 10)))
        val eveningSections = WeekScheduleSnapshotParser.buildSections(withEvening)
        val keptEvening = WeekScheduleSnapshotParser.trimEmptyTrailingEveningSection(eveningSections)
        assertEquals(listOf(1..4, 5..8, 9..11), keptEvening.map { it.startPeriod..it.endPeriod })

        val withMergedEvening = daytimeOnly.toMutableList()
        withMergedEvening[1] = listOf(WeekCourseBlock(5, 11, listOf(sampleCourse("通宵实验", 5, 11))))
        val mergedSections = WeekScheduleSnapshotParser.buildSections(withMergedEvening)
        val keptMerged = WeekScheduleSnapshotParser.trimEmptyTrailingEveningSection(mergedSections)
        assertEquals(listOf(1..4, 5..11), keptMerged.map { it.startPeriod..it.endPeriod })
    }

    @Test
    fun `static layout compresses row height to fit bucket and hides details on short buckets`() {
        val sections8 = WeekScheduleSnapshotParser.trimEmptyTrailingEveningSection(
            WeekScheduleSnapshotParser.buildSections(
                List(5) { listOf(WeekCourseBlock(1, 2, listOf(sampleCourse("高数", 1, 2)))) },
            ),
        )
        val sections11 = WeekScheduleSnapshotParser.buildSections(
            List(5) { listOf(WeekCourseBlock(9, 10, listOf(sampleCourse("夜课", 9, 10)))) },
        )

        val short220 = resolveWeekStaticLayout(heightDp = 220f, sections = sections8)
        assertEquals(WeekAxisTimeMode.HIDDEN, short220.axisTimeMode)
        assertFalse(short220.showLocations)
        val shortSlot = resolveWeekSlotDisplay(slotSpan = 2, plan = short220, dayCount = 5)
        assertFalse(shortSlot.showLocation)

        val compact280With11 = resolveWeekStaticLayout(heightDp = 280f, sections = sections11)
        assertEquals(WeekAxisTimeMode.HIDDEN, compact280With11.axisTimeMode)
        assertFalse(compact280With11.showLocations)

        val medium340With8 = resolveWeekStaticLayout(heightDp = 340f, sections = sections8)
        assertEquals(WeekAxisTimeMode.START_ONLY, medium340With8.axisTimeMode)
        assertTrue(medium340With8.showLocations)
        val mediumDoubleSlot = resolveWeekSlotDisplay(slotSpan = 2, plan = medium340With8, dayCount = 5)
        assertTrue(mediumDoubleSlot.showLocation)
        val mediumSingleSlot = resolveWeekSlotDisplay(slotSpan = 1, plan = medium340With8, dayCount = 5)
        assertFalse(mediumSingleSlot.showLocation)

        val tall420With8 = resolveWeekStaticLayout(heightDp = 420f, sections = sections8)
        assertEquals(WeekAxisTimeMode.FULL, tall420With8.axisTimeMode)
        assertTrue(tall420With8.showLocations)
        assertTrue(tall420With8.periodHeightDp >= 36)

        for (bucket in WEEK_SCHEDULE_RESPONSIVE_SIZES) {
            for (sections in listOf(sections8, sections11)) {
                val plan = resolveWeekStaticLayout(bucket.height.value, sections)
                val periods = sections.sumOf { it.endPeriod - it.startPeriod + 1 }
                val dividerSpace = (sections.size - 1) * (plan.dividerVerticalPaddingDp * 2 + 1)
                assertTrue(plan.periodHeightDp * periods + dividerSpace <= bucket.height.value.toInt())
                assertTrue(sections.size * 2 - 1 <= 10)
            }
        }
    }

    private fun sampleCourse(name: String, startPeriod: Int, endPeriod: Int) = TodayScheduleCourse(
        courseName = name,
        location = "A101",
        displayTime = "第${startPeriod}–${endPeriod}节",
        startPeriod = startPeriod,
        endPeriod = endPeriod,
        endAt = null,
    )
}
