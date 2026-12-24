package moe.rinn.mychu.shared.session.core

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

internal fun sessionTestProvider(id: String): SessionProviderId =
    SessionProviderId.trustedHostBinding(id)

internal fun sessionTestGuard(
    providerId: SessionProviderId = sessionTestProvider("synthetic-a"),
    processBootId: String = "synthetic-boot",
    ownerTag: String = "KMP",
    ownerGeneration: Long = 1L,
    accountKey: String = "same-account",
    identityEpoch: String = "epoch-1",
    accountRevision: Long = 1L,
    privacyEpoch: Long = 0L,
    serviceId: String = "same-service",
    scopeKey: String = "/",
    serviceGeneration: Long = 1L,
    routeGeneration: Long = 0L,
    cacheGeneration: Long = 0L,
): SessionScopeGuard = SessionScopeGuard(
    providerId = providerId,
    processBootId = processBootId,
    ownerTag = ownerTag,
    ownerGeneration = ownerGeneration,
    accountKey = accountKey,
    identityEpoch = identityEpoch,
    accountRevision = accountRevision,
    privacyEpoch = privacyEpoch,
    serviceId = serviceId,
    scopeKey = scopeKey,
    serviceGeneration = serviceGeneration,
    routeGeneration = routeGeneration,
    cacheGeneration = cacheGeneration,
)

internal fun sessionTestUrl(raw: String): SessionUrl =
    requireNotNull(SessionUrl.parse(raw)) { "invalid test URL: $raw" }

internal fun sessionTestRequest(
    providerId: SessionProviderId,
    url: String = "https://api.example.test/v1/data",
    serviceId: String = "same-service",
    scopeKey: String = "/",
    method: SessionHttpMethod = SessionHttpMethod.GET,
    headers: List<SessionHttpHeader> = emptyList(),
    body: ByteArray? = null,
    timeoutMs: Long = 5_000L,
    maxResponseBodyBytes: Int = 1_048_576,
): SessionHttpRequest = SessionHttpRequest(
    providerId = providerId,
    serviceId = serviceId,
    scopeKey = scopeKey,
    method = method,
    url = sessionTestUrl(url),
    headers = headers,
    body = body,
    timeoutMs = timeoutMs,
    maxResponseBodyBytes = maxResponseBodyBytes,
)

internal class AtomicGuardAuthority(
    initial: SessionScopeGuard,
    val privacyGate: SessionGlobalPrivacyGate = SessionGlobalPrivacyGate(),
) : SessionDispatchAuthority {
    override val providerId: SessionProviderId = initial.providerId
    private val mutex = Mutex()
    private var current: SessionScopeGuard = initial
    private val activeAdmissions = mutableMapOf<Long, SessionDispatchAdmission>()
    private var nextAdmissionId = 0L

    override suspend fun isBlocked(): Boolean = privacyGate.isBlocked()

    override suspend fun admitDispatch(
        guard: SessionScopeGuard,
        contract: SessionOperationContract,
        request: SessionHttpRequest,
        reservation: suspend () -> SessionDispatchReservation,
    ): SessionAdmissionDecision = mutex.withLock {
        val decision = privacyGate.withAllowed {
            if (guard.providerId != providerId || guard != current) {
                return@withAllowed SessionAdmissionDecision.Rejected(
                    SessionRequestFailureReason.GUARD_NOT_CURRENT,
                )
            }
            if (contract.key != guard.operationKey || !contract.matches(request)) {
                return@withAllowed SessionAdmissionDecision.Rejected(
                    SessionRequestFailureReason.OPERATION_SCOPE_MISMATCH,
                )
            }
            val reserved = try {
                reservation()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Throwable) {
                return@withAllowed SessionAdmissionDecision.Rejected(
                    SessionRequestFailureReason.PERSISTENCE_FAILED,
                )
            }
            nextAdmissionId += 1L
            val admission = SessionDispatchAdmission(
                admissionId = nextAdmissionId,
                guard = guard,
                effect = contract.effect,
                request = request,
            )
            activeAdmissions[admission.admissionId] = admission
            SessionAdmissionDecision.Admitted(
                admission = admission,
                cookieTicket = reserved.cookieTicket,
                reconciliationRecordId = reserved.reconciliationRecordId,
            )
        } ?: SessionAdmissionDecision.Rejected(SessionRequestFailureReason.PRIVACY_BLOCKED)
        decision
    }

    override suspend fun <T> settleDispatch(
        admission: SessionDispatchAdmission,
        settlement: suspend () -> T,
    ): SessionSettlementOutcome<T> = mutex.withLock {
        val registered = activeAdmissions.remove(admission.admissionId)
        if (registered != admission) {
            return@withLock SessionSettlementOutcome.WaiterNotLive
        }
        if (admission.guard != current) {
            return@withLock SessionSettlementOutcome.GuardNotCurrent
        }
        privacyGate.withAllowed { settlement() }
            ?.let { SessionSettlementOutcome.Applied(it) }
            ?: SessionSettlementOutcome.PrivacyBlocked
    }

    override suspend fun abandonDispatch(admission: SessionDispatchAdmission) {
        mutex.withLock { activeAdmissions.remove(admission.admissionId) }
    }

    override suspend fun <T> withCurrentAllowed(
        guard: SessionScopeGuard,
        block: suspend () -> T,
    ): T? = mutex.withLock {
        if (guard.providerId != providerId || guard != current) {
            return@withLock null
        }
        privacyGate.withAllowed { block() }
    }

    suspend fun replace(next: SessionScopeGuard) {
        mutex.withLock { current = next }
    }

    suspend fun current(): SessionScopeGuard = mutex.withLock { current }

    suspend fun activeAdmissionCountForTest(): Int = mutex.withLock { activeAdmissions.size }
}

internal class TestDurableStateStore<State>(
    initial: State? = null,
) : SessionDurableStateStore<State> {
    private val mutex = Mutex()
    private var stored: State? = initial
    var failNextCommit: Boolean = false
    var failLoad: Boolean = false
    var commitCount: Int = 0
        private set

    override suspend fun load(): State? = mutex.withLock {
        if (failLoad) error("synthetic durable load failure")
        stored
    }

    override suspend fun commit(expected: State?, next: State): Boolean = mutex.withLock {
        if (failNextCommit) {
            failNextCommit = false
            return@withLock false
        }
        if (stored != expected) return@withLock false
        stored = next
        commitCount += 1
        true
    }
}

internal fun sessionTestReadContract(
    guard: SessionScopeGuard,
    url: String = "https://api.example.test/v1/data",
    method: SessionHttpMethod = SessionHttpMethod.GET,
    allowAuthRecoveryForReadOnlyPost: Boolean = false,
): SessionOperationContract = SessionOperationContract(
    key = guard.operationKey,
    effect = SessionOperationEffect.READ_ONLY,
    method = method,
    target = sessionTestUrl(url),
    allowAuthRecoveryForReadOnlyPost = allowAuthRecoveryForReadOnlyPost,
)

internal fun sessionTestWriteContract(
    guard: SessionScopeGuard,
    url: String = "https://api.example.test/v1/data",
    method: SessionHttpMethod = SessionHttpMethod.POST,
): SessionOperationContract = SessionOperationContract(
    key = guard.operationKey,
    effect = SessionOperationEffect.NON_IDEMPOTENT_WRITE,
    method = method,
    target = sessionTestUrl(url),
)

internal class ScriptedTransport : SessionHttpTransport {
    val requests = mutableListOf<SessionHttpRequest>()
    var handler: suspend (SessionHttpRequest) -> SessionTransportOutcome = {
        SessionTransportOutcome.Failure(SessionTransportFailureKind.UNAVAILABLE, false)
    }

    override suspend fun execute(request: SessionHttpRequest): SessionTransportOutcome {
        requests += request
        return handler(request)
    }
}

internal fun sessionTestPolicy(
    providerId: SessionProviderId,
    targets: List<SessionNetworkTarget>,
    nowMs: () -> Long = ::sessionNowEpochMs,
): SessionNetworkPolicy = SessionNetworkPolicy(providerId, targets, nowMs = nowMs)

internal fun sessionTestTarget(
    providerId: SessionProviderId,
    serviceId: String = "same-service",
    scheme: String = "https",
    host: String = "api.example.test",
    port: Int = 443,
    pathPrefix: String = "/v1",
    methods: Set<SessionHttpMethod> = setOf(SessionHttpMethod.GET, SessionHttpMethod.HEAD),
): SessionNetworkTarget = SessionNetworkTarget(
    providerId = providerId,
    serviceId = serviceId,
    scheme = scheme,
    host = host,
    port = port,
    pathPrefix = pathPrefix,
    allowedMethods = methods,
)
