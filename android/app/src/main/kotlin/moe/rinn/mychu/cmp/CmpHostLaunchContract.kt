package moe.rinn.mychu.cmp

import android.content.Intent
import android.os.Bundle
import moe.rinn.mychu.sharedui.theme.EffectivePaletteSnapshot
import moe.rinn.mychu.sharedui.theme.ThemeModeSnapshot
import moe.rinn.mychu.sharedui.theme.ThemeSnapshot
import moe.rinn.mychu.typed.CmpOpenRouteRequestDto
import moe.rinn.mychu.typed.CmpRouteId
import moe.rinn.mychu.typed.CmpRouteOutcome
import moe.rinn.mychu.typed.CmpThemeSnapshotDto

/**
 * Pure launch and result payload contract between [CmpNavigationTypedAdapter]
 * and [CmpHostActivity].
 *
 * Uses primitive fields so launch validation and result decoding are testable on
 * the JVM without requiring Android Robolectric shadows.
 */
internal object CmpHostLaunchContract {
    const val EXTRA_PROCESS_INSTANCE_ID = "mychu.cmp.process_instance_id"
    const val EXTRA_SESSION_TOKEN = "mychu.cmp.session_token"
    const val EXTRA_REQUEST_ID = "mychu.cmp.request_id"
    const val EXTRA_ROUTE_ID = "mychu.cmp.route_id"
    const val EXTRA_THEME_IS_DARK = "mychu.cmp.theme_is_dark"
    const val EXTRA_THEME_PURE_BLACK = "mychu.cmp.theme_pure_black"
    const val EXTRA_THEME_COLORS = "mychu.cmp.theme_colors"
    const val EXTRA_OUTCOME = "mychu.cmp.outcome"
    const val EXTRA_URL = "mychu.cmp.url"

    data class LaunchPayload(
        val processInstanceId: String,
        val sessionToken: Long,
        val requestId: Long,
        val route: CmpRouteId,
        val isDark: Boolean,
        val pureBlackDark: Boolean,
        val colors: LongArray,
        val activityRequestCode: Int = CmpNavigationCoordinator.REQUEST_CODE_BASE,
    ) {
        fun toThemeSnapshot(): ThemeSnapshot {
            val palette = EffectivePaletteSnapshot.fromColorArray(isDark = isDark, colors = colors)
            return ThemeSnapshot(
                mode = if (isDark) ThemeModeSnapshot.Dark else ThemeModeSnapshot.Light,
                pureBlackDark = pureBlackDark,
                effectivePalette = palette,
            )
        }
    }

    sealed interface DecodeLaunchResult {
        data class Valid(val payload: LaunchPayload) : DecodeLaunchResult
        data class Invalid(val reason: String) : DecodeLaunchResult
    }

    data class DecodedResult(
        val hasIdentityExtras: Boolean,
        val processInstanceId: String?,
        val sessionToken: Long,
        val requestId: Long,
        val outcome: CmpRouteOutcome,
        val url: String?,
    )

    data class ResultIdentity(
        val processInstanceId: String?,
        val sessionToken: Long,
    )

    data class RawLaunchIdentity(
        val processInstanceId: String?,
        val sessionToken: Long,
        val requestId: Long,
    )

    fun extractRawLaunchIdentity(
        intent: Intent?,
        bundle: Bundle? = null,
    ): RawLaunchIdentity? {
        val processId = bundle?.getString(EXTRA_PROCESS_INSTANCE_ID)
            ?: intent?.getStringExtra(EXTRA_PROCESS_INSTANCE_ID)
        val sessionToken = if (bundle?.containsKey(EXTRA_SESSION_TOKEN) == true) {
            bundle.getLong(EXTRA_SESSION_TOKEN, -1L)
        } else {
            intent?.getLongExtra(EXTRA_SESSION_TOKEN, -1L) ?: -1L
        }
        val requestId = if (bundle?.containsKey(EXTRA_REQUEST_ID) == true) {
            bundle.getLong(EXTRA_REQUEST_ID, -1L)
        } else {
            intent?.getLongExtra(EXTRA_REQUEST_ID, -1L) ?: -1L
        }
        if (processId == null && sessionToken <= 0L && requestId <= 0L) {
            return null
        }
        return RawLaunchIdentity(
            processInstanceId = processId,
            sessionToken = sessionToken,
            requestId = requestId,
        )
    }

    fun encodeLaunch(
        request: CmpOpenRouteRequestDto,
        processInstanceId: String,
        sessionToken: Long,
        activityRequestCode: Int = CmpNavigationCoordinator.REQUEST_CODE_BASE,
    ): LaunchPayload {
        val theme = request.theme
        return LaunchPayload(
            processInstanceId = processInstanceId,
            sessionToken = sessionToken,
            requestId = request.requestId,
            route = request.route,
            isDark = theme.isDark,
            pureBlackDark = theme.pureBlackDark,
            colors = theme.toColorArray(),
            activityRequestCode = activityRequestCode,
        )
    }

    fun writeToIntent(intent: Intent, payload: LaunchPayload): Intent = intent.apply {
        putExtra(EXTRA_PROCESS_INSTANCE_ID, payload.processInstanceId)
        putExtra(EXTRA_SESSION_TOKEN, payload.sessionToken)
        putExtra(EXTRA_REQUEST_ID, payload.requestId)
        putExtra(EXTRA_ROUTE_ID, payload.route.raw)
        putExtra(EXTRA_THEME_IS_DARK, payload.isDark)
        putExtra(EXTRA_THEME_PURE_BLACK, payload.pureBlackDark)
        putExtra(EXTRA_THEME_COLORS, payload.colors)
    }

    fun writeToBundle(bundle: Bundle, payload: LaunchPayload) {
        bundle.putString(EXTRA_PROCESS_INSTANCE_ID, payload.processInstanceId)
        bundle.putLong(EXTRA_SESSION_TOKEN, payload.sessionToken)
        bundle.putLong(EXTRA_REQUEST_ID, payload.requestId)
        bundle.putInt(EXTRA_ROUTE_ID, payload.route.raw)
        bundle.putBoolean(EXTRA_THEME_IS_DARK, payload.isDark)
        bundle.putBoolean(EXTRA_THEME_PURE_BLACK, payload.pureBlackDark)
        bundle.putLongArray(EXTRA_THEME_COLORS, payload.colors)
    }

    fun decodeFromIntent(
        intent: Intent?,
        expectedProcessInstanceId: String,
    ): DecodeLaunchResult {
        if (intent == null) return DecodeLaunchResult.Invalid("missing_intent")
        return decodeLaunchFields(
            processInstanceId = intent.getStringExtra(EXTRA_PROCESS_INSTANCE_ID),
            sessionToken = intent.getLongExtra(EXTRA_SESSION_TOKEN, -1L),
            requestId = intent.getLongExtra(EXTRA_REQUEST_ID, -1L),
            routeRaw = intent.getIntExtra(EXTRA_ROUTE_ID, -1),
            isDark = intent.getBooleanExtra(EXTRA_THEME_IS_DARK, false),
            pureBlackDark = intent.getBooleanExtra(EXTRA_THEME_PURE_BLACK, false),
            colors = intent.getLongArrayExtra(EXTRA_THEME_COLORS),
            expectedProcessInstanceId = expectedProcessInstanceId,
        )
    }

    fun decodeFromBundle(
        bundle: Bundle?,
        expectedProcessInstanceId: String,
    ): DecodeLaunchResult {
        if (bundle == null) return DecodeLaunchResult.Invalid("missing_bundle")
        return decodeLaunchFields(
            processInstanceId = bundle.getString(EXTRA_PROCESS_INSTANCE_ID),
            sessionToken = bundle.getLong(EXTRA_SESSION_TOKEN, -1L),
            requestId = bundle.getLong(EXTRA_REQUEST_ID, -1L),
            routeRaw = bundle.getInt(EXTRA_ROUTE_ID, -1),
            isDark = bundle.getBoolean(EXTRA_THEME_IS_DARK, false),
            pureBlackDark = bundle.getBoolean(EXTRA_THEME_PURE_BLACK, false),
            colors = bundle.getLongArray(EXTRA_THEME_COLORS),
            expectedProcessInstanceId = expectedProcessInstanceId,
        )
    }

    fun decodeLaunchFields(
        processInstanceId: String?,
        sessionToken: Long,
        requestId: Long,
        routeRaw: Int,
        isDark: Boolean,
        pureBlackDark: Boolean,
        colors: LongArray?,
        expectedProcessInstanceId: String,
    ): DecodeLaunchResult {
        if (processInstanceId.isNullOrBlank() || processInstanceId != expectedProcessInstanceId) {
            return DecodeLaunchResult.Invalid("stale_process")
        }
        if (sessionToken <= 0L) {
            return DecodeLaunchResult.Invalid("invalid_session_token")
        }
        if (requestId <= 0L) {
            return DecodeLaunchResult.Invalid("invalid_request_id")
        }
        val route = CmpRouteId.ofRaw(routeRaw)
            ?: return DecodeLaunchResult.Invalid("unknown_route")
        if (colors == null || colors.size != EffectivePaletteSnapshot.COLOR_ROLE_COUNT) {
            return DecodeLaunchResult.Invalid("invalid_theme_palette")
        }
        return DecodeLaunchResult.Valid(
            LaunchPayload(
                processInstanceId = processInstanceId,
                sessionToken = sessionToken,
                requestId = requestId,
                route = route,
                isDark = isDark,
                pureBlackDark = pureBlackDark,
                colors = colors.copyOf(),
            ),
        )
    }

    fun writeResultToIntent(
        intent: Intent,
        processInstanceId: String,
        sessionToken: Long,
        requestId: Long,
        outcome: CmpRouteOutcome,
        url: String? = null,
    ): Intent = intent.apply {
        putExtra(EXTRA_PROCESS_INSTANCE_ID, processInstanceId)
        putExtra(EXTRA_SESSION_TOKEN, sessionToken)
        putExtra(EXTRA_REQUEST_ID, requestId)
        putExtra(EXTRA_OUTCOME, outcome.raw)
        val sanitizedUrl = sanitizeExternalUrl(url)
        if (sanitizedUrl != null) {
            putExtra(EXTRA_URL, sanitizedUrl)
        }
    }

    fun extractResultIdentity(intent: Intent?): ResultIdentity = ResultIdentity(
        processInstanceId = intent?.getStringExtra(EXTRA_PROCESS_INSTANCE_ID),
        sessionToken = intent?.getLongExtra(EXTRA_SESSION_TOKEN, -1L) ?: -1L,
    )

    fun decodeResultFromIntent(
        intent: Intent?,
        fallbackCancelled: Boolean,
    ): DecodedResult {
        if (intent == null) {
            return DecodedResult(
                hasIdentityExtras = false,
                processInstanceId = null,
                sessionToken = -1L,
                requestId = -1L,
                outcome = CmpRouteOutcome.DISMISSED,
                url = null,
            )
        }
        val hasIdentityExtras = intent.hasExtra(EXTRA_PROCESS_INSTANCE_ID) ||
            intent.hasExtra(EXTRA_SESSION_TOKEN) ||
            intent.hasExtra(EXTRA_REQUEST_ID)
        return decodeResultFields(
            hasIdentityExtras = hasIdentityExtras,
            processInstanceId = intent.getStringExtra(EXTRA_PROCESS_INSTANCE_ID),
            sessionToken = intent.getLongExtra(EXTRA_SESSION_TOKEN, -1L),
            requestId = intent.getLongExtra(EXTRA_REQUEST_ID, -1L),
            outcomeRaw = intent.getIntExtra(
                EXTRA_OUTCOME,
                if (fallbackCancelled) CmpRouteOutcome.DISMISSED.raw else -1,
            ),
            url = intent.getStringExtra(EXTRA_URL),
        )
    }

    fun decodeResultFields(
        hasIdentityExtras: Boolean,
        processInstanceId: String?,
        sessionToken: Long,
        requestId: Long,
        outcomeRaw: Int,
        url: String?,
    ): DecodedResult {
        val rawOutcome = CmpRouteOutcome.ofRaw(outcomeRaw) ?: CmpRouteOutcome.DISMISSED
        val sanitizedUrl = if (rawOutcome == CmpRouteOutcome.OPEN_EXTERNAL_URL) {
            sanitizeExternalUrl(url)
        } else {
            null
        }
        val effectiveOutcome = if (rawOutcome == CmpRouteOutcome.OPEN_EXTERNAL_URL && sanitizedUrl == null) {
            CmpRouteOutcome.DISMISSED
        } else {
            rawOutcome
        }
        return DecodedResult(
            hasIdentityExtras = hasIdentityExtras,
            processInstanceId = processInstanceId,
            sessionToken = sessionToken,
            requestId = requestId,
            outcome = effectiveOutcome,
            url = sanitizedUrl,
        )
    }

    fun sanitizeExternalUrl(url: String?): String? {
        val trimmed = url?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        return trimmed.takeIf { it.startsWith("https://", ignoreCase = true) }
    }

    private fun CmpThemeSnapshotDto.toColorArray(): LongArray = longArrayOf(
        primary,
        onPrimary,
        primaryContainer,
        onPrimaryContainer,
        secondary,
        onSecondary,
        secondaryContainer,
        onSecondaryContainer,
        tertiary,
        onTertiary,
        tertiaryContainer,
        onTertiaryContainer,
        error,
        onError,
        errorContainer,
        onErrorContainer,
        surface,
        onSurface,
        surfaceVariant,
        onSurfaceVariant,
        surfaceDim,
        surfaceBright,
        surfaceContainerLowest,
        surfaceContainerLow,
        surfaceContainer,
        surfaceContainerHigh,
        surfaceContainerHighest,
        outline,
        outlineVariant,
        inverseSurface,
        inverseOnSurface,
        inversePrimary,
        scrim,
    )
}
