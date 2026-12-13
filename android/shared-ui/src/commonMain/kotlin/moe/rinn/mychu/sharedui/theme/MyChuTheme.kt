package moe.rinn.mychu.sharedui.theme

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance

/**
 * Read-only theme mode snapshot mirrored from Flutter `AppThemeMode`
 * (`lib/services/theme_service.dart`). Flutter remains the sole persistence
 * authority; `:shared-ui` never reads or writes theme preferences.
 */
enum class ThemeModeSnapshot {
    System,
    Light,
    Dark,
}

/**
 * Read-only snapshot of the effective Material 3 `ColorScheme` already resolved
 * by the Flutter host (`Theme.of(context).colorScheme`).
 *
 * Passing the host's resolved palette keeps custom seed colors, dynamic colors
 * (including surface completion), light/dark mode, and OLED pure-black mode
 * strictly consistent with Flutter without maintaining two diverging generators.
 */
data class EffectivePaletteSnapshot(
    val isDark: Boolean,
    val primary: Long,
    val onPrimary: Long,
    val primaryContainer: Long,
    val onPrimaryContainer: Long,
    val secondary: Long,
    val onSecondary: Long,
    val secondaryContainer: Long,
    val onSecondaryContainer: Long,
    val tertiary: Long,
    val onTertiary: Long,
    val tertiaryContainer: Long,
    val onTertiaryContainer: Long,
    val error: Long,
    val onError: Long,
    val errorContainer: Long,
    val onErrorContainer: Long,
    val surface: Long,
    val onSurface: Long,
    val surfaceVariant: Long,
    val onSurfaceVariant: Long,
    val surfaceDim: Long,
    val surfaceBright: Long,
    val surfaceContainerLowest: Long,
    val surfaceContainerLow: Long,
    val surfaceContainer: Long,
    val surfaceContainerHigh: Long,
    val surfaceContainerHighest: Long,
    val outline: Long,
    val outlineVariant: Long,
    val inverseSurface: Long,
    val inverseOnSurface: Long,
    val inversePrimary: Long,
    val scrim: Long,
) {
    /** Reconstructs the Compose Material 3 `ColorScheme` from host ARGB roles. */
    fun toColorScheme(): ColorScheme {
        val p = color(primary)
        val op = color(onPrimary)
        val pc = color(primaryContainer)
        val opc = color(onPrimaryContainer)
        val s = color(secondary)
        val os = color(onSecondary)
        val sc = color(secondaryContainer)
        val osc = color(onSecondaryContainer)
        val t = color(tertiary)
        val ot = color(onTertiary)
        val tc = color(tertiaryContainer)
        val otc = color(onTertiaryContainer)
        val e = color(error)
        val oe = color(onError)
        val ec = color(errorContainer)
        val oec = color(onErrorContainer)
        val sf = color(surface)
        val osf = color(onSurface)
        val sv = color(surfaceVariant)
        val osv = color(onSurfaceVariant)
        val sd = color(surfaceDim)
        val sb = color(surfaceBright)
        val scl = color(surfaceContainerLowest)
        val sclo = color(surfaceContainerLow)
        val sco = color(surfaceContainer)
        val sch = color(surfaceContainerHigh)
        val schi = color(surfaceContainerHighest)
        val out = color(outline)
        val outV = color(outlineVariant)
        val invS = color(inverseSurface)
        val invOs = color(inverseOnSurface)
        val invP = color(inversePrimary)
        val scr = color(scrim)

        return if (isDark) {
            darkColorScheme(
                primary = p,
                onPrimary = op,
                primaryContainer = pc,
                onPrimaryContainer = opc,
                secondary = s,
                onSecondary = os,
                secondaryContainer = sc,
                onSecondaryContainer = osc,
                tertiary = t,
                onTertiary = ot,
                tertiaryContainer = tc,
                onTertiaryContainer = otc,
                error = e,
                onError = oe,
                errorContainer = ec,
                onErrorContainer = oec,
                background = sf,
                onBackground = osf,
                surface = sf,
                onSurface = osf,
                surfaceVariant = sv,
                onSurfaceVariant = osv,
                surfaceTint = Color.Transparent,
                inverseSurface = invS,
                inverseOnSurface = invOs,
                inversePrimary = invP,
                outline = out,
                outlineVariant = outV,
                scrim = scr,
                surfaceBright = sb,
                surfaceDim = sd,
                surfaceContainerLowest = scl,
                surfaceContainerLow = sclo,
                surfaceContainer = sco,
                surfaceContainerHigh = sch,
                surfaceContainerHighest = schi,
            )
        } else {
            lightColorScheme(
                primary = p,
                onPrimary = op,
                primaryContainer = pc,
                onPrimaryContainer = opc,
                secondary = s,
                onSecondary = os,
                secondaryContainer = sc,
                onSecondaryContainer = osc,
                tertiary = t,
                onTertiary = ot,
                tertiaryContainer = tc,
                onTertiaryContainer = otc,
                error = e,
                onError = oe,
                errorContainer = ec,
                onErrorContainer = oec,
                background = sf,
                onBackground = osf,
                surface = sf,
                onSurface = osf,
                surfaceVariant = sv,
                onSurfaceVariant = osv,
                surfaceTint = Color.Transparent,
                inverseSurface = invS,
                inverseOnSurface = invOs,
                inversePrimary = invP,
                outline = out,
                outlineVariant = outV,
                scrim = scr,
                surfaceBright = sb,
                surfaceDim = sd,
                surfaceContainerLowest = scl,
                surfaceContainerLow = sclo,
                surfaceContainer = sco,
                surfaceContainerHigh = sch,
                surfaceContainerHighest = schi,
            )
        }
    }

    /** Packs the 33 color roles in fixed canonical order for platform transport. */
    fun toColorArray(): LongArray = longArrayOf(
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

    companion object {
        const val COLOR_ROLE_COUNT: Int = 33

        /** Decodes a canonical 33-element array; returns `null` if size mismatches. */
        fun fromColorArray(isDark: Boolean, colors: LongArray): EffectivePaletteSnapshot? {
            if (colors.size != COLOR_ROLE_COUNT) return null
            return EffectivePaletteSnapshot(
                isDark = isDark,
                primary = colors[0],
                onPrimary = colors[1],
                primaryContainer = colors[2],
                onPrimaryContainer = colors[3],
                secondary = colors[4],
                onSecondary = colors[5],
                secondaryContainer = colors[6],
                onSecondaryContainer = colors[7],
                tertiary = colors[8],
                onTertiary = colors[9],
                tertiaryContainer = colors[10],
                onTertiaryContainer = colors[11],
                error = colors[12],
                onError = colors[13],
                errorContainer = colors[14],
                onErrorContainer = colors[15],
                surface = colors[16],
                onSurface = colors[17],
                surfaceVariant = colors[18],
                onSurfaceVariant = colors[19],
                surfaceDim = colors[20],
                surfaceBright = colors[21],
                surfaceContainerLowest = colors[22],
                surfaceContainerLow = colors[23],
                surfaceContainer = colors[24],
                surfaceContainerHigh = colors[25],
                surfaceContainerHighest = colors[26],
                outline = colors[27],
                outlineVariant = colors[28],
                inverseSurface = colors[29],
                inverseOnSurface = colors[30],
                inversePrimary = colors[31],
                scrim = colors[32],
            )
        }

        private fun color(argb: Long): Color = Color((argb and 0xFFFFFFFFL).toInt())
    }
}

/**
 * Finite, read-only theme snapshot supplied by the host when rendering shared
 * Compose UI screens.
 */
data class ThemeSnapshot(
    val mode: ThemeModeSnapshot = ThemeModeSnapshot.System,
    val pureBlackDark: Boolean = false,
    val dynamicColorEnabled: Boolean = false,
    val seedColorArgb: Long? = null,
    val effectivePalette: EffectivePaletteSnapshot? = null,
) {
    /** Resolves effective dark-mode state from this snapshot and the host OS. */
    fun resolveDarkTheme(systemDarkTheme: Boolean): Boolean =
        when (mode) {
            ThemeModeSnapshot.System -> systemDarkTheme
            ThemeModeSnapshot.Light -> false
            ThemeModeSnapshot.Dark -> true
        }

    /** Resolves effective dark-mode state, preferring [effectivePalette] when supplied. */
    fun effectiveDarkTheme(systemDarkTheme: Boolean): Boolean =
        effectivePalette?.isDark ?: resolveDarkTheme(systemDarkTheme)
}

private val BrandSeed = Color(0xFF0A5CAD)
private val BrandLight = Color(0xFFE5EEFF)
private val BrandDarkPrimary = Color(0xFFA9C7F2)
private val BrandNavy = Color(0xFF001E3B)

/** Light brand `ColorScheme` aligned with `lib/theme/app_palette.dart`. */
val MyChuLightColorScheme: ColorScheme = lightColorScheme(
    primary = BrandSeed,
    onPrimary = Color.White,
    primaryContainer = BrandLight,
    onPrimaryContainer = BrandNavy,
    secondary = Color(0xFF555F71),
    onSecondary = Color.White,
    secondaryContainer = Color(0xFFD9E3F8),
    onSecondaryContainer = Color(0xFF121C2B),
    tertiary = Color(0xFF6E5675),
    onTertiary = Color.White,
    tertiaryContainer = Color(0xFFF8D8FE),
    onTertiaryContainer = Color(0xFF28132F),
    error = Color(0xFFBA1A1A),
    onError = Color.White,
    errorContainer = Color(0xFFFFDAD6),
    onErrorContainer = Color(0xFF410002),
    background = Color(0xFFF7F6FA),
    onBackground = Color(0xFF1A1C1E),
    surface = Color(0xFFF7F6FA),
    onSurface = Color(0xFF1A1C1E),
    surfaceVariant = Color(0xFFE0E2EC),
    onSurfaceVariant = Color(0xFF43474E),
    surfaceTint = Color.Transparent,
    inverseSurface = Color(0xFF2F3033),
    inverseOnSurface = Color(0xFFF1F0F4),
    inversePrimary = BrandDarkPrimary,
    outline = Color(0xFF74777F),
    outlineVariant = Color(0xFFC4C6CF),
    scrim = Color.Black,
    surfaceBright = Color(0xFFFFFFFF),
    surfaceDim = Color(0xFFDAD9DD),
    surfaceContainerLowest = Color(0xFFFFFFFF),
    surfaceContainerLow = Color(0xFFF4F3F7),
    surfaceContainer = Color(0xFFEEEDF1),
    surfaceContainerHigh = Color(0xFFE9E7EB),
    surfaceContainerHighest = Color(0xFFE3E2E6),
)

/** Dark brand `ColorScheme` aligned with `lib/theme/app_palette.dart`. */
val MyChuDarkColorScheme: ColorScheme = darkColorScheme(
    primary = BrandDarkPrimary,
    onPrimary = Color(0xFF00315F),
    primaryContainer = BrandSeed,
    onPrimaryContainer = BrandLight,
    secondary = Color(0xFFBDC7DC),
    onSecondary = Color(0xFF273141),
    secondaryContainer = Color(0xFF3D4758),
    onSecondaryContainer = Color(0xFFD9E3F8),
    tertiary = Color(0xFFDBBCE1),
    onTertiary = Color(0xFF3E2845),
    tertiaryContainer = Color(0xFF563E5D),
    onTertiaryContainer = Color(0xFFF8D8FE),
    error = Color(0xFFFFB4AB),
    onError = Color(0xFF690005),
    errorContainer = Color(0xFF93000A),
    onErrorContainer = Color(0xFFFFDAD6),
    background = Color(0xFF181A1C),
    onBackground = Color(0xFFE3E2E6),
    surface = Color(0xFF181A1C),
    onSurface = Color(0xFFE3E2E6),
    surfaceVariant = Color(0xFF43474E),
    onSurfaceVariant = Color(0xFFC4C6CF),
    surfaceTint = Color.Transparent,
    inverseSurface = Color(0xFFE3E2E6),
    inverseOnSurface = Color(0xFF2F3033),
    inversePrimary = BrandSeed,
    outline = Color(0xFF8E9199),
    outlineVariant = Color(0xFF43474E),
    scrim = Color.Black,
    surfaceBright = Color(0xFF38393C),
    surfaceDim = Color(0xFF121316),
    surfaceContainerLowest = Color(0xFF0D0E11),
    surfaceContainerLow = Color(0xFF1E2023),
    surfaceContainer = Color(0xFF27282B),
    surfaceContainerHigh = Color(0xFF2F3033),
    surfaceContainerHighest = Color(0xFF38393C),
)

/** Applies pure-black OLED surface overrides onto a dark `ColorScheme`. */
fun applyPureBlackDarkSurfaces(scheme: ColorScheme): ColorScheme = scheme.copy(
    background = Color.Black,
    surface = Color.Black,
    surfaceDim = Color.Black,
    surfaceBright = Color(0xFF242424),
    surfaceContainerLowest = Color.Black,
    surfaceContainerLow = Color(0xFF121212),
    surfaceContainer = Color(0xFF181818),
    surfaceContainerHigh = Color(0xFF222222),
    surfaceContainerHighest = Color(0xFF2C2C2C),
    surfaceTint = Color.Transparent,
)

private fun isColorSchemeBrightnessMatching(scheme: ColorScheme, expectDark: Boolean): Boolean {
    val surfaceIsDark = scheme.surface.luminance() < 0.5f
    return surfaceIsDark == expectDark
}

/**
 * Resolves the effective Material 3 `ColorScheme` for [snapshot].
 *
 * When [ThemeSnapshot.effectivePalette] is provided by the Flutter host, it is
 * returned directly so custom seed colors, dynamic colors, and OLED pure-black
 * remain identical to Flutter. Otherwise falls back to [platformColorScheme]
 * (only when [ThemeSnapshot.dynamicColorEnabled] is true and its surface
 * luminance matches the resolved dark/light mode) or the MyCHU brand palette.
 */
fun resolveMyChuColorScheme(
    snapshot: ThemeSnapshot,
    systemDarkTheme: Boolean,
    platformColorScheme: ColorScheme? = null,
): ColorScheme {
    snapshot.effectivePalette?.let { return it.toColorScheme() }

    val isDark = snapshot.resolveDarkTheme(systemDarkTheme)
    val base = if (
        snapshot.dynamicColorEnabled &&
        platformColorScheme != null &&
        isColorSchemeBrightnessMatching(platformColorScheme, isDark)
    ) {
        platformColorScheme
    } else if (isDark) {
        MyChuDarkColorScheme
    } else {
        MyChuLightColorScheme
    }
    return if (isDark && snapshot.pureBlackDark) {
        applyPureBlackDarkSurfaces(base)
    } else {
        base
    }
}

/** Minimal official Material 3 theme wrapper for `:shared-ui` screens. */
@Composable
fun MyChuTheme(
    snapshot: ThemeSnapshot = ThemeSnapshot(),
    systemDarkTheme: Boolean = isSystemInDarkTheme(),
    platformColorScheme: ColorScheme? = null,
    content: @Composable () -> Unit,
) {
    MaterialTheme(
        colorScheme = resolveMyChuColorScheme(
            snapshot = snapshot,
            systemDarkTheme = systemDarkTheme,
            platformColorScheme = platformColorScheme,
        ),
        content = content,
    )
}
