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

internal class TodayScheduleWidget : GlanceAppWidget() {
    override val sizeMode: SizeMode = SizeMode.Responsive(
        setOf(
            DpSize(110.dp, 110.dp),
            DpSize(250.dp, 110.dp),
            DpSize(250.dp, 180.dp),
            DpSize(300.dp, 220.dp),
        ),
    )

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
    val compactSquare = size.width < 200.dp && size.height < 180.dp

    val showingTomorrow = data.status == TodayScheduleStatus.READY &&
        data.allEndedToday &&
        data.style.showTomorrowWhenDone &&
        data.tomorrowCourses.isNotEmpty()
    val activeCourses = if (showingTomorrow) data.tomorrowCourses else data.courses
    val displayDate = if (showingTomorrow) data.tomorrowDate else data.businessDate
    val activeSource = if (showingTomorrow) data.tomorrowSourceLabel else data.sourceLabel
    val displayCount = activeCourses.size

    WidgetSurfaceScaffold(
        style = data.style,
        horizontalPadding = if (compactSquare) 12.dp else 14.dp,
    ) {
        Column(
            modifier = GlanceModifier
                .fillMaxSize()
                .clickable(scheduleClick)
                .padding(vertical = if (compactSquare) 10.dp else 12.dp),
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
                )
            }

            Spacer(GlanceModifier.height(if (compactSquare) 8.dp else 9.dp))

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
                LazyColumn(
                    modifier = GlanceModifier
                        .fillMaxWidth()
                        .defaultWeight(),
                ) {
                    items(
                        items = activeCourses,
                        itemId = { course ->
                            listOf(
                                course.courseName,
                                course.location,
                                course.displayTime,
                                course.startPeriod,
                                course.endPeriod,
                                showingTomorrow,
                            ).joinToString("|").hashCode().toLong()
                        },
                    ) { course ->
                        Column(modifier = GlanceModifier.fillMaxWidth()) {
                            WidgetCourseCardRow(
                                course = course,
                                style = data.style,
                                ongoing = !showingTomorrow && course.isOngoing(now),
                                compact = size.height < 180.dp,
                                openSchedule = openSchedule,
                            )
                            Spacer(GlanceModifier.height(6.dp))
                        }
                    }
                }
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
        WidgetSettingsButton(targetId = DesktopWidgetTargets.SETTINGS_TODAY)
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
            val nextSlot = DesktopWidgetPalette.slotFor(style.palette, next.courseName)
            Spacer(GlanceModifier.height(6.dp))
            Row(
                modifier = GlanceModifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Box(
                    modifier = GlanceModifier
                        .size(6.dp)
                        .background(nextSlot.accentColorProvider())
                        .cornerRadius(3.dp),
                ) {}
                Spacer(GlanceModifier.width(5.dp))
                Text(
                    text = next.startTimeText ?: next.periodLabel,
                    style = TextStyle(
                        color = DesktopWidgetColors.onSurfaceVariant,
                        fontSize = 10.sp,
                    ),
                    maxLines = 1,
                )
                Spacer(GlanceModifier.width(4.dp))
                Text(
                    text = next.courseName,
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
