package moe.rinn.mychu.shared.chaoxing.auth

import kotlin.random.Random
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityCode
import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingAuthorityService
import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingRootCookieCodec
import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingSessionProvider
import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingStoredCookie
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingHostFailureCode
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingLibrarySeatKind
import moe.rinn.mychu.shared.chaoxing.transport.ChaoxingPayloadParsers
import moe.rinn.mychu.shared.chaoxing.transport.ChaoxingResponseClassifier
import moe.rinn.mychu.shared.chaoxing.transport.ChaoxingResponseKind
import moe.rinn.mychu.shared.chaoxing.transport.ChaoxingServiceCatalog
import moe.rinn.mychu.shared.chaoxing.transport.ChaoxingServiceId
import moe.rinn.mychu.shared.chaoxing.transport.ChaoxingSetCookieParser
import moe.rinn.mychu.shared.session.core.SessionAdmissionDecision
import moe.rinn.mychu.shared.session.core.SessionAuthFlightFailureReason
import moe.rinn.mychu.shared.session.core.SessionAuthFlightRegistry
import moe.rinn.mychu.shared.session.core.SessionAuthFlightResult
import moe.rinn.mychu.shared.session.core.SessionConcurrencyGovernor
import moe.rinn.mychu.shared.session.core.SessionCookieCommitResult
import moe.rinn.mychu.shared.session.core.SessionCookieJar
import moe.rinn.mychu.shared.session.core.SessionDispatchAdmission
import moe.rinn.mychu.shared.session.core.SessionDispatchAuthority
import moe.rinn.mychu.shared.session.core.SessionDispatchReservation
import moe.rinn.mychu.shared.session.core.SessionHttpHeader
import moe.rinn.mychu.shared.session.core.SessionHttpMethod
import moe.rinn.mychu.shared.session.core.SessionHttpRequest
import moe.rinn.mychu.shared.session.core.SessionHttpResponse
import moe.rinn.mychu.shared.session.core.SessionHttpTransport
import moe.rinn.mychu.shared.session.core.SessionNetworkDecision
import moe.rinn.mychu.shared.session.core.SessionNetworkPolicy
import moe.rinn.mychu.shared.session.core.SessionOperationContract
import moe.rinn.mychu.shared.session.core.SessionOperationEffect
import moe.rinn.mychu.shared.session.core.SessionProviderId
import moe.rinn.mychu.shared.session.core.SessionReadAttempt
import moe.rinn.mychu.shared.session.core.SessionReadClassification
import moe.rinn.mychu.shared.session.core.SessionReadOperation
import moe.rinn.mychu.shared.session.core.SessionReadOutcome
import moe.rinn.mychu.shared.session.core.SessionReconciliationLedger
import moe.rinn.mychu.shared.session.core.SessionRequestEngine
import moe.rinn.mychu.shared.session.core.SessionRequestFailureReason
import moe.rinn.mychu.shared.session.core.SessionScopeGuard
import moe.rinn.mychu.shared.session.core.SessionSetCookieEvent
import moe.rinn.mychu.shared.session.core.SessionSettlementOutcome
import moe.rinn.mychu.shared.session.core.SessionTransportOutcome
import moe.rinn.mychu.shared.session.core.SessionUrl
import moe.rinn.mychu.shared.session.core.matchesRequestScope
import moe.rinn.mychu.shared.session.core.sessionNowEpochMs

/** Host-internal candidate cookies presented after WebView login harvest. */
internal data class ChaoxingLoginCandidate(
    val cookies: List<ChaoxingStoredCookie>,
) {
    override fun toString(): String = "ChaoxingLoginCandidate(cookies=${cookies.size})"
}

internal sealed interface ChaoxingVerifyResult {
    data class Installed(
        val verifiedUid: String,
        val accountKey: String,
        val identityEpoch: String,
        val displayName: String? = null,
    ) : ChaoxingVerifyResult

    data class Refreshed(
        val verifiedUid: String,
        val accountRevision: Long,
        val displayName: String? = null,
    ) : ChaoxingVerifyResult

    data class Failed(val reason: SessionRequestFailureReason) : ChaoxingVerifyResult
}

/**
 * Verifies a candidate Chaoxing cookie set before it touches the vault:
 * - rejects non-chaoxing domains (`chd.edu.cn` etc.) via [ChaoxingRootCookieCodec];
 * - extracts numeric `_uid` / `UID`;
 * - performs a fixed courses GET through [SessionRequestEngine] requiring exact
 *   `result == 1` and `channelList is JsonArray` (never blind trust of `_uid`);
 * - optional best-effort profile name fetch (failure -> null, never blocks);
 * - only on success calls `installVerifiedAccount` (new/switch UID, fresh
 *   `identityEpoch`) or `applyRootRefresh` (same UID, CAS `expectedAccountRevision`).
 * Any verification failure leaves the original account and root vault intact.
 */
internal class ChaoxingSessionVerifier(
    private val authority: ChaoxingAuthorityService,
    private val transport: SessionHttpTransport,
    private val globalPrivacyGate: moe.rinn.mychu.shared.session.core.SessionGlobalPrivacyGate? = null,
    private val nowMs: () -> Long = ::sessionNowEpochMs,
    private val epochGenerator: () -> String = { freshIdentityEpoch() },
) {
    private val verifyCookieJar = SessionCookieJar(
        providerId = ChaoxingSessionProvider.id,
        rootCookieDomains = emptySet(),
    )
    private val verifyNetworkPolicy = ChaoxingServiceCatalog.networkPolicy(nowMs)
    private val verifyGovernor = SessionConcurrencyGovernor()
    private val verifyAuthority = CandidateProbeDispatchAuthority(authority, globalPrivacyGate)
    private val verifyEngine: SessionRequestEngine = SessionRequestEngine(
        providerId = ChaoxingSessionProvider.id,
        dispatchAuthority = verifyAuthority,
        networkPolicy = verifyNetworkPolicy,
        cookieJar = verifyCookieJar,
        governor = verifyGovernor,
        transport = transport,
        reconciliationLedger = SessionReconciliationLedger(ChaoxingSessionProvider.id),
        nowMs = nowMs,
    )

    private suspend fun isPrivacyBlockedNow(): Boolean {
        if (globalPrivacyGate?.isBlocked() == true) return true
        val snap = authority.snapshot()
        // NO_ACTIVE_ACCOUNT is the normal pre-first-login state (candidate login is how it
        // gets installed). Privacy/admission block for login verification is governed by
        // privacyState != GRANTED, pending withdrawal cleanup, or global privacy gate.
        return snap.privacyState != moe.rinn.mychu.shared.campus.authority.CampusPrivacyState.GRANTED ||
            snap.privacyCleanupStepsDone > 0 || snap.cleanupKind != null
    }

    suspend fun verifyAndInstall(candidate: ChaoxingLoginCandidate): ChaoxingVerifyResult {
        // P1-3: refuse before any network send when privacy is not granted or admission is blocked.
        if (isPrivacyBlockedNow()) {
            return ChaoxingVerifyResult.Failed(SessionRequestFailureReason.PRIVACY_BLOCKED)
        }
        val normalized = normalizeCandidate(candidate.cookies)
            ?: return ChaoxingVerifyResult.Failed(SessionRequestFailureReason.AUTHENTICATION_REQUIRED)
        val uid = extractUid(normalized)
            ?: return ChaoxingVerifyResult.Failed(SessionRequestFailureReason.AUTHENTICATION_REQUIRED)

        val courseUrl = ChaoxingServiceCatalog.coursesUrl(uid)
        val guard = probeGuard(uid, ChaoxingServiceId.COURSES.value)
        val contract = SessionOperationContract(
            key = guard.operationKey,
            effect = SessionOperationEffect.READ_ONLY,
            method = SessionHttpMethod.GET,
            target = courseUrl,
        )
        val outcome = verifyEngine.executeRead(
            operation = SessionReadOperation(contract),
            materialize = { _, _ ->
                val cookieHeader = ChaoxingCookieHeaderBuilder.headerFor(normalized, courseUrl, nowMs())
                SessionReadAttempt(
                    guard = guard,
                    request = SessionHttpRequest(
                        providerId = guard.providerId,
                        serviceId = guard.serviceId,
                        scopeKey = guard.scopeKey,
                        method = SessionHttpMethod.GET,
                        url = courseUrl,
                        headers = if (cookieHeader.isEmpty()) emptyList() else listOf(
                            SessionHttpHeader("Cookie", cookieHeader),
                        ),
                    ),
                    setCookieEvents = { response ->
                        ChaoxingSetCookieParser.parse(response.headers, courseUrl).acceptedEvents
                    },
                )
            },
            classifyResponse = { ChaoxingResponseClassifier.classify(it) },
        )
        if (outcome !is SessionReadOutcome.Completed) {
            val reason = (outcome as? SessionReadOutcome.Failed)?.reason
                ?: SessionRequestFailureReason.AUTHENTICATION_REQUIRED
            return ChaoxingVerifyResult.Failed(
                if (reason == SessionRequestFailureReason.HTTP_ERROR ||
                    reason == SessionRequestFailureReason.TRANSPORT_UNAVAILABLE
                ) {
                    SessionRequestFailureReason.AUTHENTICATION_REQUIRED
                } else {
                    reason
                },
            )
        }
        val body = outcome.response.body.decodeToString()
        if (!hasExactResultOneAndChannelList(body)) {
            return ChaoxingVerifyResult.Failed(SessionRequestFailureReason.AUTHENTICATION_REQUIRED)
        }

        if (isPrivacyBlockedNow()) {
            return ChaoxingVerifyResult.Failed(SessionRequestFailureReason.PRIVACY_BLOCKED)
        }
        val displayName = if (isPrivacyBlockedNow()) null else fetchDisplayNameBestEffort(normalized, uid)
        if (isPrivacyBlockedNow()) {
            return ChaoxingVerifyResult.Failed(SessionRequestFailureReason.PRIVACY_BLOCKED)
        }
        val latest = authority.snapshot()
        val expectedAccountKey = ChaoxingSessionProvider.accountKeyForVerifiedUid(uid)
        if (latest.accountKey == expectedAccountKey && latest.accountRevision != null) {
            val res = authority.applyRootRefresh(
                expectedAccountRevision = latest.accountRevision,
                cookies = normalized,
            )
            return if (res.code == CampusAuthorityCode.OK) {
                ChaoxingVerifyResult.Refreshed(
                    verifiedUid = uid,
                    accountRevision = latest.accountRevision + 1L,
                    displayName = displayName,
                )
            } else {
                ChaoxingVerifyResult.Failed(reasonForAuthorityCode(res.code))
            }
        }

        val epoch = epochGenerator()
        val res = authority.installVerifiedAccount(
            verifiedUid = uid,
            identityEpoch = epoch,
            cookies = normalized,
        )
        return if (res.code == CampusAuthorityCode.OK) {
            ChaoxingVerifyResult.Installed(
                verifiedUid = uid,
                accountKey = expectedAccountKey,
                identityEpoch = epoch,
                displayName = displayName,
            )
        } else {
            ChaoxingVerifyResult.Failed(reasonForAuthorityCode(res.code))
        }
    }

    private suspend fun fetchDisplayNameBestEffort(
        cookies: List<ChaoxingStoredCookie>,
        uid: String,
    ): String? = try {
        val url = ChaoxingServiceCatalog.profileUrl
        val cookieHeader = ChaoxingCookieHeaderBuilder.headerFor(cookies, url, nowMs())
        val request = SessionHttpRequest(
            providerId = ChaoxingSessionProvider.id,
            serviceId = ChaoxingServiceId.PROFILE.value,
            scopeKey = "/",
            method = SessionHttpMethod.GET,
            url = url,
            headers = if (cookieHeader.isEmpty()) emptyList() else listOf(SessionHttpHeader("Cookie", cookieHeader)),
        )
        // One bounded direct GET, no retry, no redirect follow, no jar commit.
        if (isPrivacyBlockedNow() ||
            verifyNetworkPolicy.evaluateRequest(request) !is SessionNetworkDecision.Allowed
        ) {
            null
        } else {
            val outcome = transport.execute(request)
            val response = (outcome as? SessionTransportOutcome.Response)?.response
            if (response == null || response.statusCode != 200) {
                null
            } else {
                ChaoxingPayloadParsers.profileName(response.body.decodeToString())
            }
        }
    } catch (cancelled: kotlinx.coroutines.CancellationException) {
        throw cancelled
    } catch (_: IllegalStateException) {
        null
    } catch (_: IllegalArgumentException) {
        null
    }

    companion object {
        fun extractUid(cookies: List<ChaoxingStoredCookie>): String? {
            for (name in listOf("_uid", "UID")) {
                for (cookie in cookies) {
                    if (cookie.name == name && ChaoxingSessionProvider.isValidUid(cookie.value)) return cookie.value
                }
            }
            return null
        }

        /**
         * Validates via [ChaoxingRootCookieCodec] and normalizes the 13 shared
         * root auth cookie names to `chaoxing.com` / `/` (non-hostOnly), matching
         * `ChaoxingCookieNormalizer.normalize` in Dart.
         */
        fun normalizeCandidate(raw: List<ChaoxingStoredCookie>): List<ChaoxingStoredCookie>? {
            val cleaned = raw.map {
                val normalizedSameSite = when (it.sameSite?.lowercase()) {
                    "lax" -> "Lax"
                    "strict" -> "Strict"
                    "none" -> if (it.secure) "None" else null
                    else -> null
                }
                it.copy(
                    domain = it.domain.lowercase(),
                    path = it.path.ifBlank { "/" },
                    sameSite = normalizedSameSite,
                )
            }.filter { it.value.isNotEmpty() }
            try {
                ChaoxingRootCookieCodec.encode(cleaned)
            } catch (_: IllegalArgumentException) {
                return null
            }
            val deduped = LinkedHashMap<String, ChaoxingStoredCookie>()
            for (cookie in cleaned) {
                val bareDomain = cookie.domain.trimStart('.')
                if (bareDomain != "chaoxing.com" && !bareDomain.endsWith(".chaoxing.com")) return null
                val isSharedAuth = cookie.name in ChaoxingSetCookieParser.PROTECTED_ROOT_AUTH_COOKIE_NAMES
                val normalized = if (isSharedAuth) {
                    cookie.copy(domain = "chaoxing.com", hostOnly = false, path = "/")
                } else {
                    cookie.copy(domain = bareDomain)
                }
                val key = "${normalized.name}|${normalized.domain}|${normalized.hostOnly}|${normalized.path}"
                deduped[key] = normalized
            }
            val list = deduped.values.toList()
            return try {
                ChaoxingRootCookieCodec.encode(list)
                list
            } catch (_: IllegalArgumentException) {
                null
            }
        }

        internal fun hasExactResultOneAndChannelList(body: String): Boolean {
            val root = try {
                Json.parseToJsonElement(body) as? JsonObject
            } catch (_: kotlinx.serialization.SerializationException) {
                null
            } catch (_: IllegalArgumentException) {
                null
            } ?: return false
            val result = root["result"] as? JsonPrimitive ?: return false
            if (result.isString || result.content != "1") return false
            return root["channelList"] is JsonArray
        }

        private fun probeGuard(uid: String, serviceId: String): SessionScopeGuard = SessionScopeGuard(
            providerId = ChaoxingSessionProvider.id,
            processBootId = "chaoxing-candidate-probe",
            ownerTag = "KMP",
            ownerGeneration = 1L,
            accountKey = "chaoxing-candidate:$uid",
            identityEpoch = "candidate-probe-$uid",
            accountRevision = 1L,
            privacyEpoch = 0L,
            serviceId = serviceId,
            scopeKey = "/",
            serviceGeneration = 1L,
            routeGeneration = 0L,
            cacheGeneration = 0L,
        )

        private fun reasonForAuthorityCode(code: CampusAuthorityCode): SessionRequestFailureReason = when (code) {
            CampusAuthorityCode.ACCOUNT_REVISION_CONFLICT,
            CampusAuthorityCode.STALE_GUARD,
            CampusAuthorityCode.STALE_AUTHORITY,
            -> SessionRequestFailureReason.GUARD_NOT_CURRENT
            CampusAuthorityCode.PRIVACY_NOT_GRANTED -> SessionRequestFailureReason.PRIVACY_BLOCKED
            else -> SessionRequestFailureReason.UNKNOWN
        }

        private fun freshIdentityEpoch(): String {
            val bytes = ByteArray(16).also { Random.Default.nextBytes(it) }
            val hex = bytes.joinToString("") { (it.toInt() and 0xFF).toString(16).padStart(2, '0') }
            return "cx-epoch-$hex"
        }
    }

    /**
     * Pre-install candidate probes cannot pass through the authority's
     * `isBridgeGuardCurrent` because the candidate account is not installed yet.
     * This local authority enforces immutable contracts, read-only GET method,
     * exact target host, and network policy. Cookie tickets are still issued
     * and settled through the real [SessionCookieJar] by [SessionRequestEngine].
     */
    private class CandidateProbeDispatchAuthority(
        private val authority: ChaoxingAuthorityService,
        private val globalPrivacyGate: moe.rinn.mychu.shared.session.core.SessionGlobalPrivacyGate?,
    ) : SessionDispatchAuthority {
        override val providerId: SessionProviderId = ChaoxingSessionProvider.id
        private val mutex = Mutex()
        private val active = mutableMapOf<Long, SessionDispatchAdmission>()
        private var nextId = 0L

        private suspend fun isPrivacyBlocked(): Boolean {
            if (globalPrivacyGate?.isBlocked() == true) return true
            val snap = authority.snapshot()
            return snap.privacyState != moe.rinn.mychu.shared.campus.authority.CampusPrivacyState.GRANTED ||
                snap.privacyCleanupStepsDone > 0 || snap.cleanupKind != null
        }

        override suspend fun isBlocked(): Boolean = isPrivacyBlocked()

        override suspend fun admitDispatch(
            guard: SessionScopeGuard,
            contract: SessionOperationContract,
            request: SessionHttpRequest,
            reservation: suspend () -> SessionDispatchReservation,
        ): SessionAdmissionDecision {
            if (isPrivacyBlocked()) {
                return SessionAdmissionDecision.Rejected(SessionRequestFailureReason.PRIVACY_BLOCKED)
            }
            if (guard.providerId != providerId || contract.key != guard.operationKey || !contract.matches(request)) {
                return SessionAdmissionDecision.Rejected(SessionRequestFailureReason.OPERATION_SCOPE_MISMATCH)
            }
            if (request.method != SessionHttpMethod.GET) {
                return SessionAdmissionDecision.Rejected(SessionRequestFailureReason.OPERATION_SCOPE_MISMATCH)
            }
            val reserved = try {
                reservation()
            } catch (cancelled: kotlinx.coroutines.CancellationException) {
                throw cancelled
            } catch (_: IllegalStateException) {
                return SessionAdmissionDecision.Rejected(SessionRequestFailureReason.PERSISTENCE_FAILED)
            } catch (_: IllegalArgumentException) {
                return SessionAdmissionDecision.Rejected(SessionRequestFailureReason.PERSISTENCE_FAILED)
            }
            if (isPrivacyBlocked()) {
                return SessionAdmissionDecision.Rejected(SessionRequestFailureReason.PRIVACY_BLOCKED)
            }
            val admission = mutex.withLock {
                nextId += 1L
                val entry = SessionDispatchAdmission(nextId, guard, contract.effect, request)
                active[nextId] = entry
                entry
            }
            return SessionAdmissionDecision.Admitted(admission, reserved.cookieTicket, null)
        }

        override suspend fun <T> settleDispatch(
            admission: SessionDispatchAdmission,
            settlement: suspend () -> T,
        ): SessionSettlementOutcome<T> {
            val removed = mutex.withLock {
                if (active.remove(admission.admissionId) != admission) null else true
            }
            if (removed != true) return SessionSettlementOutcome.WaiterNotLive
            if (isPrivacyBlocked()) return SessionSettlementOutcome.PrivacyBlocked
            return SessionSettlementOutcome.Applied(settlement())
        }

        override suspend fun abandonDispatch(admission: SessionDispatchAdmission) {
            mutex.withLock { active.remove(admission.admissionId) }
        }

        override suspend fun <T> withCurrentAllowed(guard: SessionScopeGuard, block: suspend () -> T): T? =
            if (guard.providerId == providerId && !isPrivacyBlocked()) block() else null
    }
}

internal object ChaoxingCookieHeaderBuilder {
    fun headerFor(cookies: List<ChaoxingStoredCookie>, url: SessionUrl, nowMs: Long): String {
        val matching = cookies.filter { ChaoxingRootMaterializer.cookieMatchesUrl(it, url, nowMs) }
            .sortedByDescending { it.path.length }
        val seen = LinkedHashSet<String>()
        val parts = ArrayList<String>()
        for (cookie in matching) {
            if (!seen.add(cookie.name)) continue
            parts += "${cookie.name}=${cookie.value}"
        }
        return parts.joinToString("; ")
    }

    fun mergeCookieEvents(
        existing: List<ChaoxingStoredCookie>,
        events: List<SessionSetCookieEvent>,
        nowMs: Long,
    ): List<ChaoxingStoredCookie> {
        val map = LinkedHashMap<String, ChaoxingStoredCookie>()
        for (c in existing) map["${c.name}|${c.domain}|${c.path}"] = c
        for (event in events) {
            val id = event.identity
            val key = "${id.name}|${id.domain}|${id.path}"
            if (event.delete) {
                map.remove(key)
            } else {
                val maxAge = event.maxAgeSeconds
                val expires = when {
                    maxAge != null && maxAge > 0 -> nowMs + maxAge * 1000L
                    maxAge != null && maxAge <= 0 -> nowMs
                    else -> event.expiresAtEpochMs
                }
                if (expires != null && expires <= nowMs) {
                    map.remove(key)
                } else {
                    map[key] = ChaoxingStoredCookie(
                        name = id.name,
                        value = event.value,
                        domain = id.domain,
                        hostOnly = id.hostOnly,
                        path = id.path,
                        expiresAtEpochMs = expires,
                        secure = event.secure,
                        httpOnly = event.httpOnly,
                        sameSite = event.sameSite,
                    )
                }
            }
        }
        return map.values.toList()
    }
}

// ---------------------------------------------------------------------------
// Library seat bootstrap (C0 review hard constraint #3)
// ---------------------------------------------------------------------------

internal sealed interface LibrarySeatBootstrapResult {
    data object Ready : LibrarySeatBootstrapResult
    data object AuthenticationRequired : LibrarySeatBootstrapResult
    data class Failed(val code: ChaoxingHostFailureCode) : LibrarySeatBootstrapResult
}

/**
 * Explicit, single-flight library seat bootstrap coordinator.
 *
 * - Uses [SessionAuthFlightRegistry] so concurrent callers for the same guard
 *   and seat kind share one physical bootstrap flight.
 * - Sends explicit GET requests through the transport (never lets
 *   `SessionRequestEngine` or OkHttp implicitly follow 3xx), materializing
 *   cookies via [ChaoxingRootMaterializer] and committing non-protected
 *   service cookies into `SessionCookieJar` with per-hop tickets.
 * - Maximum 3 hops on `reserve.chaoxing.com` explicit whitelist edges; a
 *   `passport2` host or `/login` path immediately reports
 *   AUTHENTICATION_REQUIRED.
 * - Session readiness requires `JSESSIONID`, `oa_uid == verifiedUid` and
 *   `oa_enc` matching the target summary URL.
 * - Failures only return typed errors and NEVER mutate root vault cookies or
 *   disturb the main Chaoxing session.
 */
internal class LibrarySeatBootstrapCoordinator(
    private val transport: SessionHttpTransport,
    private val rootMaterializer: ChaoxingRootMaterializer,
    private val cookieJar: SessionCookieJar,
    private val authFlightRegistry: SessionAuthFlightRegistry,
    private val dispatchAuthority: SessionDispatchAuthority,
    private val networkPolicy: SessionNetworkPolicy = ChaoxingServiceCatalog.networkPolicy(),
    private val nowMs: () -> Long = ::sessionNowEpochMs,
) {
    private val seqMutex = Mutex()
    private var waiterSeq = 0L

    suspend fun ensureSession(
        guard: SessionScopeGuard,
        kind: ChaoxingLibrarySeatKind,
        verifiedUid: String,
        force: Boolean = false,
    ): LibrarySeatBootstrapResult {
        if (guard.providerId != ChaoxingSessionProvider.id || !ChaoxingSessionProvider.isValidUid(verifiedUid)) {
            return LibrarySeatBootstrapResult.Failed(ChaoxingHostFailureCode.INVALID_ARGUMENT)
        }
        if (!force && hasLibrarySeatSession(guard, kind, verifiedUid)) {
            return LibrarySeatBootstrapResult.Ready
        }
        val waiterId = nextWaiterId()
        val flight = authFlightRegistry.join(
            guard = guard,
            purpose = "library-seat-bootstrap:${kind.seatId}",
            waiterId = waiterId,
        ) {
            executeBootstrapFlight(guard, kind, verifiedUid)
        }
        return when (flight) {
            is SessionAuthFlightResult.Success -> when (flight.value) {
                FLIGHT_OK -> LibrarySeatBootstrapResult.Ready
                FLIGHT_AUTH -> LibrarySeatBootstrapResult.AuthenticationRequired
                FLIGHT_BLOCKED -> LibrarySeatBootstrapResult.Failed(ChaoxingHostFailureCode.PRIVACY_BLOCKED)
                else -> LibrarySeatBootstrapResult.Failed(ChaoxingHostFailureCode.UNAVAILABLE)
            }
            is SessionAuthFlightResult.Failed -> when (flight.reason) {
                SessionAuthFlightFailureReason.PRIVACY_BLOCKED ->
                    LibrarySeatBootstrapResult.Failed(ChaoxingHostFailureCode.PRIVACY_BLOCKED)
                SessionAuthFlightFailureReason.GUARD_NOT_CURRENT,
                SessionAuthFlightFailureReason.CANCELLED,
                -> LibrarySeatBootstrapResult.Failed(ChaoxingHostFailureCode.STALE_GUARD)
                SessionAuthFlightFailureReason.TIMEOUT,
                SessionAuthFlightFailureReason.EXECUTION_FAILED,
                -> LibrarySeatBootstrapResult.Failed(ChaoxingHostFailureCode.UNAVAILABLE)
            }
        }
    }

    suspend fun hasLibrarySeatSession(
        guard: SessionScopeGuard,
        kind: ChaoxingLibrarySeatKind,
        verifiedUid: String,
    ): Boolean {
        if (guard.providerId != ChaoxingSessionProvider.id) return false
        if (guard.serviceId != ChaoxingServiceId.LIBRARY_SEAT.value || guard.scopeKey != "/") return false
        val targetUrl = ChaoxingServiceCatalog.librarySeatSummaryUrl(kind)
        val probeRequest = SessionHttpRequest(
            providerId = ChaoxingSessionProvider.id,
            serviceId = guard.serviceId,
            scopeKey = guard.scopeKey,
            method = SessionHttpMethod.GET,
            url = targetUrl,
        )
        val now = nowMs()
        val jsession = cookieJar.cookieValueFor(guard, probeRequest, "JSESSIONID", now)
        val oaUid = cookieJar.cookieValueFor(guard, probeRequest, "oa_uid", now)
        val oaEnc = cookieJar.cookieValueFor(guard, probeRequest, "oa_enc", now)
        return !jsession.isNullOrEmpty() && oaUid == verifiedUid && !oaEnc.isNullOrEmpty()
    }

    private suspend fun executeBootstrapFlight(
        guard: SessionScopeGuard,
        kind: ChaoxingLibrarySeatKind,
        verifiedUid: String,
    ): String {
        if (hasLibrarySeatSession(guard, kind, verifiedUid)) return FLIGHT_OK
        var currentUrl = ChaoxingServiceCatalog.librarySeatBootstrapUrl(kind)
        val serviceId = ChaoxingServiceId.LIBRARY_SEAT.value
        var previousTicket: moe.rinn.mychu.shared.session.core.SessionCookieWriteTicket? = null

        for (hopSeq in 0 until MAX_BOOTSTRAP_HOPS) {
            val request = SessionHttpRequest(
                providerId = ChaoxingSessionProvider.id,
                serviceId = serviceId,
                scopeKey = "/",
                method = SessionHttpMethod.GET,
                url = currentUrl,
                headers = listOf(
                    SessionHttpHeader("Accept", "application/json, text/javascript, */*; q=0.01"),
                    SessionHttpHeader("X-Requested-With", "XMLHttpRequest"),
                ),
            )
            val materialized = rootMaterializer.materialize(guard, request, nowMs())
            if (networkPolicy.evaluateRequest(materialized) !is SessionNetworkDecision.Allowed) {
                return FLIGHT_NETWORK
            }

            // 1. Issue (or advance) ticket INSIDE authority guard/privacy critical section BEFORE sending.
            val prevTicket = previousTicket
            val ticketIssued: moe.rinn.mychu.shared.session.core.SessionCookieWriteTicket? =
                dispatchAuthority.withCurrentAllowed(guard) {
                    if (hopSeq == 0 || prevTicket == null) {
                        cookieJar.issueDispatchTicket(guard, materialized)
                    } else {
                        try {
                            cookieJar.nextHopTicket(prevTicket, materialized, hopSeq.toLong())
                        } catch (_: IllegalArgumentException) {
                            // Previous hop's ticket was already committed/consumed at settlement;
                            // advance with a freshly issued ticket bound to this hop's exact URL.
                            cookieJar.issueDispatchTicket(guard, materialized, hopSeq.toLong())
                        }
                    }
                }
            if (ticketIssued == null) {
                // Guard no longer current or privacy blocked: zero network send.
                return FLIGHT_BLOCKED
            }
            val ticket = ticketIssued

            // 2. Physical send; on cancellation/failure abandon ticket in NonCancellable before exiting.
            val outcome = try {
                transport.execute(materialized)
            } catch (cancelled: kotlinx.coroutines.CancellationException) {
                kotlinx.coroutines.withContext(kotlinx.coroutines.NonCancellable) {
                    cookieJar.abandonTicket(ticket)
                }
                throw cancelled
            } catch (_: IllegalStateException) {
                kotlinx.coroutines.withContext(kotlinx.coroutines.NonCancellable) {
                    cookieJar.abandonTicket(ticket)
                }
                return FLIGHT_NETWORK
            } catch (_: IllegalArgumentException) {
                kotlinx.coroutines.withContext(kotlinx.coroutines.NonCancellable) {
                    cookieJar.abandonTicket(ticket)
                }
                return FLIGHT_NETWORK
            }
            val response = when (outcome) {
                is SessionTransportOutcome.Response -> outcome.response
                is SessionTransportOutcome.Failure -> {
                    kotlinx.coroutines.withContext(kotlinx.coroutines.NonCancellable) {
                        cookieJar.abandonTicket(ticket)
                    }
                    return FLIGHT_NETWORK
                }
            }

            // 3. Commit cookies INSIDE authority guard/privacy critical section; late response for a
            // stale guard / withdrawn privacy is never written into cookieJar.
            val commitResult: SessionCookieCommitResult? = dispatchAuthority.withCurrentAllowed(guard) {
                val parsedCookies = ChaoxingSetCookieParser.parse(response.headers, currentUrl)
                cookieJar.commit(ticket, guard, parsedCookies.acceptedEvents, nowMs())
            }
            if (commitResult == null) {
                kotlinx.coroutines.withContext(kotlinx.coroutines.NonCancellable) {
                    cookieJar.abandonTicket(ticket)
                }
                return FLIGHT_BLOCKED
            }
            if (commitResult !is SessionCookieCommitResult.Applied) {
                cookieJar.abandonTicket(ticket)
                return FLIGHT_NETWORK
            }
            previousTicket = ticket

            if (hasLibrarySeatSession(guard, kind, verifiedUid)) return FLIGHT_OK

            // Only 3xx may advance to a next explicit hop. Any non-3xx (e.g. HTTP 200 without the
            // required session cookies, or 401) stops immediately — never repeat GETs on the same URL.
            if (response.statusCode !in 300..399) {
                return when (ChaoxingResponseClassifier.classifyKind(response)) {
                    ChaoxingResponseKind.AUTHENTICATION_REQUIRED -> FLIGHT_AUTH
                    else -> FLIGHT_NETWORK
                }
            }

            val location = ChaoxingResponseClassifier.locationHeader(response) ?: return FLIGHT_NETWORK
            val next = resolveLocation(currentUrl, location) ?: return FLIGHT_NETWORK
            val lowerPath = next.path.lowercase()
            if (next.host.contains("passport2") || "/login" in lowerPath) {
                return FLIGHT_AUTH
            }
            if (next.scheme != "https" || next.host != ChaoxingServiceCatalog.RESERVE_HOST ||
                next.path !in EXPLICIT_BOOTSTRAP_PATHS
            ) {
                return FLIGHT_NETWORK
            }
            if (networkPolicy.evaluateExplicitHop(currentUrl, next, SessionHttpMethod.GET, serviceId) !is
                SessionNetworkDecision.Allowed
            ) {
                return FLIGHT_NETWORK
            }
            currentUrl = next
        }
        return FLIGHT_NETWORK
    }

    private suspend fun nextWaiterId(): String = seqMutex.withLock {
        waiterSeq += 1L
        "cx-lib-waiter-$waiterSeq-${Random.Default.nextInt(100_000)}"
    }

    private fun resolveLocation(base: SessionUrl, location: String): SessionUrl? {
        val trimmed = location.trim()
        if (trimmed.isEmpty()) return null
        if (trimmed.startsWith("https://")) return SessionUrl.parse(trimmed)
        if (trimmed.startsWith("http://")) return null
        if (trimmed.startsWith("//")) return SessionUrl.parse("https:$trimmed")
        if (trimmed.startsWith("/")) return SessionUrl.parse("https://${base.host}$trimmed")
        val dir = base.path.substringBeforeLast('/', "/")
        return SessionUrl.parse("https://${base.host}$dir/$trimmed")
    }

    companion object {
        const val MAX_BOOTSTRAP_HOPS: Int = 3
        private const val FLIGHT_OK = "ready"
        private const val FLIGHT_AUTH = "auth"
        private const val FLIGHT_NETWORK = "unavailable"
        private const val FLIGHT_BLOCKED = "blocked"

        val EXPLICIT_BOOTSTRAP_PATHS: Set<String> = setOf(
            "/front/apps/seatengine/index",
            "/data/apps/seatengine/index",
        )
    }
}
