package moe.rinn.mychu.shared.campus.s3

import moe.rinn.mychu.shared.session.core.SessionUrl

/**
 * Default Android WebView runtime driver.
 *
 * Same-process Android `CookieManager.getInstance()` and `WebStorage.getInstance()`
 * are global singletons shared with existing Dart/Chaoxing WebViews, and this
 * repository does not yet verify androidx.webkit `ProfileStore` multi-profile
 * isolation across target API levels (minSdk 24–25 have no multi-profile API).
 *
 * Therefore this default implementation MUST report
 * [CampusWebViewIsolationStatus.UNVERIFIED_SHARED_GLOBAL_STORE] and fail closed
 * without touching global CookieManager or WebStorage state.
 */
internal class AndroidSystemWebViewDriver(
    override val namespace: String = DEFAULT_ISOLATED_NAMESPACE,
) : CampusWebViewRuntimeDriver {
    override val isolationStatus: CampusWebViewIsolationStatus =
        CampusWebViewIsolationStatus.UNVERIFIED_SHARED_GLOBAL_STORE

    override suspend fun createInstance(instanceId: String, namespace: String): Boolean = false

    override suspend fun seedCookiesAndVerify(
        instanceId: String,
        cookies: List<CampusWebViewCookieSeed>,
    ): Boolean = false

    override suspend fun loadReviewedEntry(
        instanceId: String,
        entryUrl: SessionUrl,
        navigationGeneration: Long,
    ): Boolean = false

    override suspend fun applyFixedScript(
        instanceId: String,
        scriptId: CampusFixedScriptId,
        targetUrl: SessionUrl,
        navigationGeneration: Long,
    ): Boolean = false

    override suspend fun stopLoading(instanceId: String): Boolean = false

    override suspend fun destroyInstance(instanceId: String): Boolean = false

    override suspend fun clearIsolatedCookiesAndVerify(
        instanceId: String,
        namespace: String,
    ): Boolean = false

    override suspend fun clearIsolatedStorageAndVerify(
        instanceId: String,
        namespace: String,
    ): Boolean = false

    internal companion object {
        const val DEFAULT_ISOLATED_NAMESPACE: String = "campus-kmp-isolated-v1"
    }
}

internal object AndroidCampusWebViewPlatform {
    /**
     * Production-safe fail-closed factory: never touches global Android
     * `CookieManager` / `WebStorage`.
     */
    fun createFailClosed(
        composition: CampusIsolatedHostComposition,
        namespace: String = AndroidSystemWebViewDriver.DEFAULT_ISOLATED_NAMESPACE,
    ): CampusWebViewPlatformController = CampusWebViewPlatformController(
        composition = composition,
        driver = AndroidSystemWebViewDriver(namespace = namespace),
    )

    /** Test-only injection entry point for offline deterministic driver tests. */
    internal fun createWithDriverForTest(
        composition: CampusIsolatedHostComposition,
        driver: CampusWebViewRuntimeDriver,
    ): CampusWebViewPlatformController = CampusWebViewPlatformController(
        composition = composition,
        driver = driver,
    )
}
