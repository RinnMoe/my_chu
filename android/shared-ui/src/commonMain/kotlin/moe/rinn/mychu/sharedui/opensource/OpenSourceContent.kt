package moe.rinn.mychu.sharedui.opensource

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.withLink
import androidx.compose.ui.unit.dp
import moe.rinn.mychu.sharedui.resources.Res
import moe.rinn.mychu.sharedui.resources.ic_arrow_back
import moe.rinn.mychu.sharedui.resources.ic_chevron_right
import moe.rinn.mychu.sharedui.resources.ic_open_in_new
import moe.rinn.mychu.sharedui.resources.open_source_ack_prefix
import moe.rinn.mychu.sharedui.resources.open_source_ack_separator
import moe.rinn.mychu.sharedui.resources.open_source_ack_suffix
import moe.rinn.mychu.sharedui.resources.open_source_license_summary
import moe.rinn.mychu.sharedui.resources.open_source_navigate_back
import moe.rinn.mychu.sharedui.resources.open_source_section_acknowledgements
import moe.rinn.mychu.sharedui.resources.open_source_section_dependencies
import moe.rinn.mychu.sharedui.resources.open_source_section_license
import moe.rinn.mychu.sharedui.resources.open_source_title
import moe.rinn.mychu.sharedui.resources.open_source_view_repository
import moe.rinn.mychu.sharedui.resources.open_source_view_third_party_licenses
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource

/**
 * Shared Compose Multiplatform implementation of the open-source screen body.
 *
 * Uses official Material 3 and Compose Foundation directly without custom
 * component wrappers. Platform-specific URL launching, third-party license
 * display, and back navigation are delegated via [onAction].
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun OpenSourceContent(
    state: OpenSourceUiState = OpenSourceUiState.default(),
    onAction: (OpenSourceAction) -> Unit,
    modifier: Modifier = Modifier,
    glassEnabled: Boolean = false,
) {
    val colorScheme = MaterialTheme.colorScheme
    val isDark = colorScheme.surface.luminance() < 0.5f
    val transparentListItemColors = ListItemDefaults.colors(
        containerColor = Color.Transparent,
    )
    val viewRepositoryLabel = stringResource(Res.string.open_source_view_repository)
    val viewThirdPartyLicensesLabel = stringResource(Res.string.open_source_view_third_party_licenses)

    OpenSourceGlassContainer(
        glassEnabled = glassEnabled,
        backgroundColor = colorScheme.surface,
        isDark = isDark,
        viewRepositoryLabel = viewRepositoryLabel,
        viewThirdPartyLicensesLabel = viewThirdPartyLicensesLabel,
        onViewRepository = { onAction(OpenSourceAction.OpenExternalUrl(state.repositoryUrl)) },
        onViewThirdPartyLicenses = { onAction(OpenSourceAction.OpenThirdPartyLicenses) },
        modifier = modifier,
    ) { contentModifier, bottomOverlayPadding ->
        Scaffold(
            modifier = contentModifier,
            containerColor = colorScheme.surface,
            contentWindowInsets = WindowInsets.safeDrawing,
            topBar = {
                TopAppBar(
                    title = { Text(stringResource(Res.string.open_source_title)) },
                    navigationIcon = {
                        IconButton(onClick = { onAction(OpenSourceAction.NavigateBack) }) {
                            Icon(
                                painter = painterResource(Res.drawable.ic_arrow_back),
                                contentDescription = stringResource(Res.string.open_source_navigate_back),
                            )
                        }
                    },
                    windowInsets = WindowInsets.safeDrawing.only(
                        WindowInsetsSides.Top + WindowInsetsSides.Horizontal,
                    ),
                    colors = TopAppBarDefaults.topAppBarColors(
                        containerColor = colorScheme.surface,
                        scrolledContainerColor = colorScheme.surface,
                        titleContentColor = colorScheme.onSurface,
                        navigationIconContentColor = colorScheme.onSurface,
                    ),
                )
            },
        ) { innerPadding ->
            val ackPrefix = stringResource(Res.string.open_source_ack_prefix)
            val ackSeparator = stringResource(Res.string.open_source_ack_separator)
            val ackSuffix = stringResource(Res.string.open_source_ack_suffix)
            val fallbackSummary = stringResource(Res.string.open_source_license_summary)
            val linkStyle = TextLinkStyles(
                style = SpanStyle(
                    color = colorScheme.primary,
                    textDecoration = TextDecoration.Underline,
                ),
            )
            val acknowledgementText = buildAnnotatedString {
                append(ackPrefix)
                append(' ')
                state.acknowledgements.forEachIndexed { index, item ->
                    if (index > 0) append(ackSeparator)
                    withLink(
                        LinkAnnotation.Clickable(
                            tag = item.id,
                            styles = linkStyle,
                            linkInteractionListener = {
                                onAction(OpenSourceAction.OpenExternalUrl(item.url))
                            },
                        ),
                    ) {
                        append(item.title)
                    }
                }
                append(' ')
                append(ackSuffix)
            }

            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .padding(innerPadding),
                contentAlignment = Alignment.TopCenter,
            ) {
                LazyColumn(
                    modifier = Modifier
                        .widthIn(max = 720.dp)
                        .fillMaxSize(),
                    contentPadding = PaddingValues(
                        start = 16.dp,
                        top = 12.dp,
                        end = 16.dp,
                        bottom = 32.dp + bottomOverlayPadding,
                    ),
                ) {
                    item(key = "section-license") {
                        Text(
                            text = stringResource(Res.string.open_source_section_license),
                            style = MaterialTheme.typography.titleSmall,
                            color = colorScheme.onSurface,
                            modifier = Modifier
                                .padding(start = 16.dp, top = 16.dp, end = 16.dp, bottom = 8.dp)
                                .semantics { heading() },
                        )
                    }
                    item(key = "license-summary") {
                        Text(
                            text = state.licenseSummary.ifBlank { fallbackSummary },
                            style = MaterialTheme.typography.bodyMedium,
                            color = colorScheme.onSurface,
                            modifier = Modifier.padding(start = 16.dp, top = 4.dp, end = 16.dp, bottom = 8.dp),
                        )
                    }
                    item(key = "repository-link") {
                        ListItem(
                            headlineContent = { Text(viewRepositoryLabel) },
                            trailingContent = {
                                Icon(
                                    painter = painterResource(Res.drawable.ic_open_in_new),
                                    contentDescription = null,
                                )
                            },
                            colors = transparentListItemColors,
                            modifier = Modifier.clickable(role = Role.Button) {
                                onAction(OpenSourceAction.OpenExternalUrl(state.repositoryUrl))
                            },
                        )
                    }
                    item(key = "divider-license") {
                        HorizontalDivider(color = colorScheme.outlineVariant)
                    }
                    item(key = "section-acknowledgements") {
                        Text(
                            text = stringResource(Res.string.open_source_section_acknowledgements),
                            style = MaterialTheme.typography.titleSmall,
                            color = colorScheme.onSurface,
                            modifier = Modifier
                                .padding(start = 16.dp, top = 16.dp, end = 16.dp, bottom = 8.dp)
                                .semantics { heading() },
                        )
                    }
                    item(key = "acknowledgements-body") {
                        Text(
                            text = acknowledgementText,
                            style = MaterialTheme.typography.bodyMedium.copy(color = colorScheme.onSurface),
                            modifier = Modifier.padding(start = 16.dp, top = 4.dp, end = 16.dp, bottom = 16.dp),
                        )
                    }
                    item(key = "divider-acknowledgements") {
                        HorizontalDivider(color = colorScheme.outlineVariant)
                    }
                    item(key = "section-dependencies") {
                        Text(
                            text = stringResource(Res.string.open_source_section_dependencies),
                            style = MaterialTheme.typography.titleSmall,
                            color = colorScheme.onSurface,
                            modifier = Modifier
                                .padding(start = 16.dp, top = 16.dp, end = 16.dp, bottom = 8.dp)
                                .semantics { heading() },
                        )
                    }
                    item(key = "highlighted-dependency") {
                        ListItem(
                            headlineContent = { Text(state.highlightedDependency.title) },
                            supportingContent = state.highlightedDependency.subtitle?.let { subtitle ->
                                { Text(subtitle) }
                            },
                            trailingContent = {
                                Icon(
                                    painter = painterResource(Res.drawable.ic_open_in_new),
                                    contentDescription = null,
                                )
                            },
                            colors = transparentListItemColors,
                            modifier = Modifier.clickable(role = Role.Button) {
                                onAction(OpenSourceAction.OpenExternalUrl(state.highlightedDependency.url))
                            },
                        )
                    }
                    items(
                        items = state.dependencies,
                        key = { item -> "dependency-${item.name}" },
                    ) { dependency ->
                        ListItem(
                            headlineContent = { Text(dependency.name) },
                            supportingContent = { Text(dependency.purpose) },
                            colors = transparentListItemColors,
                        )
                    }
                    item(key = "divider-licenses") {
                        HorizontalDivider(color = colorScheme.outlineVariant)
                    }
                    item(key = "third-party-licenses") {
                        ListItem(
                            headlineContent = {
                                Text(viewThirdPartyLicensesLabel)
                            },
                            trailingContent = {
                                Icon(
                                    painter = painterResource(Res.drawable.ic_chevron_right),
                                    contentDescription = null,
                                )
                            },
                            colors = transparentListItemColors,
                            modifier = Modifier.clickable(role = Role.Button) {
                                onAction(OpenSourceAction.OpenThirdPartyLicenses)
                            },
                        )
                    }
                }
            }
        }
    }
}
