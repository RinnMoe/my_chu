package moe.rinn.mychu.sharedui.opensource

import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp

/**
 * No-op build-time fallback used when `MYCHU_ADAPTIVEGLASS_PILOT` is disabled
 * (including all default, Profile, and Release builds). Contains zero
 * AdaptiveGlass imports or symbols.
 */
internal object OpenSourceGlassBridge {
    const val isCompiledIn: Boolean = false
}

@Composable
internal fun OpenSourceGlassContainer(
    glassEnabled: Boolean,
    backgroundColor: Color,
    isDark: Boolean,
    viewRepositoryLabel: String,
    viewThirdPartyLicensesLabel: String,
    onViewRepository: () -> Unit,
    onViewThirdPartyLicenses: () -> Unit,
    modifier: Modifier = Modifier,
    content: @Composable (contentModifier: Modifier, bottomOverlayPadding: Dp) -> Unit,
) {
    content(modifier, 0.dp)
}
