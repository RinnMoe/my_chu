package moe.rinn.mychu.shared.chaoxing.host

import moe.rinn.mychu.shared.campus.authority.CampusAuthorityCode
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityCommandResult
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityIdSource
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityJournalStore
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityLeasePort
import moe.rinn.mychu.shared.campus.authority.CampusAuthorityOwner
import moe.rinn.mychu.shared.campus.authority.CampusAuthoritySnapshot
import moe.rinn.mychu.shared.campus.authority.CampusAuthoritySwitchPort
import moe.rinn.mychu.shared.campus.authority.CampusCredentialVault
import moe.rinn.mychu.shared.campus.authority.CampusLegacyNamespaceProbe
import moe.rinn.mychu.shared.campus.authority.CampusPrivacyCleanupPort
import moe.rinn.mychu.shared.campus.authority.CampusScopedStorePort
import moe.rinn.mychu.shared.campus.authority.UnavailableCampusAuthorityLeasePort
import moe.rinn.mychu.shared.campus.authority.UnavailableCampusScopedStorePort
import moe.rinn.mychu.shared.campus.authority.UnverifiedCampusAuthoritySwitchPort
import moe.rinn.mychu.shared.campus.authority.UnverifiedCampusLegacyNamespaceProbe
import moe.rinn.mychu.shared.campus.authority.UnverifiedCampusPrivacyCleanupPort
import moe.rinn.mychu.shared.chaoxing.auth.ChaoxingLoginCandidate
import moe.rinn.mychu.shared.chaoxing.auth.ChaoxingRootCookieReader
import moe.rinn.mychu.shared.chaoxing.auth.ChaoxingRootMaterializer
import moe.rinn.mychu.shared.chaoxing.auth.ChaoxingSessionVerifier
import moe.rinn.mychu.shared.chaoxing.auth.ChaoxingVerifyResult
import moe.rinn.mychu.shared.chaoxing.auth.LibrarySeatBootstrapCoordinator
import moe.rinn.mychu.shared.chaoxing.auth.LibrarySeatBootstrapResult
import moe.rinn.mychu.shared.chaoxing.auth.VaultChaoxingRootCookieReader
import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingAuthorityService
import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingScopeGuardFactory
import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingSessionProvider
import moe.rinn.mychu.shared.chaoxing.transport.ChaoxingOperationId
import moe.rinn.mychu.shared.chaoxing.transport.ChaoxingParseResult
import moe.rinn.mychu.shared.chaoxing.transport.ChaoxingPayloadParsers
import moe.rinn.mychu.shared.chaoxing.transport.ChaoxingResponseClassifier
import moe.rinn.mychu.shared.chaoxing.transport.ChaoxingServiceCatalog
import moe.rinn.mychu.shared.chaoxing.transport.ChaoxingServiceId
import moe.rinn.mychu.shared.chaoxing.transport.ChaoxingSetCookieParser
import moe.rinn.mychu.shared.chaoxing.webview.ChaoxingWebViewLeaseBroker
import moe.rinn.mychu.shared.chaoxing.webview.ChaoxingWebViewNavigationPolicy
import moe.rinn.mychu.shared.session.core.SessionAuthFlightRegistry
import moe.rinn.mychu.shared.session.core.SessionConcurrencyGovernor
import moe.rinn.mychu.shared.session.core.SessionCookieJar
import moe.rinn.mychu.shared.session.core.SessionDurableStateStore
import moe.rinn.mychu.shared.session.core.SessionGlobalPrivacyGate
import moe.rinn.mychu.shared.session.core.SessionHttpHeader
import moe.rinn.mychu.shared.session.core.SessionHttpMethod
import moe.rinn.mychu.shared.session.core.SessionHttpRequest
import moe.rinn.mychu.shared.session.core.SessionHttpResponse
import moe.rinn.mychu.shared.session.core.SessionHttpTransport
import moe.rinn.mychu.shared.session.core.SessionNetworkPolicy
import moe.rinn.mychu.shared.session.core.SessionReadOperation
import moe.rinn.mychu.shared.session.core.SessionReadOutcome
import moe.rinn.mychu.shared.session.core.SessionReconciliationLedger
import moe.rinn.mychu.shared.session.core.SessionReconciliationSnapshot
import moe.rinn.mychu.shared.session.core.SessionRequestEngine
import moe.rinn.mychu.shared.session.core.SessionRequestFailureReason
import moe.rinn.mychu.shared.session.core.SessionScopeGuard
import moe.rinn.mychu.shared.session.core.SessionTransportFailureKind
import moe.rinn.mychu.shared.session.core.SessionTransportOutcome
import moe.rinn.mychu.shared.session.core.SessionUrl
import moe.rinn.mychu.shared.session.core.sessionNowEpochMs
import moe.rinn.mychu.shared.session.host.SessionAuthorityDispatchBridge

internal data class ChaoxingIsolatedHostConfig(
    val journalStore: CampusAuthorityJournalStore,
    val vault: CampusCredentialVault,
    val transport: SessionHttpTransport,
    val legacyProbe: CampusLegacyNamespaceProbe = UnverifiedCampusLegacyNamespaceProbe,
    val switchPort: CampusAuthoritySwitchPort = UnverifiedCampusAuthoritySwitchPort,
    val privacyPort: CampusPrivacyCleanupPort = UnverifiedCampusPrivacyCleanupPort,
    val scopedPort: CampusScopedStorePort = UnavailableCampusScopedStorePort,
    val leasePort: CampusAuthorityLeasePort = UnavailableCampusAuthorityLeasePort,
    val ids: CampusAuthorityIdSource? = null,
    val nowMs: () -> Long = ::sessionNowEpochMs,
    val rootCookieReader: ChaoxingRootCookieReader? = null,
    val reconciliationDurableStore: SessionDurableStateStore<SessionReconciliationSnapshot>? = null,
    val webViewCleanup: suspend (Boolean) -> Boolean = { true },
    val extraApprovedLoginWebViewRules: List<Pair<String, String>> = emptyList(),
    val globalPrivacyGate: SessionGlobalPrivacyGate? = null,
)

internal object UnavailableChaoxingHttpTransport : SessionHttpTransport {
    override suspend fun execute(request: SessionHttpRequest): SessionTransportOutcome =
        SessionTransportOutcome.Failure(SessionTransportFailureKind.UNAVAILABLE, definitelyNotSent = true)
}

/**
 * Independent Chaoxing host composition root.
 *
 * Owns its own S2 primitives (governor, network policy, cookie jar with
 * `rootCookieDomains = emptySet()` per C0 hard constraint #2, auth-flight
 * registry, reconciliation ledger), its own [ChaoxingAuthorityService], bridge,
 * WebView lease broker and library bootstrap coordinator. It is never wired
 * into `SharedAppContainer`, `AppContainer`, `MainActivity` or Pigeon.
 */
internal class ChaoxingIsolatedHostComposition(
    private val config: ChaoxingIsolatedHostConfig,
) : ChaoxingTypedHostPort {
    private val defaultAuthorityIds = object : CampusAuthorityIdSource {
        private var seq = 0L
        override fun nextHex(byteCount: Int): String {
            seq += 1L
            return "cx${config.nowMs().toString(16)}$seq".padEnd(byteCount * 2, '0').take(byteCount * 2)
        }
    }

    private val authorityService = ChaoxingAuthorityService(
        journalStore = config.journalStore,
        vault = config.vault,
        legacyProbe = config.legacyProbe,
        switchPort = config.switchPort,
        privacyPort = config.privacyPort,
        scopedPort = config.scopedPort,
        leasePort = config.leasePort,
        ids = config.ids ?: defaultAuthorityIds,
        nowMs = config.nowMs,
    )

    private val governor = SessionConcurrencyGovernor()
    private val networkPolicy: SessionNetworkPolicy = ChaoxingServiceCatalog.networkPolicy(config.nowMs)

    /** Hard constraint #2: never put `chaoxing.com` into `rootCookieDomains`. */
    private val cookieJar = SessionCookieJar(
        providerId = ChaoxingSessionProvider.id,
        rootCookieDomains = emptySet(),
    )
    private val reconciliationLedger = SessionReconciliationLedger(
        providerId = ChaoxingSessionProvider.id,
        durableStore = config.reconciliationDurableStore,
    )
    private val dispatchBridge = SessionAuthorityDispatchBridge(
        providerId = ChaoxingSessionProvider.id,
        authorityPort = authorityService,
        globalPrivacyGate = config.globalPrivacyGate,
    )
    private val authFlightRegistry = SessionAuthFlightRegistry(
        providerId = ChaoxingSessionProvider.id,
        authority = dispatchBridge,
        governor = governor,
    )
    private val requestEngine = SessionRequestEngine(
        providerId = ChaoxingSessionProvider.id,
        dispatchAuthority = dispatchBridge,
        networkPolicy = networkPolicy,
        cookieJar = cookieJar,
        governor = governor,
        transport = config.transport,
        reconciliationLedger = reconciliationLedger,
        nowMs = config.nowMs,
    )

    private val rootMaterializer = ChaoxingRootMaterializer(
        cookieJar = cookieJar,
        rootCookieReader = config.rootCookieReader ?: VaultChaoxingRootCookieReader(
            vault = config.vault,
            isGuardCurrent = { guard ->
                config.globalPrivacyGate?.isBlocked() != true &&
                    authorityService.isGuardCurrentForTrustedSeed(guard)
            },
        ),
        nowMs = config.nowMs,
    )

    private val libraryBootstrapCoordinator = LibrarySeatBootstrapCoordinator(
        transport = config.transport,
        rootMaterializer = rootMaterializer,
        cookieJar = cookieJar,
        authFlightRegistry = authFlightRegistry,
        dispatchAuthority = dispatchBridge,
        networkPolicy = networkPolicy,
        nowMs = config.nowMs,
    )

    val webViewLeaseBroker: ChaoxingWebViewLeaseBroker = ChaoxingWebViewLeaseBroker(
        navigationPolicy = ChaoxingWebViewNavigationPolicy(config.extraApprovedLoginWebViewRules),
        platformCleanup = config.webViewCleanup,
        isGloballyPrivacyBlocked = { config.globalPrivacyGate?.isBlocked() == true },
    )

    private val verifier = ChaoxingSessionVerifier(
        authority = authorityService,
        transport = config.transport,
        globalPrivacyGate = config.globalPrivacyGate,
        nowMs = config.nowMs,
    )

    suspend fun open(): CampusAuthorityCode = authorityService.open().code
    suspend fun recover(): CampusAuthorityCode = authorityService.recover().code
    suspend fun snapshot(): CampusAuthoritySnapshot = authorityService.snapshot()
    suspend fun grantConsent(version: String, hash: String): CampusAuthorityCommandResult {
        val result = authorityService.grantConsent(version, hash)
        if (result.code == CampusAuthorityCode.OK) {
            webViewLeaseBroker.onPrivacyRestored()
        }
        return result
    }
    suspend fun upgradeConsent(version: String, hash: String): CampusAuthorityCommandResult {
        val result = authorityService.upgradeConsent(version, hash)
        if (result.code == CampusAuthorityCode.OK) {
            webViewLeaseBroker.onPrivacyRestored()
        }
        return result
    }
    suspend fun beginPrivacyWithdrawal(): CampusAuthorityCommandResult {
        webViewLeaseBroker.onPrivacyBlocked()
        return authorityService.beginPrivacyWithdrawal()
    }
    suspend fun switchOwner(targetOwner: CampusAuthorityOwner): CampusAuthorityCommandResult {
        val result = authorityService.switchOwner(targetOwner)
        if (result.code == CampusAuthorityCode.OK) webViewLeaseBroker.onAccountOrOwnerInvalidated()
        return result
    }
    suspend fun signOutAccount(): CampusAuthorityCommandResult {
        val result = authorityService.signOutAccount()
        if (result.code == CampusAuthorityCode.OK) webViewLeaseBroker.onAccountOrOwnerInvalidated()
        return result
    }

    suspend fun verifyAndInstallCandidate(candidate: ChaoxingLoginCandidate): ChaoxingVerifyResult {
        return verifier.verifyAndInstall(candidate)
    }

    suspend fun captureGuard(
        serviceId: ChaoxingServiceId,
        scopeKey: String = "/",
    ): SessionScopeGuard? {
        val fence = authorityService.captureFence(serviceId.value, scopeKey).fence ?: return null
        return ChaoxingScopeGuardFactory.fromFence(fence)
    }

    internal val coordinator: LibrarySeatBootstrapCoordinator get() = libraryBootstrapCoordinator
    internal val materializer: ChaoxingRootMaterializer get() = rootMaterializer
    internal val jar: SessionCookieJar get() = cookieJar
    internal val policy: SessionNetworkPolicy get() = networkPolicy

    // ------------------------------------------------------------------
    // 6 typed read operations (all read-only, zero writes)
    // ------------------------------------------------------------------

    override suspend fun courses(): ChaoxingTypedReadResult {
        val uid = currentVerifiedUid()
        val url = ChaoxingServiceCatalog.coursesUrl(uid)
        val response = fetch(ChaoxingOperationId.COURSES, url, service = ChaoxingServiceId.COURSES)
            .let { it as? SessionHttpResponse ?: return mapFailureOrError(it) }
        return when (val parsed = ChaoxingPayloadParsers.courses(response.body.decodeToString())) {
            is ChaoxingParseResult.Ok -> ChaoxingTypedReadResult.Courses(parsed.value)
            is ChaoxingParseResult.Failed -> ChaoxingTypedReadResult.Failed(parsed.code)
        }
    }

    override suspend fun assignments(): ChaoxingTypedReadResult {
        val url = ChaoxingServiceCatalog.assignmentsUrl
        val response = fetch(ChaoxingOperationId.ASSIGNMENTS, url, service = ChaoxingServiceId.ASSIGNMENTS)
            .let { it as? SessionHttpResponse ?: return mapFailureOrError(it) }
        return when (val parsed = ChaoxingPayloadParsers.tasks(response.body.decodeToString(), exams = false, nowMs = config.nowMs())) {
            is ChaoxingParseResult.Ok -> ChaoxingTypedReadResult.Assignments(parsed.value)
            is ChaoxingParseResult.Failed -> ChaoxingTypedReadResult.Failed(parsed.code)
        }
    }

    override suspend fun exams(): ChaoxingTypedReadResult {
        val url = ChaoxingServiceCatalog.examsUrl
        val response = fetch(ChaoxingOperationId.EXAMS, url, service = ChaoxingServiceId.EXAMS)
            .let { it as? SessionHttpResponse ?: return mapFailureOrError(it) }
        return when (val parsed = ChaoxingPayloadParsers.tasks(response.body.decodeToString(), exams = true, nowMs = config.nowMs())) {
            is ChaoxingParseResult.Ok -> ChaoxingTypedReadResult.Exams(parsed.value)
            is ChaoxingParseResult.Failed -> ChaoxingTypedReadResult.Failed(parsed.code)
        }
    }

    override suspend fun noticesPage(cursor: String?): ChaoxingTypedReadResult {
        if (!ChaoxingServiceCatalog.isValidCursor(cursor)) {
            return ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.INVALID_ARGUMENT)
        }
        val url = ChaoxingServiceCatalog.noticesPageUrl
        val body = ChaoxingServiceCatalog.buildNoticeListFormBody(cursor, ChaoxingServiceCatalog.east8YearAt(config.nowMs()))
        val extraHeaders = listOf(
            SessionHttpHeader("Content-Type", "application/x-www-form-urlencoded; charset=UTF-8"),
        )
        val response = fetch(
            ChaoxingOperationId.NOTICES_PAGE,
            url,
            service = ChaoxingServiceId.NOTICES,
            extraHeaders = extraHeaders,
            body = body,
        ).let { it as? SessionHttpResponse ?: return mapFailureOrError(it) }
        return when (val parsed = ChaoxingPayloadParsers.noticesPage(response.body.decodeToString(), cursor)) {
            is ChaoxingParseResult.Ok -> ChaoxingTypedReadResult.NoticesPage(parsed.value)
            is ChaoxingParseResult.Failed -> ChaoxingTypedReadResult.Failed(parsed.code)
        }
    }

    override suspend fun noticeDetail(noticeId: String): ChaoxingTypedReadResult {
        if (!ChaoxingServiceCatalog.isValidNoticeId(noticeId)) {
            return ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.INVALID_ARGUMENT)
        }
        val url = ChaoxingServiceCatalog.noticeDetailUrl(noticeId)
            ?: return ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.INVALID_ARGUMENT)
        val response = fetch(ChaoxingOperationId.NOTICE_DETAIL, url, service = ChaoxingServiceId.NOTICES)
            .let { it as? SessionHttpResponse ?: return mapFailureOrError(it) }
        return when (val parsed = ChaoxingPayloadParsers.noticeDetail(response.body.decodeToString())) {
            is ChaoxingParseResult.Ok -> ChaoxingTypedReadResult.NoticeDetail(parsed.value)
            is ChaoxingParseResult.Failed -> ChaoxingTypedReadResult.Failed(parsed.code)
        }
    }

    override suspend fun librarySeatSummary(seatKind: ChaoxingLibrarySeatKind): ChaoxingTypedReadResult {
        if (isPrivacyBlockedNow()) {
            return ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.PRIVACY_BLOCKED)
        }
        val uid = currentVerifiedUid()
            ?: return ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.NOT_SIGNED_IN)
        val guard = captureGuard(ChaoxingServiceId.LIBRARY_SEAT)
            ?: return ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.NOT_SIGNED_IN)

        if (!libraryBootstrapCoordinator.hasLibrarySeatSession(guard, seatKind, uid)) {
            val boot = libraryBootstrapCoordinator.ensureSession(guard, seatKind, uid)
            val bootFailure = bootFailureResult(boot)
            if (bootFailure != null) return bootFailure
        }

        val first = fetchLibrarySummaryOnce(guard, seatKind)
        val firstAuthFailure = first.isAuthenticationFailure()
        if (!firstAuthFailure) return first

        // Authentication invalid: re-bootstrap at most once, never touching main vault.
        val reBoot = libraryBootstrapCoordinator.ensureSession(guard, seatKind, uid, force = true)
        val reBootFailure = bootFailureResult(reBoot)
        if (reBootFailure != null) {
            return if (reBootFailure == ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.AUTHENTICATION_REQUIRED)) {
                ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.AUTHENTICATION_REQUIRED)
            } else {
                reBootFailure
            }
        }
        return fetchLibrarySummaryOnce(guard, seatKind)
    }

    private suspend fun fetchLibrarySummaryOnce(
        guard: SessionScopeGuard,
        seatKind: ChaoxingLibrarySeatKind,
    ): ChaoxingTypedReadResult {
        val url = ChaoxingServiceCatalog.librarySeatSummaryUrl(seatKind)
        val outcome = executeReadWithGuard(
            operation = ChaoxingOperationId.LIBRARY_SEAT_SUMMARY,
            guard = guard,
            url = url,
            body = null,
            extraHeaders = listOf(
                SessionHttpHeader("Accept", "application/json, text/javascript, */*; q=0.01"),
                SessionHttpHeader("X-Requested-With", "XMLHttpRequest"),
            ),
        )
        val response = (outcome as? SessionReadOutcome.Completed)?.response
            ?: return mapFailureOrError(outcome)
        return when (val parsed = ChaoxingPayloadParsers.librarySeatReservations(response.body.decodeToString(), seatKind)) {
            is ChaoxingParseResult.Ok ->
                ChaoxingTypedReadResult.LibrarySeatSummary(ChaoxingLibrarySeatSummaryDto(seatKind, parsed.value))
            is ChaoxingParseResult.Failed -> ChaoxingTypedReadResult.Failed(parsed.code)
        }
    }

    /** Hard write boundary: constant rejection code, zero transport dispatch. */
    override suspend fun executeWrite(): ChaoxingHostFailureCode =
        ChaoxingHostFailureCode.WRITE_FORBIDDEN_USE_WEBVIEW

    suspend fun executeWrite(operation: ChaoxingOperationId): ChaoxingTypedReadResult =
        ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.WRITE_FORBIDDEN_USE_WEBVIEW)

    suspend fun close() {
        authFlightRegistry.close()
        webViewLeaseBroker.close()
        authorityService.close()
    }

    // ------------------------------------------------------------------
    // Internals
    // ------------------------------------------------------------------

    internal suspend fun isGlobalPrivacyBlocked(): Boolean =
        config.globalPrivacyGate?.isBlocked() == true

    private suspend fun isPrivacyBlockedNow(): Boolean {
        if (config.globalPrivacyGate?.isBlocked() == true) return true
        val privacyState = authorityService.snapshot().privacyState
        return privacyState != null &&
            privacyState != moe.rinn.mychu.shared.campus.authority.CampusPrivacyState.GRANTED
    }

    private suspend fun fetch(
        operation: ChaoxingOperationId,
        url: SessionUrl,
        service: ChaoxingServiceId,
        extraHeaders: List<SessionHttpHeader> = emptyList(),
        body: ByteArray? = null,
    ): Any? {
        if (isPrivacyBlockedNow()) return ChaoxingHostFailureCode.PRIVACY_BLOCKED
        val guard = captureGuard(service) ?: return ChaoxingHostFailureCode.NOT_SIGNED_IN
        val outcome = executeReadWithGuard(operation, guard, url, body, extraHeaders)
        return (outcome as? SessionReadOutcome.Completed)?.response ?: outcome
    }

    private suspend fun executeReadWithGuard(
        operation: ChaoxingOperationId,
        guard: SessionScopeGuard,
        url: SessionUrl,
        body: ByteArray?,
        extraHeaders: List<SessionHttpHeader>,
    ): SessionReadOutcome {
        val contract = ChaoxingServiceCatalog.contractFor(operation, guard, url)
        val readOperation = SessionReadOperation(contract)
        return requestEngine.executeRead(
            operation = readOperation,
            materialize = { _, _ ->
                val raw = SessionHttpRequest(
                    providerId = ChaoxingSessionProvider.id,
                    serviceId = guard.serviceId,
                    scopeKey = guard.scopeKey,
                    method = operation.method,
                    url = url,
                    headers = extraHeaders,
                    body = body,
                )
                val materialized = try {
                    rootMaterializer.materialize(guard, raw, config.nowMs())
                } catch (_: IllegalArgumentException) {
                    return@executeRead null
                }
                moe.rinn.mychu.shared.session.core.SessionReadAttempt(
                    guard = guard,
                    request = materialized,
                    setCookieEvents = { response ->
                        ChaoxingSetCookieParser.parse(response.headers, url).acceptedEvents
                    },
                )
            },
            classifyResponse = { ChaoxingResponseClassifier.classify(it) },
        )
    }

    private suspend fun currentVerifiedUid(): String? {
        val accountKey = authorityService.snapshot().accountKey ?: return null
        if (!ChaoxingSessionProvider.isChaoxingAccountKey(accountKey)) return null
        val uid = accountKey.removePrefix("chaoxing-uid:")
        return uid.takeIf { ChaoxingSessionProvider.isValidUid(it) }
    }

    private fun bootFailureResult(boot: LibrarySeatBootstrapResult): ChaoxingTypedReadResult? = when (boot) {
        LibrarySeatBootstrapResult.Ready -> null
        LibrarySeatBootstrapResult.AuthenticationRequired ->
            ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.AUTHENTICATION_REQUIRED)
        is LibrarySeatBootstrapResult.Failed -> ChaoxingTypedReadResult.Failed(boot.code)
    }

    private fun Any?.isAuthenticationFailure(): Boolean {
        if (this is SessionReadOutcome.Failed) {
            return reason == SessionRequestFailureReason.AUTHENTICATION_REQUIRED
        }
        val result = this as? ChaoxingTypedReadResult ?: return false
        return result is ChaoxingTypedReadResult.Failed &&
            result.code == ChaoxingHostFailureCode.AUTHENTICATION_REQUIRED
    }

    private fun mapFailureOrError(outcome: Any?): ChaoxingTypedReadResult.Failed {
        val reason = (outcome as? SessionReadOutcome.Failed)?.reason
            ?: (outcome as? ChaoxingHostFailureCode)?.let { code ->
                return ChaoxingTypedReadResult.Failed(code)
            }
        val code = when (reason) {
            null, SessionRequestFailureReason.AUTHENTICATION_REQUIRED -> ChaoxingHostFailureCode.AUTHENTICATION_REQUIRED
            SessionRequestFailureReason.PRIVACY_BLOCKED -> ChaoxingHostFailureCode.PRIVACY_BLOCKED
            SessionRequestFailureReason.GUARD_NOT_CURRENT,
            SessionRequestFailureReason.OPERATION_SCOPE_MISMATCH,
            -> ChaoxingHostFailureCode.STALE_GUARD
            SessionRequestFailureReason.REDIRECT_REJECTED -> ChaoxingHostFailureCode.REDIRECT_REJECTED
            SessionRequestFailureReason.PROTOCOL_REJECTED -> ChaoxingHostFailureCode.VERIFICATION_REQUIRED
            else -> ChaoxingHostFailureCode.UNAVAILABLE
        }
        return ChaoxingTypedReadResult.Failed(code)
    }
}
