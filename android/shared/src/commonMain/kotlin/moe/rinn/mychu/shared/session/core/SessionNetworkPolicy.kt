package moe.rinn.mychu.shared.session.core

/**
 * Exact provider/service network target. There is no suffix/wildcard host or
 * path matching. A target allows only the listed methods on the exact origin
 * and a path-boundary prefix.
 */
internal data class SessionNetworkTarget(
    val providerId: SessionProviderId,
    val serviceId: String,
    val scheme: String,
    val host: String,
    val port: Int,
    val pathPrefix: String,
    val allowedMethods: Set<SessionHttpMethod> = SessionHttpMethod.values().toSet(),
) {
    init {
        require(serviceId.isNotBlank() && serviceId.length <= 256)
        require(scheme == "https" || scheme == "http")
        require(host.isNotBlank() && host.length <= 255)
        require(port in 1..65535)
        require(pathPrefix.startsWith("/") && pathPrefix.length <= 2048)
        require(allowedMethods.isNotEmpty())
    }
}

/**
 * Per-item, host-approved compatibility exception. S2's campus policy has an
 * empty list. TLS trust/tamper exceptions are intentionally NOT representable:
 * actual transports always use platform trust with no insecure override.
 */
internal data class SessionNetworkException(
    val id: String,
    val providerId: SessionProviderId,
    val serviceId: String,
    val scheme: String,
    val host: String,
    val port: Int,
    val pathPrefix: String,
    val approvedByHost: Boolean,
    val expiresAtEpochMs: Long,
) {
    init {
        require(id.isNotBlank())
        require(serviceId.isNotBlank())
        require(scheme == "http") { "S2 cannot represent TLS trust exceptions" }
        require(host.isNotBlank())
        require(port in 1..65535)
        require(pathPrefix.startsWith("/"))
    }
}

/**
 * One explicitly allowed, read-only hop. Source and destination origins, both
 * path prefixes, service and methods are all exact; there is no provider-wide
 * or wildcard redirect permission.
 */
internal data class SessionNetworkHop(
    val id: String,
    val providerId: SessionProviderId,
    val serviceId: String,
    val from: SessionOrigin,
    val fromPathPrefix: String,
    val to: SessionOrigin,
    val toPathPrefix: String,
    val allowedMethods: Set<SessionHttpMethod> = setOf(SessionHttpMethod.GET, SessionHttpMethod.HEAD),
) {
    init {
        require(id.isNotBlank())
        require(serviceId.isNotBlank())
        require(fromPathPrefix.startsWith("/") && toPathPrefix.startsWith("/"))
        require(allowedMethods.isNotEmpty() && allowedMethods.all { it.isReadSafeMethod })
    }
}

internal enum class SessionNetworkRejectReason {
    PROVIDER_MISMATCH,
    HTTPS_REQUIRED,
    ORIGIN_REJECTED,
    PORT_REJECTED,
    PATH_REJECTED,
    METHOD_REJECTED,
    ORIGIN_HEADER_REJECTED,
    REDIRECT_NOT_ALLOWED,
    HOP_NOT_ALLOWED,
    EXCEPTION_NOT_APPROVED,
    EXCEPTION_EXPIRED,
    PLAINTEXT_CREDENTIALS_FORBIDDEN,
}

internal sealed interface SessionNetworkDecision {
    data object Allowed : SessionNetworkDecision
    data class Rejected(val reason: SessionNetworkRejectReason) : SessionNetworkDecision
}

internal class SessionNetworkPolicy(
    val providerId: SessionProviderId,
    private val targets: List<SessionNetworkTarget>,
    private val exceptions: List<SessionNetworkException> = emptyList(),
    private val hops: List<SessionNetworkHop> = emptyList(),
    private val nowMs: () -> Long = ::sessionNowEpochMs,
) {
    init {
        require(targets.all { it.providerId == providerId })
        require(exceptions.all { it.providerId == providerId })
        require(hops.all { it.providerId == providerId })
    }

    fun evaluateRequest(request: SessionHttpRequest): SessionNetworkDecision {
        if (request.providerId != providerId) {
            return SessionNetworkDecision.Rejected(SessionNetworkRejectReason.PROVIDER_MISMATCH)
        }
        if (request.url.scheme != "https" &&
            request.headers.any {
                it.name.equals("Cookie", true) ||
                    it.name.equals("Authorization", true) ||
                    it.name.equals("Proxy-Authorization", true)
            }
        ) {
            return SessionNetworkDecision.Rejected(SessionNetworkRejectReason.PLAINTEXT_CREDENTIALS_FORBIDDEN)
        }
        val originHeader = request.headers.firstOrNull {
            it.name.equals("Origin", ignoreCase = true)
        }?.value
        return evaluate(
            url = request.url,
            method = request.method,
            serviceId = request.serviceId,
            originHeader = originHeader,
        )
    }

    fun evaluate(
        url: SessionUrl,
        method: SessionHttpMethod,
        serviceId: String,
        originHeader: String? = null,
    ): SessionNetworkDecision {
        if (url.scheme != "https") {
            val exception = exceptions.firstOrNull { candidate ->
                candidate.serviceId == serviceId &&
                    candidate.scheme == url.scheme &&
                    candidate.host == url.host &&
                    candidate.port == url.port &&
                    pathMatches(url.path, candidate.pathPrefix)
            } ?: return SessionNetworkDecision.Rejected(SessionNetworkRejectReason.HTTPS_REQUIRED)
            if (!exception.approvedByHost) {
                return SessionNetworkDecision.Rejected(SessionNetworkRejectReason.EXCEPTION_NOT_APPROVED)
            }
            if (exception.expiresAtEpochMs <= nowMs()) {
                return SessionNetworkDecision.Rejected(SessionNetworkRejectReason.EXCEPTION_EXPIRED)
            }
            // An exception never bypasses the target's path/method/operation
            // constraints; it only permits the already-listed plaintext scheme.
            val plaintextTargetDecision = evaluateTarget(url, method, serviceId)
            if (plaintextTargetDecision is SessionNetworkDecision.Rejected) {
                return plaintextTargetDecision
            }
            return validateOriginHeader(url, originHeader)
        }
        val targetDecision = evaluateTarget(url, method, serviceId)
        if (targetDecision is SessionNetworkDecision.Rejected) return targetDecision
        return validateOriginHeader(url, originHeader)
    }

    private fun evaluateTarget(
        url: SessionUrl,
        method: SessionHttpMethod,
        serviceId: String,
    ): SessionNetworkDecision {
        val providerTargets = targets.filter {
            it.serviceId == serviceId && it.scheme == url.scheme
        }
        val originTargets = providerTargets.filter {
            it.host == url.host && it.port == url.port
        }
        if (originTargets.isEmpty()) {
            return SessionNetworkDecision.Rejected(
                if (providerTargets.any { it.host == url.host }) {
                    SessionNetworkRejectReason.PORT_REJECTED
                } else {
                    SessionNetworkRejectReason.ORIGIN_REJECTED
                },
            )
        }
        val pathTargets = originTargets.filter { pathMatches(url.path, it.pathPrefix) }
        if (pathTargets.isEmpty()) {
            return SessionNetworkDecision.Rejected(SessionNetworkRejectReason.PATH_REJECTED)
        }
        if (pathTargets.none { method in it.allowedMethods }) {
            return SessionNetworkDecision.Rejected(SessionNetworkRejectReason.METHOD_REJECTED)
        }
        return SessionNetworkDecision.Allowed
    }

    fun isOriginAllowed(origin: SessionOrigin): Boolean =
        targets.any {
            it.scheme == origin.scheme && it.host == origin.host && it.port == origin.port
        } || exceptions.any {
            it.approvedByHost && it.expiresAtEpochMs > nowMs() &&
                it.scheme == origin.scheme && it.host == origin.host && it.port == origin.port
        }

    /**
     * Explicit auth-driver hop check. S2's transport never follows redirects;
     * this helper is only for a future host-controlled flow that materializes
     * each hop as its own request. Writes, downgrades, and absent exact edges
     * are rejected.
     */
    fun evaluateExplicitHop(
        from: SessionUrl,
        to: SessionUrl,
        method: SessionHttpMethod,
        serviceId: String,
    ): SessionNetworkDecision {
        if (!method.isReadSafeMethod) {
            return SessionNetworkDecision.Rejected(SessionNetworkRejectReason.REDIRECT_NOT_ALLOWED)
        }
        val sourceDecision = evaluate(from, method, serviceId)
        if (sourceDecision is SessionNetworkDecision.Rejected) return sourceDecision
        if (from.scheme == "https" && to.scheme != "https") {
            return SessionNetworkDecision.Rejected(SessionNetworkRejectReason.HTTPS_REQUIRED)
        }
        val hasEdge = hops.any { hop ->
            hop.serviceId == serviceId &&
                hop.from == from.origin &&
                hop.to == to.origin &&
                pathMatches(from.path, hop.fromPathPrefix) &&
                pathMatches(to.path, hop.toPathPrefix) &&
                method in hop.allowedMethods
        }
        if (!hasEdge) {
            return SessionNetworkDecision.Rejected(SessionNetworkRejectReason.HOP_NOT_ALLOWED)
        }
        val targetDecision = evaluate(to, method, serviceId)
        if (targetDecision is SessionNetworkDecision.Rejected) return targetDecision
        return SessionNetworkDecision.Allowed
    }

    private fun validateOriginHeader(
        url: SessionUrl,
        originHeader: String?,
    ): SessionNetworkDecision {
        if (originHeader == null) return SessionNetworkDecision.Allowed
        val parsed = parseOriginHeader(originHeader)
            ?: return SessionNetworkDecision.Rejected(SessionNetworkRejectReason.ORIGIN_HEADER_REJECTED)
        if (parsed != url.origin || !isOriginAllowed(parsed)) {
            return SessionNetworkDecision.Rejected(SessionNetworkRejectReason.ORIGIN_HEADER_REJECTED)
        }
        return SessionNetworkDecision.Allowed
    }

    companion object {
        internal fun parseOriginHeader(raw: String): SessionOrigin? {
            if (raw.isEmpty() || raw.length > 512 || raw.endsWith("/")) return null
            val parsed = SessionUrl.parse("$raw/")
                ?: SessionUrl.parse(raw)
                ?: return null
            if (parsed.path != "/" || parsed.query != null) return null
            return parsed.origin
        }

        internal fun pathMatches(path: String, prefix: String): Boolean {
            if (prefix == "/") return true
            val trimmed = prefix.trimEnd('/')
            return path == trimmed || path.startsWith("$trimmed/")
        }
    }
}
