package moe.rinn.mychu.desktopwidgets

import android.content.Context
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.glance.GlanceId
import androidx.glance.GlanceModifier
import androidx.glance.LocalContext
import androidx.glance.action.Action
import androidx.glance.action.actionParametersOf
import androidx.glance.action.clickable
import androidx.glance.appwidget.GlanceAppWidget
import androidx.glance.appwidget.GlanceAppWidgetReceiver
import androidx.glance.appwidget.SizeMode
import androidx.glance.appwidget.action.actionStartActivity
import androidx.glance.appwidget.cornerRadius
import androidx.glance.appwidget.lazy.LazyColumn
import androidx.glance.appwidget.provideContent
import androidx.glance.background
import androidx.glance.color.ColorProvider
import androidx.glance.layout.Alignment
import androidx.glance.layout.Box
import androidx.glance.layout.Column
import androidx.glance.layout.Row
import androidx.glance.layout.Spacer
import androidx.glance.layout.fillMaxSize
import androidx.glance.layout.fillMaxWidth
import androidx.glance.layout.height
import androidx.glance.layout.padding
import androidx.glance.layout.width
import androidx.glance.text.FontWeight
import androidx.glance.text.Text
import androidx.glance.text.TextAlign
import androidx.glance.text.TextStyle
import java.time.Instant
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import moe.rinn.mychu.NativeErrorLog

private const val AXIS_WIDTH_DP = 34
private const val PERIOD_HEIGHT_DP = 56

internal class WeekScheduleWidget : GlanceAppWidget() {
    override val sizeMode = SizeMode.Single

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
            NativeErrorLog.record(diagnosticError, "WeekScheduleWidget")
        }
        provideContent {
            val pulse by DesktopWidgetSnapshotBus.state.collectAsState()
            val effectiveNow = if (pulse.version > startVersion) pulse.now else initialNow
            val effectiveRaw = if (pulse.version > startVersion) pulse.raw else initialRaw
            val data = remember(effectiveRaw, effectiveNow) {
                WidgetSnapshotStore.parseWeek(effectiveRaw, effectiveNow)
            }
            WeekScheduleContent(data = data)
        }
    }
}

internal class WeekScheduleWidgetReceiver : GlanceAppWidgetReceiver() {
    override val glanceAppWidget = WeekScheduleWidget()

    override fun onDeleted(context: Context, appWidgetIds: IntArray) {
        super.onDeleted(context, appWidgetIds)
        DesktopWidgetScheduler.scheduleOffMainThread(context, "WeekScheduleWidget")
    }
}

@Composable
private fun WeekScheduleContent(data: WeekScheduleWidgetData) {
    val context = LocalContext.current
    val open = DesktopWidgetTargets.scheduleIntent(context)
    val openAction = actionStartActivity(open, actionParametersOf())
    val visibleDays = if (data.showWeekend) data.days else data.days.take(5)
    val sections = remember(visibleDays) {
        WeekScheduleSnapshotParser.buildSections(visibleDays)
    }
    val timesByPeriod = remember(data.periodTimes) {
        data.periodTimes.associateBy { it.period }
    }
    val translucent = data.style.backgroundOpacity < 0.99f

    WidgetSurfaceScaffold(
        style = data.style,
        horizontalPadding = 12.dp,
    ) {
        Column(
            modifier = GlanceModifier
                .fillMaxSize()
                .clickable(openAction)
                .padding(vertical = 12.dp),
        ) {
            Row(
                modifier = GlanceModifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                val primaryTitle = when {
                    data.currentWeek != null -> "第${data.currentWeek}周"
                    data.termPhase is TermPhase.BeforeTerm -> "${data.termPhase.daysUntilStart}天后开学"
                    data.termPhase is TermPhase.AfterTerm -> "已结课"
                    else -> "周课表"
                }
                Text(
                    text = primaryTitle,
                    style = TextStyle(
                        color = DesktopWidgetColors.onSurface,
                        fontSize = 14.sp,
                        fontWeight = FontWeight.Bold,
                    ),
                    maxLines = 1,
                )
                Spacer(GlanceModifier.width(8.dp))
                Text(
                    text = "${formatCompactDate(data.weekStart)}–${formatCompactDate(data.weekStart.plusDays(6))}",
                    modifier = GlanceModifier.defaultWeight(),
                    style = TextStyle(
                        color = DesktopWidgetColors.onSurfaceVariant,
                        fontSize = 11.sp,
                    ),
                    maxLines = 1,
                )
                Spacer(GlanceModifier.width(4.dp))
                WidgetSettingsButton(targetId = DesktopWidgetTargets.SETTINGS_WEEK)
            }

            Spacer(GlanceModifier.height(6.dp))

            if (data.status != WeekScheduleStatus.READY) {
                val (message, cta) = weekUnavailableCopy(data)
                WidgetEmptyState(
                    message = message,
                    ctaLabel = cta,
                    openSchedule = open,
                    modifier = GlanceModifier.defaultWeight(),
                )
            } else if (visibleDays.all { it.isEmpty() }) {
                WidgetEmptyState(
                    message = "本周没有课哦",
                    openSchedule = open,
                    modifier = GlanceModifier.defaultWeight(),
                )
            } else {
                WeekHeaderRow(data = data)
                Spacer(GlanceModifier.height(4.dp))
                LazyColumn(
                    modifier = GlanceModifier
                        .fillMaxWidth()
                        .defaultWeight(),
                ) {
                    sections.forEachIndexed { sectionIndex, section ->
                        if (sectionIndex > 0) {
                            item(itemId = 100L + sectionIndex) {
                                Row(
                                    modifier = GlanceModifier
                                        .fillMaxWidth()
                                        .padding(vertical = 4.dp),
                                ) {
                                    Spacer(GlanceModifier.width((AXIS_WIDTH_DP + 2).dp))
                                    Box(
                                        modifier = GlanceModifier
                                            .defaultWeight()
                                            .height(1.dp)
                                            .background(DesktopWidgetColors.divider),
                                    ) {}
                                }
                            }
                        }
                        item(itemId = section.startPeriod.toLong()) {
                            WeekSectionRow(
                                section = section,
                                data = data,
                                timesByPeriod = timesByPeriod,
                                translucent = translucent,
                                openAction = openAction,
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun WeekSectionRow(
    section: WeekPeriodSection,
    data: WeekScheduleWidgetData,
    timesByPeriod: Map<Int, WeekPeriodTime>,
    translucent: Boolean,
    openAction: Action,
) {
    Row(modifier = GlanceModifier.fillMaxWidth()) {
        Column(modifier = GlanceModifier.width(AXIS_WIDTH_DP.dp)) {
            val periods = (section.startPeriod..section.endPeriod).toList()
            if (periods.size <= 8) {
                for (period in periods) {
                    PeriodAxisCell(period = period, bell = timesByPeriod[period])
                }
            } else {
                for (group in periods.chunked(8)) {
                    Column(modifier = GlanceModifier.fillMaxWidth()) {
                        for (period in group) {
                            PeriodAxisCell(period = period, bell = timesByPeriod[period])
                        }
                    }
                }
            }
        }
        Spacer(GlanceModifier.width(2.dp))
        for (day in 0 until section.days.size) {
            val slots = section.days[day]
            Column(
                modifier = GlanceModifier.defaultWeight(),
            ) {
                if (slots.size <= 8) {
                    for (slot in slots) {
                        WeekSlotCell(
                            slot = slot,
                            dayCount = section.days.size,
                            paletteId = data.style.palette,
                            translucent = translucent,
                            openAction = openAction,
                        )
                    }
                } else {
                    for (group in slots.chunked(8)) {
                        Column(modifier = GlanceModifier.fillMaxWidth()) {
                            for (slot in group) {
                                WeekSlotCell(
                                    slot = slot,
                                    dayCount = section.days.size,
                                    paletteId = data.style.palette,
                                    translucent = translucent,
                                    openAction = openAction,
                                )
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun PeriodAxisCell(
    period: Int,
    bell: WeekPeriodTime?,
) {
    Column(
        modifier = GlanceModifier
            .fillMaxWidth()
            .height(PERIOD_HEIGHT_DP.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            text = "$period",
            style = TextStyle(
                color = DesktopWidgetColors.onSurface,
                fontSize = 10.sp,
                fontWeight = FontWeight.Bold,
            ),
            maxLines = 1,
        )
        if (bell != null) {
            Text(
                text = bell.startTime,
                style = TextStyle(
                    color = DesktopWidgetColors.onSurfaceVariant,
                    fontSize = 8.sp,
                ),
                maxLines = 1,
            )
            Text(
                text = bell.endTime,
                style = TextStyle(
                    color = DesktopWidgetColors.onSurfaceVariant,
                    fontSize = 8.sp,
                ),
                maxLines = 1,
            )
        }
    }
}

@Composable
private fun WeekSlotCell(
    slot: WeekGridSlot,
    dayCount: Int,
    paletteId: String,
    translucent: Boolean,
    openAction: Action,
) {
    if (slot.isEmpty) {
        Spacer(GlanceModifier.fillMaxWidth().height((slot.span * PERIOD_HEIGHT_DP).dp))
        return
    }
    val course = slot.courses.first()
    val conflictCount = slot.courses.size - 1
    val paletteSlot = DesktopWidgetPalette.slotFor(paletteId, course.courseName)
    val fgColor = paletteSlot.fgColorProvider()
    val formattedTitle = WeekScheduleSnapshotParser.formatCellText(course.courseName, 6, 2)
    val formattedLocation = WeekScheduleSnapshotParser.formatCellText(course.location, 6, 2)
    Box(
        modifier = GlanceModifier
            .fillMaxWidth()
            .height((slot.span * PERIOD_HEIGHT_DP).dp)
            .padding(horizontal = 1.5.dp, vertical = 1.5.dp),
    ) {
        Column(
            modifier = GlanceModifier
                .fillMaxSize()
                .background(paletteSlot.bgColorProvider(translucent))
                .cornerRadius(6.5.dp)
                .clickable(openAction)
                .padding(horizontal = 2.dp, vertical = 3.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            if (conflictCount > 0) {
                Text(
                    text = "${slot.courses.size}门冲突",
                    style = TextStyle(
                        color = fgColor,
                        fontSize = 7.5.sp,
                        fontWeight = FontWeight.Medium,
                        textAlign = TextAlign.Center,
                    ),
                    maxLines = 1,
                )
            }
            Box(
                modifier = GlanceModifier
                    .fillMaxWidth()
                    .defaultWeight(),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = formattedTitle,
                    style = TextStyle(
                        color = fgColor,
                        fontSize = if (dayCount <= 5) 10.sp else 9.sp,
                        fontWeight = FontWeight.Medium,
                        textAlign = TextAlign.Center,
                    ),
                    maxLines = 2,
                )
            }
            if (formattedLocation.isNotBlank()) {
                Text(
                    text = formattedLocation,
                    style = TextStyle(
                        color = fgColor,
                        fontSize = if (dayCount <= 5) 8.sp else 7.5.sp,
                        textAlign = TextAlign.Center,
                    ),
                    maxLines = 2,
                )
            }
        }
    }
}

@Composable
private fun WeekHeaderRow(data: WeekScheduleWidgetData) {
    val weekdays = listOf("一", "二", "三", "四", "五", "六", "日")
    val dayCount = if (data.showWeekend) 7 else 5
    Row(
        modifier = GlanceModifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(
            modifier = GlanceModifier.width(AXIS_WIDTH_DP.dp),
            contentAlignment = Alignment.Center,
        ) {
            Text(
                text = "${data.weekStart.monthValue}月",
                style = TextStyle(
                    color = DesktopWidgetColors.onSurfaceVariant,
                    fontSize = 10.sp,
                    fontWeight = FontWeight.Medium,
                ),
                maxLines = 1,
            )
        }
        Spacer(GlanceModifier.width(2.dp))
        for (day in 0 until dayCount) {
            val date = data.weekStart.plusDays(day.toLong())
            val isToday = date == data.businessDate
            Column(
                modifier = GlanceModifier.defaultWeight(),
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                Text(
                    text = weekdays[day],
                    style = TextStyle(
                        color = if (isToday) DesktopWidgetColors.primary else DesktopWidgetColors.onSurfaceVariant,
                        fontSize = 9.5.sp,
                        fontWeight = if (isToday) FontWeight.Bold else FontWeight.Normal,
                    ),
                    maxLines = 1,
                )
                Spacer(GlanceModifier.height(1.dp))
                Box(
                    modifier = GlanceModifier
                        .background(
                            if (isToday) {
                                DesktopWidgetColors.primary
                            } else {
                                ColorProvider(day = Color.Transparent, night = Color.Transparent)
                            },
                        )
                        .cornerRadius(6.dp)
                        .padding(horizontal = 4.dp, vertical = 1.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = "${date.monthValue}/${date.dayOfMonth}",
                        style = TextStyle(
                            color = if (isToday) {
                                ColorProvider(day = Color.White, night = Color(0xFF00315F))
                            } else {
                                DesktopWidgetColors.onSurfaceVariant
                            },
                            fontSize = 9.sp,
                            fontWeight = if (isToday) FontWeight.Bold else FontWeight.Normal,
                        ),
                        maxLines = 1,
                    )
                }
            }
        }
    }
}

private fun weekUnavailableCopy(data: WeekScheduleWidgetData): Pair<String, String?> =
    when (data.status) {
        WeekScheduleStatus.SIGNED_OUT -> "未登录" to "去登录"
        WeekScheduleStatus.NO_SCHEDULE -> "尚未导入课表" to "去导入"
        WeekScheduleStatus.CALENDAR_UNAVAILABLE -> "学期尚未同步" to "打开课表"
        WeekScheduleStatus.UNAVAILABLE -> "打开应用同步课表" to "去同步"
        WeekScheduleStatus.OUTSIDE_TERM -> when (val phase = data.termPhase) {
            is TermPhase.BeforeTerm -> "距离开学还有 ${phase.daysUntilStart} 天" to null
            is TermPhase.AfterTerm -> "学期已经结束啦" to null
            else -> "当前不在教学周" to null
        }
        WeekScheduleStatus.READY -> "" to null
    }
