package moe.rinn.mychu.desktopwidgets

import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class TodayScheduleWidgetLayoutTest {
    @Test
    fun `responsive size set covers compact split and standard fullscreen buckets`() {
        assertEquals(
            setOf(
                DpSize(110.dp, 110.dp),
                DpSize(250.dp, 110.dp),
                DpSize(250.dp, 180.dp),
                DpSize(300.dp, 220.dp),
                DpSize(300.dp, 290.dp),
            ),
            TODAY_SCHEDULE_RESPONSIVE_SIZES,
        )
    }

    @Test
    fun `layout mode and max card count scale across responsive buckets`() {
        val compact = resolveTodayScheduleLayout(110f, 110f, courseCount = 4)
        assertEquals(TodayScheduleBodyMode.COMPACT_SQUARE, compact.mode)
        assertTrue(compact.compactCards)
        assertEquals(1, compact.maxCardCount)

        val expectedStandard = listOf(
            DpSize(250.dp, 110.dp) to (1 to true),
            DpSize(250.dp, 180.dp) to (2 to true),
            DpSize(300.dp, 220.dp) to (3 to true),
            DpSize(300.dp, 290.dp) to (4 to false),
        )
        for ((bucket, expectations) in expectedStandard) {
            val (expectedMaxCards, expectedCompactForFour) = expectations
            val plan = resolveTodayScheduleLayout(bucket.width.value, bucket.height.value, courseCount = 4)
            assertEquals(TodayScheduleBodyMode.STANDARD_LIST, plan.mode)
            assertEquals(expectedMaxCards, plan.maxCardCount)
            assertEquals(expectedCompactForFour, plan.compactCards)
        }
    }

    @Test
    fun `every responsive bucket shows at least one card when courses exist and stays within Glance child limit`() {
        for (bucket in TODAY_SCHEDULE_RESPONSIVE_SIZES) {
            for (count in listOf(0, 1, 2, 4, 6, 10)) {
                val courses = sampleCourses(count)
                val plan = resolveTodayScheduleLayout(bucket.width.value, bucket.height.value, count)
                val slice = sliceTodayCoursesForLayout(courses, plan)
                val overflowCount = if (slice.nextOverflowCourse != null) 1 else 0
                val accounted = slice.cardCourses.size + overflowCount + slice.extraOverflowCount

                assertEquals(count, accounted)
                assertTrue(slice.cardCourses.size + overflowCount <= 10)
                if (count > 0) {
                    assertTrue(slice.cardCourses.isNotEmpty())
                    assertEquals(courses.first(), slice.cardCourses.first())
                } else {
                    assertTrue(slice.cardCourses.isEmpty())
                    assertNull(slice.nextOverflowCourse)
                    assertEquals(0, slice.extraOverflowCount)
                }
            }
        }
    }

    @Test
    fun `four courses in standard fullscreen buckets account for all courses without omission`() {
        val courses = sampleCourses(4)

        val shortStandard = sliceTodayCoursesForLayout(
            courses,
            resolveTodayScheduleLayout(250f, 110f, courses.size),
        )
        assertEquals(listOf("课程1"), shortStandard.cardCourses.map { it.courseName })
        assertEquals("课程2", shortStandard.nextOverflowCourse?.courseName)
        assertEquals(2, shortStandard.extraOverflowCount)

        val mediumStandard = sliceTodayCoursesForLayout(
            courses,
            resolveTodayScheduleLayout(250f, 180f, courses.size),
        )
        assertEquals(listOf("课程1", "课程2"), mediumStandard.cardCourses.map { it.courseName })
        assertEquals("课程3", mediumStandard.nextOverflowCourse?.courseName)
        assertEquals(1, mediumStandard.extraOverflowCount)

        val tallStandard = sliceTodayCoursesForLayout(
            courses,
            resolveTodayScheduleLayout(300f, 220f, courses.size),
        )
        assertEquals(listOf("课程1", "课程2", "课程3"), tallStandard.cardCourses.map { it.courseName })
        assertEquals("课程4", tallStandard.nextOverflowCourse?.courseName)
        assertEquals(0, tallStandard.extraOverflowCount)

        val extraTallStandard = sliceTodayCoursesForLayout(
            courses,
            resolveTodayScheduleLayout(300f, 290f, courses.size),
        )
        assertEquals(listOf("课程1", "课程2", "课程3", "课程4"), extraTallStandard.cardCourses.map { it.courseName })
        assertNull(extraTallStandard.nextOverflowCourse)
        assertEquals(0, extraTallStandard.extraOverflowCount)
    }

    private fun sampleCourses(count: Int): List<TodayScheduleCourse> =
        (1..count).map { index ->
            TodayScheduleCourse(
                courseName = "课程$index",
                location = "教学楼$index",
                displayTime = "08:00–09:40",
                startPeriod = index * 2 - 1,
                endPeriod = index * 2,
                endAt = null,
                startTimeText = "08:00",
                endTimeText = "09:40",
                periodLabel = "第${index * 2 - 1}–${index * 2}节",
            )
        }
}
