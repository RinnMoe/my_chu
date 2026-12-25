package moe.rinn.mychu.shared.campus.authority

import java.io.File
import java.io.RandomAccessFile
import java.nio.channels.FileLock

/**
 * Android file-lock-backed exclusive authority lease.
 *
 * An OS FileLock is held for the lifetime of the authority instance, so a
 * second process cannot acquire the same journal domain. A same-JVM registry
 * closes the additional gap that Java FileLock is process-scoped (overlapping
 * locks throw rather than excluding one another). If the holder process dies,
 * the OS releases the lock and a new process may acquire it; a stale instance
 * observes `isHeld == false` and fails closed on its next boundary check.
 *
 * The constructor takes an explicit isolated directory. S1 does not wire this
 * adapter into a production container. Host-JVM tests cover acquisition,
 * release, and same-JVM exclusion; a child-JVM test covers OS file-lock
 * exclusion on the host filesystem. Actual Android device filesystem behavior
 * is not claimed as device evidence.
 */
class AndroidCampusAuthorityLeaseStore(
    private val isolatedDirectory: File,
) : CampusAuthorityLeasePort {
    private val leaseFile = File(isolatedDirectory, LEASE_FILE_NAME)
    private val leasePath: String = try {
        leaseFile.canonicalPath
    } catch (_: Exception) {
        leaseFile.absolutePath
    }

    override fun tryAcquire(leaseId: String): Boolean {
        if (leaseId.isBlank()) return false
        synchronized(holdersGuard) {
            if (holders.containsKey(leasePath)) return false
            if (!isolatedDirectory.exists() &&
                !isolatedDirectory.mkdirs() &&
                !isolatedDirectory.isDirectory
            ) {
                return false
            }
            val randomAccessFile = try {
                RandomAccessFile(leaseFile, "rw")
            } catch (_: Exception) {
                return false
            }
            val lock = try {
                randomAccessFile.channel.tryLock()
            } catch (_: Exception) {
                null
            }
            if (lock == null) {
                try {
                    randomAccessFile.close()
                } catch (_: Exception) {
                    // No lease was published.
                }
                return false
            }
            holders[leasePath] = Holder(this, leaseId, randomAccessFile, lock)
            return true
        }
    }

    override fun isHeld(leaseId: String): Boolean {
        synchronized(holdersGuard) {
            val holder = holders[leasePath] ?: return false
            return holder.store === this &&
                holder.leaseId == leaseId &&
                holder.lock.isValid &&
                holder.randomAccessFile.channel.isOpen
        }
    }

    override fun release(leaseId: String) {
        val holder = synchronized(holdersGuard) {
            val current = holders[leasePath]
            if (current?.store === this && current.leaseId == leaseId) {
                holders.remove(leasePath)
            } else {
                null
            }
        } ?: return
        try {
            holder.lock.release()
        } catch (_: Exception) {
            // Closing the channel below also releases the OS lock.
        }
        try {
            holder.randomAccessFile.close()
        } catch (_: Exception) {
            // The holder is already removed from the registry and fenced.
        }
    }

    private data class Holder(
        val store: AndroidCampusAuthorityLeaseStore,
        val leaseId: String,
        val randomAccessFile: RandomAccessFile,
        val lock: FileLock,
    )

    companion object {
        internal const val LEASE_FILE_NAME: String = ".campus-authority.lease"
        private val holders = HashMap<String, Holder>()
        private val holdersGuard = Any()
    }
}
