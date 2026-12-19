package moe.rinn.mychu.shared.storage

import java.util.concurrent.locks.ReentrantLock

private class AndroidPilotStateLock : PilotStateLock {
    private val lock = ReentrantLock()

    override fun <T> withLock(block: () -> T): T {
        lock.lock()
        try {
            return block()
        } finally {
            lock.unlock()
        }
    }
}

internal actual fun createPilotStateLock(): PilotStateLock = AndroidPilotStateLock()
