package moe.rinn.mychu.desktopwidgets

import android.app.AlarmManager
import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Build
import java.time.Instant
import java.time.ZoneOffset
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import moe.rinn.mychu.NativeErrorLog

/** All desktop widget providers reconcile the same boundary from the same local snapshot. */
internal object DesktopWidgetScheduler {
    fun schedule(context: Context, now: Instant = Instant.now()) {
        val manager = AppWidgetManager.getInstance(context)
        val hasToday = manager.getAppWidgetIds(ComponentName(context, TodayScheduleWidgetReceiver::class.java)).isNotEmpty()
        val hasUpcoming = manager.getAppWidgetIds(ComponentName(context, UpcomingScheduleWidgetReceiver::class.java)).isNotEmpty()
        val hasWeek = manager.getAppWidgetIds(ComponentName(context, WeekScheduleWidgetReceiver::class.java)).isNotEmpty()
        val alarms = context.getSystemService(AlarmManager::class.java)
        val operation = PendingIntent.getBroadcast(
            context,
            460201,
            Intent(context, DesktopWidgetRefreshReceiver::class.java).setAction(DesktopWidgetRefreshReceiver.ACTION_REFRESH),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        alarms.cancel(operation)
        if (!hasToday && !hasUpcoming && !hasWeek) return
        val today = WidgetSnapshotStore(context).readToday(now)
        if (today.status != TodayScheduleStatus.READY &&
            today.tomorrowStatus != TodayScheduleStatus.READY
        ) {
            return
        }
        val midnight = today.businessDate.plusDays(1).atStartOfDay().toInstant(ZoneOffset.ofHours(8))
        val boundaries = if ((hasToday || hasUpcoming) && today.status == TodayScheduleStatus.READY) {
            today.courses.flatMap { listOfNotNull(it.startAt, it.endAt) }
        } else {
            emptyList()
        }
        val next = nextRefresh(now, midnight, boundaries)
        val exact = Build.VERSION.SDK_INT < Build.VERSION_CODES.S || alarms.canScheduleExactAlarms()
        if (exact) alarms.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, next.toEpochMilli(), operation)
        else alarms.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, next.toEpochMilli(), operation)
    }

    fun nextRefresh(now: Instant, midnight: Instant, boundaries: List<Instant>): Instant =
        minOf(midnight, boundaries.filter { it.isAfter(now) }.minOrNull() ?: midnight)

    /**
     * Reconciles the alarm off the main thread.
     *
     * [schedule] reads the local snapshot, and `GlanceAppWidgetReceiver.onDeleted`
     * runs inside the broadcast callback where blocking disk work is not allowed.
     * The work is best-effort: if the process dies first, the next `provideGlance`
     * re-arms the same boundary. [operation] names the failing component so a
     * failure still reaches the native error log.
     */
    fun scheduleOffMainThread(context: Context, operation: String) {
        val appContext = context.applicationContext
        CoroutineScope(SupervisorJob() + Dispatchers.IO).launch {
            runCatching { schedule(appContext) }
                .onFailure { NativeErrorLog.record(it, operation) }
        }
    }
}
