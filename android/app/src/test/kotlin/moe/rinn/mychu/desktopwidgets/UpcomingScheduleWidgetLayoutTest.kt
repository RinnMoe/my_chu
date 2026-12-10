package moe.rinn.mychu.desktopwidgets

import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class UpcomingScheduleWidgetLayoutTest {
    @Test
    fun `responsive size set covers split and full height upcoming buckets`() {
        assertEquals(
            setOf(
                DpSize(250.dp, 110.dp),
                DpSize(300.dp, 180.dp),
                DpSize(300.dp, 220.dp),
                DpSize(300.dp, 290.dp),
            ),
            UPCOMING_SCHEDULE_RESPONSIVE_SIZES,
        )
    }

    @Test
    fun `max card count and compact density scale with height and course count`() {
        val shortPlan = resolveUpcomingScheduleLayout(heightDp = 110f, maxColumnCourseCount = 2)
        assertEquals(1, shortPlan.maxCardCount)
        assertTrue(shortPlan.compactCards)

        val mediumLow = resolveUpcomingScheduleLayout(heightDp = 180f, maxColumnCourseCount = 2)
        assertEquals(2, mediumLow.maxCardCount)
        assertFalse(mediumLow.compactCards)

        val mediumLowOverflow = resolveUpcomingScheduleLayout(heightDp = 180f, maxColumnCourseCount = 4)
        assertEquals(2, mediumLowOverflow.maxCardCount)
        assertTrue(mediumLowOverflow.compactCards)

        val mediumHigh = resolveUpcomingScheduleLayout(heightDp = 220f, maxColumnCourseCount = 3)
        assertEquals(3, mediumHigh.maxCardCount)
        assertTrue(mediumHigh.compactCards)

        val tallUnpacked = resolveUpcomingScheduleLayout(heightDp = 290f, maxColumnCourseCount = 4)
        assertEquals(4, tallUnpacked.maxCardCount)
        assertFalse(tallUnpacked.compactCards)

        val tallOverflow = resolveUpcomingScheduleLayout(heightDp = 290f, maxColumnCourseCount = 5)
        assertEquals(4, tallOverflow.maxCardCount)
        assertTrue(tallOverflow.compactCards)
    }

    @Test
    fun `static slice accounts for every course and stays within Glance child limit`() {
        for (bucket in UPCOMING_SCHEDULE_RESPONSIVE_SIZES) {
            for (count in listOf(0, 1, 2, 3, 5, 8)) {
                val courses = sampleCourses(count)
                val plan = resolveUpcomingScheduleLayout(bucket.height.value, count)
                val slice = sliceStaticCourses(courses, plan.maxCardCount)
                val overflowCount = if (slice.nextOverflowCourse != null) 1 else 0
                assertEquals(count, slice.cardCourses.size + overflowCount + slice.extraOverflowCount)
                assertTrue(slice.cardCourses.size + overflowCount <= 10)
                if (count == 0) {
                    assertTrue(slice.cardCourses.isEmpty())
                    assertNull(slice.nextOverflowCourse)
                    assertEquals(0, slice.extraOverflowCount)
                } else {
                    assertTrue(slice.cardCourses.isNotEmpty())
                    assertEquals(courses.first(), slice.cardCourses.first())
                }
            }
        }
    }

    private fun sampleCourses(count: Int): List<TodayScheduleCourse> =
        (1..count).map { idx ->
            TodayScheduleCourse(
                courseName = "课程 $idx",
                location = "教$idx-101",
                displayTime = "第${idx}节",
                startPeriod = idx,
                endPeriod = idx,
                endAt = null,
                startTimeText = "08:30",
            )
        }
}
