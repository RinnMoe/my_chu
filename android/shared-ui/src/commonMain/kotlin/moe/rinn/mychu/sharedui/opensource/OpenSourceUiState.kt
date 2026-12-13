package moe.rinn.mychu.sharedui.opensource

/** External link entry displayed on the open-source screen. */
data class OpenSourceLinkItem(
    val id: String,
    val title: String,
    val url: String,
    val subtitle: String? = null,
)

/** Dependency summary item matching `assets/data/open_source/catalog.json`. */
data class OpenSourceDependencyItem(
    val name: String,
    val purpose: String,
)

/** User intents emitted by [OpenSourceContent] for the host to handle. */
sealed interface OpenSourceAction {
    data object NavigateBack : OpenSourceAction
    data class OpenExternalUrl(val url: String) : OpenSourceAction
    data object OpenThirdPartyLicenses : OpenSourceAction
}

/**
 * Pure presentation state for the first pilot migration screen (`OpenSourcePage`),
 * generated at build time from the shared `assets/data/open_source/catalog.json` contract.
 */
data class OpenSourceUiState(
    val licenseSummary: String,
    val repositoryUrl: String,
    val acknowledgements: List<OpenSourceLinkItem>,
    val highlightedDependency: OpenSourceLinkItem,
    val dependencies: List<OpenSourceDependencyItem>,
) {
    /** Returns all distinct external URLs referenced by this state. */
    fun allExternalUrls(): List<String> = buildList {
        add(repositoryUrl)
        acknowledgements.forEach { add(it.url) }
        add(highlightedDependency.url)
    }.distinct()

    companion object {
        /** Returns the generated catalog shared with Flutter (`assets/data/open_source/catalog.json`). */
        fun default(): OpenSourceUiState = GeneratedOpenSourceCatalog.defaultState()
    }
}
