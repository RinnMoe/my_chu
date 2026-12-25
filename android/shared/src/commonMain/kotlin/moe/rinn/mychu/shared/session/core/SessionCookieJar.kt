package moe.rinn.mychu.shared.session.core

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

internal data class SessionCookieIdentity(
    val domain: String,
    val hostOnly: Boolean,
    val path: String,
    val name: String,
) {
    init {
        require(domain.isNotEmpty() && domain == domain.lowercase() && domain.length <= 255)
        require(!domain.startsWith('.'))
        require(domain.none { it.code <= 0x20 || it.code >= 0x7f || it == ';' || it == ':' || it == '/' })
        require(path.startsWith("/") && path.length <= 2048)
        require(name.isNotBlank() && name.length <= 256)
        require(name.all { it.code in 0x21..0x7e && it !in "()<>@,;:\\\"/[]?={}" })
    }
}

internal data class SessionSetCookieEvent(
    val identity: SessionCookieIdentity,
    val value: String,
    val expiresAtEpochMs: Long? = null,
    val maxAgeSeconds: Long? = null,
    val secure: Boolean = false,
    val httpOnly: Boolean = false,
    val sameSite: String? = null,
    val delete: Boolean = false,
) {
    init {
        require(value.length <= 4_096)
        require(value.none { it == '\r' || it == '\n' || it == ';' })
    }

    override fun toString(): String =
        "SessionSetCookieEvent(identity=$identity, value=<redacted>, expiresAtEpochMs=$expiresAtEpochMs, " +
            "maxAgeSeconds=$maxAgeSeconds, secure=$secure, httpOnly=$httpOnly, sameSite=$sameSite, delete=$delete)"
}

internal data class SessionCookieRecord(
    val identity: SessionCookieIdentity,
    val value: String,
    val createdAtEpochMs: Long,
    val expiresAtEpochMs: Long?,
    val secure: Boolean,
    val httpOnly: Boolean,
    val sameSite: String?,
) {
    override fun toString(): String =
        "SessionCookieRecord(identity=$identity, value=<redacted>, expiresAtEpochMs=$expiresAtEpochMs)"
}

/**
 * Authority-issued write ordering ticket bound to the exact request URL and
 * operation guard. It is only accepted when its id is the in-memory issued
 * capability registered by the jar; copying fields cannot create authority.
 */
internal data class SessionCookieWriteTicket(
    val ticketId: Long,
    val guard: SessionScopeGuard,
    val requestUrl: SessionUrl,
    val dispatchSeq: Long,
    val hopSeq: Long = 0L,
) {
    init {
        require(ticketId >= 1L)
        require(dispatchSeq >= 1L)
        require(hopSeq in 0L..1_024L)
    }
}

internal enum class SessionCookieRejectReason {
    PROVIDER_MISMATCH,
    STALE_GUARD,
    TICKET_ALREADY_CONSUMED,
    INVALID_TICKET,
    ROOT_COOKIE_REQUIRES_ROOT_REFRESH,
    INVALID_COOKIE,
}

internal sealed interface SessionCookieCommitResult {
    data class Applied(
        val appliedCount: Int,
        val ignoredOlderCount: Int,
    ) : SessionCookieCommitResult

    data class Rejected(val reason: SessionCookieRejectReason) : SessionCookieCommitResult
}

internal data class SessionCookieBucketKey(
    val identityScope: SessionIdentityScope,
    val serviceId: String,
    val scopeKey: String,
)

internal data class SessionCookieCellKey(
    val bucket: SessionCookieBucketKey,
    val identity: SessionCookieIdentity,
)

internal data class SessionCookieCellSnapshot(
    val record: SessionCookieRecord?,
    val lastWriteTicket: SessionCookieWriteTicket,
)

internal data class SessionCookieDurableSnapshot(
    val providerId: SessionProviderId,
    val nextTicketId: Long,
    val nextDispatchSeq: Map<SessionCookieBucketKey, Long>,
    val cells: Map<SessionCookieCellKey, SessionCookieCellSnapshot>,
)

/**
 * Per-provider cookie jar with dispatch-ordered tickets, request-origin bound
 * writes, tombstones and an optional durable CAS snapshot. No instance is
 * shared between providers. Without a durable store it is the S2 synthetic
 * in-memory contract; with one, it is fail-closed until [restore], persists
 * ticket watermarks/cells/tombstones on every mutation, and never reissues
 * ticket ids after restore. Active ticket capabilities are intentionally not
 * persisted: a ticket issued by a previous instance is invalid after restart.
 */
internal class SessionCookieJar(
    val providerId: SessionProviderId,
    rootCookieDomains: Set<String> = emptySet(),
    private val durableStore: SessionDurableStateStore<SessionCookieDurableSnapshot>? = null,
) {
    private val mutex = Mutex()
    private val rootDomains: Set<String> = rootCookieDomains.map { it.trimStart('.').lowercase() }.toSet()
    private var loaded = durableStore == null
    private var state = SessionCookieDurableSnapshot(providerId, 0L, emptyMap(), emptyMap())
    private var persistedState: SessionCookieDurableSnapshot? = null
    private val issuedTickets = mutableMapOf<Long, IssuedTicket>()

    suspend fun restore(): Boolean = mutex.withLock {
        val store = durableStore
        if (store == null) {
            loaded = true
            return@withLock true
        }
        val snapshot = try {
            store.load()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            loaded = false
            return@withLock false
        }
        if (snapshot != null) {
            if (snapshot.providerId != providerId) {
                loaded = false
                return@withLock false
            }
            val maxTicketId = snapshot.cells.values.maxOfOrNull { it.lastWriteTicket.ticketId } ?: 0L
            if (snapshot.nextTicketId < maxTicketId) {
                loaded = false
                return@withLock false
            }
            val validCells = snapshot.cells.all { (key, cell) ->
                key.bucket.identityScope.providerId == providerId &&
                    cell.lastWriteTicket.guard.providerId == providerId &&
                    cell.lastWriteTicket.guard.identityScope == key.bucket.identityScope &&
                    cell.lastWriteTicket.guard.serviceId == key.bucket.serviceId &&
                    cell.lastWriteTicket.guard.scopeKey == key.bucket.scopeKey &&
                    (snapshot.nextDispatchSeq[key.bucket] ?: 0L) >= cell.lastWriteTicket.dispatchSeq
            }
            if (!validCells) {
                loaded = false
                return@withLock false
            }
        }
        state = snapshot ?: SessionCookieDurableSnapshot(providerId, 0L, emptyMap(), emptyMap())
        persistedState = snapshot
        issuedTickets.clear()
        loaded = true
        true
    }

    suspend fun issueDispatchTicket(
        guard: SessionScopeGuard,
        request: SessionHttpRequest,
        hopSeq: Long = 0L,
    ): SessionCookieWriteTicket = mutex.withLock {
        requireLoaded()
        require(guard.providerId == providerId)
        require(guard.matchesRequestScope(request)) { "ticket request scope does not match guard" }
        require(hopSeq in 0L..1_024L)
        val bucket = bucketOf(guard)
        val nextTicketId = state.nextTicketId + 1L
        val nextDispatchSeq = (state.nextDispatchSeq[bucket] ?: 0L) + 1L
        val ticket = SessionCookieWriteTicket(
            ticketId = nextTicketId,
            guard = guard,
            requestUrl = request.url,
            dispatchSeq = nextDispatchSeq,
            hopSeq = hopSeq,
        )
        val nextState = state.copy(
            nextTicketId = nextTicketId,
            nextDispatchSeq = state.nextDispatchSeq + (bucket to nextDispatchSeq),
        )
        if (!replaceLocked(nextState)) {
            throw SessionDurableStateException("could not persist cookie ticket watermark")
        }
        issuedTickets[nextTicketId] = IssuedTicket(ticket, bucket)
        ticket
    }

    /**
     * Advances the hop component for the same dispatch ticket. The next URL is
     * bound into the new issued ticket; explicit host policy must approve that
     * hop before this call. No implicit redirect following exists here.
     */
    suspend fun nextHopTicket(
        ticket: SessionCookieWriteTicket,
        nextRequest: SessionHttpRequest,
        nextHopSeq: Long,
    ): SessionCookieWriteTicket = mutex.withLock {
        requireLoaded()
        require(ticket.guard.providerId == providerId) { "cookie ticket provider mismatch" }
        require(ticket.guard.matchesRequestScope(nextRequest)) { "ticket hop scope does not match guard" }
        val issued = issuedTickets[ticket.ticketId]
            ?: throw IllegalArgumentException("ticket was not issued or was invalidated")
        require(issued.ticket == ticket && !issued.consumed) { "ticket is not an active issued capability" }
        require(nextHopSeq > ticket.hopSeq && nextHopSeq <= 1_024L)
        val nextTicketId = state.nextTicketId + 1L
        val next = ticket.copy(
            ticketId = nextTicketId,
            requestUrl = nextRequest.url,
            hopSeq = nextHopSeq,
        )
        val nextState = state.copy(nextTicketId = nextTicketId)
        if (!replaceLocked(nextState)) throw SessionDurableStateException("could not persist hop ticket watermark")
        issuedTickets[nextTicketId] = IssuedTicket(next, issued.bucket)
        next
    }

    suspend fun commit(
        ticket: SessionCookieWriteTicket,
        currentGuard: SessionScopeGuard,
        events: List<SessionSetCookieEvent>,
        nowMs: Long,
    ): SessionCookieCommitResult = mutex.withLock {
        requireLoaded()
        val issued = issuedTickets[ticket.ticketId]
        if (ticket.guard.providerId != providerId || currentGuard.providerId != providerId) {
            return@withLock SessionCookieCommitResult.Rejected(SessionCookieRejectReason.PROVIDER_MISMATCH)
        }
        if (issued == null || issued.ticket != ticket) {
            return@withLock SessionCookieCommitResult.Rejected(SessionCookieRejectReason.INVALID_TICKET)
        }
        if (issued.consumed) {
            return@withLock SessionCookieCommitResult.Rejected(
                SessionCookieRejectReason.TICKET_ALREADY_CONSUMED,
            )
        }
        if (ticket.guard != currentGuard) {
            issued.consumed = true
            return@withLock SessionCookieCommitResult.Rejected(SessionCookieRejectReason.STALE_GUARD)
        }
        val invalidReason = validateEventsForRequest(ticket.requestUrl, events)
        if (invalidReason != null) {
            issued.consumed = true
            return@withLock SessionCookieCommitResult.Rejected(invalidReason)
        }
        val bucket = bucketOf(currentGuard)
        val nextCells = state.cells.toMutableMap()
        var applied = 0
        var ignored = 0
        val appliedThisCommit = mutableSetOf<SessionCookieCellKey>()
        for (event in events) {
            val cellKey = SessionCookieCellKey(bucket, event.identity)
            val existing = state.cells[cellKey]
            val shouldApply = when {
                cellKey in appliedThisCommit -> true
                existing == null -> true
                else -> compareTickets(ticket, existing.lastWriteTicket) > 0
            }
            if (!shouldApply) {
                ignored += 1
                continue
            }
            val effectiveExpiry = when {
                event.maxAgeSeconds != null && event.maxAgeSeconds > 0L ->
                    nowMs + event.maxAgeSeconds * 1000L
                event.maxAgeSeconds != null && event.maxAgeSeconds <= 0L -> nowMs
                else -> event.expiresAtEpochMs
            }
            val deletes = event.delete || (effectiveExpiry != null && effectiveExpiry <= nowMs)
            nextCells[cellKey] = if (deletes) {
                SessionCookieCellSnapshot(record = null, lastWriteTicket = ticket)
            } else {
                SessionCookieCellSnapshot(
                    record = SessionCookieRecord(
                        identity = event.identity,
                        value = event.value,
                        createdAtEpochMs = nowMs,
                        expiresAtEpochMs = effectiveExpiry,
                        secure = event.secure,
                        httpOnly = event.httpOnly,
                        sameSite = event.sameSite,
                    ),
                    lastWriteTicket = ticket,
                )
            }
            appliedThisCommit.add(cellKey)
            applied += 1
        }
        if (nextCells != state.cells) {
            if (!replaceLocked(state.copy(cells = nextCells.toMap()))) {
                throw SessionDurableStateException("could not persist cookie state")
            }
        }
        issued.consumed = true
        SessionCookieCommitResult.Applied(appliedCount = applied, ignoredOlderCount = ignored)
    }

    suspend fun abandonTicket(ticket: SessionCookieWriteTicket) {
        mutex.withLock {
            val issued = issuedTickets[ticket.ticketId] ?: return@withLock
            if (issued.ticket == ticket) issuedTickets.remove(ticket.ticketId)
        }
    }

    /** Test seam: active issued ticket capabilities must be reclaimed after settlement/cancel. */
    internal suspend fun activeIssuedTicketCountForTest(): Int = mutex.withLock { issuedTickets.size }

    suspend fun cookieHeaderFor(
        guard: SessionScopeGuard,
        request: SessionHttpRequest,
        nowMs: Long,
    ): String? {
        if (guard.providerId != providerId || !guard.matchesRequestScope(request)) return null
        val bucket = bucketOf(guard)
        val selected = mutex.withLock {
            if (!loaded) return@withLock null
            state.cells.entries.mapNotNull { (key, cell) ->
                if (key.bucket != bucket) return@mapNotNull null
                val record = cell.record ?: return@mapNotNull null
                if (record.expiresAtEpochMs != null && record.expiresAtEpochMs <= nowMs) {
                    return@mapNotNull null
                }
                if (!cookieMatches(record.identity, record.secure, request.url)) return@mapNotNull null
                record
            }.sortedWith(
                compareByDescending<SessionCookieRecord> { it.identity.path.length }
                    .thenBy { it.identity.name },
            )
        } ?: return null
        if (selected.isEmpty()) return null
        return selected.joinToString("; ") { "${it.identity.name}=${it.value}" }
    }

    suspend fun cookieValueFor(
        guard: SessionScopeGuard,
        request: SessionHttpRequest,
        name: String,
        nowMs: Long,
    ): String? {
        if (guard.providerId != providerId || !guard.matchesRequestScope(request) || name.isBlank()) return null
        val bucket = bucketOf(guard)
        return mutex.withLock {
            if (!loaded) return@withLock null
            state.cells.entries.mapNotNull { (key, cell) ->
                if (key.bucket != bucket || key.identity.name != name) return@mapNotNull null
                val record = cell.record ?: return@mapNotNull null
                if (record.expiresAtEpochMs != null && record.expiresAtEpochMs <= nowMs) {
                    return@mapNotNull null
                }
                if (!cookieMatches(record.identity, record.secure, request.url)) return@mapNotNull null
                record
            }.sortedByDescending { it.identity.path.length }
                .firstOrNull()
                ?.value
        }
    }

    suspend fun recordFor(
        guard: SessionScopeGuard,
        identity: SessionCookieIdentity,
    ): SessionCookieRecord? {
        if (guard.providerId != providerId) return null
        val bucket = bucketOf(guard)
        return mutex.withLock { state.cells[SessionCookieCellKey(bucket, identity)]?.record }
    }

    suspend fun clear(): Boolean = mutex.withLock {
        if (!loaded) throw SessionDurableStateException("cookie jar is not restored")
        if (state.cells.isNotEmpty() && !replaceLocked(state.copy(cells = emptyMap()))) {
            return@withLock false
        }
        // Ticket ids and dispatch watermarks are never reset; issued ticket
        // capabilities for this jar cease to exist.
        issuedTickets.clear()
        true
    }

    suspend fun clearIdentity(identityScope: SessionIdentityScope): Boolean = mutex.withLock {
        if (identityScope.providerId != providerId) return@withLock false
        if (!loaded) throw SessionDurableStateException("cookie jar is not restored")
        val nextCells = state.cells.filterKeys { it.bucket.identityScope != identityScope }
        if (nextCells != state.cells && !replaceLocked(state.copy(cells = nextCells))) {
            return@withLock false
        }
        issuedTickets.entries
            .filter { it.value.ticket.guard.identityScope == identityScope }
            .map { it.key }
            .forEach { issuedTickets.remove(it) }
        true
    }

    private fun requireLoaded() {
        if (!loaded) throw SessionDurableStateException("cookie jar is not restored")
    }

    private suspend fun replaceLocked(next: SessionCookieDurableSnapshot): Boolean {
        val store = durableStore
        if (store == null) {
            state = next
            persistedState = next
            return true
        }
        val saved = try {
            store.commit(persistedState, next)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            false
        }
        if (saved) {
            state = next
            persistedState = next
        }
        return saved
    }

    private fun bucketOf(guard: SessionScopeGuard): SessionCookieBucketKey =
        SessionCookieBucketKey(guard.identityScope, guard.serviceId, guard.scopeKey)

    private fun validateEventsForRequest(
        requestUrl: SessionUrl,
        events: List<SessionSetCookieEvent>,
    ): SessionCookieRejectReason? {
        for (event in events) {
            val identity = event.identity
            if (isRootCovering(identity)) return SessionCookieRejectReason.ROOT_COOKIE_REQUIRES_ROOT_REFRESH
            if (identity.hostOnly) {
                if (identity.domain != requestUrl.host) return SessionCookieRejectReason.INVALID_COOKIE
            } else {
                if (!identity.domain.contains('.')) return SessionCookieRejectReason.INVALID_COOKIE
                if (requestUrl.host != identity.domain && !requestUrl.host.endsWith("." + identity.domain)) {
                    return SessionCookieRejectReason.INVALID_COOKIE
                }
            }
            if (!cookiePathMatchesRequest(identity.path, requestUrl.path)) {
                return SessionCookieRejectReason.INVALID_COOKIE
            }
            if (event.secure && requestUrl.scheme != "https") {
                return SessionCookieRejectReason.INVALID_COOKIE
            }
        }
        return null
    }

    private fun isRootCovering(identity: SessionCookieIdentity): Boolean {
        if (rootDomains.isEmpty()) return false
        return if (identity.hostOnly) {
            identity.domain in rootDomains
        } else {
            rootDomains.any { root ->
                root == identity.domain || root.endsWith("." + identity.domain)
            }
        }
    }

    private fun cookieMatches(
        identity: SessionCookieIdentity,
        secure: Boolean,
        url: SessionUrl,
    ): Boolean {
        if (secure && url.scheme != "https") return false
        val host = url.host
        val domainOk = if (identity.hostOnly) {
            host == identity.domain
        } else {
            host == identity.domain || host.endsWith("." + identity.domain)
        }
        if (!domainOk) return false
        return cookiePathMatchesRequest(identity.path, url.path)
    }

    private fun cookiePathMatchesRequest(cookiePath: String, requestPath: String): Boolean =
        if (cookiePath == "/") {
            true
        } else if (requestPath == cookiePath) {
            true
        } else if (cookiePath.endsWith("/")) {
            requestPath.startsWith(cookiePath)
        } else {
            requestPath.startsWith("$cookiePath/")
        }

    private fun compareTickets(a: SessionCookieWriteTicket, b: SessionCookieWriteTicket): Int {
        val dispatch = a.dispatchSeq.compareTo(b.dispatchSeq)
        return if (dispatch != 0) dispatch else a.hopSeq.compareTo(b.hopSeq)
    }

    private data class IssuedTicket(
        val ticket: SessionCookieWriteTicket,
        val bucket: SessionCookieBucketKey,
        var consumed: Boolean = false,
    )
}

/**
 * Host-side cookie header materializer. Any caller-supplied Cookie header is
 * forbidden; request provider/service/scope must equal the guard, and the jar
 * only returns cookies for that exact scoped bucket and request URL.
 */
internal class SessionCookieHeaderMaterializer(
    private val cookieJar: SessionCookieJar,
) {
    suspend fun materialize(
        guard: SessionScopeGuard,
        request: SessionHttpRequest,
        nowMs: Long = sessionNowEpochMs(),
    ): SessionHttpRequest {
        require(guard.providerId == cookieJar.providerId) { "cookie materializer provider mismatch" }
        require(guard.matchesRequestScope(request)) { "cookie materializer request scope mismatch" }
        require(request.headers.none { it.name.equals("Cookie", ignoreCase = true) }) {
            "caller-supplied Cookie header is forbidden"
        }
        val header = cookieJar.cookieHeaderFor(guard, request, nowMs)
            ?: return request
        return request.copy(headers = request.headers + SessionHttpHeader("Cookie", header))
    }
}
