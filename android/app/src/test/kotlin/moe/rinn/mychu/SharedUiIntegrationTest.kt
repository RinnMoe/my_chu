package moe.rinn.mychu

import androidx.compose.ui.graphics.Color
import moe.rinn.mychu.cmp.CmpHostActivity
import moe.rinn.mychu.shared.SharedBootstrap
import moe.rinn.mychu.sharedui.SharedUiBootstrap
import moe.rinn.mychu.sharedui.opensource.OpenSourceUiState
import moe.rinn.mychu.sharedui.theme.ThemeModeSnapshot
import moe.rinn.mychu.sharedui.theme.ThemeSnapshot
import moe.rinn.mychu.sharedui.theme.resolveMyChuColorScheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * RIN-29 / T1 acceptance: `:app` resolves `:shared-ui` and its transitive
 * `:shared` dependency on both the compile and runtime classpaths.
 */
class SharedUiIntegrationTest {
    @Test
    fun appResolvesSharedUiAndSharedModules() {
        assertEquals("mychu-shared-ui", SharedUiBootstrap.MODULE_ID)
        assertEquals(SharedBootstrap.MODULE_ID, SharedUiBootstrap.coreModuleId())
        assertEquals("mychu-shared-ui@Android", SharedUiBootstrap.describe())
    }

    @Test
    fun appReadsSharedUiStateAndThemeResolution() {
        val state = OpenSourceUiState.default()
        assertEquals(17, state.dependencies.size)
        assertTrue(state.dependencies.any { it.name == "Compose Multiplatform" })
        assertTrue(state.dependencies.any { it.name == "AndroidX Activity Compose" })

        val pureBlackScheme = resolveMyChuColorScheme(
            snapshot = ThemeSnapshot(
                mode = ThemeModeSnapshot.Dark,
                pureBlackDark = true,
            ),
            systemDarkTheme = false,
        )
        assertEquals(Color.Black, pureBlackScheme.surface)
        assertEquals(Color(0xFFA9C7F2), pureBlackScheme.primary)
    }

    @Test
    fun adaptiveGlassRuntimeMatchesIndependentBuildAndRuntimeExpectations() {
        val expectedPilot = requireNotNull(System.getProperty("mychu.expected.adaptiveGlassPilot")) {
            "Gradle Test task must pass -Dmychu.expected.adaptiveGlassPilot=true|false"
        }.toBooleanStrict()
        val expectedRuntime = requireNotNull(System.getProperty("mychu.expected.adaptiveGlassRuntime")) {
            "Gradle Test task must pass -Dmychu.expected.adaptiveGlassRuntime=true|false"
        }.toBooleanStrict()
        val expectedProduction = requireNotNull(System.getProperty("mychu.expected.adaptiveGlassProduction")) {
            "Gradle Test task must pass -Dmychu.expected.adaptiveGlassProduction=true|false"
        }.toBooleanStrict()

        assertEquals(expectedRuntime, BuildConfig.MYCHU_CMP_ADAPTIVE_GLASS)
        assertEquals(expectedProduction, BuildConfig.MYCHU_CMP_ADAPTIVE_GLASS_PRODUCTION)

        val glassClassPresent = runCatching {
            Class.forName("moe.rinn.adaptiveglass.GlassHost")
        }.isSuccess
        assertEquals(expectedPilot, glassClassPresent)

        assertTrue(CmpHostActivity.isAdaptiveGlassPilotEnabled(buildType = "debug", flagEnabled = true))
        assertFalse(CmpHostActivity.isAdaptiveGlassPilotEnabled(buildType = "debug", flagEnabled = false))
        assertFalse(CmpHostActivity.isAdaptiveGlassPilotEnabled(buildType = "profile", flagEnabled = true))
        assertFalse(CmpHostActivity.isAdaptiveGlassPilotEnabled(buildType = "release", flagEnabled = true))
        assertFalse(CmpHostActivity.isAdaptiveGlassPilotEnabled(buildType = "", flagEnabled = true))

        assertTrue(
            CmpHostActivity.isAdaptiveGlassRuntimeEnabled(
                buildType = "debug", runtimeFlagEnabled = true, productionBuildEnabled = false,
            ),
        )
        assertFalse(
            CmpHostActivity.isAdaptiveGlassRuntimeEnabled(
                buildType = "debug", runtimeFlagEnabled = true, productionBuildEnabled = true,
            ),
        )
        assertFalse(
            CmpHostActivity.isAdaptiveGlassRuntimeEnabled(
                buildType = "profile", runtimeFlagEnabled = true, productionBuildEnabled = true,
            ),
        )
        assertFalse(
            CmpHostActivity.isAdaptiveGlassRuntimeEnabled(
                buildType = "release", runtimeFlagEnabled = true, productionBuildEnabled = false,
            ),
        )
        assertTrue(
            CmpHostActivity.isAdaptiveGlassRuntimeEnabled(
                buildType = "release", runtimeFlagEnabled = true, productionBuildEnabled = true,
            ),
        )
        assertFalse(
            CmpHostActivity.isAdaptiveGlassRuntimeEnabled(
                buildType = "release", runtimeFlagEnabled = false, productionBuildEnabled = true,
            ),
        )
        assertFalse(
            CmpHostActivity.isAdaptiveGlassRuntimeEnabled(
                buildType = "", runtimeFlagEnabled = true, productionBuildEnabled = true,
            ),
        )
    }
}
