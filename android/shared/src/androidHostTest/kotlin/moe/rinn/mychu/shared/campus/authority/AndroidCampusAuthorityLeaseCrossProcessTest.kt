package moe.rinn.mychu.shared.campus.authority

import java.io.BufferedReader
import java.io.File
import java.io.InputStreamReader
import java.nio.file.Files
import java.util.concurrent.TimeUnit
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class AndroidCampusAuthorityLeaseCrossProcessTest {
    @Test
    fun osFileLockExcludesASecondJvmProcessAndReleasesAfterExit() {
        val directory = Files.createTempDirectory("rin33-campus-lease-process-").toFile()
        var process: Process? = null
        try {
            val javaHome = System.getProperty("java.home")?.let(::File)
            val javaExecutable = javaHome?.let { home ->
                sequenceOf(
                    File(home, "bin/java.exe"),
                    File(home, "bin/java"),
                ).firstOrNull { it.isFile }?.absolutePath
            } ?: "java"
            val classPath = listOfNotNull(
                AndroidCampusAuthorityLeaseStore::class.java.protectionDomain?.codeSource?.location,
                CampusLeaseHolderProcess::class.java.protectionDomain?.codeSource?.location,
                Unit::class.java.protectionDomain?.codeSource?.location,
            ).map { File(it.toURI()).absolutePath }
                .distinct()
                .joinToString(File.pathSeparator)
            val child = ProcessBuilder(
                javaExecutable,
                "-cp",
                classPath,
                CampusLeaseHolderProcess::class.java.name,
                directory.absolutePath,
                "child-lease",
            ).redirectErrorStream(true).start()
            process = child
            val reader = BufferedReader(InputStreamReader(child.inputStream))
            assertEquals("ACQUIRED", reader.readLine())

            // This JVM has no in-process registry entry for the child, so a
            // failure to exclude here would mean the OS FileLock is not held.
            val parentStore = AndroidCampusAuthorityLeaseStore(directory)
            assertFalse(parentStore.isHeld("child-lease"))
            assertFalse(parentStore.tryAcquire("parent-lease"))
            assertFalse(parentStore.isHeld("parent-lease"))

            child.outputStream.close()
            assertTrue(child.waitFor(15, TimeUnit.SECONDS))
            assertTrue(parentStore.tryAcquire("parent-lease"))
            assertTrue(parentStore.isHeld("parent-lease"))
            parentStore.release("parent-lease")
        } finally {
            process?.let {
                if (it.isAlive) it.destroyForcibly()
                it.waitFor(5, TimeUnit.SECONDS)
            }
            directory.deleteRecursively()
        }
    }
}
