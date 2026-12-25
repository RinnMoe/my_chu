package moe.rinn.mychu.shared.session.core

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

/**
 * Provider participation contract for the cross-provider local privacy barrier.
 * Implementations persist their own privacy state, cancel in-flight work, and
 * revoke active WebView leases without deleting vault credentials or accounts.
 */
internal interface SessionPrivacyParticipant {
    val providerId: SessionProviderId

    suspend fun onGlobalPrivacyWithdrawn()

    suspend fun onGlobalPrivacyGranted(version: String, hash: String): Boolean
}

/**
 * Coordinates local privacy withdrawal and consent grant/upgrade across
 * isolated session providers with a strict single-direction lock order:
 *
 *  `coordinatorMutex` -> short `gate.block()` / `gate.grant()` (releases
 *  `gate.mutex` immediately) -> participant callbacks.
 *
 *  - [withdraw] flips [gate] via `gate.block()` first and notifies every
 *    participant even if an earlier participant throws;
 *  - [grant] tracks succeeded participants and rolls them back (plus ensures
 *    `gate.block()`) inside [NonCancellable] if any participant returns `false`
 *    or throws, preventing half-consented state.
 */
internal class SessionGlobalPrivacyCoordinator(
    val gate: SessionGlobalPrivacyGate,
    private val participants: List<SessionPrivacyParticipant>,
) {
    private val coordinatorMutex = Mutex()

    suspend fun withdraw() {
        coordinatorMutex.withLock {
            gate.block()
            var firstError: Exception? = null
            var cancelledError: CancellationException? = null
            for (index in participants.indices) {
                val participant = participants[index]
                try {
                    if (cancelledError != null) {
                        withContext(NonCancellable) {
                            participant.onGlobalPrivacyWithdrawn()
                        }
                    } else {
                        participant.onGlobalPrivacyWithdrawn()
                    }
                } catch (cancelled: CancellationException) {
                    if (cancelledError == null) cancelledError = cancelled
                } catch (e: Exception) {
                    if (firstError == null) firstError = e
                }
            }
            if (cancelledError != null) throw cancelledError
            if (firstError != null) throw firstError
        }
    }

    suspend fun grant(version: String, hash: String): Boolean {
        if (version.isBlank() || hash.isBlank()) return false
        return coordinatorMutex.withLock {
            val succeeded = mutableListOf<SessionPrivacyParticipant>()
            for (participant in participants) {
                val ok = try {
                    participant.onGlobalPrivacyGranted(version, hash)
                } catch (cancelled: CancellationException) {
                    rollbackOnPartialGrant(succeeded)
                    throw cancelled
                } catch (e: Exception) {
                    rollbackOnPartialGrant(succeeded)
                    throw e
                }
                if (!ok) {
                    rollbackOnPartialGrant(succeeded)
                    return@withLock false
                }
                succeeded += participant
            }
            gate.grant()
            true
        }
    }

    private suspend fun rollbackOnPartialGrant(succeeded: List<SessionPrivacyParticipant>) {
        withContext(NonCancellable) {
            gate.block()
            for (participant in succeeded) {
                try {
                    participant.onGlobalPrivacyWithdrawn()
                } catch (_: IllegalStateException) {
                    // Best-effort rollback for remaining participants.
                } catch (_: IllegalArgumentException) {
                    // Best-effort rollback for remaining participants.
                }
            }
        }
    }
}
