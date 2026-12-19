package moe.rinn.mychu.sharedui.opensource

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import moe.rinn.adaptiveglass.ExperimentalAdaptiveGlassApi
import moe.rinn.adaptiveglass.GlassHost
import moe.rinn.adaptiveglass.GlassMaterial
import moe.rinn.adaptiveglass.glassMaterialFor
import moe.rinn.adaptiveglass.material3.GlassButton
import moe.rinn.adaptiveglass.material3.GlassControlsBackdrop
import moe.rinn.adaptiveglass.material3.GlassSurface

/**
 * Opt-in AdaptiveGlass integration for [OpenSourceContent] (RIN-68 debug pilot;
 * RIN-79 release-only production candidate). The caller decides whether the
 * runtime gate is active; this source set only means the dependency is compiled.
 *
 * Mounts [GlassControlsBackdrop] at initial composition so the real scrolling
 * Material 3 content behind the localized bottom action dock is sampled
 * without consumer-specific color overrides or warmup hacks.
 */
internal object OpenSourceGlassBridge {
    const val isCompiledIn: Boolean = true
}

@OptIn(ExperimentalAdaptiveGlassApi::class, ExperimentalLayoutApi::class)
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
    val resolvedMaterial = glassMaterialFor(GlassHost.AndroidBackdrop)
    if (!glassEnabled || resolvedMaterial == GlassMaterial.Unavailable) {
        content(modifier, 0.dp)
        return
    }

    val density = LocalDensity.current
    var dockHeightPx by remember { mutableIntStateOf(0) }
    val bottomOverlayPadding = with(density) { dockHeightPx.toDp() }

    GlassControlsBackdrop(
        background = backgroundColor,
        dark = isDark,
    ) {
        Box(modifier = modifier.fillMaxSize()) {
            content(Modifier.fillMaxSize(), bottomOverlayPadding)

            Box(
                modifier = Modifier
                    .align(Alignment.BottomCenter)
                    .windowInsetsPadding(
                        WindowInsets.safeDrawing.only(
                            WindowInsetsSides.Bottom + WindowInsetsSides.Horizontal,
                        ),
                    )
                    .onSizeChanged { size -> dockHeightPx = size.height }
                    .padding(horizontal = 16.dp, vertical = 12.dp)
                    .widthIn(max = 560.dp),
                contentAlignment = Alignment.Center,
            ) {
                GlassSurface(
                    host = GlassHost.AndroidBackdrop,
                    modifier = Modifier.matchParentSize(),
                )
                FlowRow(
                    modifier = Modifier.padding(horizontal = 14.dp, vertical = 12.dp),
                    horizontalArrangement = Arrangement.spacedBy(12.dp, Alignment.CenterHorizontally),
                    verticalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterVertically),
                ) {
                    GlassButton(
                        label = viewRepositoryLabel,
                        onClick = onViewRepository,
                        modifier = Modifier.widthIn(min = 160.dp),
                    )
                    GlassButton(
                        label = viewThirdPartyLicensesLabel,
                        onClick = onViewThirdPartyLicenses,
                        modifier = Modifier.widthIn(min = 160.dp),
                    )
                }
            }
        }
    }
}
