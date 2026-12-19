package moe.rinn.mychu

import android.app.Application
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProviderInfo
import android.content.ComponentName
import android.content.SharedPreferences
import android.os.Build
import android.widget.RemoteViews
import java.io.File
import moe.rinn.mychu.desktopwidgets.DesktopWidgetRefresher
import moe.rinn.mychu.desktopwidgets.TodayScheduleWidgetReceiver
import moe.rinn.mychu.desktopwidgets.UpcomingScheduleWidgetReceiver
import moe.rinn.mychu.desktopwidgets.WeekScheduleWidgetReceiver
import moe.rinn.mychu.desktopwidgets.WidgetSnapshotStore
import moe.rinn.mychu.shared.SharedBootstrap
import moe.rinn.mychu.shared.storage.CourseRecordPilotService
import moe.rinn.mychu.shared.weather.createCampusWeatherService
import moe.rinn.mychu.storage.AndroidCourseRecordFilePort
import moe.rinn.mychu.storage.SecureScopeTokenSource
import moe.rinn.mychu.typed.AndroidPublicHolidayIo
import moe.rinn.mychu.typed.TypedBridgeBuildGate

class MyChuApplication : Application() {
    /**
     * Process-scoped composition root (RIN-25 / M1.1).
     *
     * Exactly one instance per process. It is built on first use — after the
     * framework attached this Application — and never rebuilt, so an Activity or
     * FlutterEngine recreation cannot reset process state.
     */
    val appContainer: AppContainer by lazy(LazyThreadSafetyMode.SYNCHRONIZED) { createAppContainer() }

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

    /**
     * Wires the process graph. Every dependency is passed explicitly: this is the
     * only place that knows how to build an [AppContainer].
     */
    private fun createAppContainer(): AppContainer = AppContainer(
        appUpdateEngine = AppUpdateEngine(this),
        publicHolidayIo = if (TypedBridgeBuildGate.isEnabled && BuildConfig.MYCHU_KOTLIN_PUBLIC_HOLIDAYS) {
            AndroidPublicHolidayIo(this)
        } else {
            null
        },
        courseRecordPilotFactory = if (
            TypedBridgeBuildGate.isEnabled && BuildConfig.MYCHU_COURSE_RECORD_PILOT
        ) {
            {
                CourseRecordPilotService(
                    port = AndroidCourseRecordFilePort(
                        File(noBackupFilesDir, "rin30_course_record_pilot_v1"),
                    ),
                    tokens = SecureScopeTokenSource(),
                )
            }
        } else {
            null
        },
        weatherFactory = if (
            TypedBridgeBuildGate.isEnabled && BuildConfig.MYCHU_WEATHER_KMP_PILOT
        ) {
            { createCampusWeatherService() }
        } else {
            null
        },
        publishDesktopWidgetSnapshot = { snapshot ->
            WidgetSnapshotStore(this).writeSnapshot(snapshot)
            DesktopWidgetRefresher.refreshAll(this)
        },
    )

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

    companion object {
        /**
         * Linkage probe for the `:shared` KMP module.
         *
         * Pure function of compile-time constants: it touches no Android API and
         * changes no startup behaviour. M0.1 only needs the module to be resolved
         * at compile time and loaded at run time.
         */
        fun sharedBootstrapIdentity(): String = SharedBootstrap.describe()

        private const val PREVIEW_PREFERENCES = "desktop_widget_previews"

        /** Bumped whenever a preview layout changes so existing installs republish. */
        private const val TODAY_SCHEDULE_PREVIEW_ATTEMPTED = "today_schedule_published_v9"
        private const val UPCOMING_SCHEDULE_PREVIEW_ATTEMPTED = "upcoming_schedule_published_v2"
        private const val WEEK_SCHEDULE_PREVIEW_ATTEMPTED = "week_schedule_published_v4"
    }
}
