package moe.rinn.mychu.shared.campus.authority

import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.nio.file.StandardOpenOption
import java.util.UUID
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

/**
 * Small pure-JDK file helpers for the S1 Android journal/vault adapters.
 *
 * The OS file lock plus the journal sequence CAS protect cross-instance and
 * cross-process writers. A single-file rename is only a visibility primitive
 * for one file; cross-store consistency is handled by the journal's staged
 * records, never assumed from this helper.
 */
/**
 * Directory-entry durability confirmation. The Android production default is
 * strict: a filesystem that cannot confirm the directory operation returns
 * false and the store reports failure. Host tests inject a fixture because
 * the Windows host cannot fsync a directory; that fixture is not device proof.
 */
fun interface CampusDirectorySync {
    fun sync(directory: File): Boolean
}

internal object CampusAuthorityFileIo {
    private val processLocks = HashMap<String, ReentrantLock>()
    private val processLocksGuard = Any()

    val defaultDirectorySync: CampusDirectorySync = CampusDirectorySync { directory ->
        try {
            FileChannel.open(directory.toPath(), StandardOpenOption.READ).use { it.force(true) }
            true
        } catch (_: Exception) {
            false
        }
    }

    fun <T> withDirectoryLock(directory: File, block: () -> T): T {
        if (!directory.exists() && !directory.mkdirs() && !directory.isDirectory) {
            throw IllegalStateException("cannot create isolated authority directory")
        }
        val lockFile = File(directory, ".campus-authority.lock")
        val lockKey = try {
            lockFile.canonicalPath
        } catch (_: Exception) {
            lockFile.absolutePath
        }
        val processLock = synchronized(processLocksGuard) {
            processLocks.getOrPut(lockKey) { ReentrantLock() }
        }
        return processLock.withLock {
            RandomAccessFile(lockFile, "rw").use { randomAccessFile ->
                val fileLock = randomAccessFile.channel.lock()
                try {
                    block()
                } finally {
                    fileLock.release()
                }
            }
        }
    }

    fun writeAtomic(
        target: File,
        bytes: ByteArray,
        directorySync: CampusDirectorySync,
        replace: (File, File) -> Boolean = { source, destination ->
            replaceAtomically(source, destination)
        },
    ): Boolean {
        val parent = target.parentFile ?: return false
        if (!parent.exists() && !parent.mkdirs() && !parent.isDirectory) return false
        val temp = File(parent, ".${target.name}.${UUID.randomUUID()}.tmp")
        try {
            FileOutputStream(temp).use { output ->
                output.write(bytes)
                output.flush()
                output.fd.sync()
            }
            if (!replace(temp, target)) return false
            // A replacement is not confirmed until the directory entry is
            // durably synced. Never report success when that confirmation
            // fails, and never pre-delete the previous target as a fallback.
            return directorySync.sync(parent)
        } catch (_: Exception) {
            return false
        } finally {
            if (temp.exists()) temp.delete()
        }
    }

    private fun replaceAtomically(source: File, target: File): Boolean {
        val nioMoved = try {
            Files.move(
                source.toPath(),
                target.toPath(),
                StandardCopyOption.ATOMIC_MOVE,
                StandardCopyOption.REPLACE_EXISTING,
            )
            true
        } catch (_: Exception) {
            false
        }
        if (nioMoved) return true
        // Android API 24/25 does not expose java.nio.file.Files. On those
        // Linux-based runtimes same-directory rename(2) atomically replaces
        // an existing file. If the platform rejects replacing an existing
        // target, return false and leave the old target untouched.
        return source.renameTo(target)
    }
}
