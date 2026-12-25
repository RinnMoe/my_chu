package moe.rinn.mychu.shared.chaoxing.webview

/**
 * Isolation verification status for the Android Chaoxing WebView platform.
 * Because Android's global `CookieManager` / `WebStorage` are shared singletons
 * across same-process WebViews, the default platform driver MUST report
 * [UNVERIFIED_SHARED_GLOBAL_STORE] and fail closed.
 */
enum class ChaoxingWebViewIsolationStatus {
    VERIFIED_ISOLATED_PROFILE,
    UNVERIFIED_SHARED_GLOBAL_STORE,
}

/**
 * Validates that a Chaoxing WebView namespace cannot alias the default/global
 * WebView profile, escape via path traversal, or collide with any campus
 * namespace.
 */
internal fun validateChaoxingWebViewNamespace(namespace: String): String {
    require(namespace.isNotBlank()) { "Chaoxing WebView namespace must not be blank" }
    val lowered = namespace.lowercase()
    require(lowered != "default" && lowered != "global") {
        "Chaoxing WebView namespace must not alias default/global store"
    }
    require(!namespace.contains("..") && !namespace.contains('/') && !namespace.contains('\\')) {
        "Chaoxing WebView namespace must not contain path separators or traversal"
    }
    require(!lowered.contains("campus")) {
        "Chaoxing WebView namespace must not reference campus"
    }
    return namespace
}

/**
 * Default fail-closed Android Chaoxing WebView platform driver.
 *
 * Always reports [ChaoxingWebViewIsolationStatus.UNVERIFIED_SHARED_GLOBAL_STORE]
 * and refuses every operation without touching global Android `CookieManager`
 * or `WebStorage`.
 */
internal class AndroidChaoxingWebViewPlatform(
    namespace: String = DEFAULT_ISOLATED_NAMESPACE,
) {
    val namespace: String = validateChaoxingWebViewNamespace(namespace)

    val isolationStatus: ChaoxingWebViewIsolationStatus =
        ChaoxingWebViewIsolationStatus.UNVERIFIED_SHARED_GLOBAL_STORE

    suspend fun createInstance(instanceId: String): Boolean = false

    suspend fun clearIsolatedCookiesAndVerify(instanceId: String): Boolean = false

    suspend fun clearIsolatedStorageAndVerify(instanceId: String): Boolean = false

    suspend fun destroyInstance(instanceId: String): Boolean = false

    companion object {
        const val DEFAULT_ISOLATED_NAMESPACE: String = "chaoxing-kmp-isolated-v1"
    }
}
