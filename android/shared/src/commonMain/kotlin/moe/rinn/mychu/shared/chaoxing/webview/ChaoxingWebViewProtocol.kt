package moe.rinn.mychu.shared.chaoxing.webview

import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingRootCookieCodec
import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingStoredCookie
import moe.rinn.mychu.shared.session.core.SessionUrl

internal enum class ChaoxingWebViewPageId {
    LOGIN,
    COURSE_DETAIL,
    NOTICE_DETAIL,
    LIBRARY_SEAT_SHORT,
    LIBRARY_SEAT_LONG,
}

internal data class ChaoxingExactHostPathRule(
    val host: String,
    val pathPrefix: String,
) {
    init {
        require(host.isNotBlank() && host == host.lowercase()) { "rule host must be lowercase exact host" }
        require('.' in host && !host.startsWith('*') && '*' !in host) { "wildcards are forbidden" }
        require(pathPrefix.startsWith('/')) { "pathPrefix must start with /" }
    }

    fun matches(url: SessionUrl): Boolean {
        if (url.scheme != "https" || url.port != 443 || url.host != host) return false
        if (pathPrefix == "/") return true
        val trimmed = pathPrefix.trimEnd('/')
        return url.path == trimmed || url.path.startsWith("$trimmed/")
    }
}

/**
 * Explicit navigation policy for Chaoxing WebView leases.
 *
 * Every rule requires HTTPS + port 443 + exact host equality + path prefix +
 * `isMainFrame == true`. Arbitrary HTTPS, wildcard TLDs, non-443 ports and
 * subframes are strictly forbidden.
 */
internal class ChaoxingWebViewNavigationPolicy(
    extraApprovedLoginRules: List<Pair<String, String>> = emptyList(),
) {
    private val extraRules: List<ChaoxingExactHostPathRule> = extraApprovedLoginRules.map { (host, prefix) ->
        ChaoxingExactHostPathRule(host.trim().lowercase(), prefix)
    }

    private val loginRules: List<ChaoxingExactHostPathRule> =
        listOf(
            ChaoxingExactHostPathRule("passport2.chaoxing.com", "/login"),
            ChaoxingExactHostPathRule("passport2.chaoxing.com", "/auth"),
            ChaoxingExactHostPathRule("passport2.chaoxing.com", "/v11"),
            ChaoxingExactHostPathRule("i.chaoxing.com", "/"),
        ) + extraRules

    private val courseDetailRules: List<ChaoxingExactHostPathRule> = listOf(
        ChaoxingExactHostPathRule("mooc1.chaoxing.com", "/mooc2-ans/mycourse"),
        ChaoxingExactHostPathRule("mooc1.chaoxing.com", "/mycourse"),
        ChaoxingExactHostPathRule("mooc1.chaoxing.com", "/mooc-ans/work"),
        ChaoxingExactHostPathRule("mooc1.chaoxing.com", "/exam-ans/exam/phone"),
        ChaoxingExactHostPathRule("mooc1-api.chaoxing.com", "/mycourse"),
        ChaoxingExactHostPathRule("mooc1-api.chaoxing.com", "/mooc-ans/work"),
        ChaoxingExactHostPathRule("mooc1-api.chaoxing.com", "/exam-ans/exam/phone"),
        ChaoxingExactHostPathRule("notice.chaoxing.com", "/pc/notice"),
        ChaoxingExactHostPathRule("i.chaoxing.com", "/"),
    )

    private val noticeDetailRules: List<ChaoxingExactHostPathRule> = listOf(
        ChaoxingExactHostPathRule("notice.chaoxing.com", "/pc/notice"),
        ChaoxingExactHostPathRule("i.chaoxing.com", "/base"),
        ChaoxingExactHostPathRule("mooc1.chaoxing.com", "/mooc-ans/work"),
        ChaoxingExactHostPathRule("mooc1-api.chaoxing.com", "/mycourse"),
    )

    private val libraryShortRules: List<ChaoxingExactHostPathRule> = listOf(
        ChaoxingExactHostPathRule("reserve.chaoxing.com", "/front/apps/seatengine/index"),
    )

    private val libraryLongRules: List<ChaoxingExactHostPathRule> = listOf(
        ChaoxingExactHostPathRule("reserve.chaoxing.com", "/front/apps/seatengine/index"),
    )

    fun rulesFor(pageId: ChaoxingWebViewPageId): List<ChaoxingExactHostPathRule> = when (pageId) {
        ChaoxingWebViewPageId.LOGIN -> loginRules
        ChaoxingWebViewPageId.COURSE_DETAIL -> courseDetailRules
        ChaoxingWebViewPageId.NOTICE_DETAIL -> noticeDetailRules
        ChaoxingWebViewPageId.LIBRARY_SEAT_SHORT -> libraryShortRules
        ChaoxingWebViewPageId.LIBRARY_SEAT_LONG -> libraryLongRules
    }

    fun isAllowed(pageId: ChaoxingWebViewPageId, url: SessionUrl, isMainFrame: Boolean): Boolean {
        if (!isMainFrame) return false
        if (url.scheme != "https" || url.port != 443) return false
        if (url.host != url.host.lowercase() || '*' in url.host) return false
        if (url.host == "chd.edu.cn" || url.host.endsWith(".chd.edu.cn")) {
            // Only explicitly maintainer-approved SSO host rules may match
            // (caller must pass them in extraApprovedLoginRules for LOGIN).
            if (pageId != ChaoxingWebViewPageId.LOGIN || extraRules.none { it.matches(url) }) return false
        }
        return when (pageId) {
            ChaoxingWebViewPageId.LIBRARY_SEAT_SHORT ->
                url.path == "/front/apps/seatengine/index" &&
                    hasExactSeatId(url, "4306") &&
                    isInRules(url, libraryShortRules)
            ChaoxingWebViewPageId.LIBRARY_SEAT_LONG ->
                url.path == "/front/apps/seatengine/index" &&
                    hasExactSeatId(url, "4314") &&
                    isInRules(url, libraryLongRules)
            else -> isInRules(url, rulesFor(pageId))
        }
    }

    private fun isInRules(url: SessionUrl, rules: List<ChaoxingExactHostPathRule>): Boolean =
        rules.any { it.matches(url) }

    private fun hasExactSeatId(url: SessionUrl, seatId: String): Boolean {
        val query = url.query ?: return false
        val params = query.split('&').mapNotNull {
            val idx = it.indexOf('=')
            if (idx <= 0) null else it.substring(0, idx) to it.substring(idx + 1)
        }
        val seatParams = params.filter { it.first == "seatId" }
        return seatParams.size == 1 && seatParams.single().second == seatId &&
            params.none { it.first == "seatIdEnc" || it.first == "submit" }
    }

    fun entryUrlFor(pageId: ChaoxingWebViewPageId, noticeId: String? = null): SessionUrl {
        val raw = when (pageId) {
            ChaoxingWebViewPageId.LOGIN ->
                "https://passport2.chaoxing.com/login?newversion=true&refer=https%3A%2F%2Fi.chaoxing.com%2F"
            ChaoxingWebViewPageId.COURSE_DETAIL ->
                "https://mooc1.chaoxing.com/mycourse"
            ChaoxingWebViewPageId.NOTICE_DETAIL -> {
                val safeId = noticeId?.takeIf { moe.rinn.mychu.shared.chaoxing.transport.ChaoxingServiceCatalog.isValidNoticeId(it) }
                    ?: return requireNotNull(SessionUrl.parse("https://notice.chaoxing.com/pc/notice"))
                "https://notice.chaoxing.com/pc/notice/$safeId/getNoticeDetail?sendTag=0"
            }
            ChaoxingWebViewPageId.LIBRARY_SEAT_SHORT ->
                "https://reserve.chaoxing.com/front/apps/seatengine/index?seatId=4306"
            ChaoxingWebViewPageId.LIBRARY_SEAT_LONG ->
                "https://reserve.chaoxing.com/front/apps/seatengine/index?seatId=4314"
        }
        return requireNotNull(SessionUrl.parse(raw))
    }
}

/**
 * Strict root-cookie harvest filter for LOGIN leases: runs every candidate
 * through [ChaoxingRootCookieCodec] domain/value rules and drops any
 * `chd.edu.cn` / non-Chaoxing cookie. Non-auth cookies outside the 13 protected
 * names are preserved with their domain, protected names normalize to root.
 */
internal object ChaoxingWebViewCookieHarvester {
    fun harvestRootCookies(raw: List<ChaoxingStoredCookie>): List<ChaoxingStoredCookie> =
        moe.rinn.mychu.shared.chaoxing.auth.ChaoxingSessionVerifier.normalizeCandidate(raw).orEmpty()
}

/** Opaque handle only; never exposes bare Cookie, arbitrary URL or JS. */
internal data class ChaoxingWebViewLeaseHandle(val token: String) {
    init {
        require(Regex("^cx-wv-lease-\\d+$").matches(token)) { "invalid opaque lease handle" }
    }

    override fun toString(): String = token
}

internal enum class ChaoxingWebViewNavigationDecision {
    ALLOWED,
    REJECTED_URL,
    LEASE_INACTIVE,
}

internal sealed interface ChaoxingWebViewAcquireResult {
    data class Granted(val handle: ChaoxingWebViewLeaseHandle) : ChaoxingWebViewAcquireResult
    data class Rejected(val code: String) : ChaoxingWebViewAcquireResult
}

/**
 * Restricted WebView lease broker.
 *
 * - `acquire` returns only an opaque `cx-wv-lease-N` handle.
 * - `checkNavigation` enforces pageId whitelist + main frame + active handle.
 * - `onPrivacyBlocked` immediately revokes all active leases without setting
 *   `cleanupFailed` (matches the 2026-12-24 minimal local privacy gate).
 * - `onAccountOrOwnerInvalidated` invokes the platform cleanup hook; if cleanup
 *   fails it keeps fail-closed `cleanupFailed = true`.
 */
internal class ChaoxingWebViewLeaseBroker(
    private val navigationPolicy: ChaoxingWebViewNavigationPolicy = ChaoxingWebViewNavigationPolicy(),
    private val platformCleanup: suspend (revokeAll: Boolean) -> Boolean = { true },
    private val isGloballyPrivacyBlocked: suspend () -> Boolean = { false },
) {
    internal data class LeaseRecord(
        val pageId: ChaoxingWebViewPageId,
        val entryUrl: SessionUrl,
    )

    private val mutex = Mutex()
    private val active = mutableMapOf<String, LeaseRecord>()

    @kotlin.concurrent.Volatile
    private var activeSnapshot: Map<String, LeaseRecord> = emptyMap()

    @kotlin.concurrent.Volatile
    private var nextSeq = 0L

    @kotlin.concurrent.Volatile
    private var closed = false

    @kotlin.concurrent.Volatile
    var cleanupFailed: Boolean = false
        private set

    @kotlin.concurrent.Volatile
    var privacyBlocked: Boolean = false
        private set

    suspend fun acquire(pageId: ChaoxingWebViewPageId, noticeId: String? = null): ChaoxingWebViewAcquireResult =
        mutex.withLock {
            if (isGloballyPrivacyBlocked() || privacyBlocked) {
                return@withLock ChaoxingWebViewAcquireResult.Rejected("PRIVACY_BLOCKED")
            }
            if (closed || cleanupFailed) {
                return@withLock ChaoxingWebViewAcquireResult.Rejected("BROKER_UNAVAILABLE")
            }
            nextSeq += 1L
            val handle = ChaoxingWebViewLeaseHandle("cx-wv-lease-$nextSeq")
            active[handle.token] = LeaseRecord(pageId, navigationPolicy.entryUrlFor(pageId, noticeId))
            activeSnapshot = active.toMap()
            ChaoxingWebViewAcquireResult.Granted(handle)
        }

    fun checkNavigation(
        handle: ChaoxingWebViewLeaseHandle,
        url: SessionUrl,
        isMainFrame: Boolean,
    ): ChaoxingWebViewNavigationDecision = checkNavigation(handle.token, url, isMainFrame)

    fun checkNavigation(
        handleToken: String,
        url: SessionUrl,
        isMainFrame: Boolean,
    ): ChaoxingWebViewNavigationDecision {
        if (closed || privacyBlocked || cleanupFailed) return ChaoxingWebViewNavigationDecision.LEASE_INACTIVE
        val record = activeSnapshot[handleToken] ?: return ChaoxingWebViewNavigationDecision.LEASE_INACTIVE
        if (closed || privacyBlocked || cleanupFailed) return ChaoxingWebViewNavigationDecision.LEASE_INACTIVE
        return if (navigationPolicy.isAllowed(record.pageId, url, isMainFrame)) {
            ChaoxingWebViewNavigationDecision.ALLOWED
        } else {
            ChaoxingWebViewNavigationDecision.REJECTED_URL
        }
    }

    suspend fun revoke(handle: ChaoxingWebViewLeaseHandle): Boolean = mutex.withLock {
        val removed = active.remove(handle.token) != null
        if (removed) {
            activeSnapshot = active.toMap()
            platformCleanup(false)
        }
        removed
    }

    suspend fun onPrivacyBlocked() {
        mutex.withLock {
            privacyBlocked = true
            active.clear()
            activeSnapshot = active.toMap()
            // Minimal local privacy gate: clearing local active lease records is
            // non-fatal. Never latch cleanupFailed=true here, and never wash away
            // an already-latched cleanupFailed=true from account/owner switch.
            platformCleanup(true)
        }
    }

    suspend fun onPrivacyRestored() {
        mutex.withLock {
            privacyBlocked = false
        }
    }

    suspend fun onAccountOrOwnerInvalidated() {
        mutex.withLock {
            active.clear()
            activeSnapshot = active.toMap()
            val ok = platformCleanup(true)
            if (!ok) cleanupFailed = true
        }
    }

    suspend fun close(): Boolean = mutex.withLock {
        closed = true
        active.clear()
        activeSnapshot = active.toMap()
        val ok = platformCleanup(true)
        if (!ok) cleanupFailed = true
        ok
    }

    suspend fun activeLeaseCountForTest(): Int = mutex.withLock { active.size }

    suspend fun isActive(handle: ChaoxingWebViewLeaseHandle): Boolean = mutex.withLock {
        activeSnapshot.containsKey(handle.token) && !privacyBlocked && !closed && !cleanupFailed
    }
}
