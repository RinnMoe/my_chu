package moe.rinn.mychu.shared.chaoxing.auth

import moe.rinn.mychu.shared.campus.authority.CampusAuthorityOwner
import moe.rinn.mychu.shared.campus.authority.CampusCredentialVault
import moe.rinn.mychu.shared.campus.authority.CampusVaultReadResult
import moe.rinn.mychu.shared.campus.authority.campusRootVaultKey
import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingRootCookieCodec
import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingSessionProvider
import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingStoredCookie
import moe.rinn.mychu.shared.session.core.SessionCookieJar
import moe.rinn.mychu.shared.session.core.SessionHttpHeader
import moe.rinn.mychu.shared.session.core.SessionHttpRequest
import moe.rinn.mychu.shared.session.core.SessionScopeGuard
import moe.rinn.mychu.shared.session.core.SessionUrl
import moe.rinn.mychu.shared.session.core.matchesRequestScope
import moe.rinn.mychu.shared.session.core.sessionNowEpochMs

/**
 * Guard-bound read port for root cookies from the Chaoxing root vault.
 * Implementations never expose a vault handle or arbitrary key lookup; they
 * only return root cookies for the exact current Chaoxing guard.
 */
internal fun interface ChaoxingRootCookieReader {
    suspend fun readRootCookies(guard: SessionScopeGuard): List<ChaoxingStoredCookie>?
}

/**
 * Vault-backed root cookie reader. Builds the exact Chaoxing root vault key
 * from the guard binding (`ChaoxingSessionProvider.rootServiceId` + namespace),
 * reads and decodes via [ChaoxingRootCookieCodec] (which rejects `chd.edu.cn`
 * and all non-Chaoxing domains), and optionally rechecks guard currency.
 */
internal class VaultChaoxingRootCookieReader(
    private val vault: CampusCredentialVault,
    private val isGuardCurrent: suspend (SessionScopeGuard) -> Boolean = { true },
) : ChaoxingRootCookieReader {
    override suspend fun readRootCookies(guard: SessionScopeGuard): List<ChaoxingStoredCookie>? {
        if (guard.providerId != ChaoxingSessionProvider.id) return null
        val owner = CampusAuthorityOwner.entries.firstOrNull { it.name == guard.ownerTag } ?: return null
        val key = campusRootVaultKey(
            owner = owner,
            ownerGeneration = guard.ownerGeneration,
            accountKey = guard.accountKey,
            identityEpoch = guard.identityEpoch,
            rootServiceId = ChaoxingSessionProvider.rootServiceId,
        )
        val record = when (val result = vault.get(key)) {
            is CampusVaultReadResult.Found -> result.record
            else -> return null
        }
        if (!isGuardCurrent(guard)) return null
        return when (val decoded = ChaoxingRootCookieCodec.decode(record.secret)) {
            is ChaoxingRootCookieCodec.DecodeResult.Valid -> decoded.cookies
            is ChaoxingRootCookieCodec.DecodeResult.Invalid -> null
        }
    }
}

/**
 * Materializes the physical `Cookie` header for a Chaoxing request by combining:
 * 1. service-bucket cookies from the composition's [SessionCookieJar] (fine
 *    path scope, already sorted by descending path length), and
 * 2. root cookies from the guard-bound vault source (only `chaoxing.com` /
 *    `*.chaoxing.com`, never `chd.edu.cn`).
 *
 * Precedence: service bucket path-specific cookies win over shared root-domain
 * cookies on equal path length; longer path wins overall; duplicate names keep
 * the higher-precedence cookie. Caller-supplied `Cookie` or `Authorization`
 * headers are rejected outright and never forwarded.
 */
internal class ChaoxingRootMaterializer(
    private val cookieJar: SessionCookieJar,
    private val rootCookieReader: ChaoxingRootCookieReader,
    private val nowMs: () -> Long = ::sessionNowEpochMs,
) {
    init {
        require(cookieJar.providerId == ChaoxingSessionProvider.id)
    }

    suspend fun materialize(
        guard: SessionScopeGuard,
        request: SessionHttpRequest,
        nowMs: Long = this.nowMs(),
    ): SessionHttpRequest {
        require(guard.providerId == ChaoxingSessionProvider.id && cookieJar.providerId == guard.providerId)
        require(guard.matchesRequestScope(request)) { "cookie materializer request scope mismatch" }
        require(
            request.headers.none {
                it.name.equals("Cookie", ignoreCase = true) ||
                    it.name.equals("Authorization", ignoreCase = true) ||
                    it.name.equals("Proxy-Authorization", ignoreCase = true)
            },
        ) { "caller-supplied Cookie/Authorization header is forbidden" }

        val baseHeaders = request.headers.filterNot { it.name.equals("Cookie", ignoreCase = true) }
        val header = cookieHeaderFor(guard, request.url, nowMs)
        return if (header.isEmpty()) {
            request.copy(headers = baseHeaders)
        } else {
            request.copy(headers = baseHeaders + SessionHttpHeader("Cookie", header))
        }
    }

    suspend fun cookieHeaderFor(
        guard: SessionScopeGuard,
        url: SessionUrl,
        nowMs: Long = this.nowMs(),
    ): String {
        if (guard.providerId != ChaoxingSessionProvider.id || url.scheme != "https") return ""
        val serviceHeader = cookieJar.cookieHeaderFor(guard, requestForUrl(guard, url), nowMs)
        val servicePairs = serviceHeader?.let(::parseCookieHeaderPairs).orEmpty()

        val rootCookies = rootCookieReader.readRootCookies(guard).orEmpty()
        // Re-validate each cookie individually via codec domain rules so an
        // untrusted custom reader can never inject chd.edu.cn or non-chaoxing
        // cookies, and a single bad entry never poisons valid root cookies.
        val safeRoot = rootCookies.filter { candidate ->
            try {
                ChaoxingRootCookieCodec.encode(listOf(candidate))
                true
            } catch (_: IllegalArgumentException) {
                false
            }
        }

        data class Candidate(
            val name: String,
            val value: String,
            val pathLength: Int,
            val isRoot: Boolean,
            val order: Int,
        )

        val candidates = ArrayList<Candidate>()
        for ((index, pair) in servicePairs.withIndex()) {
            candidates += Candidate(pair.first, pair.second, pathLength = 1, isRoot = false, order = index)
        }
        var rootOrder = 0
        for (cookie in safeRoot) {
            if (!cookieMatchesUrl(cookie, url, nowMs)) continue
            candidates += Candidate(cookie.name, cookie.value, cookie.path.length, isRoot = true, order = rootOrder++)
        }
        val sorted = candidates.sortedWith(
            compareByDescending<Candidate> { it.pathLength }
                .thenBy { it.isRoot }
                .thenBy { it.order },
        )
        val seen = LinkedHashSet<String>()
        val parts = ArrayList<String>()
        for (candidate in sorted) {
            if (!seen.add(candidate.name)) continue
            parts += "${candidate.name}=${candidate.value}"
        }
        return parts.joinToString("; ")
    }

    companion object {
        fun cookieMatchesUrl(cookie: ChaoxingStoredCookie, url: SessionUrl, nowMs: Long): Boolean {
            if (cookie.expiresAtEpochMs != null && cookie.expiresAtEpochMs <= nowMs) return false
            if (cookie.secure && url.scheme != "https") return false
            val bareDomain = cookie.domain.trimStart('.').lowercase()
            if (bareDomain != "chaoxing.com" && !bareDomain.endsWith(".chaoxing.com")) return false
            val bare = bareDomain
            val host = url.host
            val domainOk = if (cookie.hostOnly) {
                host == bare
            } else {
                host == bare || host.endsWith(".$bare")
            }
            if (!domainOk) return false
            return cookiePathMatches(cookie.path, url.path)
        }

        private fun cookiePathMatches(cookiePath: String, requestPath: String): Boolean =
            if (cookiePath == "/") {
                true
            } else if (requestPath == cookiePath) {
                true
            } else if (cookiePath.endsWith("/")) {
                requestPath.startsWith(cookiePath)
            } else {
                requestPath.startsWith("$cookiePath/")
            }

        private fun parseCookieHeaderPairs(header: String): List<Pair<String, String>> =
            header.split("; ").mapNotNull { part ->
                val idx = part.indexOf('=')
                if (idx <= 0) null else part.substring(0, idx) to part.substring(idx + 1)
            }

        fun requestForUrl(guard: SessionScopeGuard, url: SessionUrl): SessionHttpRequest =
            SessionHttpRequest(
                providerId = guard.providerId,
                serviceId = guard.serviceId,
                scopeKey = guard.scopeKey,
                method = moe.rinn.mychu.shared.session.core.SessionHttpMethod.GET,
                url = url,
            )
    }
}
