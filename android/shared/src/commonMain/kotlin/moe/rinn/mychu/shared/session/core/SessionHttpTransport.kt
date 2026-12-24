package moe.rinn.mychu.shared.session.core

internal enum class SessionHttpMethod {
    GET,
    HEAD,
    POST,
    PUT,
    PATCH,
    DELETE,
    ;

    val isReadSafeMethod: Boolean get() = this == GET || this == HEAD
}

internal data class SessionHttpHeader(
    val name: String,
    val value: String,
) {
    init {
        require(name.isNotEmpty() && name.length <= 128)
        require(value.length <= 16_384)
        require(name.all { it.code in 0x21..0x7e && it !in "()<>@,;:\\\"/[]?={}" })
        require(value.none { it == '\r' || it == '\n' })
    }

    val isSensitive: Boolean
        get() = name.equals("Cookie", ignoreCase = true) ||
            name.equals("Set-Cookie", ignoreCase = true) ||
            name.equals("Authorization", ignoreCase = true) ||
            name.equals("Proxy-Authorization", ignoreCase = true)

    override fun toString(): String =
        "SessionHttpHeader(name=$name, value=<redacted>)"
}

internal data class SessionOrigin(
    val scheme: String,
    val host: String,
    val port: Int,
) {
    init {
        require(scheme == "http" || scheme == "https")
        require(host.isNotEmpty() && host.length <= 255)
        require(port in 1..65535)
    }

    fun authorityString(): String {
        val defaultPort = if (scheme == "https") 443 else 80
        return if (port == defaultPort) "$scheme://$host" else "$scheme://$host:$port"
    }
}

/**
 * Strict absolute URL model for S2 network policy and transport boundaries.
 * Parsing rejects userinfo, fragments, backslashes, whitespace/control bytes,
 * malformed ports, dot-segment paths, and non-http(s) schemes.
 */
@ConsistentCopyVisibility
internal data class SessionUrl private constructor(
    val scheme: String,
    val host: String,
    val port: Int,
    val path: String,
    val query: String?,
) {
    val origin: SessionOrigin get() = SessionOrigin(scheme, host, port)

    fun toUriString(): String {
        val defaultPort = if (scheme == "https") 443 else 80
        val authority = if (port == defaultPort) host else "$host:$port"
        return buildString {
            append(scheme).append("://").append(authority).append(path)
            if (query != null) append('?').append(query)
        }
    }

    override fun toString(): String {
        val defaultPort = if (scheme == "https") 443 else 80
        val authority = if (port == defaultPort) host else "$host:$port"
        return "$scheme://$authority$path" + if (query != null) "?<redacted>" else ""
    }

    companion object {
        fun parse(raw: String): SessionUrl? {
            if (raw.isEmpty() || raw.length > 4096) return null
            if (raw.any { it.code <= 0x20 || it.code == 0x7f || it == '\\' || it == '#' }) return null
            val schemeEnd = raw.indexOf("://")
            if (schemeEnd <= 0) return null
            val scheme = raw.substring(0, schemeEnd).lowercase()
            if (!isValidScheme(scheme) || (scheme != "http" && scheme != "https")) return null
            val rest = raw.substring(schemeEnd + 3)
            val authorityEnd = rest.indexOfAny(charArrayOf('/', '?')).let {
                if (it < 0) rest.length else it
            }
            val authority = rest.substring(0, authorityEnd)
            if (authority.isEmpty() || '@' in authority) return null
            val afterAuthority = rest.substring(authorityEnd)
            val queryIndex = afterAuthority.indexOf('?')
            val pathRaw = if (queryIndex >= 0) {
                afterAuthority.substring(0, queryIndex)
            } else {
                afterAuthority
            }
            val query = if (queryIndex >= 0) afterAuthority.substring(queryIndex + 1) else null
            val path = if (pathRaw.isEmpty()) "/" else pathRaw
            if (!path.startsWith("/") || path.length > 2048) return null
            if (path.contains("%2e", ignoreCase = true) ||
                path.contains("%2f", ignoreCase = true) ||
                path.contains("%5c", ignoreCase = true)
            ) {
                return null
            }
            val segments = path.split('/')
            if (segments.any { it == "." || it == ".." }) return null
            if (query != null && query.length > 2048) return null

            val defaultPort = if (scheme == "https") 443 else 80
            val parsedAuthority = parseAuthority(authority, defaultPort) ?: return null
            val (host, port) = parsedAuthority
            return SessionUrl(scheme, host, port, path, query)
        }

        private fun isValidScheme(scheme: String): Boolean =
            scheme.isNotEmpty() &&
                scheme.length <= 32 &&
                scheme.first() in 'a'..'z' &&
                scheme.all { it in 'a'..'z' || it in '0'..'9' || it == '+' || it == '.' || it == '-' }

        private fun parseAuthority(authority: String, defaultPort: Int): Pair<String, Int>? {
            val host: String
            val portPart: String?
            if (authority.startsWith("[")) {
                val end = authority.indexOf(']')
                if (end <= 1) return null
                val inner = authority.substring(1, end).lowercase()
                if (inner.any { it !in '0'..'9' && it !in 'a'..'f' && it != ':' && it != '.' }) return null
                host = "[$inner]"
                val suffix = authority.substring(end + 1)
                portPart = when {
                    suffix.isEmpty() -> null
                    suffix.startsWith(":") -> suffix.substring(1)
                    else -> return null
                }
            } else {
                if (authority.count { it == ':' } > 1) return null
                val colon = authority.indexOf(':')
                host = (if (colon >= 0) authority.substring(0, colon) else authority).lowercase()
                portPart = if (colon >= 0) authority.substring(colon + 1) else null
                if (host.isEmpty() || host.length > 253) return null
                if (host.endsWith('.')) return null
                val labels = host.split('.')
                if (labels.any { label ->
                        label.isEmpty() || label.length > 63 ||
                            label.startsWith('-') || label.endsWith('-') ||
                            label.any { it !in 'a'..'z' && it !in '0'..'9' && it != '-' }
                    }
                ) {
                    return null
                }
            }
            val port = if (portPart == null) {
                defaultPort
            } else {
                if (portPart.isEmpty() || portPart.length > 5 || portPart.any { it !in '0'..'9' }) {
                    return null
                }
                portPart.toIntOrNull()?.takeIf { it in 1..65535 } ?: return null
            }
            return host to port
        }
    }
}

@ConsistentCopyVisibility
internal data class SessionHttpRequest internal constructor(
    val providerId: SessionProviderId,
    val serviceId: String,
    val scopeKey: String,
    val method: SessionHttpMethod,
    val url: SessionUrl,
    val headers: List<SessionHttpHeader> = emptyList(),
    val body: ByteArray? = null,
    val timeoutMs: Long = 15_000L,
    val maxResponseBodyBytes: Int = 1_048_576,
) {
    init {
        require(serviceId.isNotBlank() && serviceId.length <= 256)
        require(scopeKey.isNotBlank() && scopeKey.length <= 1024)
        require(headers.size <= 64)
        require(timeoutMs in 1L..120_000L)
        require(maxResponseBodyBytes in 1..16_777_216)
        require((body?.size ?: 0) <= 4_194_304)
        val names = HashSet<String>()
        for (header in headers) {
            require(names.add(header.name.lowercase())) { "duplicate request header" }
        }
    }

    override fun toString(): String =
        "SessionHttpRequest(providerId=$providerId, serviceId=$serviceId, scopeKey=$scopeKey, " +
            "method=$method, url=$url, headers=${headers.size}, bodyBytes=${body?.size ?: 0})"
}

internal data class SessionHttpResponse(
    val statusCode: Int,
    val headers: List<SessionHttpHeader>,
    val body: ByteArray,
) {
    init {
        require(statusCode in 100..599)
        require(headers.size <= 512)
    }

    override fun toString(): String =
        "SessionHttpResponse(statusCode=$statusCode, headers=${headers.size}, bodyBytes=${body.size})"
}

internal enum class SessionTransportFailureKind {
    TLS_REJECTED,
    CONNECTION,
    TIMEOUT,
    RESPONSE_TOO_LARGE,
    REDIRECT_NOT_ALLOWED,
    PROTOCOL_ERROR,
    UNAVAILABLE,
}

internal sealed interface SessionTransportOutcome {
    data class Response(val response: SessionHttpResponse) : SessionTransportOutcome

    data class Failure(
        val kind: SessionTransportFailureKind,
        /**
         * True only when the transport proves no request bytes were sent.
         * A write must otherwise be reported Unknown.
         */
        val definitelyNotSent: Boolean,
    ) : SessionTransportOutcome
}

/**
 * Provider-neutral physical HTTP transport contract.
 *
 * Implementations must not follow redirects, retry, manage cookies, use
 * implicit authentication, or accept custom trust roots from request data.
 * TLS failures map to [SessionTransportFailureKind.TLS_REJECTED] and never
 * downgrade or fall back. Response bodies are bounded by the request limit.
 */
internal interface SessionHttpTransport {
    suspend fun execute(request: SessionHttpRequest): SessionTransportOutcome
}
