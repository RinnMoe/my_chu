package moe.rinn.mychu

import moe.rinn.mychu.typed.TemporalChangeKind
import moe.rinn.mychu.typed.isTypedBridgeEnabled
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Build-type gating and temporal action mapping (RIN-26 / M1.2).
 *
 * The gate is checked on the explicit build type rather than `BuildConfig.DEBUG`
 * because Flutter's Gradle plugin initialises the `profile` build type from the
 * `debug` build type, so `BuildConfig.DEBUG` is also true for Profile.
 */
class TypedBridgeGateTest {
    @Test
    fun onlyTheDebugBuildTypeEnablesTheTypedHandlers() {
        assertTrue(isTypedBridgeEnabled("debug"))
        assertFalse(isTypedBridgeEnabled("profile"))
        assertFalse(isTypedBridgeEnabled("release"))
        assertFalse(isTypedBridgeEnabled(""))
    }

    @Test
    fun broadcastActionsMapToTheClosedEnum() {
        assertEquals(
            TemporalChangeKind.DATE_CHANGED,
            TemporalChangeDispatcher.kindFor(android.content.Intent.ACTION_DATE_CHANGED),
        )
        assertEquals(
            TemporalChangeKind.TIME_CHANGED,
            TemporalChangeDispatcher.kindFor(android.content.Intent.ACTION_TIME_CHANGED),
        )
        assertEquals(
            TemporalChangeKind.TIMEZONE_CHANGED,
            TemporalChangeDispatcher.kindFor(android.content.Intent.ACTION_TIMEZONE_CHANGED),
        )
        assertNull(TemporalChangeDispatcher.kindFor(null))
        assertNull(TemporalChangeDispatcher.kindFor("android.intent.action.SCREEN_ON"))
        assertNull(
            TemporalChangeDispatcher.kindFor(
                "android.app.action.SCHEDULE_EXACT_ALARM_PERMISSION_STATE_CHANGED",
            ),
        )
    }

    @Test
    fun legacyPayloadsAreUnchangedFromBeforeRin26() {
        // The pre-RIN-26 channel forwarded `intent.action` verbatim, so the typed
        // enum must map back to exactly those strings.
        assertEquals(
            android.content.Intent.ACTION_DATE_CHANGED,
            TemporalChangeDispatcher.legacyActionFor(TemporalChangeKind.DATE_CHANGED),
        )
        assertEquals(
            android.content.Intent.ACTION_TIME_CHANGED,
            TemporalChangeDispatcher.legacyActionFor(TemporalChangeKind.TIME_CHANGED),
        )
        assertEquals(
            android.content.Intent.ACTION_TIMEZONE_CHANGED,
            TemporalChangeDispatcher.legacyActionFor(TemporalChangeKind.TIMEZONE_CHANGED),
        )
    }
}
