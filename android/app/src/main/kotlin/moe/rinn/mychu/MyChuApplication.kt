package moe.rinn.mychu

import android.app.Application
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProviderInfo
import android.content.ComponentName
import android.content.SharedPreferences
import android.os.Build
import android.widget.RemoteViews
import moe.rinn.mychu.desktopwidgets.TodayScheduleWidgetReceiver
import moe.rinn.mychu.desktopwidgets.UpcomingScheduleWidgetReceiver
import moe.rinn.mychu.desktopwidgets.WeekScheduleWidgetReceiver

class MyChuApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        // Public crash reports are opt-in for this process.
        // Preserve the previous uncaught-exception handler after saving.
        runCatching { NativeCrashRecorder.install(this) }.onFailure { NativeErrorLog.record(it, "MyChuApplication") }

        // Retry incomplete upgrade cleanup on the next startup without blocking launch.
        runCatching { TimeReminderEngine.resetLegacy(this) }.onFailure { NativeErrorLog.record(it, "MyChuApplication") }

        if (
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.VANILLA_ICE_CREAM &&
                Application.getProcessName() == packageName
        ) {
            publishWidgetPreviews()
        }
    }

    private fun publishWidgetPreviews() {
        val preferences = getSharedPreferences(PREVIEW_PREFERENCES, MODE_PRIVATE)
        val widgetManager = AppWidgetManager.getInstance(this)

        publishWidgetPreviewOnce(
            preferences,
            widgetManager,
            TODAY_SCHEDULE_PREVIEW_ATTEMPTED,
            TodayScheduleWidgetReceiver::class.java,
            R.layout.today_schedule_widget_preview,
        )
        publishWidgetPreviewOnce(
            preferences,
            widgetManager,
            UPCOMING_SCHEDULE_PREVIEW_ATTEMPTED,
            UpcomingScheduleWidgetReceiver::class.java,
            R.layout.upcoming_schedule_widget_preview,
        )
        publishWidgetPreviewOnce(
            preferences,
            widgetManager,
            WEEK_SCHEDULE_PREVIEW_ATTEMPTED,
            WeekScheduleWidgetReceiver::class.java,
            R.layout.week_schedule_widget_preview,
        )
    }

    private fun publishWidgetPreviewOnce(
        preferences: SharedPreferences,
        widgetManager: AppWidgetManager,
        attemptKey: String,
        receiver: Class<*>,
        layout: Int,
    ) {
        if (preferences.getBoolean(attemptKey, false)) return

        val published = runCatching {
            widgetManager.setWidgetPreview(
                ComponentName(this, receiver),
                AppWidgetProviderInfo.WIDGET_CATEGORY_HOME_SCREEN,
                RemoteViews(packageName, layout),
            )
        }.onFailure { NativeErrorLog.record(it, "MyChuApplication") }.getOrDefault(false)
        if (published) preferences.edit().putBoolean(attemptKey, true).apply()
    }

    private companion object {
        const val PREVIEW_PREFERENCES = "desktop_widget_previews"

        /** Bumped whenever a preview layout changes so existing installs republish. */
        const val TODAY_SCHEDULE_PREVIEW_ATTEMPTED = "today_schedule_published_v9"
        const val UPCOMING_SCHEDULE_PREVIEW_ATTEMPTED = "upcoming_schedule_published_v2"
        const val WEEK_SCHEDULE_PREVIEW_ATTEMPTED = "week_schedule_published_v4"
    }
}
