package moe.rinn.mychu.desktopwidgets

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import androidx.glance.appwidget.updateAll
import java.time.Instant
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import moe.rinn.mychu.NativeErrorLog

internal data class DesktopWidgetRefreshPulse(
    val version: Long,
    val now: Instant,
    val raw: String?,
)

/** Pushes live snapshot updates into active Glance composition sessions. */
internal object DesktopWidgetSnapshotBus {
    private val _state = MutableStateFlow(DesktopWidgetRefreshPulse(0L, Instant.EPOCH, null))
    val state: StateFlow<DesktopWidgetRefreshPulse> = _state.asStateFlow()

    fun publish(now: Instant, raw: String?) {
        _state.update { DesktopWidgetRefreshPulse(it.version + 1L, now, raw) }
    }
}

internal object DesktopWidgetRefresher {
    private val refreshMutex = Mutex()

    suspend fun refreshAll(context: Context, now: Instant = Instant.now()) {
        refreshMutex.withLock {
            val appContext = context.applicationContext
            val raw = WidgetSnapshotStore(appContext).readRawSnapshot()
            DesktopWidgetSnapshotBus.publish(now, raw)
            try {
                TodayScheduleWidget().updateAll(appContext)
            } finally {
                try {
                    UpcomingScheduleWidget().updateAll(appContext)
                } finally {
                    try {
                        WeekScheduleWidget().updateAll(appContext)
                    } finally {
                        DesktopWidgetScheduler.schedule(appContext, now)
                    }
                }
            }
        }
    }
}

/** Runs Glance refresh requests inside the process that owns widget sessions. */
internal class DesktopWidgetRefreshReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action !in setOf(
                ACTION_REFRESH,
                Intent.ACTION_BOOT_COMPLETED,
                Intent.ACTION_TIME_CHANGED,
                Intent.ACTION_TIMEZONE_CHANGED,
                Intent.ACTION_DATE_CHANGED,
            )
        ) {
            return
        }

        val pendingResult = goAsync()
        CoroutineScope(SupervisorJob() + Dispatchers.IO).launch {
            try {
                DesktopWidgetRefresher.refreshAll(context.applicationContext)
            } catch (diagnosticError: Exception) {
                NativeErrorLog.record(diagnosticError, "DesktopWidgetRefreshReceiver")
            } finally {
                pendingResult.finish()
            }
        }
    }

    companion object {
        const val ACTION_REFRESH = "moe.rinn.mychu.action.REFRESH_DESKTOP_WIDGETS"
    }
}
