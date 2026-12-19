package moe.rinn.mychu.storage

import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull
import moe.rinn.mychu.HostEngineLifecycle
import moe.rinn.mychu.PendingReplyRegistry
import moe.rinn.mychu.shared.storage.CourseRecordCodes
import moe.rinn.mychu.shared.storage.CourseRecordFilePort
import moe.rinn.mychu.shared.storage.CourseRecordMutation
import moe.rinn.mychu.shared.storage.CourseRecordNoteRecord
import moe.rinn.mychu.shared.storage.CourseRecordPilotService
import moe.rinn.mychu.shared.storage.CourseRecordStorageStatus
import moe.rinn.mychu.shared.storage.RenameOutcome
import moe.rinn.mychu.typed.CourseRecordPilotNoteDto
import moe.rinn.mychu.typed.CourseRecordPilotScopeDto
import moe.rinn.mychu.typed.CourseRecordPilotStatusDto
import moe.rinn.mychu.typed.CourseRecordPilotTypedAdapter
import moe.rinn.mychu.typed.FlutterError
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class CourseRecordPilotAndroidTest {
    @get:Rule
    val temporary = TemporaryFolder()

    private fun noteRecord(id: String, text: String = "hello") = CourseRecordNoteRecord(
        id = id,
        courseKey = "term|course",
        dayKey = "2026-10-08",
        text = text,
        createdAtUtcMicros = 1_700_000_000_000_000L,
        tags = listOf("tag"),
        lessonId = "lesson",
        positionMs = 12L,
    )

    private fun noteDto(id: String, text: String = "hello") = CourseRecordPilotNoteDto(
        id = id,
        courseKey = "term|course",
        dayKey = "2026-10-08",
        text = text,
        createdAtUtcMicros = 1_700_000_000_000_000L,
        tags = listOf("tag"),
        lessonId = "lesson",
        positionMs = 12L,
    )

    private fun service(root: File): CourseRecordPilotService =
        CourseRecordPilotService(AndroidCourseRecordFilePort(root))

    @Test
    fun filePortFsyncRenameNoReplaceAndPathGuards() {
        val root = temporary.newFolder("pilot-port")
        val port = AndroidCourseRecordFilePort(root)
        val hash = "a".repeat(64)
        port.writeTempSynced(hash, "course_records.1.tmp", "one".encodeToByteArray())
        assertTrue(port.exists(hash, "course_records.1.tmp"))
        assertEquals(RenameOutcome.RENAMED, port.renameNoReplace(hash, "course_records.1.tmp", "course_records.1.json"))
        assertEquals("one", port.readBytes(hash, "course_records.1.json")?.decodeToString())
        port.writeTempSynced(hash, "course_records.1.again.tmp", "two".encodeToByteArray())
        assertEquals(
            RenameOutcome.TARGET_EXISTS,
            port.renameNoReplace(hash, "course_records.1.again.tmp", "course_records.1.json"),
        )
        assertEquals("one", port.readBytes(hash, "course_records.1.json")?.decodeToString())
        assertTrue(port.delete(hash, "missing"))
        assertTrue(port.delete(hash, "course_records.1.again.tmp"))
        assertTrue(port.listFileNames(hash).contains("course_records.1.json"))
        var rejected = false
        try {
            port.listFileNames("not-a-hash")
        } catch (_: IllegalArgumentException) {
            rejected = true
        }
        assertTrue(rejected)
        rejected = false
        try {
            port.writeTempSynced(hash, "../escape", "x".encodeToByteArray())
        } catch (_: IllegalArgumentException) {
            rejected = true
        }
        assertTrue(rejected)
    }

    @Test
    fun realServicePersistsAcrossRecreationAndFailsClosedOnCorruption() = runBlocking {
        val root = temporary.newFolder("pilot-service")
        val first = service(root)
        val lease = first.transitionTo("synthetic:rin30:store", "engine-1").lease!!
        val saved = first.mutate(
            lease.leaseId,
            "engine-1",
            "op-save",
            false,
            null,
            CourseRecordMutation.Save(noteRecord("n1")),
        )
        assertEquals(CourseRecordStorageStatus.COMMITTED, saved.status)
        assertEquals(1L, saved.revision)
        val file = File(File(root, lease.accountHash), "course_records.1.json")
        assertTrue(file.isFile)
        assertTrue(file.length() in 1..(512 * 1024))
        assertTrue(File(file.parentFile, "course_records.1.json").readText().contains("course_records"))

        val recreated = service(root)
        val lease2 = recreated.transitionTo("synthetic:rin30:store", "engine-2").lease!!
        val read = recreated.listNotes(lease2.leaseId, "engine-2")
        assertEquals(CourseRecordStorageStatus.OK, read.status)
        assertEquals(1L, read.revision)
        assertEquals(listOf("n1"), read.notes.map { it.id })

        file.writeText("corrupt")
        val corrupt = recreated.listNotes(lease2.leaseId, "engine-2")
        assertEquals(CourseRecordStorageStatus.STORAGE_CORRUPT, corrupt.status)
        assertTrue(corrupt.notes.isEmpty())
        assertTrue(file.exists())
    }

    @Test
    fun concurrentWritesAndReadsRemainSerializedAndSurviveRecreation() = runBlocking {
        val root = temporary.newFolder("pilot-concurrent")
        val service = service(root)
        val lease = service.transitionTo(
            "synthetic:rin30:concurrent",
            "engine-concurrent",
        ).lease!!
        val writes = (1..8).map { index ->
            async(Dispatchers.Default) {
                service.mutate(
                    lease.leaseId,
                    "engine-concurrent",
                    "op-write-$index",
                    false,
                    null,
                    CourseRecordMutation.Save(noteRecord("n$index")),
                )
            }
        }
        val readBursts = (1..4).map {
            async(Dispatchers.Default) {
                (1..6).map {
                    service.listNotes(lease.leaseId, "engine-concurrent")
                }
            }
        }
        val writeResults = writes.awaitAll()
        assertTrue(writeResults.all { it.status == CourseRecordStorageStatus.COMMITTED })
        assertEquals((1L..8L).toSet(), writeResults.mapNotNull { it.revision }.toSet())
        val readResults = readBursts.awaitAll().flatten()
        assertTrue(readResults.all { it.status == CourseRecordStorageStatus.OK })
        for (read in readResults) {
            assertEquals(read.revision ?: 0L, read.notes.size.toLong())
            assertEquals(read.notes.size, read.notes.map { it.id }.toSet().size)
            assertTrue((read.revision ?: 0L) in 0L..8L)
        }
        val finalRead = service.listNotes(lease.leaseId, "engine-concurrent")
        assertEquals(8L, finalRead.revision)
        assertEquals(
            (1..8).map { "n$it" }.toSet(),
            finalRead.notes.map { it.id }.toSet(),
        )

        val reopened = service(root)
        val reopenedLease = reopened.transitionTo(
            "synthetic:rin30:concurrent",
            "engine-reopened",
        ).lease!!
        val persisted = reopened.listNotes(reopenedLease.leaseId, "engine-reopened")
        assertEquals(CourseRecordStorageStatus.OK, persisted.status)
        assertEquals(8L, persisted.revision)
        assertEquals(
            finalRead.notes.map { it.id }.toSet(),
            persisted.notes.map { it.id }.toSet(),
        )
    }

    private fun <T> invoke(block: ((Result<T>) -> Unit) -> Unit): Result<T> =
        runBlocking {
            val deferred = CompletableDeferred<Result<T>>()
            block { deferred.complete(it) }
            deferred.await()
        }

    private fun <T> requireSuccess(result: Result<T>): T {
        val failure = result.exceptionOrNull()
        if (failure != null) throw AssertionError("expected success but got $failure")
        return result.getOrThrow()
    }

    private fun <T> requireFailure(result: Result<T>): FlutterError {
        val error = result.exceptionOrNull()
        assertTrue("expected FlutterError but got $error", error is FlutterError)
        return error as FlutterError
    }

    @Test
    fun adapterBindsLeaseAtRequestAndRejectsOldLeaseAfterNewGrantInSameEngine() {
        val root = temporary.newFolder("pilot-adapter")
        val lifecycle = HostEngineLifecycle()
        val binding = lifecycle.attach { }
        val replies = PendingReplyRegistry()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        val service = service(root)
        val adapter = CourseRecordPilotTypedAdapter(
            service = service,
            lifecycle = lifecycle,
            binding = binding,
            replies = replies,
            workerScope = scope,
            revocationScope = scope,
            ioDispatcher = Dispatchers.Unconfined,
            engineBindingNonce = "engine-a",
        )
        try {
            val mismatch = invoke<CourseRecordPilotScopeDto?> {
                adapter.grantPilotScope(1L, 2L, "synthetic:rin30:a", it)
            }
            assertEquals(CourseRecordCodes.PILOT_PROTOCOL_MISMATCH, requireFailure(mismatch).code)

            val forbidden = invoke {
                adapter.grantPilotScope(2L, 1L, "real:account", it)
            }
            assertEquals(CourseRecordCodes.PILOT_SCOPE_FORBIDDEN, requireFailure(forbidden).code)
            assertEquals(null, requireFailure(forbidden).message)

            val leaseA = requireSuccess(
                invoke { adapter.grantPilotScope(3L, 1L, "synthetic:rin30:a", it) },
            )
            assertNotNull(leaseA)
            val saved = requireSuccess(
                invoke {
                    adapter.saveNote(
                        4L,
                        1L,
                        leaseA!!.leaseId,
                        "op-a-1",
                        false,
                        null,
                        noteDto("a-note"),
                        it,
                    )
                },
            )
            assertEquals(CourseRecordPilotStatusDto.COMMITTED, saved.status)
            assertEquals(1L, saved.revision)

            val leaseB = requireSuccess(
                invoke { adapter.grantPilotScope(5L, 1L, "synthetic:rin30:b", it) },
            )
            assertNotNull(leaseB)
            assertFalse(leaseA!!.leaseId == leaseB!!.leaseId)
            val oldRead = requireSuccess(
                invoke { adapter.listNotes(6L, 1L, leaseA.leaseId, it) },
            )
            assertEquals(CourseRecordPilotStatusDto.SCOPE_UNAVAILABLE, oldRead.status)
            assertTrue(oldRead.notes.isEmpty())
            val oldWrite = requireSuccess(
                invoke {
                    adapter.saveNote(
                        7L,
                        1L,
                        leaseA.leaseId,
                        "op-a-late",
                        false,
                        null,
                        noteDto("late"),
                        it,
                    )
                },
            )
            assertEquals(CourseRecordPilotStatusDto.SCOPE_REVOKED, oldWrite.status)
            val newRead = requireSuccess(
                invoke { adapter.listNotes(8L, 1L, leaseB.leaseId, it) },
            )
            assertEquals(CourseRecordPilotStatusDto.OK, newRead.status)
            assertTrue(newRead.notes.isEmpty())

            val retry = requireSuccess(
                invoke {
                    adapter.saveNote(
                        9L,
                        1L,
                        leaseB.leaseId,
                        "op-b-1",
                        false,
                        null,
                        noteDto("b-note"),
                        it,
                    )
                },
            )
            assertEquals(CourseRecordPilotStatusDto.COMMITTED, retry.status)
            val retryAgain = requireSuccess(
                invoke {
                    adapter.saveNote(
                        10L,
                        1L,
                        leaseB.leaseId,
                        "op-b-1",
                        true,
                        null,
                        noteDto("b-note"),
                        it,
                    )
                },
            )
            assertEquals(CourseRecordPilotStatusDto.COMMITTED, retryAgain.status)
            assertEquals(1L, retryAgain.revision)
            val conflict = requireSuccess(
                invoke {
                    adapter.saveNote(
                        11L,
                        1L,
                        leaseB.leaseId,
                        "op-b-1",
                        false,
                        null,
                        noteDto("b-note", text = "changed"),
                        it,
                    )
                },
            )
            assertEquals(CourseRecordPilotStatusDto.NOT_COMMITTED, conflict.status)
            assertEquals(CourseRecordCodes.OPERATION_ID_CONFLICT, conflict.code)
        } finally {
            adapter.close()
            replies.clear()
            lifecycle.detach(binding)
            scope.cancel()
        }
    }

    @Test
    fun oldEngineAdapterCannotCallOrGrantAfterNewBindingAndCloseRevokesLease() {
        val root = temporary.newFolder("pilot-engine")
        val lifecycle = HostEngineLifecycle()
        val oldBinding = lifecycle.attach { }
        val oldReplies = PendingReplyRegistry()
        val oldScope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        val service = service(root)
        val oldAdapter = CourseRecordPilotTypedAdapter(
            service = service,
            lifecycle = lifecycle,
            binding = oldBinding,
            replies = oldReplies,
            workerScope = oldScope,
            revocationScope = oldScope,
            ioDispatcher = Dispatchers.Unconfined,
            engineBindingNonce = "engine-old",
        )
        val leaseOld = requireSuccess(
            invoke { oldAdapter.grantPilotScope(1L, 1L, "synthetic:rin30:a", it) },
        )
        assertNotNull(leaseOld)
        val oldRepliesCleared = oldReplies
        oldRepliesCleared.clear()
        val newReplies = PendingReplyRegistry()
        val newScope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        val newBinding = lifecycle.attach { }
        val newAdapter = CourseRecordPilotTypedAdapter(
            service = service,
            lifecycle = lifecycle,
            binding = newBinding,
            replies = newReplies,
            workerScope = newScope,
            revocationScope = newScope,
            ioDispatcher = Dispatchers.Unconfined,
            engineBindingNonce = "engine-new",
        )
        try {
            val lateOld = invoke {
                oldAdapter.listNotes(2L, 1L, leaseOld!!.leaseId, it)
            }
            assertEquals(
                CourseRecordCodes.PILOT_ENGINE_DETACHED,
                requireFailure(lateOld).code,
            )
            val lateGrant = invoke {
                oldAdapter.grantPilotScope(3L, 1L, "synthetic:rin30:old", it)
            }
            assertEquals(
                CourseRecordCodes.PILOT_ENGINE_DETACHED,
                requireFailure(lateGrant).code,
            )
            val leaseNew = requireSuccess(
                invoke { newAdapter.grantPilotScope(4L, 1L, "synthetic:rin30:b", it) },
            )
            assertNotNull(leaseNew)
            val oldLeaseRead = requireSuccess(
                invoke { newAdapter.listNotes(5L, 1L, leaseOld!!.leaseId, it) },
            )
            assertEquals(CourseRecordPilotStatusDto.SCOPE_UNAVAILABLE, oldLeaseRead.status)
            val ok = requireSuccess(
                invoke { newAdapter.listNotes(6L, 1L, leaseNew!!.leaseId, it) },
            )
            assertEquals(CourseRecordPilotStatusDto.OK, ok.status)
            newAdapter.close()
            runBlocking {
                val afterClose = service.listNotes(leaseNew!!.leaseId, "engine-new")
                assertEquals(CourseRecordStorageStatus.SCOPE_UNAVAILABLE, afterClose.status)
            }
        } finally {
            oldAdapter.close()
            oldReplies.clear()
            newAdapter.close()
            newReplies.clear()
            lifecycle.detach(newBinding)
            oldScope.cancel()
            newScope.cancel()
        }
    }

    @Test
    fun adapterMapsMigrationResultWithoutLeakingText() {
        val root = temporary.newFolder("pilot-migrate")
        val lifecycle = HostEngineLifecycle()
        val binding = lifecycle.attach { }
        val replies = PendingReplyRegistry()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        val service = service(root)
        val adapter = CourseRecordPilotTypedAdapter(
            service = service,
            lifecycle = lifecycle,
            binding = binding,
            replies = replies,
            workerScope = scope,
            revocationScope = scope,
            ioDispatcher = Dispatchers.Unconfined,
            engineBindingNonce = "engine-migrate",
        )
        try {
            val lease = requireSuccess(
                invoke { adapter.grantPilotScope(1L, 1L, "synthetic:rin30:legacy", it) },
            )
            assertNotNull(lease)
            val migrated = requireSuccess(
                invoke {
                    adapter.importLegacySynthetic(
                        2L,
                        1L,
                        lease!!.leaseId,
                        "op-migrate",
                        """[{"id":"n1","courseKey":"c","dayKey":"d","text":"legacy text","createdAt":"1970-01-01T00:00:00Z"}]""",
                        0L,
                        it,
                    )
                },
            )
            assertEquals(CourseRecordPilotStatusDto.COMMITTED, migrated.status)
            assertEquals(CourseRecordCodes.LEGACY_MIGRATED, migrated.code)
            assertEquals(1L, migrated.migratedCount)
            val read = requireSuccess(
                invoke { adapter.listNotes(3L, 1L, lease!!.leaseId, it) },
            )
            assertEquals(CourseRecordPilotStatusDto.OK, read.status)
            assertEquals("legacy text", read.notes.single().text)
            assertNull(read.notes.single().legacyCreatedAtText)
        } finally {
            adapter.close()
            replies.clear()
            lifecycle.detach(binding)
            scope.cancel()
        }
    }

    @Test
    fun adapterCloseIsNonBlockingAndNewLeaseStillWaitsForCommitBarrier() = runBlocking {
        val root = temporary.newFolder("pilot-close-barrier")
        val renameEntered = CountDownLatch(1)
        val releaseRename = CountDownLatch(1)
        val blockingPort = BlockingRenamePort(
            AndroidCourseRecordFilePort(root),
            renameEntered,
            releaseRename,
        )
        val service = CourseRecordPilotService(blockingPort)
        val lifecycle = HostEngineLifecycle()
        val oldBinding = lifecycle.attach { }
        val oldReplies = PendingReplyRegistry()
        val oldScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val oldAdapter = CourseRecordPilotTypedAdapter(
            service = service,
            lifecycle = lifecycle,
            binding = oldBinding,
            replies = oldReplies,
            workerScope = oldScope,
            revocationScope = oldScope,
            ioDispatcher = Dispatchers.Unconfined,
            engineBindingNonce = "engine-old",
        )
        var newBinding: HostEngineLifecycle.Binding? = null
        var newAdapter: CourseRecordPilotTypedAdapter? = null
        val newReplies = PendingReplyRegistry()
        val newScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        try {
            val leaseOld = requireSuccess(
                invoke { oldAdapter.grantPilotScope(1L, 1L, "synthetic:rin30:a", it) },
            )!!
            // Simulate the new engine attaching before the old adapter tears down.
            val oldCommit = async(Dispatchers.Default) {
                service.mutate(
                    leaseOld.leaseId,
                    "engine-old",
                    "op-old",
                    false,
                    null,
                    CourseRecordMutation.Save(noteRecord("old")),
                )
            }
            assertTrue(renameEntered.await(5, TimeUnit.SECONDS))
            val closeStarted = System.nanoTime()
            oldAdapter.close()
            val closeElapsedMs = (System.nanoTime() - closeStarted) / 1_000_000
            assertTrue("close blocked for ${closeElapsedMs}ms", closeElapsedMs < 1_000)
            val oldRejected = invoke {
                oldAdapter.listNotes(2L, 1L, leaseOld.leaseId, it)
            }
            assertEquals(
                CourseRecordCodes.PILOT_ENGINE_DETACHED,
                requireFailure(oldRejected).code,
            )
            newBinding = lifecycle.attach { }
            val attachedNewAdapter = CourseRecordPilotTypedAdapter(
                service = service,
                lifecycle = lifecycle,
                binding = newBinding,
                replies = newReplies,
                workerScope = newScope,
                revocationScope = newScope,
                ioDispatcher = Dispatchers.Unconfined,
                engineBindingNonce = "engine-new",
            )
            newAdapter = attachedNewAdapter
            val grantResult = CompletableDeferred<Result<CourseRecordPilotScopeDto?>>()
            attachedNewAdapter.grantPilotScope(3L, 1L, "synthetic:rin30:b") {
                grantResult.complete(it)
            }
            val earlyGrant = withTimeoutOrNull(200) { grantResult.await() }
            assertNull(earlyGrant)
            releaseRename.countDown()
            val committed = oldCommit.await()
            assertEquals(CourseRecordStorageStatus.COMMITTED, committed.status)
            val leaseNew = requireSuccess(grantResult.await())
            assertNotNull(leaseNew)
            val readNew = requireSuccess(
                invoke { attachedNewAdapter.listNotes(4L, 1L, leaseNew!!.leaseId, it) },
            )
            assertEquals(CourseRecordPilotStatusDto.OK, readNew.status)
            val oldAfter = service.listNotes(leaseOld.leaseId, "engine-old")
            assertEquals(CourseRecordStorageStatus.SCOPE_UNAVAILABLE, oldAfter.status)
        } finally {
            releaseRename.countDown()
            oldAdapter.close()
            newAdapter?.close()
            oldReplies.clear()
            newReplies.clear()
            newBinding?.let { lifecycle.detach(it) }
            lifecycle.detach(oldBinding)
            oldScope.cancel()
            newScope.cancel()
        }
    }
}

private class BlockingRenamePort(
    private val delegate: CourseRecordFilePort,
    private val renameEntered: CountDownLatch,
    private val releaseRename: CountDownLatch,
) : CourseRecordFilePort {
    override fun listFileNames(accountHash: String): List<String> =
        delegate.listFileNames(accountHash)

    override fun readBytes(accountHash: String, fileName: String): ByteArray? =
        delegate.readBytes(accountHash, fileName)

    override fun writeTempSynced(accountHash: String, tempName: String, bytes: ByteArray) =
        delegate.writeTempSynced(accountHash, tempName, bytes)

    override fun exists(accountHash: String, fileName: String): Boolean =
        delegate.exists(accountHash, fileName)

    override fun renameNoReplace(
        accountHash: String,
        tempName: String,
        targetName: String,
    ): RenameOutcome {
        renameEntered.countDown()
        releaseRename.await(5, TimeUnit.SECONDS)
        return delegate.renameNoReplace(accountHash, tempName, targetName)
    }

    override fun delete(accountHash: String, fileName: String): Boolean =
        delegate.delete(accountHash, fileName)
}
