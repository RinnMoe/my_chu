package moe.rinn.mychu.cmp

import android.app.Activity
import java.lang.ref.WeakReference
import java.util.UUID
import moe.rinn.mychu.typed.CmpRouteId

/**
 * Process-scoped coordinator for the Flutter <-> CMP hybrid navigation host.
 *
 * Owned solely by `AppContainer`, so its state survives `MainActivity`,
 * `FlutterEngine`, and `CmpHostActivity` recreation within the same process,
 * while [processInstanceId] changes across OS process restarts so stale
 * restored Intents and outstanding request codes are quarantined immediately.
 *
 * Never holds strong `Activity`, `Context`, `FlutterEngine`, `Binding`, or
 * callback references; host closure handles and owner observers are retained
 * only via [WeakReference] and cleared on detach/destroy.
 */
class CmpNavigationCoordinator(
    val processInstanceId: String = UUID.randomUUID().toString(),
    private val requestCodePoolSize: Int = DEFAULT_REQUEST_CODE_POOL_SIZE,
) {
    init {
        require(requestCodePoolSize in 1..MAX_REQUEST_CODE_POOL_SIZE) {
            "requestCodePoolSize must be in 1..$MAX_REQUEST_CODE_POOL_SIZE"
        }
    }

    /** Weakly-held cancellation handle attached by `CmpHostActivity`. */
    interface HostCloser {
        fun closeAsCancelled()
    }

    /** Weakly-held notification target for host finish without an Activity result yet. */
    interface OwnerObserver {
        fun onHostActivityFinished(sessionToken: Long, requestId: Long)
    }

    private enum class SessionState {
        ACTIVE,
        CANCELLED,
        SETTLED,
    }

    private enum class ReservationState {
        ACTIVE,
        CANCELLED,
        ORPHANED,
        SETTLED_WITHOUT_RESULT,
    }

    private data class LaunchReservation(
        val sessionToken: Long,
        val requestId: Long,
        var state: ReservationState,
    )

    private data class ActiveSession(
        val sessionToken: Long,
        val requestId: Long,
        val activityRequestCode: Int,
        val route: CmpRouteId,
        val ownerToken: Long,
        var state: SessionState = SessionState.ACTIVE,
        var ownerDetached: Boolean = false,
        var hostFinished: Boolean = false,
        var hostCloserRef: WeakReference<HostCloser>? = null,
    )

    sealed interface BeginResult {
        data class Accepted(
            val sessionToken: Long,
            val activityRequestCode: Int,
        ) : BeginResult

        data object Busy : BeginResult
        data object DuplicateRequest : BeginResult
        data object LaunchCapacityExhausted : BeginResult
    }

    sealed interface ConsumeResult {
        data class Matched(val requestId: Long) : ConsumeResult
        data class MalformedFailClosed(val requestId: Long) : ConsumeResult
        data object StaleOrLate : ConsumeResult
    }

    private val lock = Any()
    private var nextOwnerToken: Long = 0L
    private var nextSessionToken: Long = 0L
    private var nextRequestCodeOffset: Int = 0
    private var activeSession: ActiveSession? = null
    private val retiredTokens = ArrayDeque<Long>()
    private val outstandingRequestCodes = HashMap<Int, LaunchReservation>()
    private val quarantinedRequestCodes = HashSet<Int>()
    private val ownerObservers = HashMap<Long, WeakReference<OwnerObserver>>()

    /** True while an active (non-retired) CMP session is open. Diagnostics/tests only. */
    val hasActiveSession: Boolean
        get() = synchronized(lock) { activeSession != null }

    /** Number of currently reserved Android `activityRequestCode` slots. Diagnostics/tests only. */
    val outstandingRequestCodeCount: Int
        get() = synchronized(lock) { outstandingRequestCodes.size }

    /** Number of request codes quarantined from a previous OS process. Diagnostics/tests only. */
    val quarantinedRequestCodeCount: Int
        get() = synchronized(lock) { quarantinedRequestCodes.size }

    /** Allocates a closureless monotonic token identifying one adapter/Engine owner. */
    fun allocateOwnerToken(): Long = synchronized(lock) { ++nextOwnerToken }

    /** Registers a weak observer for [ownerToken] host-finished notifications. */
    fun registerOwnerObserver(ownerToken: Long, observer: OwnerObserver) {
        if (ownerToken <= 0L) return
        synchronized(lock) {
            ownerObservers[ownerToken] = WeakReference(observer)
        }
    }

    /** Unregisters the weak observer for [ownerToken]. */
    fun unregisterOwnerObserver(ownerToken: Long) {
        if (ownerToken <= 0L) return
        synchronized(lock) {
            ownerObservers.remove(ownerToken)
        }
    }

    /**
     * Snapshots all reserved and quarantined `activityRequestCode` values for
     * `MainActivity.onSaveInstanceState` so an OS process kill cannot reuse a
     * code with a pending system callback.
     */
    fun snapshotOutstandingRequestCodes(): IntArray = synchronized(lock) {
        if (outstandingRequestCodes.isEmpty() && quarantinedRequestCodes.isEmpty()) {
            return IntArray(0)
        }
        val combined = LinkedHashSet<Int>(outstandingRequestCodes.size + quarantinedRequestCodes.size)
        combined.addAll(outstandingRequestCodes.keys)
        combined.addAll(quarantinedRequestCodes)
        combined.toIntArray()
    }

    /**
     * Quarantines any saved `activityRequestCode` restored from a previous OS
     * process ([savedProcessInstanceId] != [processInstanceId]) until its stale
     * callback is observed or rejected.
     */
    fun restoreSavedInstanceState(
        savedProcessInstanceId: String?,
        savedRequestCodes: IntArray?,
    ) {
        if (savedProcessInstanceId.isNullOrBlank() ||
            savedProcessInstanceId == processInstanceId ||
            savedRequestCodes == null ||
            savedRequestCodes.isEmpty()
        ) {
            return
        }
        synchronized(lock) {
            for (code in savedRequestCodes) {
                if (isCmpRouteRequestCode(code)) {
                    quarantinedRequestCodes.add(code)
                }
            }
        }
    }

    /**
     * Attempts to reserve the single active CMP session slot and an unused
     * `activityRequestCode` for [ownerToken] and [requestId].
     *
     * Never reuses any outstanding or quarantined `activityRequestCode`; returns
     * [BeginResult.LaunchCapacityExhausted] if all codes in the pool are awaiting
     * Android callbacks.
     */
    fun tryBeginSession(
        ownerToken: Long,
        requestId: Long,
        route: CmpRouteId,
    ): BeginResult {
        var closerToClose: HostCloser? = null
        val result = synchronized(lock) {
            if (ownerToken <= 0L || requestId <= 0L) {
                return@synchronized BeginResult.Busy
            }
            val current = activeSession
            if (current != null) {
                val liveOwned = current.state == SessionState.ACTIVE && !current.ownerDetached
                if (liveOwned) {
                    return@synchronized if (current.ownerToken == ownerToken && current.requestId == requestId) {
                        BeginResult.DuplicateRequest
                    } else {
                        BeginResult.Busy
                    }
                }
            }

            var allocatedOffset: Int? = null
            for (i in 0 until requestCodePoolSize) {
                val candidateOffset = (nextRequestCodeOffset + i) % requestCodePoolSize
                val candidateCode = REQUEST_CODE_BASE or candidateOffset
                if (!outstandingRequestCodes.containsKey(candidateCode) &&
                    !quarantinedRequestCodes.contains(candidateCode)
                ) {
                    allocatedOffset = candidateOffset
                    break
                }
            }
            if (allocatedOffset == null) {
                return@synchronized BeginResult.LaunchCapacityExhausted
            }

            if (current != null) {
                if (current.state == SessionState.ACTIVE && current.ownerDetached) {
                    closerToClose = current.hostCloserRef?.get()
                    val existingRes = outstandingRequestCodes[current.activityRequestCode]
                    if (existingRes != null && existingRes.state == ReservationState.ACTIVE) {
                        existingRes.state = ReservationState.ORPHANED
                    }
                }
                current.hostCloserRef = null
                retireTokenLocked(current.sessionToken)
                activeSession = null
            }

            val token = ++nextSessionToken
            val requestCode = REQUEST_CODE_BASE or allocatedOffset
            nextRequestCodeOffset = (allocatedOffset + 1) % requestCodePoolSize
            outstandingRequestCodes[requestCode] = LaunchReservation(
                sessionToken = token,
                requestId = requestId,
                state = ReservationState.ACTIVE,
            )
            activeSession = ActiveSession(
                sessionToken = token,
                requestId = requestId,
                activityRequestCode = requestCode,
                route = route,
                ownerToken = ownerToken,
            )
            BeginResult.Accepted(sessionToken = token, activityRequestCode = requestCode)
        }
        closerToClose?.closeAsCancelled()
        return result
    }

    /**
     * Checks whether [candidateProcessId], [sessionToken], and [requestId]
     * belong to a live, non-detached, non-finished active session in this process.
     */
    fun isActiveSession(
        candidateProcessId: String?,
        sessionToken: Long,
        requestId: Long,
    ): Boolean = synchronized(lock) {
        if (candidateProcessId != processInstanceId || sessionToken <= 0L || requestId <= 0L) {
            return false
        }
        val current = activeSession ?: return false
        current.sessionToken == sessionToken &&
            current.requestId == requestId &&
            current.state == SessionState.ACTIVE &&
            !current.ownerDetached &&
            !current.hostFinished &&
            !retiredTokens.contains(sessionToken)
    }

    /**
     * Weakly attaches [closer] to the active session identified by [sessionToken].
     * Returns `false` if the session was already cancelled, settled, or detached.
     */
    fun attachHost(sessionToken: Long, closer: HostCloser): Boolean = synchronized(lock) {
        if (sessionToken <= 0L) return false
        val current = activeSession ?: return false
        if (current.sessionToken != sessionToken ||
            current.state != SessionState.ACTIVE ||
            current.ownerDetached
        ) {
            return false
        }
        current.hostCloserRef = WeakReference(closer)
        true
    }

    /** Detaches [closer] from [sessionToken] without retiring the active session. */
    fun detachHost(sessionToken: Long, closer: HostCloser) {
        if (sessionToken <= 0L) return
        synchronized(lock) {
            val current = activeSession ?: return
            if (current.sessionToken == sessionToken && current.hostCloserRef?.get() === closer) {
                current.hostCloserRef = null
            }
        }
    }

    /**
     * Cancels an active session belonging to [ownerToken] and [requestId], retiring
     * its token and closing any attached native host as cancelled. Keeps its
     * `activityRequestCode` reserved until Android delivers the pending callback.
     */
    fun cancelSession(ownerToken: Long, requestId: Long): Long? {
        var closerToClose: HostCloser? = null
        val cancelledToken = synchronized(lock) {
            val current = activeSession ?: return@synchronized null
            if (current.ownerToken != ownerToken ||
                current.requestId != requestId ||
                current.state != SessionState.ACTIVE ||
                current.ownerDetached
            ) {
                return@synchronized null
            }
            current.state = SessionState.CANCELLED
            outstandingRequestCodes[current.activityRequestCode]?.state = ReservationState.CANCELLED
            closerToClose = current.hostCloserRef?.get()
            current.hostCloserRef = null
            activeSession = null
            retireTokenLocked(current.sessionToken)
            current.sessionToken
        }
        closerToClose?.closeAsCancelled()
        return cancelledToken
    }

    /**
     * Aborts an accepted session when starting the Android Activity fails before
     * any `CmpHostActivity` instance or `onActivityResult` can exist, freeing its
     * `activityRequestCode` reservation immediately.
     */
    fun abortLaunch(ownerToken: Long, sessionToken: Long) {
        if (ownerToken <= 0L || sessionToken <= 0L) return
        synchronized(lock) {
            val current = activeSession ?: return
            if (current.ownerToken == ownerToken &&
                current.sessionToken == sessionToken &&
                current.state == SessionState.ACTIVE
            ) {
                outstandingRequestCodes.remove(current.activityRequestCode)
                current.hostCloserRef = null
                activeSession = null
                retireTokenLocked(sessionToken)
            }
        }
    }

    /**
     * Marks any active session created by [ownerToken] as detached when its Engine
     * or adapter tears down. Keeps non-finished sessions identifiable and their
     * `activityRequestCode` reserved until Android delivers a result; clears an
     * already-finished session immediately.
     */
    fun onOwnerDetached(ownerToken: Long) {
        if (ownerToken <= 0L) return
        synchronized(lock) {
            ownerObservers.remove(ownerToken)
            val current = activeSession ?: return
            if (current.ownerToken != ownerToken) return
            current.ownerDetached = true
            if (current.state == SessionState.ACTIVE) {
                outstandingRequestCodes[current.activityRequestCode]?.state = ReservationState.ORPHANED
            }
            if (current.hostFinished || current.state != SessionState.ACTIVE) {
                current.hostCloserRef = null
                activeSession = null
                retireTokenLocked(current.sessionToken)
            }
        }
    }

    /**
     * Validates and consumes an Android `Activity` result for `(ownerToken, activityRequestCode)`.
     *
     * - If the callback belongs to a quarantined/cancelled/orphaned/expired request code,
     *   its reservation is released and [ConsumeResult.StaleOrLate] is returned without
     *   touching the active session.
     * - Complete foreign identity extras (`processInstanceId`, `sessionToken`, `requestId`
     *   all present but mismatching) never modify or evict the active session or reservation.
     * - Under a trusted exclusive [activityRequestCode], malformed results (payloadless
     *   non-`RESULT_CANCELED`, or partial identity extras) settle fail-closed once as
     *   [ConsumeResult.MalformedFailClosed] without running side effects.
     */
    fun consumeActivityResult(
        ownerToken: Long,
        activityRequestCode: Int,
        resultCode: Int,
        hasIdentityExtras: Boolean,
        processInstanceId: String?,
        sessionToken: Long,
        requestId: Long,
    ): ConsumeResult = synchronized(lock) {
        val active = activeSession
        if (active == null ||
            active.state != SessionState.ACTIVE ||
            active.ownerDetached ||
            active.ownerToken != ownerToken ||
            active.activityRequestCode != activityRequestCode
        ) {
            releaseStaleReservationLocked(activityRequestCode)
            return ConsumeResult.StaleOrLate
        }

        if (hasIdentityExtras) {
            val completeIdentity = !processInstanceId.isNullOrBlank() &&
                sessionToken > 0L &&
                requestId > 0L
            if (!completeIdentity) {
                settleActiveLocked(active)
                return ConsumeResult.MalformedFailClosed(active.requestId)
            }
            val exactMatch = processInstanceId == this.processInstanceId &&
                sessionToken == active.sessionToken &&
                requestId == active.requestId
            if (!exactMatch) {
                return ConsumeResult.StaleOrLate
            }
            settleActiveLocked(active)
            return ConsumeResult.Matched(active.requestId)
        }

        if (resultCode == Activity.RESULT_CANCELED) {
            settleActiveLocked(active)
            return ConsumeResult.Matched(active.requestId)
        }

        settleActiveLocked(active)
        ConsumeResult.MalformedFailClosed(active.requestId)
    }

    /**
     * Releases a quarantined or non-active `activityRequestCode` reservation when an
     * orphaned result is delivered directly without a live `CmpNavigationTypedAdapter`.
     */
    fun onOrphanedResult(
        processInstanceId: String?,
        sessionToken: Long,
        activityRequestCode: Int,
    ) {
        synchronized(lock) {
            releaseStaleReservationLocked(activityRequestCode)
            val current = activeSession ?: return
            if (!current.ownerDetached || current.activityRequestCode != activityRequestCode) {
                return
            }
            val identityMatches = if (sessionToken > 0L) {
                processInstanceId == this.processInstanceId && current.sessionToken == sessionToken
            } else {
                processInstanceId == null
            }
            if (identityMatches) {
                outstandingRequestCodes.remove(activityRequestCode)
                current.hostCloserRef = null
                activeSession = null
                retireTokenLocked(current.sessionToken)
            }
        }
    }

    /**
     * Called only when `CmpHostActivity` finishes (`isFinishing == true`), not
     * during configuration-change recreation.
     *
     * When the session is still [SessionState.ACTIVE] and attached to its owner,
     * [activeSession] is retained with `hostFinished = true` until `onActivityResult`
     * settles it cleanly, and the owning adapter's weak [OwnerObserver] is notified
     * so a finite post-finish grace window can recover if no valid result arrives.
     */
    fun onHostActivityFinished(sessionToken: Long) {
        if (sessionToken <= 0L) return
        var observerToNotify: OwnerObserver? = null
        var finishedRequestId = -1L
        synchronized(lock) {
            val current = activeSession
            if (current != null && current.sessionToken == sessionToken) {
                current.hostFinished = true
                current.hostCloserRef = null
                if (current.state != SessionState.ACTIVE || current.ownerDetached) {
                    activeSession = null
                    retireTokenLocked(sessionToken)
                } else {
                    observerToNotify = ownerObservers[current.ownerToken]?.get()
                    finishedRequestId = current.requestId
                }
            } else if (retiredTokens.contains(sessionToken)) {
                retiredTokens.remove(sessionToken)
            }
        }
        val targetObserver = observerToNotify
        if (targetObserver != null && finishedRequestId > 0L) {
            targetObserver.onHostActivityFinished(sessionToken, finishedRequestId)
        }
    }

    /**
     * Expires an already-finished (`hostFinished == true`) host session whose valid
     * `onActivityResult` never arrived within the post-finish grace window. Keeps
     * its `activityRequestCode` reserved as [ReservationState.SETTLED_WITHOUT_RESULT]
     * until Android delivers any delayed callback.
     */
    fun expireFinishedHostWithoutResult(
        ownerToken: Long,
        sessionToken: Long,
        requestId: Long,
        activityRequestCode: Int,
    ): Boolean = synchronized(lock) {
        val current = activeSession ?: return false
        if (current.state != SessionState.ACTIVE ||
            current.ownerDetached ||
            !current.hostFinished ||
            current.ownerToken != ownerToken ||
            current.sessionToken != sessionToken ||
            current.requestId != requestId ||
            current.activityRequestCode != activityRequestCode
        ) {
            return false
        }
        current.state = SessionState.SETTLED
        current.hostCloserRef = null
        outstandingRequestCodes[activityRequestCode]?.state = ReservationState.SETTLED_WITHOUT_RESULT
        activeSession = null
        retireTokenLocked(sessionToken)
        true
    }

    /** Clears all coordinator state when `AppContainer` closes. */
    fun clear() {
        synchronized(lock) {
            activeSession?.hostCloserRef = null
            activeSession = null
            retiredTokens.clear()
            outstandingRequestCodes.clear()
            quarantinedRequestCodes.clear()
            ownerObservers.clear()
        }
    }

    private fun settleActiveLocked(active: ActiveSession) {
        outstandingRequestCodes.remove(active.activityRequestCode)
        active.state = SessionState.SETTLED
        active.hostCloserRef = null
        if (active.hostFinished) {
            activeSession = null
            retireTokenLocked(active.sessionToken)
        }
    }

    private fun releaseStaleReservationLocked(activityRequestCode: Int) {
        quarantinedRequestCodes.remove(activityRequestCode)
        val reservation = outstandingRequestCodes[activityRequestCode]
        if (reservation != null && reservation.state != ReservationState.ACTIVE) {
            outstandingRequestCodes.remove(activityRequestCode)
        }
    }

    private fun retireTokenLocked(token: Long) {
        if (!retiredTokens.contains(token)) {
            if (retiredTokens.size >= MAX_RETIRED_TOKENS) {
                retiredTokens.removeFirst()
            }
            retiredTokens.addLast(token)
        }
    }

    companion object {
        const val REQUEST_CODE_BASE = 0x4300
        const val REQUEST_CODE_MASK = 0xFF00
        const val DEFAULT_REQUEST_CODE_POOL_SIZE = 256
        private const val MAX_REQUEST_CODE_POOL_SIZE = 256
        private const val MAX_RETIRED_TOKENS = 64

        fun isCmpRouteRequestCode(requestCode: Int): Boolean =
            (requestCode and REQUEST_CODE_MASK) == REQUEST_CODE_BASE
    }
}
