package moe.rinn.mychu.shared.storage

/**
 * Synchronous mutual exclusion for the isolated pilot's in-memory lease
 * control state.
 *
 * Adapter teardown acquires this from the host thread to fence a detached
 * engine binding. Every critical section guarded by it must contain only
 * bounded, non-blocking in-memory updates; potentially blocking work (token
 * generation, hashing, file I/O) and unbounded iteration stay outside it.
 */
internal interface PilotStateLock {
    fun <T> withLock(block: () -> T): T
}

internal expect fun createPilotStateLock(): PilotStateLock
