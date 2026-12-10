package moe.rinn.mychu.desktopwidgets

import android.content.Intent
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.glance.ColorFilter
import androidx.glance.GlanceModifier
import androidx.glance.Image
import androidx.glance.ImageProvider
import androidx.glance.LocalContext
import androidx.glance.action.actionParametersOf
import androidx.glance.action.clickable
import androidx.glance.appwidget.action.actionStartActivity
import androidx.glance.appwidget.components.Scaffold
import androidx.glance.appwidget.cornerRadius
import androidx.glance.background
import androidx.glance.color.ColorProvider
import androidx.glance.layout.Alignment
import androidx.glance.layout.Box
import androidx.glance.layout.Column
import androidx.glance.layout.Row
import androidx.glance.layout.Spacer
import androidx.glance.layout.fillMaxWidth
import androidx.glance.layout.fillMaxSize
import androidx.glance.layout.height
import androidx.glance.layout.padding
import androidx.glance.layout.size
import androidx.glance.layout.width
import androidx.glance.text.FontWeight
import androidx.glance.text.Text
import androidx.glance.text.TextAlign
import androidx.glance.text.TextStyle
import androidx.glance.unit.ColorProvider
import java.time.LocalDate
import moe.rinn.mychu.R

internal object DesktopWidgetColors {
    val surface = ColorProvider(R.color.widget_surface)
    val card = ColorProvider(R.color.widget_card)
    val cardSubtle = ColorProvider(R.color.widget_card_subtle)
    val divider = ColorProvider(R.color.widget_divider)
    val primary = ColorProvider(R.color.widget_primary)
    val primaryContainer = ColorProvider(R.color.widget_primary_container)
    val onPrimaryContainer = ColorProvider(R.color.widget_on_primary_container)
    val onSurface = ColorProvider(R.color.widget_on_surface)
    val onSurfaceVariant = ColorProvider(R.color.widget_on_surface_variant)
}

internal fun widgetSurfaceColorProvider(style: DesktopWidgetStyle): ColorProvider {
    val alpha = style.backgroundOpacity.coerceIn(0f, 1f)
    return ColorProvider(
        day = Color(0xFFF7F8FC).copy(alpha = alpha),
        night = Color(0xFF181A1E).copy(alpha = alpha),
    )
}

internal fun widgetCardColorProvider(
    style: DesktopWidgetStyle,
    ongoing: Boolean = false,
): ColorProvider {
    val opacity = style.backgroundOpacity.coerceIn(0f, 1f)
    val soft = opacity < 0.99f
    return if (ongoing) {
        if (!soft) return DesktopWidgetColors.primaryContainer
        val alpha = (0.55f + opacity * 0.45f).coerceIn(0.55f, 1f)
        ColorProvider(
            day = Color(0xFFE5EEFF).copy(alpha = alpha),
            night = Color(0xFF1E3A5F).copy(alpha = alpha),
        )
    } else {
        if (!soft) return DesktopWidgetColors.card
        val alpha = (0.45f + opacity * 0.55f).coerceIn(0.45f, 1f)
        ColorProvider(
            day = Color(0xFFFFFFFF).copy(alpha = alpha),
            night = Color(0xFF22252B).copy(alpha = alpha),
        )
    }
}

@Composable
internal fun WidgetSurfaceScaffold(
    style: DesktopWidgetStyle,
    horizontalPadding: Dp,
    content: @Composable () -> Unit,
) {
    Scaffold(
        modifier = GlanceModifier.fillMaxSize(),
        backgroundColor = widgetSurfaceColorProvider(style),
        horizontalPadding = horizontalPadding,
        content = content,
    )
}

@Composable
internal fun WidgetSettingsButton(
    targetId: String,
    compact: Boolean = false,
) {
    val context = LocalContext.current
    val openSettings = DesktopWidgetTargets.settingsIntent(context, targetId)
    Box(
        modifier = GlanceModifier
            .clickable(actionStartActivity(openSettings, actionParametersOf()))
            .padding(if (compact) 2.dp else 4.dp),
        contentAlignment = Alignment.Center,
    ) {
        Image(
            provider = ImageProvider(R.drawable.ic_widget_settings),
            contentDescription = "小组件设置",
            colorFilter = ColorFilter.tint(DesktopWidgetColors.onSurfaceVariant),
            modifier = GlanceModifier.size(if (compact) 14.dp else 16.dp),
        )
    }
}

internal fun formatWidgetDate(date: LocalDate): String {
    val weekdays = listOf("一", "二", "三", "四", "五", "六", "日")
    val weekday = weekdays[date.dayOfWeek.value - 1]
    return "${date.monthValue}.${date.dayOfMonth} 周$weekday"
}

internal fun formatCompactDate(date: LocalDate): String =
    "${date.monthValue}.${date.dayOfMonth}"

@Composable
internal fun WidgetPillButton(
    label: String,
    modifier: GlanceModifier = GlanceModifier,
    highlight: Boolean = false,
) {
    Box(
        modifier = modifier
            .background(if (highlight) DesktopWidgetColors.primaryContainer else DesktopWidgetColors.cardSubtle)
            .cornerRadius(12.dp)
            .padding(horizontal = 9.dp, vertical = 4.dp),
        contentAlignment = Alignment.Center,
    ) {
        Text(
            text = label,
            style = TextStyle(
                color = if (highlight) DesktopWidgetColors.onPrimaryContainer else DesktopWidgetColors.onSurfaceVariant,
                fontSize = 10.sp,
                fontWeight = FontWeight.Medium,
            ),
            maxLines = 1,
        )
    }
}

@Composable
internal fun WidgetCourseCardRow(
    course: TodayScheduleCourse,
    style: DesktopWidgetStyle,
    ongoing: Boolean,
    compact: Boolean,
    openSchedule: Intent,
) {
    val slot = DesktopWidgetPalette.slotFor(style.palette, course.courseName)
    val cardBg = widgetCardColorProvider(style, ongoing)
    val titleColor = if (ongoing) DesktopWidgetColors.onPrimaryContainer else DesktopWidgetColors.onSurface
    val metaColor = if (ongoing) DesktopWidgetColors.primary else DesktopWidgetColors.onSurfaceVariant

    Row(
        modifier = GlanceModifier
            .fillMaxWidth()
            .background(cardBg)
            .cornerRadius(12.dp)
            .clickable(actionStartActivity(openSchedule, actionParametersOf()))
            .padding(horizontal = 10.dp, vertical = if (compact) 7.dp else 9.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Spacer(
            modifier = GlanceModifier
                .width(3.5.dp)
                .height(if (compact) 28.dp else 34.dp)
                .background(slot.accentColorProvider())
                .cornerRadius(2.dp),
        )
        Column(
            modifier = GlanceModifier
                .defaultWeight()
                .padding(start = 9.dp, end = 6.dp),
        ) {
            Row(
                modifier = GlanceModifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = course.courseName,
                    modifier = GlanceModifier.defaultWeight(),
                    style = TextStyle(
                        color = titleColor,
                        fontSize = if (compact) 12.sp else 13.5.sp,
                        fontWeight = FontWeight.Bold,
                    ),
                    maxLines = 1,
                )
                if (ongoing) {
                    Spacer(GlanceModifier.width(4.dp))
                    Text(
                        text = "上课中",
                        style = TextStyle(
                            color = DesktopWidgetColors.primary,
                            fontSize = 10.sp,
                            fontWeight = FontWeight.Bold,
                        ),
                        maxLines = 1,
                    )
                }
            }
            Spacer(GlanceModifier.height(2.dp))
            val detailParts = buildList {
                if (course.location.isNotBlank()) add(course.location)
                if (course.periodLabel.isNotBlank()) add(course.periodLabel)
            }
            Text(
                text = if (detailParts.isEmpty()) "待定" else detailParts.joinToString(" · "),
                style = TextStyle(
                    color = metaColor,
                    fontSize = if (compact) 10.sp else 11.sp,
                ),
                maxLines = 1,
            )
        }
        if (course.startTimeText != null && course.endTimeText != null) {
            Column(
                horizontalAlignment = Alignment.End,
            ) {
                Text(
                    text = course.startTimeText,
                    style = TextStyle(
                        color = titleColor,
                        fontSize = if (compact) 11.sp else 12.sp,
                        fontWeight = FontWeight.Medium,
                    ),
                    maxLines = 1,
                )
                Text(
                    text = course.endTimeText,
                    style = TextStyle(
                        color = metaColor,
                        fontSize = if (compact) 10.sp else 10.5.sp,
                    ),
                    maxLines = 1,
                )
            }
        } else {
            Text(
                text = course.displayTime,
                style = TextStyle(
                    color = metaColor,
                    fontSize = 10.5.sp,
                ),
                maxLines = 1,
            )
        }
    }
}

@Composable
internal fun WidgetEmptyState(
    message: String,
    subtitle: String? = null,
    ctaLabel: String? = null,
    compact: Boolean = false,
    openSchedule: Intent,
    modifier: GlanceModifier = GlanceModifier,
) {
    Column(
        modifier = modifier
            .fillMaxWidth()
            .clickable(actionStartActivity(openSchedule, actionParametersOf()))
            .padding(horizontal = if (compact) 6.dp else 12.dp, vertical = 6.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            text = message,
            style = TextStyle(
                color = DesktopWidgetColors.onSurface,
                fontSize = if (compact) 12.5.sp else 14.sp,
                fontWeight = FontWeight.Medium,
                textAlign = TextAlign.Center,
            ),
            maxLines = 2,
        )
        if (!subtitle.isNullOrBlank()) {
            Spacer(GlanceModifier.height(4.dp))
            Text(
                text = subtitle,
                style = TextStyle(
                    color = DesktopWidgetColors.onSurfaceVariant,
                    fontSize = if (compact) 10.sp else 11.sp,
                    textAlign = TextAlign.Center,
                ),
                maxLines = 1,
            )
        }
        if (!ctaLabel.isNullOrBlank()) {
            Spacer(GlanceModifier.height(8.dp))
            WidgetPillButton(label = ctaLabel, highlight = true)
        }
    }
}

internal data class StaticCourseSlice(
    val cardCourses: List<TodayScheduleCourse>,
    val nextOverflowCourse: TodayScheduleCourse?,
    val extraOverflowCount: Int,
)

/**
 * Slices visible course cards and optional overflow summary within static Glance container limits.
 */
internal fun sliceStaticCourses(
    courses: List<TodayScheduleCourse>,
    maxCardCount: Int,
): StaticCourseSlice {
    if (courses.isEmpty()) {
        return StaticCourseSlice(
            cardCourses = emptyList(),
            nextOverflowCourse = null,
            extraOverflowCount = 0,
        )
    }
    val visibleCards = courses.take(maxCardCount.coerceAtLeast(1))
    val nextOverflow = courses.getOrNull(visibleCards.size)
    val extraOverflow = (courses.size - visibleCards.size - 1).coerceAtLeast(0)
    return StaticCourseSlice(
        cardCourses = visibleCards,
        nextOverflowCourse = nextOverflow,
        extraOverflowCount = extraOverflow,
    )
}

@Composable
internal fun CompactNextCourseRow(
    course: TodayScheduleCourse,
    style: DesktopWidgetStyle,
    extraCount: Int,
    openSchedule: Intent,
    dense: Boolean = false,
) {
    val slot = DesktopWidgetPalette.slotFor(style.palette, course.courseName)
    val timeText = course.startTimeText ?: course.periodLabel.ifBlank { course.displayTime }
    val dotSize = if (dense) 5.dp else 6.dp
    val timeFont = if (dense) 9.5.sp else 10.sp
    val titleFont = if (dense) 10.sp else 10.5.sp
    val countFont = if (dense) 9.5.sp else 10.sp
    Row(
        modifier = GlanceModifier
            .fillMaxWidth()
            .clickable(actionStartActivity(openSchedule, actionParametersOf())),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(
            modifier = GlanceModifier
                .size(dotSize)
                .background(slot.accentColorProvider())
                .cornerRadius(dotSize / 2),
        ) {}
        Spacer(GlanceModifier.width(if (dense) 4.dp else 5.dp))
        if (timeText.isNotBlank()) {
            Text(
                text = timeText,
                style = TextStyle(
                    color = DesktopWidgetColors.onSurfaceVariant,
                    fontSize = timeFont,
                ),
                maxLines = 1,
            )
            Spacer(GlanceModifier.width(if (dense) 3.dp else 4.dp))
        }
        Text(
            text = course.courseName,
            modifier = GlanceModifier.defaultWeight(),
            style = TextStyle(
                color = DesktopWidgetColors.onSurface,
                fontSize = titleFont,
            ),
            maxLines = 1,
        )
        if (extraCount > 0) {
            Text(
                text = "+$extraCount",
                style = TextStyle(
                    color = DesktopWidgetColors.primary,
                    fontSize = countFont,
                    fontWeight = FontWeight.Bold,
                ),
                maxLines = 1,
            )
        }
    }
}

internal fun unavailableStatusCopy(status: TodayScheduleStatus): Pair<String, String> = when (status) {
    TodayScheduleStatus.SIGNED_OUT -> "未登录" to "去登录"
    TodayScheduleStatus.NO_SCHEDULE -> "尚未导入课表" to "去导入"
    TodayScheduleStatus.CALENDAR_UNAVAILABLE -> "学期尚未同步" to "打开课表"
    TodayScheduleStatus.UNAVAILABLE -> "打开应用同步课表" to "去同步"
    TodayScheduleStatus.READY -> "" to ""
}
