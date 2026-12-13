package moe.rinn.mychu.sharedui

import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.ui.graphics.Color
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue
import moe.rinn.mychu.sharedui.opensource.OpenSourceUiState
import moe.rinn.mychu.sharedui.theme.EffectivePaletteSnapshot
import moe.rinn.mychu.sharedui.theme.MyChuDarkColorScheme
import moe.rinn.mychu.sharedui.theme.MyChuLightColorScheme
import moe.rinn.mychu.sharedui.theme.ThemeModeSnapshot
import moe.rinn.mychu.sharedui.theme.ThemeSnapshot
import moe.rinn.mychu.sharedui.theme.resolveMyChuColorScheme

class SharedUiBaselineTest {
    @Test
    fun bootstrapConsumesSharedCoreWithoutReverseDependency() {
        assertEquals("mychu-shared", SharedUiBootstrap.coreModuleId())
        assertTrue(SharedUiBootstrap.coreDescribe().startsWith("mychu-shared/"))
        assertTrue(SharedUiBootstrap.describe().startsWith("mychu-shared-ui@"))
    }

    @Test
    fun themeSnapshotResolvesAllModeAndSystemCombinations() {
        assertFalse(ThemeSnapshot(ThemeModeSnapshot.System).resolveDarkTheme(systemDarkTheme = false))
        assertTrue(ThemeSnapshot(ThemeModeSnapshot.System).resolveDarkTheme(systemDarkTheme = true))
        assertFalse(ThemeSnapshot(ThemeModeSnapshot.Light).resolveDarkTheme(systemDarkTheme = false))
        assertFalse(ThemeSnapshot(ThemeModeSnapshot.Light).resolveDarkTheme(systemDarkTheme = true))
        assertTrue(ThemeSnapshot(ThemeModeSnapshot.Dark).resolveDarkTheme(systemDarkTheme = false))
        assertTrue(ThemeSnapshot(ThemeModeSnapshot.Dark).resolveDarkTheme(systemDarkTheme = true))
    }

    @Test
    fun colorSchemeResolutionMatchesBrandPaletteAndPureBlackRules() {
        val light = resolveMyChuColorScheme(
            snapshot = ThemeSnapshot(mode = ThemeModeSnapshot.Light, pureBlackDark = true),
            systemDarkTheme = true,
        )
        assertEquals(Color(0xFF0A5CAD), light.primary)
        assertEquals(MyChuLightColorScheme.surface, light.surface)
        assertNotEquals(Color.Black, light.surface)

        val dark = resolveMyChuColorScheme(
            snapshot = ThemeSnapshot(mode = ThemeModeSnapshot.Dark, pureBlackDark = false),
            systemDarkTheme = false,
        )
        assertEquals(Color(0xFFA9C7F2), dark.primary)
        assertEquals(MyChuDarkColorScheme.surface, dark.surface)

        val pureBlack = resolveMyChuColorScheme(
            snapshot = ThemeSnapshot(mode = ThemeModeSnapshot.Dark, pureBlackDark = true),
            systemDarkTheme = false,
        )
        assertEquals(Color(0xFFA9C7F2), pureBlack.primary)
        assertEquals(Color.Black, pureBlack.surface)
        assertEquals(Color(0xFF181818), pureBlack.surfaceContainer)
    }

    @Test
    fun colorSchemeResolutionHonorsDynamicColorOnlyWhenEnabledAndProvided() {
        val dynamicLight = lightColorScheme(primary = Color(0xFF123456))
        val dynamicDark = darkColorScheme(primary = Color(0xFF654321))

        val disabled = resolveMyChuColorScheme(
            snapshot = ThemeSnapshot(mode = ThemeModeSnapshot.Light, dynamicColorEnabled = false),
            systemDarkTheme = false,
            platformColorScheme = dynamicLight,
        )
        assertEquals(MyChuLightColorScheme.primary, disabled.primary)

        val enabled = resolveMyChuColorScheme(
            snapshot = ThemeSnapshot(mode = ThemeModeSnapshot.Light, dynamicColorEnabled = true),
            systemDarkTheme = false,
            platformColorScheme = dynamicLight,
        )
        assertEquals(Color(0xFF123456), enabled.primary)

        val fallbackWhenNull = resolveMyChuColorScheme(
            snapshot = ThemeSnapshot(mode = ThemeModeSnapshot.Dark, dynamicColorEnabled = true),
            systemDarkTheme = false,
            platformColorScheme = null,
        )
        assertEquals(MyChuDarkColorScheme.primary, fallbackWhenNull.primary)

        val enabledDarkPureBlack = resolveMyChuColorScheme(
            snapshot = ThemeSnapshot(
                mode = ThemeModeSnapshot.Dark,
                dynamicColorEnabled = true,
                pureBlackDark = true,
            ),
            systemDarkTheme = false,
            platformColorScheme = dynamicDark,
        )
        assertEquals(Color(0xFF654321), enabledDarkPureBlack.primary)
        assertEquals(Color.Black, enabledDarkPureBlack.surface)

        val mismatchedLightForDarkMode = resolveMyChuColorScheme(
            snapshot = ThemeSnapshot(mode = ThemeModeSnapshot.Dark, dynamicColorEnabled = true),
            systemDarkTheme = true,
            platformColorScheme = dynamicLight,
        )
        assertEquals(MyChuDarkColorScheme.primary, mismatchedLightForDarkMode.primary)
        assertEquals(MyChuDarkColorScheme.surface, mismatchedLightForDarkMode.surface)
    }

    @Test
    fun effectivePaletteSnapshotTakesPrecedenceAndRoundTrips33Roles() {
        val customRoles = LongArray(EffectivePaletteSnapshot.COLOR_ROLE_COUNT) { index ->
            0xFF100000L + index
        }
        val decoded = EffectivePaletteSnapshot.fromColorArray(isDark = true, colors = customRoles)
        checkNotNull(decoded)
        assertNull(EffectivePaletteSnapshot.fromColorArray(isDark = true, colors = LongArray(32)))

        val snapshot = ThemeSnapshot(
            mode = ThemeModeSnapshot.Light,
            pureBlackDark = false,
            effectivePalette = decoded,
        )
        assertTrue(snapshot.effectiveDarkTheme(systemDarkTheme = false))

        val resolved = resolveMyChuColorScheme(
            snapshot = snapshot,
            systemDarkTheme = false,
            platformColorScheme = MyChuLightColorScheme,
        )
        assertEquals(Color(0xFF100000), resolved.primary)
        assertEquals(Color(0xFF100010), resolved.surface)
        assertEquals(Color(0xFF100018), resolved.surfaceContainer)
        assertEquals(Color(0xFF100020), resolved.scrim)
        assertEquals(customRoles.toList(), decoded.toColorArray().toList())
    }

    @Test
    fun defaultOpenSourceStateHasValidLinksAndUniqueDependencies() {
        val state = OpenSourceUiState.default()
        assertTrue(state.licenseSummary.contains("Mozilla Public License 2.0"))
        assertEquals("https://github.com/RinnMoe/my_chu", state.repositoryUrl)
        assertEquals(2, state.acknowledgements.size)
        assertEquals("bdfairy-fetch", state.highlightedDependency.id)
        assertEquals(17, state.dependencies.size)

        val urls = state.allExternalUrls()
        assertEquals(4, urls.size)
        assertTrue(urls.all { it.startsWith("https://") })

        val names = state.dependencies.map { it.name }
        assertTrue(names.all { it.isNotBlank() })
        assertTrue(names.contains("Compose Multiplatform"))
        assertTrue(names.contains("AndroidX Activity Compose"))
        assertEquals(names.size, names.distinct().size)
        assertTrue(state.dependencies.all { it.purpose.isNotBlank() })
    }
}
