package moe.rinn.mychu.desktopwidgets

import android.content.Context
import android.content.Intent
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.glance.GlanceId
import androidx.glance.GlanceModifier
import androidx.glance.LocalContext
import androidx.glance.LocalSize
import androidx.glance.action.actionParametersOf
import androidx.glance.action.clickable
import androidx.glance.appwidget.GlanceAppWidget
import androidx.glance.appwidget.GlanceAppWidgetReceiver
import androidx.glance.appwidget.SizeMode
import androidx.glance.appwidget.action.actionStartActivity
import androidx.glance.appwidget.cornerRadius
import androidx.glance.appwidget.lazy.LazyColumn
import androidx.glance.appwidget.lazy.items
import androidx.glance.appwidget.provideContent
import androidx.glance.background
import androidx.glance.layout.Alignment
import androidx.glance.layout.Box
import androidx.glance.layout.Column
import androidx.glance.layout.Row
import androidx.glance.layout.Spacer
import androidx.glance.layout.fillMaxHeight
import androidx.glance.layout.fillMaxSize
import androidx.glance.layout.fillMaxWidth
import androidx.glance.layout.height
import androidx.glance.layout.padding
import androidx.glance.layout.width
import androidx.glance.text.FontWeight
import androidx.glance.text.Text
import androidx.glance.text.TextStyle
import java.time.Instant
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import moe.rinn.mychu.NativeErrorLog

internal val UPCOMING_SCHEDULE_RESPONSIVE_SIZES: Set<DpSize> = setOf(
    DpSize(250.dp, 110.dp),
    DpSize(300.dp, 180.dp),
    DpSize(300.dp, 220.dp),
    DpSize(300.dp, 290.dp),
)

internal data class UpcomingScheduleLayoutPlan(
    val compactCards: Boolean,
    val maxCardCount: Int,
)

/**
 * Resolves static card count and density for dual-column compatibility mode.
 */
internal fun resolveUpcomingScheduleLayout(
    heightDp: Float,
    maxColumnCourseCount: Int,
): UpcomingScheduleLayoutPlan {
    val maxCardCount = when {
        heightDp < 180f -> 1
        heightDp < 220f -> 2
        heightDp < 290f -> 3
        else -> 4
    }
    val compactCards = heightDp < 180f ||
        maxColumnCourseCount > maxCardCount ||
        (heightDp < 290f && maxCardCount >= 3 && maxColumnCourseCount >= 3)
    return UpcomingScheduleLayoutPlan(
        compactCards = compactCards,
        maxCardCount = maxCardCount,
    )
}

internal class UpcomingScheduleWidget : GlanceAppWidget() {
    override val sizeMode: SizeMode = SizeMode.Responsive(UPCOMING_SCHEDULE_RESPONSIVE_SIZES)

    override suspend fun provideGlance(context: Context, id: GlanceId) {
        val appContext = context.applicationContext
        val startVersion = DesktopWidgetSnapshotBus.state.value.version
        val initialNow = Instant.now()
        val initialRaw = withContext(Dispatchers.IO) {
            WidgetSnapshotStore(appContext).readRawSnapshot()
        }
        try {
            DesktopWidgetScheduler.schedule(appContext, initialNow)
        } catch (diagnosticError: Exception) {
            NativeErrorLog.record(diagnosticError, "UpcomingScheduleWidget")
        }
        provideContent {
            val pulse by DesktopWidgetSnapshotBus.state.collectAsState()
            val effectiveNow = if (pulse.version > startVersion) pulse.now else initialNow
            val effectiveRaw = if (pulse.version > startVersion) pulse.raw else initialRaw
            val data = remember(effectiveRaw, effectiveNow) {
                WidgetSnapshotStore.parseUpcoming(effectiveRaw, effectiveNow)
            }
            UpcomingScheduleContent(data = data, now = effectiveNow)
        }
    }
}

internal class UpcomingScheduleWidgetReceiver : GlanceAppWidgetReceiver() {
    override val glanceAppWidget = UpcomingScheduleWidget()

    override fun onDeleted(context: Context, appWidgetIds: IntArray) {
        super.onDeleted(context, appWidgetIds)
        DesktopWidgetScheduler.scheduleOffMainThread(context, "UpcomingScheduleWidget")
    }
}

@Composable
private fun UpcomingScheduleContent(
    data: UpcomingScheduleWidgetData,
    now: Instant,
) {
    val context = LocalContext.current
    val size = LocalSize.current
    val openSchedule = DesktopWidgetTargets.scheduleIntent(context)
    val scheduleClick = actionStartActivity(openSchedule, actionParametersOf())
    val compatibilityMode = data.style.compatibilityMode
    val maxColumnCourseCount = maxOf(data.todayCourses.size, data.tomorrowCourses.size)
    val layoutPlan = resolveUpcomingScheduleLayout(
        heightDp = size.height.value,
        maxColumnCourseCount = maxColumnCourseCount,
    )
    val denseLayout = compatibilityMode && (size.height < 180.dp || layoutPlan.compactCards)

    WidgetSurfaceScaffold(
        style = data.style,
        horizontalPadding = 14.dp,
    ) {
        Column(
            modifier = GlanceModifier
                .fillMaxSize()
                .clickable(scheduleClick)
                .padding(vertical = if (denseLayout) 10.dp else 12.dp),
        ) {
            Row(
                modifier = GlanceModifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                val weekText = when (val phase = data.termPhase) {
                    is TermPhase.InTerm -> "第${phase.currentWeek}周"
                    is TermPhase.BeforeTerm -> "${phase.daysUntilStart}天后开学"
                    is TermPhase.AfterTerm -> "已结课"
                    is TermPhase.Unknown -> "近日课程"
                }
                Text(
                    text = weekText,
                    style = TextStyle(
                        color = DesktopWidgetColors.onSurface,
                        fontSize = 13.5.sp,
                        fontWeight = FontWeight.Bold,
                    ),
                    maxLines = 1,
                )
                Spacer(GlanceModifier.width(6.dp))
                Text(
                    text = "${formatCompactDate(data.businessDate)}–${formatCompactDate(data.tomorrowDate)}",
                    modifier = GlanceModifier.defaultWeight(),
                    style = TextStyle(
                        color = DesktopWidgetColors.onSurfaceVariant,
                        fontSize = 11.sp,
                    ),
                    maxLines = 1,
                )
                data.sourceLabel?.let { hint ->
                    Text(
                        text = hint,
                        style = TextStyle(
                            color = DesktopWidgetColors.onSurfaceVariant,
                            fontSize = 10.sp,
                        ),
                        maxLines = 1,
                    )
                }
                Spacer(GlanceModifier.width(4.dp))
                WidgetSettingsButton(targetId = DesktopWidgetTargets.SETTINGS_UPCOMING)
            }

            Spacer(GlanceModifier.height(if (denseLayout) 6.dp else 8.dp))

            if (data.todayStatus != TodayScheduleStatus.READY &&
                data.tomorrowStatus != TodayScheduleStatus.READY
            ) {
                val (message, cta) = unavailableStatusCopy(data.todayStatus)
                WidgetEmptyState(
                    message = message,
                    ctaLabel = cta,
                    openSchedule = openSchedule,
                    modifier = GlanceModifier.defaultWeight(),
                )
            } else {
                Row(
                    modifier = GlanceModifier
                        .fillMaxWidth()
                        .defaultWeight(),
                ) {
                    DayColumn(
                        label = "今天",
                        dateLabel = formatCompactDate(data.businessDate),
                        highlightHeader = true,
                        courses = data.todayCourses,
                        emptyText = when {
                            data.allEndedToday -> "今天上完啦"
                            data.termPhase is TermPhase.BeforeTerm -> "距离开学还有 ${data.termPhase.daysUntilStart} 天"
                            data.termPhase is TermPhase.AfterTerm -> "学期已经结束啦"
                            else -> "今天没有课啦"
                        },
                        style = data.style,
                        now = now,
                        compatibilityMode = compatibilityMode,
                        layoutPlan = layoutPlan,
                        openSchedule = openSchedule,
                        modifier = GlanceModifier.defaultWeight().fillMaxHeight(),
                    )
                    Spacer(GlanceModifier.width(8.dp))
                    Box(
                        modifier = GlanceModifier
                            .width(1.dp)
                            .fillMaxHeight()
                            .background(DesktopWidgetColors.divider),
                    ) {}
                    Spacer(GlanceModifier.width(8.dp))
                    DayColumn(
                        label = "明天",
                        dateLabel = formatCompactDate(data.tomorrowDate),
                        highlightHeader = false,
                        courses = data.tomorrowCourses,
                        emptyText = "明天没有课哦",
                        style = data.style,
                        now = null,
                        compatibilityMode = compatibilityMode,
                        layoutPlan = layoutPlan,
                        openSchedule = openSchedule,
                        modifier = GlanceModifier.defaultWeight().fillMaxHeight(),
                    )
                }
            }
        }
    }
}

@Composable
private fun DayColumn(
    label: String,
    dateLabel: String,
    highlightHeader: Boolean,
    courses: List<TodayScheduleCourse>,
    emptyText: String,
    style: DesktopWidgetStyle,
    now: Instant?,
    compatibilityMode: Boolean,
    layoutPlan: UpcomingScheduleLayoutPlan,
    openSchedule: Intent,
    modifier: GlanceModifier,
) {
    Column(modifier = modifier) {
        Row(
            modifier = GlanceModifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                text = label,
                style = TextStyle(
                    color = if (highlightHeader) DesktopWidgetColors.primary else DesktopWidgetColors.onSurfaceVariant,
                    fontSize = 11.5.sp,
                    fontWeight = FontWeight.Bold,
                ),
                maxLines = 1,
            )
            Spacer(GlanceModifier.width(4.dp))
            Text(
                text = dateLabel,
                modifier = GlanceModifier.defaultWeight(),
                style = TextStyle(
                    color = DesktopWidgetColors.onSurfaceVariant,
                    fontSize = 10.sp,
                ),
                maxLines = 1,
            )
            if (courses.isNotEmpty()) {
                Text(
                    text = "${courses.size}",
                    style = TextStyle(
                        color = DesktopWidgetColors.onSurfaceVariant,
                        fontSize = 10.sp,
                    ),
                    maxLines = 1,
                )
            }
        }
        Spacer(GlanceModifier.height(6.dp))
        if (courses.isEmpty()) {
            WidgetEmptyState(
                message = emptyText,
                compact = true,
                openSchedule = openSchedule,
                modifier = GlanceModifier.defaultWeight(),
            )
        } else if (compatibilityMode) {
            val slice = sliceStaticCourses(courses, layoutPlan.maxCardCount)
            Column(
                modifier = GlanceModifier
                    .fillMaxWidth()
                    .defaultWeight(),
                verticalAlignment = Alignment.Top,
            ) {
                slice.cardCourses.forEachIndexed { index, course ->
                    Column(modifier = GlanceModifier.fillMaxWidth()) {
                        CompactColumnCourseItem(
                            course = course,
                            style = style,
                            ongoing = now != null && course.isOngoing(now),
                            compact = layoutPlan.compactCards,
                            openSchedule = openSchedule,
                        )
                        if (index < slice.cardCourses.lastIndex || slice.nextOverflowCourse != null) {
                            Spacer(GlanceModifier.height(4.dp))
                        }
                    }
                }
                slice.nextOverflowCourse?.let { overflow ->
                    CompactNextCourseRow(
                        course = overflow,
                        style = style,
                        extraCount = slice.extraOverflowCount,
                        openSchedule = openSchedule,
                        dense = true,
                    )
                }
            }
        } else {
            LazyColumn(
                modifier = GlanceModifier
                    .fillMaxWidth()
                    .defaultWeight(),
            ) {
                items(
                    items = courses,
                    itemId = { course ->
                        listOf(
                            label,
                            course.courseName,
                            course.location,
                            course.displayTime,
                            course.startPeriod,
                            course.endPeriod,
                        ).joinToString("|").hashCode().toLong()
                    },
                ) { course ->
                    Column(modifier = GlanceModifier.fillMaxWidth()) {
                        CompactColumnCourseItem(
                            course = course,
                            style = style,
                            ongoing = now != null && course.isOngoing(now),
                            openSchedule = openSchedule,
                        )
                        Spacer(GlanceModifier.height(5.dp))
                    }
                }
            }
        }
    }
}

@Composable
private fun CompactColumnCourseItem(
    course: TodayScheduleCourse,
    style: DesktopWidgetStyle,
    ongoing: Boolean,
    openSchedule: Intent,
    compact: Boolean = false,
) {
    val slot = DesktopWidgetPalette.slotFor(style.palette, course.courseName)
    Row(
        modifier = GlanceModifier
            .fillMaxWidth()
            .background(widgetCardColorProvider(style, ongoing))
            .cornerRadius(if (compact) 8.5.dp else 10.dp)
            .clickable(actionStartActivity(openSchedule, actionParametersOf()))
            .padding(
                horizontal = if (compact) 7.dp else 8.dp,
                vertical = if (compact) 4.dp else 6.dp,
            ),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Spacer(
            modifier = GlanceModifier
                .width(3.dp)
                .height(if (compact) 20.dp else 24.dp)
                .background(slot.accentColorProvider())
                .cornerRadius(1.5.dp),
        )
        Column(
            modifier = GlanceModifier
                .defaultWeight()
                .padding(start = 7.dp),
        ) {
            Text(
                text = course.courseName,
                style = TextStyle(
                    color = if (ongoing) DesktopWidgetColors.onPrimaryContainer else DesktopWidgetColors.onSurface,
                    fontSize = if (compact) 11.sp else 11.5.sp,
                    fontWeight = FontWeight.Medium,
                ),
                maxLines = 1,
            )
            val timeText = course.startTimeText ?: course.displayTime
            val subColor = if (ongoing) DesktopWidgetColors.primary else DesktopWidgetColors.onSurfaceVariant
            val subFontSize = if (compact) 9.sp else 9.5.sp
            Row(
                modifier = GlanceModifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                if (timeText.isNotBlank()) {
                    Text(
                        text = timeText,
                        style = TextStyle(
                            color = subColor,
                            fontSize = subFontSize,
                        ),
                        maxLines = 1,
                    )
                    if (course.location.isNotBlank()) {
                        Spacer(GlanceModifier.width(4.dp))
                    }
                }
                if (course.location.isNotBlank()) {
                    Text(
                        text = course.location,
                        modifier = GlanceModifier.defaultWeight(),
                        style = TextStyle(
                            color = subColor,
                            fontSize = subFontSize,
                        ),
                        maxLines = 1,
                    )
                }
            }
        }
    }
}
