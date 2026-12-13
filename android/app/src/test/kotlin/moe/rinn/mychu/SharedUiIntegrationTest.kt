package moe.rinn.mychu

import androidx.compose.ui.graphics.Color
import moe.rinn.mychu.shared.SharedBootstrap
import moe.rinn.mychu.sharedui.SharedUiBootstrap
import moe.rinn.mychu.sharedui.opensource.OpenSourceUiState
import moe.rinn.mychu.sharedui.theme.ThemeModeSnapshot
import moe.rinn.mychu.sharedui.theme.ThemeSnapshot
import moe.rinn.mychu.sharedui.theme.resolveMyChuColorScheme
import org.junit.Assert.assertEquals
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
}
