package moe.rinn.mychu.desktopwidgets

import android.content.Context
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.glance.GlanceId
import androidx.glance.GlanceModifier
import androidx.glance.LocalContext
import androidx.glance.LocalSize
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
private const val MIN_STATIC_PERIOD_HEIGHT_DP = 16

internal val WEEK_SCHEDULE_RESPONSIVE_SIZES: Set<DpSize> = setOf(
    DpSize(250.dp, 220.dp),
    DpSize(280.dp, 280.dp),
    DpSize(340.dp, 340.dp),
    DpSize(400.dp, 420.dp),
)

internal enum class WeekAxisTimeMode {
    FULL,
    START_ONLY,
    HIDDEN,
}

internal data class WeekStaticLayoutPlan(
    val periodHeightDp: Int,
    val axisWidthDp: Int,
    val axisTimeMode: WeekAxisTimeMode,
    val showLocations: Boolean,
    val showConflictBadge: Boolean,
    val dividerVerticalPaddingDp: Int,
    val cellVerticalPaddingDp: Int,
)

internal data class WeekSlotDisplaySpec(
    val slotHeightDp: Int,
    val showLocation: Boolean,
    val showConflictBadge: Boolean,
    val titleMaxLines: Int,
    val locationMaxLines: Int,
    val titleFontSp: Float,
    val locationFontSp: Float,
    val cornerRadiusDp: Float,
    val outerPaddingDp: Float,
    val innerPaddingVerticalDp: Int,
)

private val DEFAULT_WEEK_LAYOUT_PLAN = WeekStaticLayoutPlan(
    periodHeightDp = PERIOD_HEIGHT_DP,
    axisWidthDp = AXIS_WIDTH_DP,
    axisTimeMode = WeekAxisTimeMode.FULL,
    showLocations = true,
    showConflictBadge = true,
    dividerVerticalPaddingDp = 4,
    cellVerticalPaddingDp = 3,
)

/**
 * Computes static full-table compression parameters for compatibility mode.
 */
internal fun resolveWeekStaticLayout(
    heightDp: Float,
    sections: List<WeekPeriodSection>,
): WeekStaticLayoutPlan {
    val totalPeriods = sections.sumOf { it.endPeriod - it.startPeriod + 1 }.coerceAtLeast(1)
    val dividerCount = (sections.size - 1).coerceAtLeast(0)
    val compactHeight = heightDp < 280f
    val dividerPaddingDp = if (compactHeight) 2 else 3
    val headerOverheadDp = if (compactHeight) 74f else 82f
    val totalOverheadDp = headerOverheadDp + dividerCount * (dividerPaddingDp * 2 + 1)
    val availableGridDp = (heightDp - totalOverheadDp)
        .coerceAtLeast((totalPeriods * MIN_STATIC_PERIOD_HEIGHT_DP).toFloat())
    val periodHeightDp = (availableGridDp / totalPeriods)
        .toInt()
        .coerceIn(MIN_STATIC_PERIOD_HEIGHT_DP, PERIOD_HEIGHT_DP)
    val axisTimeMode = when {
        periodHeightDp >= 36 -> WeekAxisTimeMode.FULL
        periodHeightDp >= 26 -> WeekAxisTimeMode.START_ONLY
        else -> WeekAxisTimeMode.HIDDEN
    }
    val axisWidthDp = when (axisTimeMode) {
        WeekAxisTimeMode.FULL -> AXIS_WIDTH_DP
        WeekAxisTimeMode.START_ONLY -> 30
        WeekAxisTimeMode.HIDDEN -> 20
    }
    return WeekStaticLayoutPlan(
        periodHeightDp = periodHeightDp,
        axisWidthDp = axisWidthDp,
        axisTimeMode = axisTimeMode,
        showLocations = periodHeightDp >= 24,
        showConflictBadge = periodHeightDp >= 28,
        dividerVerticalPaddingDp = dividerPaddingDp,
        cellVerticalPaddingDp = if (periodHeightDp < 26) 1 else 3,
    )
}

/**
 * Computes per-slot text density and location visibility inside the week grid.
 */
internal fun resolveWeekSlotDisplay(
    slotSpan: Int,
    plan: WeekStaticLayoutPlan,
    dayCount: Int,
): WeekSlotDisplaySpec {
    val slotHeightDp = (slotSpan * plan.periodHeightDp).coerceAtLeast(MIN_STATIC_PERIOD_HEIGHT_DP)
    val showLocation = plan.showLocations && slotHeightDp >= 48
    val showConflictBadge = plan.showConflictBadge && slotHeightDp >= 44
    val titleMaxLines = if (slotHeightDp >= 40) 2 else 1
    val locationMaxLines = if (slotHeightDp >= 56) 2 else 1
    val titleFontSp = when {
        slotHeightDp < 26 -> 8.5f
        slotHeightDp < 36 -> 9f
        dayCount <= 5 -> 10f
        else -> 9f
    }
    return WeekSlotDisplaySpec(
        slotHeightDp = slotHeightDp,
        showLocation = showLocation,
        showConflictBadge = showConflictBadge,
        titleMaxLines = titleMaxLines,
        locationMaxLines = locationMaxLines,
        titleFontSp = titleFontSp,
        locationFontSp = if (dayCount <= 5) 8f else 7.5f,
        cornerRadiusDp = if (plan.periodHeightDp < 26) 4.5f else 6.5f,
        outerPaddingDp = if (plan.periodHeightDp < 26) 1f else 1.5f,
        innerPaddingVerticalDp = if (slotHeightDp < 36) 1 else plan.cellVerticalPaddingDp,
    )
}

internal class WeekScheduleWidget : GlanceAppWidget() {
    override val sizeMode: SizeMode = SizeMode.Responsive(WEEK_SCHEDULE_RESPONSIVE_SIZES)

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
    val size = LocalSize.current
    val open = DesktopWidgetTargets.scheduleIntent(context)
    val openAction = actionStartActivity(open, actionParametersOf())
    val visibleDays = if (data.showWeekend) data.days else data.days.take(5)
    val baseSections = remember(visibleDays) {
        WeekScheduleSnapshotParser.buildSections(visibleDays)
    }
    val compatibilityMode = data.style.compatibilityMode
    val sections = remember(baseSections, compatibilityMode) {
        if (compatibilityMode) {
            WeekScheduleSnapshotParser.trimEmptyTrailingEveningSection(baseSections)
        } else {
            baseSections
        }
    }
    val layoutPlan = if (compatibilityMode) {
        resolveWeekStaticLayout(heightDp = size.height.value, sections = sections)
    } else {
        DEFAULT_WEEK_LAYOUT_PLAN
    }
    val compactOuterPadding = compatibilityMode && size.height < 280.dp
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
                .padding(vertical = if (compactOuterPadding) 8.dp else 12.dp),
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

            Spacer(GlanceModifier.height(if (compactOuterPadding) 4.dp else 6.dp))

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
                WeekHeaderRow(data = data, axisWidthDp = layoutPlan.axisWidthDp)
                Spacer(GlanceModifier.height(4.dp))
                if (compatibilityMode) {
                    Column(
                        modifier = GlanceModifier
                            .fillMaxWidth()
                            .defaultWeight(),
                        verticalAlignment = Alignment.Top,
                    ) {
                        sections.forEachIndexed { sectionIndex, section ->
                            if (sectionIndex > 0) {
                                WeekSectionDivider(
                                    axisWidthDp = layoutPlan.axisWidthDp,
                                    verticalPaddingDp = layoutPlan.dividerVerticalPaddingDp,
                                )
                            }
                            WeekSectionRow(
                                section = section,
                                data = data,
                                timesByPeriod = timesByPeriod,
                                translucent = translucent,
                                layoutPlan = layoutPlan,
                                openAction = openAction,
                            )
                        }
                    }
                } else {
                    LazyColumn(
                        modifier = GlanceModifier
                            .fillMaxWidth()
                            .defaultWeight(),
                    ) {
                        sections.forEachIndexed { sectionIndex, section ->
                            if (sectionIndex > 0) {
                                item(itemId = 100L + sectionIndex) {
                                    WeekSectionDivider(
                                        axisWidthDp = layoutPlan.axisWidthDp,
                                        verticalPaddingDp = layoutPlan.dividerVerticalPaddingDp,
                                    )
                                }
                            }
                            item(itemId = section.startPeriod.toLong()) {
                                WeekSectionRow(
                                    section = section,
                                    data = data,
                                    timesByPeriod = timesByPeriod,
                                    translucent = translucent,
                                    layoutPlan = layoutPlan,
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
private fun WeekSectionDivider(
    axisWidthDp: Int,
    verticalPaddingDp: Int,
) {
    Row(
        modifier = GlanceModifier
            .fillMaxWidth()
            .padding(vertical = verticalPaddingDp.dp),
    ) {
        Spacer(GlanceModifier.width((axisWidthDp + 2).dp))
        Box(
            modifier = GlanceModifier
                .defaultWeight()
                .height(1.dp)
                .background(DesktopWidgetColors.divider),
        ) {}
    }
}

@Composable
private fun WeekSectionRow(
    section: WeekPeriodSection,
    data: WeekScheduleWidgetData,
    timesByPeriod: Map<Int, WeekPeriodTime>,
    translucent: Boolean,
    layoutPlan: WeekStaticLayoutPlan,
    openAction: Action,
) {
    Row(modifier = GlanceModifier.fillMaxWidth()) {
        Column(modifier = GlanceModifier.width(layoutPlan.axisWidthDp.dp)) {
            val periods = (section.startPeriod..section.endPeriod).toList()
            if (periods.size <= 8) {
                for (period in periods) {
                    PeriodAxisCell(
                        period = period,
                        bell = timesByPeriod[period],
                        layoutPlan = layoutPlan,
                    )
                }
            } else {
                for (group in periods.chunked(8)) {
                    Column(modifier = GlanceModifier.fillMaxWidth()) {
                        for (period in group) {
                            PeriodAxisCell(
                                period = period,
                                bell = timesByPeriod[period],
                                layoutPlan = layoutPlan,
                            )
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
                            layoutPlan = layoutPlan,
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
                                    layoutPlan = layoutPlan,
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
    layoutPlan: WeekStaticLayoutPlan,
) {
    Column(
        modifier = GlanceModifier
            .fillMaxWidth()
            .height(layoutPlan.periodHeightDp.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            text = "$period",
            style = TextStyle(
                color = DesktopWidgetColors.onSurface,
                fontSize = if (layoutPlan.periodHeightDp < 24) 9.sp else 10.sp,
                fontWeight = FontWeight.Bold,
            ),
            maxLines = 1,
        )
        if (bell != null && layoutPlan.axisTimeMode != WeekAxisTimeMode.HIDDEN) {
            Text(
                text = bell.startTime,
                style = TextStyle(
                    color = DesktopWidgetColors.onSurfaceVariant,
                    fontSize = 8.sp,
                ),
                maxLines = 1,
            )
            if (layoutPlan.axisTimeMode == WeekAxisTimeMode.FULL) {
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
}

@Composable
private fun WeekSlotCell(
    slot: WeekGridSlot,
    dayCount: Int,
    paletteId: String,
    translucent: Boolean,
    layoutPlan: WeekStaticLayoutPlan,
    openAction: Action,
) {
    val display = resolveWeekSlotDisplay(
        slotSpan = slot.span,
        plan = layoutPlan,
        dayCount = dayCount,
    )
    if (slot.isEmpty) {
        Spacer(GlanceModifier.fillMaxWidth().height(display.slotHeightDp.dp))
        return
    }
    val course = slot.courses.first()
    val conflictCount = slot.courses.size - 1
    val paletteSlot = DesktopWidgetPalette.slotFor(paletteId, course.courseName)
    val fgColor = paletteSlot.fgColorProvider()
    val formattedTitle = WeekScheduleSnapshotParser.formatCellText(
        raw = course.courseName,
        maxUnitsPerLine = 6,
        maxLines = display.titleMaxLines,
    )
    val formattedLocation = if (display.showLocation) {
        WeekScheduleSnapshotParser.formatCellText(
            raw = course.location,
            maxUnitsPerLine = 6,
            maxLines = display.locationMaxLines,
        )
    } else {
        ""
    }
    Box(
        modifier = GlanceModifier
            .fillMaxWidth()
            .height(display.slotHeightDp.dp)
            .padding(horizontal = 1.5.dp, vertical = display.outerPaddingDp.dp),
    ) {
        Column(
            modifier = GlanceModifier
                .fillMaxSize()
                .background(paletteSlot.bgColorProvider(translucent))
                .cornerRadius(display.cornerRadiusDp.dp)
                .clickable(openAction)
                .padding(horizontal = 2.dp, vertical = display.innerPaddingVerticalDp.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            if (conflictCount > 0 && display.showConflictBadge) {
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
                        fontSize = display.titleFontSp.sp,
                        fontWeight = FontWeight.Medium,
                        textAlign = TextAlign.Center,
                    ),
                    maxLines = display.titleMaxLines,
                )
            }
            if (formattedLocation.isNotBlank()) {
                Text(
                    text = formattedLocation,
                    style = TextStyle(
                        color = fgColor,
                        fontSize = display.locationFontSp.sp,
                        textAlign = TextAlign.Center,
                    ),
                    maxLines = display.locationMaxLines,
                )
            }
        }
    }
}

@Composable
private fun WeekHeaderRow(
    data: WeekScheduleWidgetData,
    axisWidthDp: Int,
) {
    val weekdays = listOf("一", "二", "三", "四", "五", "六", "日")
    val dayCount = if (data.showWeekend) 7 else 5
    Row(
        modifier = GlanceModifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(
            modifier = GlanceModifier.width(axisWidthDp.dp),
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
