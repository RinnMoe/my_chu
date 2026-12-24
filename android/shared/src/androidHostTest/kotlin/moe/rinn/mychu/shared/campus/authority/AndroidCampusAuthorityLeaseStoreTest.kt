package moe.rinn.mychu.shared.campus.authority

import java.io.File
import java.nio.file.Files
import kotlin.test.Test
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class AndroidCampusAuthorityLeaseStoreTest {
    private fun freshDirectory(): File =
        Files.createTempDirectory("rin33-campus-lease-").toFile()

    @Test
    fun osLockAndJvmRegistryMakeTheLeaseExclusiveAcrossStoreInstances() {
        val directory = freshDirectory()
        try {
            val first = AndroidCampusAuthorityLeaseStore(directory)
            val second = AndroidCampusAuthorityLeaseStore(directory)
            assertTrue(first.tryAcquire("lease-a"))
            assertTrue(first.isHeld("lease-a"))
            assertFalse(second.isHeld("lease-a"))
            assertFalse(second.tryAcquire("lease-b"))
            assertFalse(first.tryAcquire("lease-c"))

            first.release("lease-a")
            assertFalse(first.isHeld("lease-a"))
            assertTrue(second.tryAcquire("lease-b"))
            assertTrue(second.isHeld("lease-b"))
            assertFalse(first.isHeld("lease-a"))
            second.release("lease-b")
            assertFalse(second.isHeld("lease-b"))
            assertTrue(first.tryAcquire("lease-c"))
            first.release("lease-c")
        } finally {
            directory.deleteRecursively()
        }
    }

    @Test
    fun unrelatedDirectoriesAndBlankLeaseIdsAreIsolated() {
        val firstDirectory = freshDirectory()
        val secondDirectory = freshDirectory()
        try {
            val first = AndroidCampusAuthorityLeaseStore(firstDirectory)
            val second = AndroidCampusAuthorityLeaseStore(secondDirectory)
            assertFalse(first.tryAcquire(" "))
            assertTrue(first.tryAcquire("lease-a"))
            assertTrue(second.tryAcquire("lease-b"))
            assertTrue(first.isHeld("lease-a"))
            assertTrue(second.isHeld("lease-b"))
            first.release("lease-a")
            second.release("lease-b")
        } finally {
            firstDirectory.deleteRecursively()
            secondDirectory.deleteRecursively()
        }
    }
}
