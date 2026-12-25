package moe.rinn.mychu.shared.chaoxing.transport

import moe.rinn.mychu.shared.session.core.SessionCookieIdentity
import moe.rinn.mychu.shared.session.core.SessionHttpHeader
import moe.rinn.mychu.shared.session.core.SessionSetCookieEvent
import moe.rinn.mychu.shared.session.core.SessionUrl

internal data class ChaoxingSetCookieParseResult(
    val acceptedEvents: List<SessionSetCookieEvent>,
    val rejectedProtectedNames: List<String>,
    val rejectedInvalidCount: Int = 0,
)

/**
 * Pure Kotlin RFC 6265 Set-Cookie parser for Chaoxing business responses.
 *
 * C0 review hard constraint #2:
 * - `"chaoxing.com"` is NEVER registered as a jar-wide root-covering domain
 *   (composition passes `rootCookieDomains = emptySet()`), so non-core
 *   `.chaoxing.com` business cookies (JSESSIONID, oa_uid, oa_enc, etc.) can
 *   land in the corresponding service bucket without `COOKIE_COMMIT_REJECTED`.
 * - The 13 protected root authentication cookie names (matching Dart
 *   `sharedAuthCookieNames` in chaoxing_cookie_store.dart:12-26) are stripped
 *   and recorded in [ChaoxingSetCookieParseResult.rejectedProtectedNames];
 *   they only enter the vault through verified install / `applyRootRefresh`.
 * - Any `chd.edu.cn`, non-Chaoxing domain, or Domain attribute that does not
 *   domain-match the request host is rejected outright.
 */
internal object ChaoxingSetCookieParser {
    val PROTECTED_ROOT_AUTH_COOKIE_NAMES: Set<String> = setOf(
        "_uid",
        "UID",
        "vc3",
        "uf",
        "_d",
        "fid",
        "DSSTASH_LOG",
        "xxtenc",
        "lv",
        "sso_puid",
        "source",
        "cx_p_token",
        "p_auth_token",
    )

    private const val CHAOXING_ROOT = "chaoxing.com"
    private const val MAX_VALUE_LENGTH = 4_096

    private val TOKEN_SEPARATORS: Set<Char> = setOf(
        '(', ')', '<', '>', '@', ',', ';', ':', '\\', '"', '/', '[', ']', '?', '=', '{', '}',
    )

    private val MONTHS: Map<String, Int> = mapOf(
        "jan" to 1, "feb" to 2, "mar" to 3, "apr" to 4, "may" to 5, "jun" to 6,
        "jul" to 7, "aug" to 8, "sep" to 9, "oct" to 10, "nov" to 11, "dec" to 12,
    )

    fun parse(
        headers: List<SessionHttpHeader>,
        requestUrl: SessionUrl,
    ): ChaoxingSetCookieParseResult = parseRaw(
        headers.filter { it.name.equals("Set-Cookie", ignoreCase = true) }.map { it.value },
        requestUrl,
    )

    fun parseRaw(
        rawSetCookieHeaders: List<String>,
        requestUrl: SessionUrl,
    ): ChaoxingSetCookieParseResult {
        val accepted = ArrayList<SessionSetCookieEvent>()
        val protectedNames = LinkedHashSet<String>()
        var invalidCount = 0
        for (raw in rawSetCookieHeaders) {
            val outcome = parseSingleInternal(raw, requestUrl, accepted, protectedNames)
            if (!outcome) invalidCount += 1
        }
        return ChaoxingSetCookieParseResult(
            acceptedEvents = accepted,
            rejectedProtectedNames = protectedNames.toList(),
            rejectedInvalidCount = invalidCount,
        )
    }

    private fun parseSingleInternal(
        raw: String,
        requestUrl: SessionUrl,
        accepted: MutableList<SessionSetCookieEvent>,
        protectedNames: MutableSet<String>,
    ): Boolean {
        if (raw.isBlank() || raw.length > 16_384 || '\r' in raw || '\n' in raw || '\u0000' in raw) {
            return false
        }
        val parts = raw.split(';')
        val first = parts.first().trim()
        val eq = first.indexOf('=')
        if (eq <= 0) return false
        val name = first.substring(0, eq).trim()
        val value = first.substring(eq + 1).trim().removeSurroundingQuotes()
        if (!isValidToken(name)) return false
        if (value.length > MAX_VALUE_LENGTH || value.any { it.code < 0x20 || it.code == 0x7f || it == ';' }) {
            return false
        }

        var domainAttr: String? = null
        var pathAttr: String? = null
        var maxAgeSeconds: Long? = null
        var expiresAtEpochMs: Long? = null
        var secure = false
        var httpOnly = false
        var sameSite: String? = null

        for (i in 1 until parts.size) {
            val part = parts[i].trim()
            if (part.isEmpty()) continue
            val attrEq = part.indexOf('=')
            val attrName = (if (attrEq >= 0) part.substring(0, attrEq) else part).trim().lowercase()
            val attrValue = if (attrEq >= 0) part.substring(attrEq + 1).trim().removeSurroundingQuotes() else ""
            when (attrName) {
                "domain" -> {
                    if (attrValue.isBlank()) return false
                    domainAttr = attrValue
                }
                "path" -> pathAttr = attrValue
                "max-age" -> {
                    val parsed = attrValue.toLongOrNull()
                    if (parsed != null) maxAgeSeconds = parsed
                }
                "expires" -> {
                    val parsed = parseHttpDate(attrValue)
                    if (parsed != null) expiresAtEpochMs = parsed
                }
                "secure" -> secure = true
                "httponly" -> httpOnly = true
                "samesite" -> {
                    sameSite = when (attrValue.lowercase()) {
                        "strict" -> "Strict"
                        "lax" -> "Lax"
                        "none" -> "None"
                        else -> null
                    }
                }
            }
        }

        val host = requestUrl.host.lowercase()
        val hostOnly = domainAttr == null
        val domain = if (domainAttr == null) {
            host
        } else {
            domainAttr.trim().trimStart('.').lowercase()
        }

        // Strict domain validation: must be chaoxing.com or *.chaoxing.com,
        // never chd.edu.cn or external/suffix lookalikes, and domain-match host.
        if (!isChaoxingDomain(domain)) return false
        if (!isValidDomainSyntax(domain)) return false
        if (domain != host && !host.endsWith(".$domain")) return false
        if (hostOnly && domain != host) return false

        if (secure && requestUrl.scheme != "https") return false
        if (sameSite == "None" && !secure) return false

        val path = pathAttr?.takeIf { it.startsWith("/") && it.length <= 2048 } ?: "/"
        val delete = value.isEmpty() || (maxAgeSeconds != null && maxAgeSeconds <= 0L)

        if (name in PROTECTED_ROOT_AUTH_COOKIE_NAMES) {
            protectedNames += name
            return true // valid header, intentionally stripped from service bucket
        }

        val identity = try {
            SessionCookieIdentity(
                domain = domain,
                hostOnly = hostOnly,
                path = path,
                name = name,
            )
        } catch (_: IllegalArgumentException) {
            return false
        }

        accepted += SessionSetCookieEvent(
            identity = identity,
            value = value,
            expiresAtEpochMs = expiresAtEpochMs,
            maxAgeSeconds = maxAgeSeconds,
            secure = secure,
            httpOnly = httpOnly,
            sameSite = sameSite,
            delete = delete,
        )
        return true
    }

    internal fun isChaoxingDomain(domain: String): Boolean {
        val bare = domain.trimStart('.').lowercase()
        if (bare == "chd.edu.cn" || bare.endsWith(".chd.edu.cn")) return false
        return bare == CHAOXING_ROOT || bare.endsWith(".$CHAOXING_ROOT")
    }

    internal fun isValidDomainSyntax(domain: String): Boolean {
        if (domain.isEmpty() || domain.length > 253 || domain.contains("..")) return false
        val labels = domain.split('.')
        for (label in labels) {
            if (label.isEmpty() || label.length > 63) return false
            if (label.first() == '-' || label.last() == '-') return false
            if (label.any { it !in 'a'..'z' && it !in '0'..'9' && it != '-' }) return false
        }
        return domain.contains('.')
    }

    private fun isValidToken(value: String): Boolean =
        value.isNotEmpty() && value.length <= 256 &&
            value.all { ch ->
                ch.code in 0x21..0x7e && ch !in TOKEN_SEPARATORS
            }

    private fun String.removeSurroundingQuotes(): String =
        if (length >= 2 && startsWith('"') && endsWith('"')) substring(1, length - 1) else this

    /** Pure Kotlin HTTP-date parser: RFC 1123, RFC 850 and asctime formats. */
    internal fun parseHttpDate(raw: String): Long? {
        val text = raw.trim()
        if (text.isEmpty()) return null

        // RFC 1123: Sun, 06 Nov 1994 08:49:37 GMT (also tolerate non-GMT tz token if UTC/GMT absent -> reject offset)
        val rfc1123 = Regex(
            """^[A-Za-z]{3},\s+(\d{1,2})\s+([A-Za-z]{3})\s+(\d{4})\s+(\d{2}):(\d{2}):(\d{2})\s+(GMT|UTC)$""",
            RegexOption.IGNORE_CASE,
        ).matchEntire(text)
        if (rfc1123 != null) {
            val g = rfc1123.groupValues
            return civilEpochMs(g[3].toInt(), MONTHS[g[2].lowercase()] ?: return null, g[1].toInt(), g[4].toInt(), g[5].toInt(), g[6].toInt())
        }

        // RFC 850: Sunday, 06-Nov-94 08:49:37 GMT
        val rfc850 = Regex(
            """^[A-Za-z]+,\s+(\d{1,2})-([A-Za-z]{3})-(\d{2})\s+(\d{2}):(\d{2}):(\d{2})\s+(GMT|UTC)$""",
            RegexOption.IGNORE_CASE,
        ).matchEntire(text)
        if (rfc850 != null) {
            val g = rfc850.groupValues
            val shortYear = g[3].toInt()
            val year = if (shortYear >= 70) 1900 + shortYear else 2000 + shortYear
            return civilEpochMs(year, MONTHS[g[2].lowercase()] ?: return null, g[1].toInt(), g[4].toInt(), g[5].toInt(), g[6].toInt())
        }

        // asctime: Sun Nov  6 08:49:37 1994
        val asctime = Regex(
            """^[A-Za-z]{3}\s+([A-Za-z]{3})\s+(\d{1,2})\s+(\d{2}):(\d{2}):(\d{2})\s+(\d{4})$""",
            RegexOption.IGNORE_CASE,
        ).matchEntire(text)
        if (asctime != null) {
            val g = asctime.groupValues
            return civilEpochMs(g[6].toInt(), MONTHS[g[1].lowercase()] ?: return null, g[2].toInt(), g[3].toInt(), g[4].toInt(), g[5].toInt())
        }
        return null
    }

    private fun civilEpochMs(
        year: Int,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int,
        second: Int,
    ): Long? {
        if (year !in 1601..9999 || month !in 1..12 || hour !in 0..23 || minute !in 0..59 || second !in 0..59) return null
        val daysInMonth = intArrayOf(31, if ((year % 4 == 0 && year % 100 != 0) || year % 400 == 0) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31)[month - 1]
        if (day !in 1..daysInMonth) return null
        val y = if (month <= 2) year - 1 else year
        val era = y.floorDiv(400L)
        val yoe = y - era * 400
        val doy = (153 * (if (month > 2) month - 3 else month + 9) + 2) / 5 + day - 1
        val doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        val days = era * 146097L + doe - 719468L
        return days * 86_400_000L + hour * 3_600_000L + minute * 60_000L + second * 1_000L
    }
}
