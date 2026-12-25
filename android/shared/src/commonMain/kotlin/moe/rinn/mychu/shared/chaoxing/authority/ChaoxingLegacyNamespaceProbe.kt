package moe.rinn.mychu.shared.chaoxing.authority

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import moe.rinn.mychu.shared.campus.authority.CampusLegacyNamespaceProbe
import moe.rinn.mychu.shared.campus.authority.CampusLegacyNamespaceState

enum class ChaoxingLegacyStorageObservation {
    ABSENT,
    PRESENT,
    CORRUPT,
    UNVERIFIED,
}

/**
 * Host-supplied existence-only observer for legacy Chaoxing storage. Callers
 * must never read or return historical cookie contents through this port.
 */
fun interface ChaoxingLegacyStorageObserver {
    suspend fun observe(): ChaoxingLegacyStorageObservation
}

object UnverifiedChaoxingLegacyStorageObserver : ChaoxingLegacyStorageObserver {
    override suspend fun observe(): ChaoxingLegacyStorageObservation =
        ChaoxingLegacyStorageObservation.UNVERIFIED
}

/**
 * Adapts existence-only Chaoxing legacy storage observations to the S1 probe.
 * Only ABSENT (proven fresh) and PRESENT (proven legacy-Dart-only) allow the S1
 * bootstrap path to proceed; CORRUPT and UNVERIFIED both map to UNKNOWN and
 * therefore fail closed. No historical cookie is read or imported here.
 */
class ChaoxingLegacyNamespaceProbe(
    private val observer: ChaoxingLegacyStorageObserver = UnverifiedChaoxingLegacyStorageObserver,
) : CampusLegacyNamespaceProbe {
    override fun observe(): CampusLegacyNamespaceState = runBlocking {
        val observation = try {
            observer.observe()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: IllegalStateException) {
            ChaoxingLegacyStorageObservation.UNVERIFIED
        } catch (_: IllegalArgumentException) {
            ChaoxingLegacyStorageObservation.UNVERIFIED
        }
        when (observation) {
            ChaoxingLegacyStorageObservation.ABSENT -> CampusLegacyNamespaceState.FRESH
            ChaoxingLegacyStorageObservation.PRESENT -> CampusLegacyNamespaceState.LEGACY_DART_ONLY
            ChaoxingLegacyStorageObservation.CORRUPT,
            ChaoxingLegacyStorageObservation.UNVERIFIED,
            -> CampusLegacyNamespaceState.UNKNOWN
        }
    }
}
