package moe.rinn.mychu.desktopwidgets

import android.content.Context
import android.util.AtomicFile
import java.io.File
import java.io.FileOutputStream
import java.nio.charset.StandardCharsets
import java.time.Instant
import moe.rinn.mychu.NativeErrorLog

internal class WidgetSnapshotStore(context: Context) {
    private val snapshotFile = File(context.filesDir, SNAPSHOT_FILE_NAME)
    private val atomicFile = AtomicFile(snapshotFile)

    fun writeSnapshot(source: String) {
        if (source.toByteArray(StandardCharsets.UTF_8).size > MAX_SNAPSHOT_BYTES) {
            throw IllegalArgumentException("Desktop widget snapshot is too large")
        }
        TodayScheduleSnapshotParser.parseForNow(source)

        var stream: FileOutputStream? = null
        try {
            stream = atomicFile.startWrite()
            stream.write(source.toByteArray(StandardCharsets.UTF_8))
            atomicFile.finishWrite(stream)
        } catch (error: Exception) {
            NativeErrorLog.record(error, "WidgetSnapshotStore")
            if (stream != null) atomicFile.failWrite(stream)
            throw error
        }
    }

    fun readRawSnapshot(): String? {
        if (!snapshotFile.exists() || snapshotFile.length() > MAX_SNAPSHOT_BYTES) {
            return null
        }
        return try {
            atomicFile.openRead().bufferedReader(StandardCharsets.UTF_8).use { it.readText() }
        } catch (diagnosticError: Exception) {
            NativeErrorLog.record(diagnosticError, "WidgetSnapshotStore")
            null
        }
    }

    fun readToday(now: Instant = Instant.now()): TodayScheduleWidgetData =
        parseToday(readRawSnapshot(), now)

    fun readUpcoming(now: Instant = Instant.now()): UpcomingScheduleWidgetData =
        parseUpcoming(readRawSnapshot(), now)

    fun readWeek(now: Instant = Instant.now()): WeekScheduleWidgetData =
        parseWeek(readRawSnapshot(), now)

    companion object {
        private const val SNAPSHOT_FILE_NAME = "desktop_widget_snapshot_v1.json"
        private const val MAX_SNAPSHOT_BYTES = 2 * 1024 * 1024

        fun parseToday(raw: String?, now: Instant = Instant.now()): TodayScheduleWidgetData {
            val today = TodayScheduleSnapshotParser.businessDate(now)
            if (raw.isNullOrBlank()) {
                return TodayScheduleWidgetData(today, TodayScheduleStatus.UNAVAILABLE)
            }
            return try {
                TodayScheduleSnapshotParser.parseForNow(raw, now)
            } catch (diagnosticError: Exception) {
                NativeErrorLog.record(diagnosticError, "WidgetSnapshotStore")
                TodayScheduleWidgetData(today, TodayScheduleStatus.UNAVAILABLE)
            }
        }

        fun parseUpcoming(raw: String?, now: Instant = Instant.now()): UpcomingScheduleWidgetData {
            val today = TodayScheduleSnapshotParser.businessDate(now)
            if (raw.isNullOrBlank()) {
                return UpcomingScheduleWidgetData(
                    businessDate = today,
                    tomorrowDate = today.plusDays(1),
                    todayStatus = TodayScheduleStatus.UNAVAILABLE,
                    tomorrowStatus = TodayScheduleStatus.UNAVAILABLE,
                )
            }
            return try {
                TodayScheduleSnapshotParser.parseUpcoming(raw, now)
            } catch (diagnosticError: Exception) {
                NativeErrorLog.record(diagnosticError, "WidgetSnapshotStore")
                UpcomingScheduleWidgetData(
                    businessDate = today,
                    tomorrowDate = today.plusDays(1),
                    todayStatus = TodayScheduleStatus.UNAVAILABLE,
                    tomorrowStatus = TodayScheduleStatus.UNAVAILABLE,
                )
            }
        }

        fun parseWeek(raw: String?, now: Instant = Instant.now()): WeekScheduleWidgetData {
            if (raw.isNullOrBlank()) {
                return WeekScheduleSnapshotParser.unavailable(now)
            }
            return try {
                WeekScheduleSnapshotParser.parse(raw, now)
            } catch (diagnosticError: Exception) {
                NativeErrorLog.record(diagnosticError, "WidgetSnapshotStore")
                WeekScheduleSnapshotParser.unavailable(now)
            }
        }
    }
}
