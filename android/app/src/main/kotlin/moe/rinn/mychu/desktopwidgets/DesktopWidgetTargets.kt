package moe.rinn.mychu.desktopwidgets

import android.content.Context
import android.content.Intent
import android.net.Uri
import moe.rinn.mychu.MainActivity
import org.json.JSONObject

/**
 * The single stable app target shared by every desktop widget card.
 *
 * [scheduleIntent] carries the versioned V1 launch request that
 * `DesktopWidgetLaunchRequestV1` validates on the Dart side. The data URI only
 * disambiguates intents so a repeated tap still reaches `onNewIntent`; it is
 * never parsed as navigation input.
 */
internal object DesktopWidgetTargets {
    const val SCHEDULE = "feature.academic.schedule"
    const val SETTINGS_TODAY = "settings.desktop_widgets.today"
    const val SETTINGS_UPCOMING = "settings.desktop_widgets.upcoming"
    const val SETTINGS_WEEK = "settings.desktop_widgets.week"

    private const val SCHEMA_VERSION = 1
    private const val SHORTCUT_SCHEME = "mychu-widget"

    private fun requestJson(targetId: String): String =
        JSONObject()
            .put("schemaVersion", SCHEMA_VERSION)
            .put("targetId", targetId)
            .toString()

    fun scheduleIntent(context: Context): Intent = targetIntent(context, SCHEDULE)

    fun settingsIntent(context: Context, targetId: String): Intent {
        val initialKind = when (targetId) {
            SETTINGS_TODAY -> "today"
            SETTINGS_UPCOMING -> "upcoming"
            SETTINGS_WEEK -> "week"
            else -> error("Unknown desktop widget settings target: $targetId")
        }
        return Intent(context, DesktopWidgetSettingsActivity::class.java).apply {
            // PendingIntent identity ignores extras, so each widget kind needs its own URI.
            data = Uri.parse("$SHORTCUT_SCHEME://shortcut/$targetId")
            putExtra(DesktopWidgetSettingsActivity.EXTRA_INITIAL_KIND, initialKind)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        }
    }

    private fun targetIntent(context: Context, targetId: String): Intent =
        Intent(context, MainActivity::class.java).apply {
            action = MainActivity.ACTION_OPEN_WIDGET_TARGET
            setData(Uri.parse("$SHORTCUT_SCHEME://shortcut/$targetId"))
            putExtra(MainActivity.EXTRA_WIDGET_LAUNCH_REQUEST, requestJson(targetId))
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        }
}
