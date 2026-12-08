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
import androidx.glance.appwidget.provideContent
import androidx.glance.background
import androidx.glance.layout.Alignment
import androidx.glance.layout.Box
import androidx.glance.layout.Column
import androidx.glance.layout.Row
import androidx.glance.layout.Spacer
import androidx.glance.layout.fillMaxSize
import androidx.glance.layout.fillMaxWidth
import androidx.glance.layout.height
import androidx.glance.layout.padding
import androidx.glance.layout.size
import androidx.glance.layout.width
import androidx.glance.text.FontWeight
import androidx.glance.text.Text
import androidx.glance.text.TextStyle
import java.time.Instant
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import moe.rinn.mychu.NativeErrorLog

internal val TODAY_SCHEDULE_RESPONSIVE_SIZES: Set<DpSize> = setOf(
    DpSize(110.dp, 110.dp),
    DpSize(250.dp, 110.dp),
    DpSize(250.dp, 180.dp),
    DpSize(300.dp, 220.dp),
    DpSize(300.dp, 290.dp),
)

internal enum class TodayScheduleBodyMode {
    COMPACT_SQUARE,
    STANDARD_LIST,
}

internal data class TodayScheduleLayoutPlan(
    val mode: TodayScheduleBodyMode,
    val compactCards: Boolean,
    val maxCardCount: Int,
)

internal data class TodayScheduleVisibleSlice(
    val cardCourses: List<TodayScheduleCourse>,
    val nextOverflowCourse: TodayScheduleCourse?,
    val extraOverflowCount: Int,
)

/**
 * Resolves the responsive body mode and card budget for a given widget bucket.
 */
internal fun resolveTodayScheduleLayout(
    widthDp: Float,
    heightDp: Float,
    courseCount: Int,
): TodayScheduleLayoutPlan {
    if (widthDp < 200f && heightDp < 180f) {
        return TodayScheduleLayoutPlan(
            mode = TodayScheduleBodyMode.COMPACT_SQUARE,
            compactCards = true,
            maxCardCount = 1,
        )
    }
    val maxCardCount = when {
        heightDp < 180f -> 1
        heightDp < 220f -> 2
        heightDp < 290f -> 3
        else -> 4
    }
    val compactCards = heightDp < 180f ||
        courseCount > maxCardCount ||
        (heightDp < 290f && maxCardCount >= 3 && courseCount >= 3)
    return TodayScheduleLayoutPlan(
        mode = TodayScheduleBodyMode.STANDARD_LIST,
        compactCards = compactCards,
        maxCardCount = maxCardCount,
    )
}

/**
 * Slices visible course cards and optional overflow summary within container limits.
 */
internal fun sliceTodayCoursesForLayout(
    courses: List<TodayScheduleCourse>,
    plan: TodayScheduleLayoutPlan,
): TodayScheduleVisibleSlice {
    if (courses.isEmpty()) {
        return TodayScheduleVisibleSlice(
            cardCourses = emptyList(),
            nextOverflowCourse = null,
            extraOverflowCount = 0,
        )
    }
    val visibleCards = courses.take(plan.maxCardCount.coerceAtLeast(1))
    val nextOverflow = courses.getOrNull(visibleCards.size)
    val extraOverflow = (courses.size - visibleCards.size - 1).coerceAtLeast(0)
    return TodayScheduleVisibleSlice(
        cardCourses = visibleCards,
        nextOverflowCourse = nextOverflow,
        extraOverflowCount = extraOverflow,
    )
}

internal class TodayScheduleWidget : GlanceAppWidget() {
    override val sizeMode: SizeMode = SizeMode.Responsive(TODAY_SCHEDULE_RESPONSIVE_SIZES)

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
            NativeErrorLog.record(diagnosticError, "TodayScheduleWidget")
        }
        provideContent {
            val pulse by DesktopWidgetSnapshotBus.state.collectAsState()
            val effectiveNow = if (pulse.version > startVersion) pulse.now else initialNow
            val effectiveRaw = if (pulse.version > startVersion) pulse.raw else initialRaw
            val data = remember(effectiveRaw, effectiveNow) {
                WidgetSnapshotStore.parseToday(effectiveRaw, effectiveNow)
            }
            TodayScheduleContent(data = data, now = effectiveNow)
        }
    }
}

internal class TodayScheduleWidgetReceiver : GlanceAppWidgetReceiver() {
    override val glanceAppWidget = TodayScheduleWidget()

    override fun onDeleted(context: Context, appWidgetIds: IntArray) {
        super.onDeleted(context, appWidgetIds)
        DesktopWidgetScheduler.scheduleOffMainThread(context, "TodayScheduleWidget")
    }
}

@Composable
private fun TodayScheduleContent(
    data: TodayScheduleWidgetData,
    now: Instant,
) {
    val context = LocalContext.current
    val openSchedule = DesktopWidgetTargets.scheduleIntent(context)
    val scheduleClick = actionStartActivity(openSchedule, actionParametersOf())
    val size = LocalSize.current
    val showingTomorrow = data.status == TodayScheduleStatus.READY &&
        data.allEndedToday &&
        data.style.showTomorrowWhenDone &&
        data.tomorrowCourses.isNotEmpty()
    val activeCourses = if (showingTomorrow) data.tomorrowCourses else data.courses
    val displayDate = if (showingTomorrow) data.tomorrowDate else data.businessDate
    val activeSource = if (showingTomorrow) data.tomorrowSourceLabel else data.sourceLabel
    val displayCount = activeCourses.size
    val layoutPlan = resolveTodayScheduleLayout(
        widthDp = size.width.value,
        heightDp = size.height.value,
        courseCount = activeCourses.size,
    )
    val compactSquare = layoutPlan.mode == TodayScheduleBodyMode.COMPACT_SQUARE
    val shortHeight = size.height < 180.dp
    val denseLayout = compactSquare || shortHeight || layoutPlan.compactCards

    WidgetSurfaceScaffold(
        style = data.style,
        horizontalPadding = if (compactSquare) 12.dp else 14.dp,
    ) {
        Column(
            modifier = GlanceModifier
                .fillMaxSize()
                .clickable(scheduleClick)
                .padding(vertical = if (denseLayout) 10.dp else 12.dp),
            verticalAlignment = Alignment.Top,
        ) {
            if (compactSquare) {
                CompactTodayHeader(
                    dateLabel = formatCompactDate(displayDate),
                    weekdayOnly = weekdayLabel(displayDate),
                    showingTomorrow = showingTomorrow,
                    sourceLabel = activeSource,
                )
            } else {
                StandardTodayHeader(
                    date = displayDate,
                    termPhase = data.termPhase,
                    status = data.status,
                    courseCount = displayCount,
                    showingTomorrow = showingTomorrow,
                    sourceLabel = activeSource,
                    compact = shortHeight,
                )
            }

            Spacer(GlanceModifier.height(if (denseLayout) 6.dp else 9.dp))

            if (data.status != TodayScheduleStatus.READY) {
                val (message, cta) = unavailableStatusCopy(data.status)
                WidgetEmptyState(
                    message = message,
                    ctaLabel = cta,
                    compact = compactSquare,
                    openSchedule = openSchedule,
                    modifier = GlanceModifier.defaultWeight(),
                )
            } else if (activeCourses.isEmpty()) {
                val emptyState = resolveTodayEmptyCopy(data, showingTomorrow)
                WidgetEmptyState(
                    message = emptyState.first,
                    subtitle = emptyState.second,
                    compact = compactSquare,
                    openSchedule = openSchedule,
                    modifier = GlanceModifier.defaultWeight(),
                )
            } else if (compactSquare) {
                CompactSquareBody(
                    courses = activeCourses,
                    style = data.style,
                    now = if (showingTomorrow) null else now,
                    openSchedule = openSchedule,
                )
            } else {
                StandardTodayBody(
                    courses = activeCourses,
                    style = data.style,
                    now = if (showingTomorrow) null else now,
                    layout = layoutPlan,
                    openSchedule = openSchedule,
                )
            }
        }
    }
}

@Composable
private fun CompactTodayHeader(
    dateLabel: String,
    weekdayOnly: String,
    showingTomorrow: Boolean,
    sourceLabel: String?,
) {
    Row(
        modifier = GlanceModifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Row(
            modifier = GlanceModifier.defaultWeight(),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                text = if (showingTomorrow) "明 $dateLabel" else "$dateLabel $weekdayOnly",
                style = TextStyle(
                    color = if (showingTomorrow) DesktopWidgetColors.primary else DesktopWidgetColors.onSurface,
                    fontSize = 12.5.sp,
                    fontWeight = FontWeight.Bold,
                ),
                maxLines = 1,
            )
            if (sourceLabel != null && !showingTomorrow) {
                Spacer(GlanceModifier.width(4.dp))
                Text(
                    text = sourceLabel,
                    style = TextStyle(
                        color = DesktopWidgetColors.onSurfaceVariant,
                        fontSize = 9.5.sp,
                    ),
                    maxLines = 1,
                )
            }
        }
        Spacer(GlanceModifier.width(4.dp))
        WidgetSettingsButton(
            targetId = DesktopWidgetTargets.SETTINGS_TODAY,
            compact = true,
        )
    }
}

@Composable
private fun StandardTodayHeader(
    date: java.time.LocalDate,
    termPhase: TermPhase,
    status: TodayScheduleStatus,
    courseCount: Int,
    showingTomorrow: Boolean,
    sourceLabel: String?,
    compact: Boolean = false,
) {
    Row(
        modifier = GlanceModifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Row(
            modifier = GlanceModifier.defaultWeight(),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                text = formatWidgetDate(date),
                style = TextStyle(
                    color = DesktopWidgetColors.onSurface,
                    fontSize = 14.sp,
                    fontWeight = FontWeight.Bold,
                ),
                maxLines = 1,
            )
            val weekBadge = when {
                showingTomorrow -> "今天上完啦 · 明天"
                termPhase is TermPhase.InTerm -> "第${termPhase.currentWeek}周"
                termPhase is TermPhase.BeforeTerm -> "${termPhase.daysUntilStart}天后开学"
                termPhase is TermPhase.AfterTerm -> "已结课"
                else -> null
            }
            if (weekBadge != null) {
                Spacer(GlanceModifier.width(6.dp))
                Text(
                    text = weekBadge,
                    style = TextStyle(
                        color = if (showingTomorrow) DesktopWidgetColors.primary else DesktopWidgetColors.onSurfaceVariant,
                        fontSize = 11.sp,
                        fontWeight = if (showingTomorrow) FontWeight.Medium else FontWeight.Normal,
                    ),
                    maxLines = 1,
                )
            }
            if (sourceLabel != null && !showingTomorrow) {
                Spacer(GlanceModifier.width(6.dp))
                Text(
                    text = sourceLabel,
                    style = TextStyle(
                        color = DesktopWidgetColors.onSurfaceVariant,
                        fontSize = 10.sp,
                    ),
                    maxLines = 1,
                )
            }
        }
        if (status == TodayScheduleStatus.READY && courseCount > 0) {
            Text(
                text = if (showingTomorrow) "共${courseCount}门" else "剩${courseCount}门",
                style = TextStyle(
                    color = DesktopWidgetColors.onSurfaceVariant,
                    fontSize = 11.sp,
                ),
                maxLines = 1,
            )
        }
        Spacer(GlanceModifier.width(4.dp))
        WidgetSettingsButton(
            targetId = DesktopWidgetTargets.SETTINGS_TODAY,
            compact = compact,
        )
    }
}

@Composable
private fun StandardTodayBody(
    courses: List<TodayScheduleCourse>,
    style: DesktopWidgetStyle,
    now: Instant?,
    layout: TodayScheduleLayoutPlan,
    openSchedule: Intent,
) {
    val slice = sliceTodayCoursesForLayout(courses, layout)
    val itemBottomPadding = if (layout.compactCards) 4.dp else 6.dp
    Column(
        modifier = GlanceModifier.fillMaxWidth(),
        verticalAlignment = Alignment.Top,
    ) {
        slice.cardCourses.forEachIndexed { index, course ->
            val hasNextSibling = index < slice.cardCourses.lastIndex || slice.nextOverflowCourse != null
            Box(
                modifier = GlanceModifier
                    .fillMaxWidth()
                    .padding(bottom = if (hasNextSibling) itemBottomPadding else 0.dp),
            ) {
                WidgetCourseCardRow(
                    course = course,
                    style = style,
                    ongoing = now != null && course.isOngoing(now),
                    compact = layout.compactCards,
                    openSchedule = openSchedule,
                )
            }
        }
        val next = slice.nextOverflowCourse
        if (next != null) {
            CompactNextCourseRow(
                course = next,
                style = style,
                extraCount = slice.extraOverflowCount,
                openSchedule = openSchedule,
            )
        }
    }
}

@Composable
private fun CompactSquareBody(
    courses: List<TodayScheduleCourse>,
    style: DesktopWidgetStyle,
    now: Instant?,
    openSchedule: Intent,
) {
    val first = courses.first()
    val slot = DesktopWidgetPalette.slotFor(style.palette, first.courseName)
    val ongoing = now != null && first.isOngoing(now)
    val next = courses.getOrNull(1)
    val extraCount = (courses.size - 2).coerceAtLeast(0)

    Column(
        modifier = GlanceModifier
            .fillMaxSize()
            .clickable(actionStartActivity(openSchedule, actionParametersOf())),
        verticalAlignment = Alignment.Top,
    ) {
        Column(
            modifier = GlanceModifier
                .fillMaxWidth()
                .defaultWeight()
                .background(widgetCardColorProvider(style, ongoing))
                .cornerRadius(12.dp)
                .padding(horizontal = 9.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Row(
                modifier = GlanceModifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Spacer(
                    modifier = GlanceModifier
                        .width(3.dp)
                        .height(12.dp)
                        .background(slot.accentColorProvider())
                        .cornerRadius(2.dp),
                )
                Spacer(GlanceModifier.width(5.dp))
                Text(
                    text = if (ongoing) "上课中" else first.displayTime,
                    style = TextStyle(
                        color = if (ongoing) DesktopWidgetColors.primary else DesktopWidgetColors.onSurfaceVariant,
                        fontSize = 10.sp,
                        fontWeight = FontWeight.Medium,
                    ),
                    maxLines = 1,
                )
            }
            Spacer(GlanceModifier.height(4.dp))
            Text(
                text = first.courseName,
                style = TextStyle(
                    color = if (ongoing) DesktopWidgetColors.onPrimaryContainer else DesktopWidgetColors.onSurface,
                    fontSize = 13.sp,
                    fontWeight = FontWeight.Bold,
                ),
                maxLines = 1,
            )
            if (first.location.isNotBlank()) {
                Spacer(GlanceModifier.height(2.dp))
                Text(
                    text = first.location,
                    style = TextStyle(
                        color = DesktopWidgetColors.onSurfaceVariant,
                        fontSize = 10.5.sp,
                    ),
                    maxLines = 1,
                )
            }
        }
        if (next != null) {
            Spacer(GlanceModifier.height(6.dp))
            CompactNextCourseRow(
                course = next,
                style = style,
                extraCount = extraCount,
                openSchedule = openSchedule,
            )
        }
    }
}

@Composable
private fun CompactNextCourseRow(
    course: TodayScheduleCourse,
    style: DesktopWidgetStyle,
    extraCount: Int,
    openSchedule: Intent,
) {
    val slot = DesktopWidgetPalette.slotFor(style.palette, course.courseName)
    val timeText = course.startTimeText ?: course.periodLabel.ifBlank { course.displayTime }
    Row(
        modifier = GlanceModifier
            .fillMaxWidth()
            .clickable(actionStartActivity(openSchedule, actionParametersOf())),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(
            modifier = GlanceModifier
                .size(6.dp)
                .background(slot.accentColorProvider())
                .cornerRadius(3.dp),
        ) {}
        Spacer(GlanceModifier.width(5.dp))
        if (timeText.isNotBlank()) {
            Text(
                text = timeText,
                style = TextStyle(
                    color = DesktopWidgetColors.onSurfaceVariant,
                    fontSize = 10.sp,
                ),
                maxLines = 1,
            )
            Spacer(GlanceModifier.width(4.dp))
        }
        Text(
            text = course.courseName,
            modifier = GlanceModifier.defaultWeight(),
            style = TextStyle(
                color = DesktopWidgetColors.onSurface,
                fontSize = 10.5.sp,
            ),
            maxLines = 1,
        )
        if (extraCount > 0) {
            Text(
                text = "+$extraCount",
                style = TextStyle(
                    color = DesktopWidgetColors.primary,
                    fontSize = 10.sp,
                    fontWeight = FontWeight.Bold,
                ),
                maxLines = 1,
            )
        }
    }
}

private fun resolveTodayEmptyCopy(
    data: TodayScheduleWidgetData,
    viewingTomorrow: Boolean,
): Pair<String, String?> {
    if (viewingTomorrow) {
        return "明天没有课哦" to null
    }
    if (data.allEndedToday) {
        val tomorrowHint = data.tomorrowCourses.firstOrNull()?.let(::formatTomorrowPreview)
        return "今天上完啦" to tomorrowHint
    }
    return when (val phase = data.termPhase) {
        is TermPhase.BeforeTerm -> "距离开学还有 ${phase.daysUntilStart} 天" to null
        is TermPhase.AfterTerm -> "学期已经结束啦" to null
        else -> {
            val tomorrowHint = data.tomorrowCourses.firstOrNull()?.let(::formatTomorrowPreview)
            "今天没有课啦" to tomorrowHint
        }
    }
}

private fun weekdayLabel(date: java.time.LocalDate): String =
    "周" + listOf("一", "二", "三", "四", "五", "六", "日")[date.dayOfWeek.value - 1]
