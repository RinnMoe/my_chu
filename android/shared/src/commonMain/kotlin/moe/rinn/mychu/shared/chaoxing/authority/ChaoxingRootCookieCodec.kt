package moe.rinn.mychu.shared.chaoxing.authority

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/** Root cookie record for Chaoxing; `value` never appears in `toString()`. */
data class ChaoxingStoredCookie(
    val name: String,
    val value: String,
    val domain: String,
    val hostOnly: Boolean,
    val path: String,
    val expiresAtEpochMs: Long?,
    val secure: Boolean,
    val httpOnly: Boolean,
    val sameSite: String?,
) {
    override fun toString(): String =
        "ChaoxingStoredCookie(name=$name, value=<redacted>, domain=$domain, hostOnly=$hostOnly, " +
            "path=$path, expiresAtEpochMs=$expiresAtEpochMs, secure=$secure, httpOnly=$httpOnly, sameSite=$sameSite)"
}

/**
 * Versioned JSON codec for Chaoxing root cookies. Strictly bounded and scoped
 * to `chaoxing.com` or `*.chaoxing.com` domains; campus identity domains
 * (`chd.edu.cn`) and every external domain are rejected on both encode and decode.
 */
internal object ChaoxingRootCookieCodec {
    const val SCHEMA_VERSION: Int = 1
    const val MAX_COOKIES: Int = 128
    const val MAX_ENCODED_BYTES: Int = 256 * 1024
    const val MAX_NAME_LENGTH: Int = 256
    const val MAX_VALUE_LENGTH: Int = 16_384
    const val MAX_DOMAIN_LENGTH: Int = 253
    const val MAX_PATH_LENGTH: Int = 1024

    private val ROOT_KEYS = setOf("schemaVersion", "cookies")
    private val COOKIE_KEYS = setOf(
        "name", "value", "domain", "hostOnly", "path",
        "expiresAtEpochMs", "secure", "httpOnly", "sameSite",
    )

    private val json = Json {
        ignoreUnknownKeys = false
        isLenient = false
    }

    sealed interface DecodeResult {
        data class Valid(val cookies: List<ChaoxingStoredCookie>) : DecodeResult
        data class Invalid(val code: String) : DecodeResult
    }

    fun encode(cookies: List<ChaoxingStoredCookie>): String {
        val normalized = validateAndNormalize(cookies)
            ?: throw IllegalArgumentException("invalid Chaoxing root cookies")
        val encoded = buildJsonObject {
            put("schemaVersion", SCHEMA_VERSION)
            put("cookies", buildJsonArray {
                for (cookie in normalized) {
                    add(
                        buildJsonObject {
                            put("name", cookie.name)
                            put("value", cookie.value)
                            put("domain", cookie.domain)
                            put("hostOnly", cookie.hostOnly)
                            put("path", cookie.path)
                            if (cookie.expiresAtEpochMs != null) {
                                put("expiresAtEpochMs", cookie.expiresAtEpochMs)
                            } else {
                                put("expiresAtEpochMs", JsonNull)
                            }
                            put("secure", cookie.secure)
                            put("httpOnly", cookie.httpOnly)
                            put("sameSite", cookie.sameSite)
                        },
                    )
                }
            })
        }.toString()
        if (encoded.encodeToByteArray().size > MAX_ENCODED_BYTES) {
            throw IllegalArgumentException("Chaoxing root cookie payload too large")
        }
        return encoded
    }

    fun decode(raw: String): DecodeResult {
        if (raw.isEmpty() || raw.encodeToByteArray().size > MAX_ENCODED_BYTES) {
            return DecodeResult.Invalid("COOKIE_PAYLOAD_TOO_LARGE")
        }
        val root = try {
            json.parseToJsonElement(raw) as? JsonObject
        } catch (_: Exception) {
            null
        } ?: return DecodeResult.Invalid("COOKIE_JSON_MALFORMED")
        if (!root.keys.all { it in ROOT_KEYS }) {
            return DecodeResult.Invalid("UNKNOWN_JSON_KEY")
        }

        val version = root.intValue("schemaVersion")
            ?: return DecodeResult.Invalid("COOKIE_SCHEMA_MISSING")
        if (version != SCHEMA_VERSION) {
            return DecodeResult.Invalid("COOKIE_SCHEMA_UNSUPPORTED")
        }
        val array = root["cookies"] as? JsonArray ?: return DecodeResult.Invalid("COOKIE_ARRAY_MISSING")
        if (array.size > MAX_COOKIES) return DecodeResult.Invalid("COOKIE_COUNT_EXCEEDED")

        val parsed = ArrayList<ChaoxingStoredCookie>(array.size)
        for (element in array) {
            val obj = element as? JsonObject ?: return DecodeResult.Invalid("COOKIE_ENTRY_MALFORMED")
            if (!obj.keys.all { it in COOKIE_KEYS }) {
                return DecodeResult.Invalid("UNKNOWN_JSON_KEY")
            }
            val cookie = parseCookie(obj) ?: return DecodeResult.Invalid("COOKIE_ENTRY_INVALID")
            parsed.add(cookie)
        }
        return DecodeResult.Valid(normalizeList(parsed))
    }

    /** Returns normalized list with lowercase domains when every entry is valid, else null. */
    private fun validateAndNormalize(cookies: List<ChaoxingStoredCookie>): List<ChaoxingStoredCookie>? {
        if (cookies.size > MAX_COOKIES) return null
        for (cookie in cookies) {
            if (!isValidCookie(cookie.copy(domain = cookie.domain.lowercase()))) return null
        }
        return normalizeList(cookies)
    }

    private fun normalizeList(cookies: List<ChaoxingStoredCookie>): List<ChaoxingStoredCookie> =
        cookies.map { if (it.domain == it.domain.lowercase()) it else it.copy(domain = it.domain.lowercase()) }

    private fun parseCookie(obj: JsonObject): ChaoxingStoredCookie? {
        val name = obj.stringValue("name") ?: return null
        val value = obj.stringValue("value") ?: return null
        val domain = obj.stringValue("domain") ?: return null
        val hostOnly = obj.booleanValue("hostOnly") ?: return null
        val path = obj.stringValue("path") ?: return null
        val expiresAt = when (val el = obj["expiresAtEpochMs"]) {
            null, is JsonNull -> null
            is JsonPrimitive -> if (el.isString) return null else el.content.toLongOrNull() ?: return null
            else -> return null
        }
        val secure = obj.booleanValue("secure") ?: return null
        val httpOnly = obj.booleanValue("httpOnly") ?: return null
        val sameSite = when (val el = obj["sameSite"]) {
            null, is JsonNull -> null
            is JsonPrimitive -> if (el.isString) el.content else return null
            else -> return null
        }
        val candidate = ChaoxingStoredCookie(
            name = name,
            value = value,
            domain = domain.lowercase(),
            hostOnly = hostOnly,
            path = path,
            expiresAtEpochMs = expiresAt,
            secure = secure,
            httpOnly = httpOnly,
            sameSite = sameSite,
        )
        return if (isValidCookie(candidate)) candidate else null
    }

    private val TOKEN_SEPARATORS: Set<Char> = setOf(
        '(', ')', '<', '>', '@', ',', ';', ':', '\\', '"', '/', '[', ']', '?', '=', '{', '}', ' ', '\t',
    )

    private fun isValidDomain(domain: String, hostOnly: Boolean): Boolean {
        if (domain.isEmpty() || domain.length > MAX_DOMAIN_LENGTH) return false
        if (domain != domain.lowercase()) return false
        if (domain.contains("..")) return false
        val bare = if (domain.startsWith('.')) domain.drop(1) else domain
        if (hostOnly && domain.startsWith('.')) return false
        val labels = bare.split('.')
        for (label in labels) {
            if (label.length !in 1..63) return false
            if (label.first() == '-' || label.last() == '-') return false
            if (label.any { it !in 'a'..'z' && it !in '0'..'9' && it != '-' }) return false
        }
        if (bare != "chaoxing.com" && !bare.endsWith(".chaoxing.com")) return false
        return true
    }

    private fun isValidCookie(cookie: ChaoxingStoredCookie): Boolean {
        if (cookie.name.isEmpty() || cookie.name.length > MAX_NAME_LENGTH) return false
        // RFC 6265 token characters only (ASCII printable non-separators)
        if (cookie.name.any { it.code < 0x21 || it.code > 0x7e || it in TOKEN_SEPARATORS }) return false

        if (cookie.value.isEmpty() || cookie.value.length > MAX_VALUE_LENGTH) return false
        // Reject control bytes, DEL, and semicolon
        if (cookie.value.any { it.code < 0x20 || it.code == 0x7f || it == ';' }) return false

        if (!isValidDomain(cookie.domain, cookie.hostOnly)) return false

        if (!cookie.path.startsWith("/") || cookie.path.length > MAX_PATH_LENGTH) return false
        if (cookie.path.any { it.code < 0x20 || it.code == 0x7f }) return false

        if (cookie.expiresAtEpochMs != null && cookie.expiresAtEpochMs < 0L) return false
        val sameSite = cookie.sameSite
        if (sameSite != null && sameSite !in setOf("Lax", "Strict", "None")) return false
        if (sameSite == "None" && !cookie.secure) return false
        return true
    }

    private fun JsonObject.stringValue(key: String): String? {
        val value = this[key]
        if (value !is JsonPrimitive || value is JsonNull || !value.isString) return null
        return value.content
    }

    private fun JsonObject.intValue(key: String): Int? {
        val value = this[key]
        if (value !is JsonPrimitive || value is JsonNull || value.isString) return null
        return value.content.toIntOrNull()
    }

    private fun JsonObject.booleanValue(key: String): Boolean? {
        val value = this[key]
        if (value !is JsonPrimitive || value is JsonNull || value.isString) return null
        return when (value.content) {
            "true" -> true
            "false" -> false
            else -> null
        }
    }
}
