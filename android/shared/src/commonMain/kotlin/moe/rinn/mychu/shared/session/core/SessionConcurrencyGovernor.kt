package moe.rinn.mychu.shared.session.core

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

internal const val SESSION_BUSINESS_PERMIT_LIMIT: Int = 4
internal const val SESSION_AUTH_PERMIT_LIMIT: Int = 2

internal data class SessionGovernorSnapshot(
    val businessActive: Int,
    val businessWaiting: Int,
    val authActive: Int,
    val authWaiting: Int,
    val serialActive: Int,
    val serialWaiting: Int,
)

/**
 * Shared physical scheduler with provider/account-separated budgets:
 * - business: 4 permits per provider+owner+account;
 * - authentication: 2 independent permits per provider+owner+account;
 * - optional per-account serialization keys acquire before a business permit.
 *
 * Waits use kotlinx's fair FIFO semaphore and consume no mailbox/permit while
 * queued. A cancelled waiter is removed by Semaphore.acquire and active
 * counts are restored in finally. Authentication waits never hold a business
 * permit; the request engine releases its physical permit before auth recovery.
 */
internal class SessionConcurrencyGovernor(
    private val businessPermitLimit: Int = SESSION_BUSINESS_PERMIT_LIMIT,
    private val authenticationPermitLimit: Int = SESSION_AUTH_PERMIT_LIMIT,
    private val beforeCountsMutation: (suspend () -> Unit)? = null,
) {
    init {
        require(businessPermitLimit == SESSION_BUSINESS_PERMIT_LIMIT) {
            "S2 campus business permit limit is fixed at 4"
        }
        require(authenticationPermitLimit == SESSION_AUTH_PERMIT_LIMIT) {
            "S2 campus authentication permit limit is fixed at 2"
        }
    }

    private val structureMutex = Mutex()
    private val pools = mutableMapOf<SessionPermitScope, ScopePools>()

    suspend fun <T> withBusinessPermit(
        scope: SessionPermitScope,
        serializationKey: String? = null,
        block: suspend () -> T,
    ): T {
        val pool = poolsFor(scope)
        val serialGate = serializationKey?.let { key ->
            require(key.isNotBlank() && key.length <= 256)
            pool.serialGateFor(key)
        }
        if (serialGate != null) serialGate.acquire()
        try {
            return pool.business.withPermit(block)
        } finally {
            serialGate?.release()
        }
    }

    suspend fun <T> withAuthenticationPermit(
        scope: SessionPermitScope,
        block: suspend () -> T,
    ): T = poolsFor(scope).auth.withPermit(block)

    suspend fun snapshot(scope: SessionPermitScope): SessionGovernorSnapshot {
        val pool = structureMutex.withLock { pools[scope] } ?: return SessionGovernorSnapshot(0, 0, 0, 0, 0, 0)
        val (businessActive, businessWaiting) = pool.business.counts()
        val (authActive, authWaiting) = pool.auth.counts()
        val serial = pool.serialCounts()
        return SessionGovernorSnapshot(
            businessActive = businessActive,
            businessWaiting = businessWaiting,
            authActive = authActive,
            authWaiting = authWaiting,
            serialActive = serial.active,
            serialWaiting = serial.waiting,
        )
    }

    private suspend fun poolsFor(scope: SessionPermitScope): ScopePools =
        structureMutex.withLock {
            pools.getOrPut(scope) {
                ScopePools(
                    business = CountingFifoGate(businessPermitLimit, beforeCountsMutation),
                    auth = CountingFifoGate(authenticationPermitLimit, beforeCountsMutation),
                    beforeCountsMutation = beforeCountsMutation,
                )
            }
        }

    private class ScopePools(
        val business: CountingFifoGate,
        val auth: CountingFifoGate,
        private val beforeCountsMutation: (suspend () -> Unit)?,
    ) {
        private val serialMutex = Mutex()
        private val serialGates = mutableMapOf<String, CountingFifoGate>()

        suspend fun serialGateFor(key: String): CountingFifoGate =
            serialMutex.withLock {
                serialGates.getOrPut(key) { CountingFifoGate(1, beforeCountsMutation) }
            }

        suspend fun serialCounts(): Counts = serialMutex.withLock {
            var active = 0
            var waiting = 0
            for (gate in serialGates.values) {
                val (a, w) = gate.counts()
                active += a
                waiting += w
            }
            Counts(active, waiting)
        }
    }

    private data class Counts(val active: Int, val waiting: Int)

    private class CountingFifoGate(
        limit: Int,
        private val beforeCountsMutation: (suspend () -> Unit)? = null,
    ) {
        private val semaphore = Semaphore(limit, acquiredPermits = 0)
        private val countsMutex = Mutex()
        private var active = 0
        private var waiting = 0

        suspend fun acquire() {
            updateCounts { waiting += 1 }
            var acquired = false
            var completed = false
            try {
                semaphore.acquire()
                acquired = true
                updateCounts {
                    waiting -= 1
                    active += 1
                }
                completed = true
            } finally {
                if (!completed) {
                    updateCounts { waiting -= 1 }
                    if (acquired) semaphore.release()
                }
            }
        }

        suspend fun release() {
            // Cancellation of the holder/waiter must never interrupt permit
            // accounting or the semaphore release. NonCancellable keeps the
            // short cleanup complete even under counts lock contention.
            withContext(NonCancellable) {
                countsMutex.withLock {
                    active -= 1
                    check(active >= 0) { "permit release without acquire" }
                }
                semaphore.release()
            }
        }

        suspend fun <T> withPermit(block: suspend () -> T): T {
            acquire()
            try {
                return block()
            } finally {
                release()
            }
        }

        private suspend fun updateCounts(block: () -> Unit) {
            withContext(NonCancellable) {
                beforeCountsMutation?.invoke()
                countsMutex.withLock { block() }
            }
        }

        suspend fun counts(): Pair<Int, Int> = withContext(NonCancellable) {
            countsMutex.withLock { active to waiting }
        }
    }
}
