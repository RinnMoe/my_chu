package moe.rinn.mychu.shared.storage

import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull

private class MemoryPort : CourseRecordFilePort {
    val files = mutableMapOf<String, MutableMap<String, ByteArray>>()
    var failWrite = false
    var failDelete = false
    var corruptNextRename = false
    var cancelNextWrite = false
    var cancelNextList = false
    var cancelNextRead = false
    var cancelNextRename = false
    var renameOverride: RenameOutcome? = null
    var onWriteTemp: (() -> Unit)? = null
    var onRename: ((String, String) -> Unit)? = null

    private fun dir(accountHash: String): MutableMap<String, ByteArray> =
        files.getOrPut(accountHash) { mutableMapOf() }

    override fun listFileNames(accountHash: String): List<String> {
        if (cancelNextList) {
            cancelNextList = false
            throw CancellationException("injected list cancel")
        }
        return dir(accountHash).keys.toList()
    }

    override fun readBytes(accountHash: String, fileName: String): ByteArray? {
        if (cancelNextRead) {
            cancelNextRead = false
            throw CancellationException("injected read cancel")
        }
        return dir(accountHash)[fileName]?.copyOf()
    }

    override fun writeTempSynced(accountHash: String, tempName: String, bytes: ByteArray) {
        onWriteTemp?.invoke()
        if (cancelNextWrite) {
            cancelNextWrite = false
            throw CancellationException("injected write cancel")
        }
        if (failWrite) throw IllegalStateException("injected write failure")
        dir(accountHash)[tempName] = bytes.copyOf()
    }

    override fun exists(accountHash: String, fileName: String): Boolean =
        dir(accountHash).containsKey(fileName)

    override fun renameNoReplace(
        accountHash: String,
        tempName: String,
        targetName: String,
    ): RenameOutcome {
        if (cancelNextRename) {
            cancelNextRename = false
            throw CancellationException("injected rename cancel")
        }
        renameOverride?.let {
            renameOverride = null
            return it
        }
        val directory = dir(accountHash)
        val bytes = directory[tempName] ?: return RenameOutcome.FAILED
        if (directory.containsKey(targetName)) return RenameOutcome.TARGET_EXISTS
        directory.remove(tempName)
        directory[targetName] = if (corruptNextRename) {
            corruptNextRename = false
            "corrupt".encodeToByteArray()
        } else {
            bytes
        }
        onRename?.invoke(tempName, targetName)
        return RenameOutcome.RENAMED
    }

    override fun delete(accountHash: String, fileName: String): Boolean {
        if (failDelete) return false
        dir(accountHash).remove(fileName)
        return true
    }
}

private fun note(
    id: String,
    text: String = "text-$id",
    createdAtUtcMicros: Long = 1_700_000_000_000_000L,
) = CourseRecordNoteRecord(
    id = id,
    courseKey = "term|course",
    dayKey = "2026-10-08",
    text = text,
    createdAtUtcMicros = createdAtUtcMicros,
    tags = listOf("t1"),
    lessonId = "lesson-1",
    positionMs = 42L,
)

private suspend fun grant(
    service: CourseRecordPilotService,
    accountKey: String = "synthetic:rin30:account-a",
    engine: String = "engine-a",
): CourseRecordScopeLease {
    val result = service.transitionTo(accountKey, engine)
    assertTrue(result.accepted, "grant should be accepted: ${result.code}")
    return assertNotNull(result.lease)
}

class CourseRecordStoragePilotTest {
    @Test
    fun crudUsesImmutableRevisionsAndPreservesBusinessAnchors() = runBlocking {
        val port = MemoryPort()
        val service = CourseRecordPilotService(port)
        val lease = grant(service)

        assertEquals(CourseRecordStorageStatus.OK, service.listNotes(lease.leaseId, "engine-a").status)
        val first = service.mutate(
            lease.leaseId,
            "engine-a",
            "op-save-1",
            false,
            null,
            CourseRecordMutation.Save(note("n1")),
        )
        assertEquals(CourseRecordStorageStatus.COMMITTED, first.status)
        assertEquals(1L, first.revision)
        val hash = lease.accountHash
        assertTrue(port.files[hash]!!.containsKey("course_records.1.json"))
        assertFalse(port.files[hash]!!.keys.any { it.endsWith(".tmp") })

        val saved = service.listNotes(lease.leaseId, "engine-a")
        assertEquals(CourseRecordStorageStatus.OK, saved.status)
        assertEquals(1L, saved.revision)
        assertEquals("n1", saved.notes.single().id)

        val moved = service.mutate(
            lease.leaseId,
            "engine-a",
            "op-move-1",
            false,
            null,
            CourseRecordMutation.Move("n1", "term|other", "2026-10-09"),
        )
        assertEquals(CourseRecordStorageStatus.COMMITTED, moved.status)
        assertEquals(2L, moved.revision)
        val movedNote = service.listNotes(lease.leaseId, "engine-a").notes.single()
        assertEquals("term|other", movedNote.courseKey)
        assertEquals("2026-10-09", movedNote.dayKey)
        assertEquals(null, movedNote.lessonId)
        assertEquals(null, movedNote.positionMs)
        assertEquals(listOf("t1"), movedNote.tags)

        val noChange = service.mutate(
            lease.leaseId,
            "engine-a",
            "op-move-noop",
            false,
            null,
            CourseRecordMutation.Move("n1", "term|other", "2026-10-09"),
        )
        assertEquals(CourseRecordStorageStatus.NOT_COMMITTED, noChange.status)
        assertEquals(CourseRecordCodes.NO_CHANGE, noChange.code)
        assertEquals(2L, service.listNotes(lease.leaseId, "engine-a").revision)

        val deleted = service.mutate(
            lease.leaseId,
            "engine-a",
            "op-delete-1",
            false,
            null,
            CourseRecordMutation.Delete("n1"),
        )
        assertEquals(CourseRecordStorageStatus.COMMITTED, deleted.status)
        assertEquals(3L, deleted.revision)
        val afterDelete = service.listNotes(lease.leaseId, "engine-a")
        assertTrue(afterDelete.notes.isEmpty())
        assertEquals(3L, afterDelete.revision)
        assertTrue(port.files[hash]!!.keys.single() == "course_records.3.json")
    }

    @Test
    fun requestLeaseIsBoundAtInitiationAndCannotRideANewGrant() = runBlocking {
        val port = MemoryPort()
        val service = CourseRecordPilotService(port)
        val leaseA = grant(service, "synthetic:rin30:account-a", "engine-a")
        assertTrue(
            service.mutate(
                leaseA.leaseId,
                "engine-a",
                "a-save",
                false,
                null,
                CourseRecordMutation.Save(note("a-note")),
            ).status == CourseRecordStorageStatus.COMMITTED,
        )

        val leaseB = grant(service, "synthetic:rin30:account-b", "engine-b")
        val lateRead = service.listNotes(leaseA.leaseId, "engine-a")
        assertEquals(CourseRecordStorageStatus.SCOPE_UNAVAILABLE, lateRead.status)
        val lateWrite = service.mutate(
            leaseA.leaseId,
            "engine-a",
            "a-late",
            false,
            null,
            CourseRecordMutation.Save(note("late")),
        )
        assertEquals(CourseRecordStorageStatus.SCOPE_REVOKED, lateWrite.status)
        val notesB = service.listNotes(leaseB.leaseId, "engine-b")
        assertEquals(CourseRecordStorageStatus.OK, notesB.status)
        assertTrue(notesB.notes.isEmpty())
        assertEquals("engine-a", leaseA.engineBindingNonce)
        assertFalse(leaseA.leaseId == leaseB.leaseId)

        val leaseA2 = grant(service, "synthetic:rin30:account-a", "engine-b")
        assertEquals(listOf("a-note"), service.listNotes(leaseA2.leaseId, "engine-b").notes.map { it.id })
    }

    @Test
    fun overlappingTransitionsAndLateGrantsCannotReviveOldScope() = runBlocking {
        val service = CourseRecordPilotService(MemoryPort())
        val ticketA = service.beginTransition("engine-a")!!
        val ticketB = service.beginTransition("engine-b")!!
        val staleA = service.completeGrant(
            ticketA,
            "synthetic:rin30:account-a",
            "engine-a",
        )
        assertFalse(staleA.accepted)
        assertEquals(CourseRecordCodes.STALE_TRANSITION, staleA.code)
        val grantedB = service.completeGrant(
            ticketB,
            "synthetic:rin30:account-b",
            "engine-b",
        )
        assertTrue(grantedB.accepted)
        val leaseB = assertNotNull(grantedB.lease)
        val lateA = service.completeGrant(
            ticketA,
            "synthetic:rin30:account-a",
            "engine-a",
        )
        assertFalse(lateA.accepted)
        assertEquals(CourseRecordStorageStatus.OK, service.listNotes(leaseB.leaseId, "engine-b").status)

        val withdrawTicket = service.beginTransition("engine-b")!!
        val lateB = service.completeGrant(
            withdrawTicket,
            null,
            "engine-b",
        )
        assertTrue(lateB.accepted)
        assertEquals(null, lateB.lease)
        assertEquals(
            CourseRecordStorageStatus.SCOPE_UNAVAILABLE,
            service.listNotes(leaseB.leaseId, "engine-b").status,
        )
        val leaseC = grant(service, "synthetic:rin30:account-c", "engine-c")
        val oldB = service.listNotes(leaseB.leaseId, "engine-b")
        assertEquals(CourseRecordStorageStatus.SCOPE_UNAVAILABLE, oldB.status)
        assertEquals(CourseRecordStorageStatus.OK, service.listNotes(leaseC.leaseId, "engine-c").status)
    }

    @Test
    fun detachedEngineCannotMutateLeaseControlPlaneOrRegainLease() = runBlocking {
        val service = CourseRecordPilotService(MemoryPort())
        val leaseOld = grant(service, "synthetic:rin30:old", "engine-old")
        val pendingTicket = service.beginTransition("engine-old")!!
        service.detachEngineBinding("engine-old")
        assertEquals(null, service.beginTransition("engine-old"))
        val stale = service.completeGrant(
            pendingTicket,
            "synthetic:rin30:old",
            "engine-old",
        )
        assertFalse(stale.accepted)
        assertEquals(CourseRecordCodes.PILOT_ENGINE_DETACHED, stale.code)
        val oldGrant = service.transitionTo("synthetic:rin30:old", "engine-old")
        assertFalse(oldGrant.accepted)
        assertEquals(CourseRecordCodes.PILOT_ENGINE_DETACHED, oldGrant.code)

        val leaseNew = grant(service, "synthetic:rin30:new", "engine-new")
        assertEquals(
            CourseRecordStorageStatus.OK,
            service.listNotes(leaseNew.leaseId, "engine-new").status,
        )
        assertEquals(null, service.beginTransition("engine-old"))
        assertFalse(service.transitionTo(null, "engine-old").accepted)
        service.revokeEngineLease("engine-old")
        assertEquals(
            CourseRecordStorageStatus.OK,
            service.listNotes(leaseNew.leaseId, "engine-new").status,
        )
        assertEquals(
            CourseRecordStorageStatus.SCOPE_UNAVAILABLE,
            service.listNotes(leaseOld.leaseId, "engine-old").status,
        )
    }

    @Test
    fun detachDuringWaitingTransitionCannotRevokeNewLease() = runBlocking {
        val port = MemoryPort()
        val renameEntered = CountDownLatch(1)
        val releaseRename = CountDownLatch(1)
        port.onRename = { _, _ ->
            renameEntered.countDown()
            releaseRename.await(5, TimeUnit.SECONDS)
        }
        val service = CourseRecordPilotService(port)
        val oldLease = grant(service, "synthetic:rin30:old", "engine-old")
        val commit = async(Dispatchers.Default) {
            service.mutate(
                oldLease.leaseId,
                "engine-old",
                "op-old",
                false,
                null,
                CourseRecordMutation.Save(note("old")),
            )
        }
        assertTrue(renameEntered.await(5, TimeUnit.SECONDS))
        val oldTransition = async(Dispatchers.Default) {
            service.beginTransition("engine-old")
        }
        service.detachEngineBinding("engine-old")
        releaseRename.countDown()
        assertEquals(CourseRecordStorageStatus.COMMITTED, commit.await().status)
        assertEquals(null, oldTransition.await())
        val leaseNew = grant(service, "synthetic:rin30:new", "engine-new")
        assertEquals(
            CourseRecordStorageStatus.OK,
            service.listNotes(leaseNew.leaseId, "engine-new").status,
        )
        assertEquals(null, service.beginTransition("engine-old"))
        assertEquals(
            CourseRecordStorageStatus.OK,
            service.listNotes(leaseNew.leaseId, "engine-new").status,
        )
    }

    @Test
    fun detachDoesNotWaitForBlockingGrantPreparation() = runBlocking {
        val tokenStarted = CountDownLatch(1)
        val releaseToken = CountDownLatch(1)
        val fallback = DefaultScopeTokenSource()
        val tokens = ScopeTokenSource { byteCount ->
            if (byteCount == 32) {
                tokenStarted.countDown()
                releaseToken.await(5, TimeUnit.SECONDS)
            }
            fallback.nextHex(byteCount)
        }
        val service = CourseRecordPilotService(MemoryPort(), tokens)
        val ticket = service.beginTransition("engine-slow")!!
        val grant = async(Dispatchers.Default) {
            service.completeGrant(ticket, "synthetic:rin30:slow", "engine-slow")
        }
        assertTrue(tokenStarted.await(5, TimeUnit.SECONDS))
        val detach = async(Dispatchers.Default) {
            service.detachEngineBinding("engine-slow")
        }
        val detachedWhileTokenBlocked = try {
            withTimeoutOrNull(1_000) { detach.await() } != null
        } finally {
            releaseToken.countDown()
        }
        assertTrue(detachedWhileTokenBlocked)
        val result = grant.await()
        assertFalse(result.accepted)
        assertEquals(CourseRecordCodes.PILOT_ENGINE_DETACHED, result.code)
        assertEquals(null, service.beginTransition("engine-slow"))
    }

    @Test
    fun realAccountKeysAndProtocolLikeLeasesAreRejected() = runBlocking {
        val service = CourseRecordPilotService(MemoryPort())
        val forbidden = service.transitionTo("real:account", "engine-a")
        assertFalse(forbidden.accepted)
        assertEquals(CourseRecordCodes.PILOT_SCOPE_FORBIDDEN, forbidden.code)
        val guest = service.completeGrant(
            CourseRecordTransitionTicket(0, "engine-a"),
            null,
            "engine-a",
        )
        assertFalse(guest.accepted)
        val ticket = service.beginTransition("engine-a")!!
        val guestComplete = service.completeGrant(ticket, null, "engine-a")
        assertTrue(guestComplete.accepted)
        assertEquals(null, guestComplete.lease)
        val unknown = service.listNotes("not-a-lease", "engine-a")
        assertEquals(CourseRecordStorageStatus.SCOPE_UNAVAILABLE, unknown.status)
    }

    @Test
    fun operationReceiptsAreContentBoundAndEvictionStaysOutcomeUnknown() = runBlocking {
        val port = MemoryPort()
        val service = CourseRecordPilotService(port, maxReceipts = 3)
        val lease = grant(service)
        val firstNote = note("n1")
        val first = service.mutate(
            lease.leaseId,
            "engine-a",
            "op-a",
            false,
            null,
            CourseRecordMutation.Save(firstNote),
        )
        assertEquals(CourseRecordStorageStatus.COMMITTED, first.status)
        val retried = service.mutate(
            lease.leaseId,
            "engine-a",
            "op-a",
            false,
            null,
            CourseRecordMutation.Save(firstNote),
        )
        assertEquals(CourseRecordStorageStatus.COMMITTED, retried.status)
        assertEquals(CourseRecordCodes.ALREADY_COMMITTED, retried.code)
        assertEquals(1L, retried.revision)
        val conflict = service.mutate(
            lease.leaseId,
            "engine-a",
            "op-a",
            false,
            null,
            CourseRecordMutation.Save(note("n1", text = "different")),
        )
        assertEquals(CourseRecordStorageStatus.NOT_COMMITTED, conflict.status)
        assertEquals(CourseRecordCodes.OPERATION_ID_CONFLICT, conflict.code)

        var revision = 1L
        for (i in 1..3) {
            val result = service.mutate(
                lease.leaseId,
                "engine-a",
                "op-follow-$i",
                false,
                null,
                CourseRecordMutation.Save(note("n$i", text = "v$i")),
            )
            assertEquals(CourseRecordStorageStatus.COMMITTED, result.status)
            revision = assertNotNull(result.revision)
        }
        val evicted = service.mutate(
            lease.leaseId,
            "engine-a",
            "op-a",
            true,
            null,
            CourseRecordMutation.Save(firstNote),
        )
        assertEquals(CourseRecordStorageStatus.OUTCOME_UNKNOWN, evicted.status)
        assertEquals(CourseRecordCodes.OPERATION_RECEIPT_EVICTED, evicted.code)
        assertEquals(revision, service.listNotes(lease.leaseId, "engine-a").revision)

        val missingDelete = service.mutate(
            lease.leaseId,
            "engine-a",
            "op-delete-missing",
            false,
            null,
            CourseRecordMutation.Delete("unknown"),
        )
        assertEquals(CourseRecordStorageStatus.NOT_COMMITTED, missingDelete.status)
        assertEquals(CourseRecordCodes.NOTE_NOT_FOUND, missingDelete.code)
        val retryDelete = service.mutate(
            lease.leaseId,
            "engine-a",
            "op-delete-missing",
            true,
            null,
            CourseRecordMutation.Delete("unknown"),
        )
        assertEquals(CourseRecordStorageStatus.OUTCOME_UNKNOWN, retryDelete.status)
    }

    @Test
    fun commitGateRevocationAbortsAStagedWriteAndPropagatesNoScopedWrite() = runBlocking {
        val port = MemoryPort()
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        port.onWriteTemp = {
            started.countDown()
            release.await(5, TimeUnit.SECONDS)
        }
        val service = CourseRecordPilotService(port)
        val lease = grant(service)
        val deferred = async(Dispatchers.Default) {
            service.mutate(
                lease.leaseId,
                "engine-a",
                "op-staged",
                false,
                null,
                CourseRecordMutation.Save(note("staged")),
            )
        }
        assertTrue(started.await(5, TimeUnit.SECONDS))
        val revoke = service.beginTransition("engine-a")!!
        release.countDown()
        val result = deferred.await()
        assertEquals(CourseRecordStorageStatus.NOT_COMMITTED, result.status)
        assertEquals(CourseRecordCodes.SCOPE_REVOKED, result.code)
        assertEquals(0, port.files[lease.accountHash]?.keys?.count { it.endsWith(".json") } ?: 0)
        assertTrue(
            port.files[lease.accountHash].orEmpty().keys.none { it.endsWith(".tmp") },
        )
        val guest = service.completeGrant(revoke, null, "engine-a")
        assertTrue(guest.accepted)
    }

    @Test
    fun revocationWaitsForCommitGateWhenCommitAlreadyHoldsIt() = runBlocking {
        val port = MemoryPort()
        val renameEntered = CountDownLatch(1)
        val releaseRename = CountDownLatch(1)
        port.onRename = { _, _ ->
            renameEntered.countDown()
            releaseRename.await(5, TimeUnit.SECONDS)
        }
        val service = CourseRecordPilotService(port)
        val lease = grant(service)
        val write = async(Dispatchers.Default) {
            service.mutate(
                lease.leaseId,
                "engine-a",
                "op-locked",
                false,
                null,
                CourseRecordMutation.Save(note("locked")),
            )
        }
        assertTrue(renameEntered.await(5, TimeUnit.SECONDS))
        val revokeStarted = CountDownLatch(1)
        val revokeDone = CountDownLatch(1)
        val revoke = async(Dispatchers.Default) {
            revokeStarted.countDown()
            val ticket = service.beginTransition("engine-a")!!
            revokeDone.countDown()
            ticket
        }
        assertTrue(revokeStarted.await(5, TimeUnit.SECONDS))
        assertFalse(revokeDone.await(200, TimeUnit.MILLISECONDS))
        releaseRename.countDown()
        val committed = write.await()
        assertEquals(CourseRecordStorageStatus.COMMITTED, committed.status)
        assertEquals(1L, committed.revision)
        val ticket = revoke.await()
        assertTrue(revokeDone.await(5, TimeUnit.SECONDS))
        assertEquals(
            CourseRecordStorageStatus.SCOPE_UNAVAILABLE,
            service.listNotes(lease.leaseId, "engine-a").status,
        )
        val late = service.mutate(
            lease.leaseId,
            "engine-a",
            "op-late",
            false,
            null,
            CourseRecordMutation.Save(note("late")),
        )
        assertEquals(CourseRecordStorageStatus.SCOPE_REVOKED, late.status)
        val guest = service.completeGrant(ticket, null, "engine-a")
        assertTrue(guest.accepted)
    }

    @Test
    fun migrationRejectsMapsEmptyAndPreservesLegacySemantics() = runBlocking {
        val service = CourseRecordPilotService(MemoryPort())
        val lease = grant(service)
        val absent = service.importLegacySynthetic(
            lease.leaseId,
            "engine-a",
            "mig-absent",
            null,
            480,
        )
        assertEquals(CourseRecordStorageStatus.NOT_COMMITTED, absent.status)
        assertEquals(CourseRecordCodes.LEGACY_ABSENT, absent.code)
        assertTrue(service.listNotes(lease.leaseId, "engine-a").notes.isEmpty())

        val corrupt = service.importLegacySynthetic(
            lease.leaseId,
            "engine-a",
            "mig-corrupt",
            "not-json",
            480,
        )
        assertEquals(CourseRecordCodes.LEGACY_CORRUPT, corrupt.code)
        val partial = service.importLegacySynthetic(
            lease.leaseId,
            "engine-a",
            "mig-partial",
            """[{"id":"a","courseKey":"c","dayKey":"d","text":"t","createdAt":"1970-01-01T00:00:00Z"},42]""",
            0,
        )
        assertEquals(CourseRecordCodes.LEGACY_PARTIAL_INVALID, partial.code)
        assertEquals(1, partial.rejectedCount)
        val duplicate = service.importLegacySynthetic(
            lease.leaseId,
            "engine-a",
            "mig-duplicate",
            """[
              {"id":"a","courseKey":"c","dayKey":"d","text":"t","createdAt":"1970-01-01T00:00:00Z"},
              {"id":" a ","courseKey":"c","dayKey":"d","text":"t","createdAt":"1970-01-01T00:00:00Z"}
            ]""".trimIndent(),
            0,
        )
        assertEquals(CourseRecordCodes.LEGACY_AMBIGUOUS_DUPLICATE_IDS, duplicate.code)
        val unsupported = service.importLegacySynthetic(
            lease.leaseId,
            "engine-a",
            "mig-unsupported",
            """[{"id":{"x":1},"courseKey":"c","dayKey":"d","text":"t","createdAt":"1970-01-01T00:00:00Z"}]""",
            0,
        )
        assertEquals(CourseRecordCodes.LEGACY_UNSUPPORTED_SHAPE, unsupported.code)
        assertTrue(service.listNotes(lease.leaseId, "engine-a").notes.isEmpty())
    }

    @Test
    fun migrationCommitsOnceAndPreservesUnknownFieldsAndAnchors() = runBlocking {
        val port = MemoryPort()
        val service = CourseRecordPilotService(port)
        val lease = grant(service)
        val raw = """[
          {
            "id":" a ","courseKey":" k ","dayKey":" d ","text":" t ",
            "createdAt":"1970-01-01T08:00:00",
            "tags":[" x ","x","",5,null],
            "lessonId":"","positionMs":-5,
            "unknownField":{"kept":true}
          }
        ]""".trimIndent()
        val migrated = service.importLegacySynthetic(
            lease.leaseId,
            "engine-a",
            "mig-ok",
            raw,
            480,
        )
        assertEquals(CourseRecordStorageStatus.COMMITTED, migrated.status)
        assertEquals(CourseRecordCodes.LEGACY_MIGRATED, migrated.code)
        assertEquals(1L, migrated.revision)
        assertEquals(1, migrated.migratedCount)
        val loaded = service.listNotes(lease.leaseId, "engine-a")
        val saved = loaded.notes.single()
        assertEquals("a", saved.id)
        assertEquals("k", saved.courseKey)
        assertEquals("d", saved.dayKey)
        assertEquals("t", saved.text)
        assertEquals(0L, saved.createdAtUtcMicros)
        assertEquals("1970-01-01T08:00:00", saved.legacyCreatedAtText)
        assertEquals(listOf("x"), saved.tags)
        assertEquals("", saved.lessonId)
        assertEquals(-5L, saved.positionMs)
        assertEquals("""{"unknownField":{"kept":true}}""", saved.legacyExtensions)

        val revision = loaded.revision
        val again = service.importLegacySynthetic(
            lease.leaseId,
            "engine-a",
            "mig-again",
            """[]""",
            480,
        )
        assertEquals(CourseRecordStorageStatus.NOT_COMMITTED, again.status)
        assertEquals(CourseRecordCodes.MIGRATION_ALREADY_PRESENT, again.code)
        assertEquals(revision, again.revision)
        assertEquals(1, service.listNotes(lease.leaseId, "engine-a").notes.size)
        val sameOperation = service.importLegacySynthetic(
            lease.leaseId,
            "engine-a",
            "mig-ok",
            raw,
            480,
        )
        assertEquals(CourseRecordStorageStatus.COMMITTED, sameOperation.status)
        assertEquals(CourseRecordCodes.MIGRATION_ALREADY_COMMITTED, sameOperation.code)
        assertEquals(1L, sameOperation.revision)
        val conflict = service.importLegacySynthetic(
            lease.leaseId,
            "engine-a",
            "mig-ok",
            raw.replace("\" t \"", "\"different\""),
            480,
        )
        assertEquals(CourseRecordStorageStatus.NOT_COMMITTED, conflict.status)
        assertEquals(CourseRecordCodes.OPERATION_ID_CONFLICT, conflict.code)
        assertEquals(1, service.listNotes(lease.leaseId, "engine-a").notes.size)
        val offsetConflict = service.importLegacySynthetic(
            lease.leaseId,
            "engine-a",
            "mig-ok",
            raw,
            0,
        )
        assertEquals(CourseRecordStorageStatus.NOT_COMMITTED, offsetConflict.status)
        assertEquals(CourseRecordCodes.OPERATION_ID_CONFLICT, offsetConflict.code)
        assertEquals(0L, service.listNotes(lease.leaseId, "engine-a").notes.single().createdAtUtcMicros)
        val files = port.files[lease.accountHash]!!
        assertTrue(files.containsKey("course_records.1.json"))
        assertEquals(1, files.keys.count { it.endsWith(".json") })
    }

    @Test
    fun legacyDecoderMatchesDeclaredFormsAndRejectsInvalidDates() {
        val local = CourseRecordLegacyDecoder.decode(
            """[{"id":1,"courseKey":"c","dayKey":"d","text":true,"createdAt":"1970-01-01T08:00:00","positionMs":1.0}]""",
            480,
        )
        assertTrue(local is LegacyDecodeResult.Converted)
        val note = local.notes.single()
        assertEquals("1", note.id)
        assertEquals("true", note.text)
        assertEquals(0L, note.createdAtUtcMicros)
        assertEquals(null, note.positionMs)
        val offset = CourseRecordLegacyDecoder.decode(
            """[{"id":"a","courseKey":"c","dayKey":"d","text":"t","createdAt":"1970-01-01T00:00:00+01:00"}]""",
            0,
        )
        assertEquals(
            -3_600_000_000L,
            (offset as LegacyDecodeResult.Converted).notes.single().createdAtUtcMicros,
        )
        val invalid = CourseRecordLegacyDecoder.decode(
            """[{"id":"a","courseKey":"c","dayKey":"d","text":"t","createdAt":"2026-02-30T00:00:00Z"}]""",
            0,
        )
        assertTrue(invalid is LegacyDecodeResult.Rejected)
        assertEquals(
            LegacyDecodeResult.Rejected(CourseRecordCodes.LEGACY_PARTIAL_INVALID, 0, 1),
            invalid,
        )
        assertEquals(
            LegacyDecodeResult.Rejected(CourseRecordCodes.LEGACY_CORRUPT),
            CourseRecordLegacyDecoder.decode("", 0),
        )
        assertEquals(
            LegacyDecodeResult.Converted(emptyList(), empty = true),
            CourseRecordLegacyDecoder.decode("[]", 0),
        )
    }

    @Test
    fun legacyDartStoreFixtureMigratesThroughPilotContract() = runBlocking {
        val raw = checkNotNull(
            javaClass.getResourceAsStream("/course_record_legacy_v1.json"),
        ).bufferedReader(Charsets.UTF_8).use { it.readText() }.trim()
        val service = CourseRecordPilotService(MemoryPort())
        val lease = grant(service, "synthetic:rin30:fixture", "engine-fixture")
        val result = service.importLegacySynthetic(
            lease.leaseId,
            "engine-fixture",
            "op-fixture",
            raw,
            480,
        )
        assertEquals(CourseRecordStorageStatus.COMMITTED, result.status)
        assertEquals(CourseRecordCodes.LEGACY_MIGRATED, result.code)
        assertEquals(2, result.migratedCount)
        val read = service.listNotes(lease.leaseId, "engine-fixture")
        assertEquals(CourseRecordStorageStatus.OK, read.status)
        assertEquals(1L, read.revision)
        assertEquals(
            listOf("synthetic-note-1", "synthetic-note-2"),
            read.notes.map { it.id },
        )
        val first = read.notes[0]
        assertEquals("2026-2027-1|phy101", first.courseKey)
        assertEquals("2026-10-08", first.dayKey)
        assertEquals("合成旧版本课堂笔记", first.text)
        assertEquals(1_791_418_530_000_000L, first.createdAtUtcMicros)
        assertEquals("2026-10-08T08:15:30.000", first.legacyCreatedAtText)
        assertEquals(listOf("考试", "重点"), first.tags)
        assertEquals("lesson-1", first.lessonId)
        assertEquals(12345L, first.positionMs)
        val second = read.notes[1]
        assertEquals("2026-2027-1|math201", second.courseKey)
        assertEquals("2026-10-09", second.dayKey)
        assertEquals("第二条合成旧笔记", second.text)
        assertEquals(1_791_536_400_000_000L, second.createdAtUtcMicros)
        assertEquals("2026-10-09T09:00:00.000Z", second.legacyCreatedAtText)
        assertTrue(second.tags.isEmpty())
        assertEquals(null, second.lessonId)
        assertEquals(null, second.positionMs)
    }

    @Test
    fun corruptHighestRevisionFailsClosedWithoutUsingOlderRevision() = runBlocking {
        val port = MemoryPort()
        val service = CourseRecordPilotService(port)
        val lease = grant(service)
        val save = service.mutate(
            lease.leaseId,
            "engine-a",
            "op-1",
            false,
            null,
            CourseRecordMutation.Save(note("n1")),
        )
        assertEquals(CourseRecordStorageStatus.COMMITTED, save.status)
        val dir = port.files[lease.accountHash]!!
        dir["course_records.2.json"] = "not-a-document".encodeToByteArray()
        val read = service.listNotes(lease.leaseId, "engine-a")
        assertEquals(CourseRecordStorageStatus.STORAGE_CORRUPT, read.status)
        val write = service.mutate(
            lease.leaseId,
            "engine-a",
            "op-2",
            false,
            null,
            CourseRecordMutation.Save(note("n2")),
        )
        assertEquals(CourseRecordStorageStatus.STORAGE_CORRUPT, write.status)
        assertTrue(dir.containsKey("course_records.1.json"))
        assertTrue(dir.containsKey("course_records.2.json"))

        val unknownService = CourseRecordPilotService(port)
        val lease2 = grant(unknownService)
        val valid = port.readBytes(lease.accountHash, "course_records.1.json")!!
        val text = valid.decodeToString().replace("\"schemaVersion\":1", "\"schemaVersion\":2")
        dir.remove("course_records.1.json")
        dir["course_records.2.json"] = text.encodeToByteArray()
        val unsupported = unknownService.listNotes(lease2.leaseId, "engine-a")
        assertEquals(CourseRecordStorageStatus.UNSUPPORTED_SCHEMA, unsupported.status)
        val unsupportedWrite = unknownService.mutate(
            lease2.leaseId,
            "engine-a",
            "op-3",
            false,
            null,
            CourseRecordMutation.Save(note("n3")),
        )
        assertEquals(CourseRecordStorageStatus.UNSUPPORTED_SCHEMA, unsupportedWrite.status)
    }

    @Test
    fun cleanupFailureRetriesAndKeepsHighestAuthority() = runBlocking {
        val port = MemoryPort()
        val service = CourseRecordPilotService(port)
        val lease = grant(service)
        assertEquals(
            CourseRecordStorageStatus.COMMITTED,
            service.mutate(
                lease.leaseId,
                "engine-a",
                "op-1",
                false,
                null,
                CourseRecordMutation.Save(note("n1")),
            ).status,
        )
        port.failDelete = true
        assertEquals(
            CourseRecordStorageStatus.COMMITTED,
            service.mutate(
                lease.leaseId,
                "engine-a",
                "op-2",
                false,
                null,
                CourseRecordMutation.Save(note("n2")),
            ).status,
        )
        val dir = port.files[lease.accountHash]!!
        assertTrue(dir.containsKey("course_records.1.json"))
        val read = service.listNotes(lease.leaseId, "engine-a")
        assertEquals(CourseRecordStorageStatus.OK, read.status)
        assertEquals(2L, read.revision)
        assertEquals(setOf("n1", "n2"), read.notes.map { it.id }.toSet())
        port.failDelete = false
        service.listNotes(lease.leaseId, "engine-a")
        assertEquals(setOf("course_records.2.json"), dir.keys.toSet())
    }

    @Test
    fun deleteNeverFallsBackToAnOlderRevisionWithDeletedNote() = runBlocking {
        val port = MemoryPort()
        val service = CourseRecordPilotService(port)
        val lease = grant(service)
        service.mutate(
            lease.leaseId,
            "engine-a",
            "op-save",
            false,
            null,
            CourseRecordMutation.Save(note("secret")),
        )
        val deleted = service.mutate(
            lease.leaseId,
            "engine-a",
            "op-delete",
            false,
            null,
            CourseRecordMutation.Delete("secret"),
        )
        assertEquals(CourseRecordStorageStatus.COMMITTED, deleted.status)
        val dir = port.files[lease.accountHash]!!
        assertEquals(setOf("course_records.2.json"), dir.keys.toSet())
        dir["course_records.2.json"] = "corrupt".encodeToByteArray()
        val read = service.listNotes(lease.leaseId, "engine-a")
        assertEquals(CourseRecordStorageStatus.STORAGE_CORRUPT, read.status)
        assertTrue(read.notes.isEmpty())
    }

    @Test
    fun readbackFailureIsOutcomeUnknownAndCapacityIsBounded() = runBlocking {
        val port = MemoryPort()
        val service = CourseRecordPilotService(port, maxNotes = 1)
        val lease = grant(service)
        port.corruptNextRename = true
        val committed = service.mutate(
            lease.leaseId,
            "engine-a",
            "op-readback",
            false,
            null,
            CourseRecordMutation.Save(note("n1")),
        )
        // Commit trusts fsynced temp write + atomic no-replace rename without redundant full readback.
        assertEquals(CourseRecordStorageStatus.COMMITTED, committed.status)
        assertEquals(1L, committed.revision)
        assertTrue(port.exists(lease.accountHash, "course_records.1.json"))
        assertEquals(
            CourseRecordStorageStatus.STORAGE_CORRUPT,
            service.listNotes(lease.leaseId, "engine-a").status,
        )

        val port2 = MemoryPort()
        val service2 = CourseRecordPilotService(port2, maxNotes = 1)
        val lease2 = grant(service2)
        assertEquals(
            CourseRecordStorageStatus.COMMITTED,
            service2.mutate(
                lease2.leaseId,
                "engine-a",
                "op-1",
                false,
                null,
                CourseRecordMutation.Save(note("n1")),
            ).status,
        )
        val tooMany = service2.mutate(
            lease2.leaseId,
            "engine-a",
            "op-2",
            false,
            null,
            CourseRecordMutation.Save(note("n2")),
        )
        assertEquals(CourseRecordCodes.SIZE_EXCEEDED, tooMany.code)
        assertEquals(1L, service2.listNotes(lease2.leaseId, "engine-a").revision)
        val badNote = service2.mutate(
            lease2.leaseId,
            "engine-a",
            "op-3",
            false,
            null,
            CourseRecordMutation.Save(note("n1", text = "   ")),
        )
        assertEquals(CourseRecordCodes.INVALID_NOTE, badNote.code)
        val writeFailPort = MemoryPort().also { it.failWrite = true }
        val writeFailService = CourseRecordPilotService(writeFailPort)
        val failLease = grant(writeFailService)
        val fail = writeFailService.mutate(
            failLease.leaseId,
            "engine-a",
            "op-fail",
            false,
            null,
            CourseRecordMutation.Save(note("n1")),
        )
        assertEquals(CourseRecordStorageStatus.NOT_COMMITTED, fail.status)
        assertEquals(CourseRecordCodes.IO_FAILURE, fail.code)
        val sizePort = MemoryPort()
        val sizeService = CourseRecordPilotService(sizePort, maxDocumentBytes = 120)
        val sizeLease = grant(sizeService)
        val tooLarge = sizeService.mutate(
            sizeLease.leaseId,
            "engine-a",
            "op-too-large",
            false,
            null,
            CourseRecordMutation.Save(note("n1", text = "x".repeat(200))),
        )
        assertEquals(CourseRecordStorageStatus.NOT_COMMITTED, tooLarge.status)
        assertEquals(CourseRecordCodes.SIZE_EXCEEDED, tooLarge.code)
        assertTrue(sizePort.files[sizeLease.accountHash].orEmpty().isEmpty())
    }

    @Test
    fun targetConflictTempAndUnexpectedFilesStayOutOfBusinessReads() = runBlocking {
        val port = MemoryPort()
        val service = CourseRecordPilotService(port)
        val lease = grant(service)
        val dir = port.files.getOrPut(lease.accountHash) { mutableMapOf() }
        dir["course_records.0.json"] = "ignored".encodeToByteArray()
        dir["course_records.01.json"] = "ignored".encodeToByteArray()
        dir["notes.txt"] = "ignored".encodeToByteArray()
        dir["course_records.7.dead.tmp"] = "temp".encodeToByteArray()
        val read = service.listNotes(lease.leaseId, "engine-a")
        assertEquals(CourseRecordStorageStatus.OK, read.status)
        assertTrue(read.notes.isEmpty())
        assertFalse(dir.containsKey("course_records.7.dead.tmp"))

        port.renameOverride = RenameOutcome.TARGET_EXISTS
        val conflict = service.mutate(
            lease.leaseId,
            "engine-a",
            "op-target",
            false,
            null,
            CourseRecordMutation.Save(note("n1")),
        )
        assertEquals(CourseRecordStorageStatus.NOT_COMMITTED, conflict.status)
        assertEquals(CourseRecordCodes.TARGET_EXISTS, conflict.code)
        assertFalse(dir.keys.any { it.endsWith(".tmp") })
        val expectedConflict = service.mutate(
            lease.leaseId,
            "engine-a",
            "op-expected",
            false,
            5L,
            CourseRecordMutation.Save(note("n1")),
        )
        assertEquals(CourseRecordCodes.REVISION_CONFLICT, expectedConflict.code)
    }

    @Test
    fun cancellationPropagatesTransparentlyFromPort() = runBlocking {
        val port = MemoryPort()
        val service = CourseRecordPilotService(port)
        val lease = grant(service)

        // Commit path: writeTempSynced cancellation propagates and cleans up temp file.
        port.cancelNextWrite = true
        var caughtWriteCancel = false
        try {
            service.mutate(lease.leaseId, "engine-a", "op-cancel-write", false, null, CourseRecordMutation.Save(note("n1")))
        } catch (_: CancellationException) {
            caughtWriteCancel = true
        }
        assertTrue(caughtWriteCancel)
        assertTrue(port.files[lease.accountHash].orEmpty().keys.none { it.endsWith(".tmp") })

        // Load path: listFileNames cancellation propagates.
        port.cancelNextList = true
        var caughtListCancel = false
        try {
            service.listNotes(lease.leaseId, "engine-a")
        } catch (_: CancellationException) {
            caughtListCancel = true
        }
        assertTrue(caughtListCancel)

        // Commit a valid revision, then verify readBytes cancellation propagates on load.
        assertEquals(
            CourseRecordStorageStatus.COMMITTED,
            service.mutate(lease.leaseId, "engine-a", "op-ok", false, null, CourseRecordMutation.Save(note("n1"))).status,
        )
        port.cancelNextRead = true
        var caughtReadCancel = false
        try {
            service.listNotes(lease.leaseId, "engine-a")
        } catch (_: CancellationException) {
            caughtReadCancel = true
        }
        assertTrue(caughtReadCancel)

        // Commit path: renameNoReplace cancellation propagates and cleans up temp file.
        port.cancelNextRename = true
        var caughtRenameCancel = false
        try {
            service.mutate(lease.leaseId, "engine-a", "op-cancel-rename", false, null, CourseRecordMutation.Save(note("n2")))
        } catch (_: CancellationException) {
            caughtRenameCancel = true
        }
        assertTrue(caughtRenameCancel)
        assertTrue(port.files[lease.accountHash].orEmpty().keys.none { it.endsWith(".tmp") })
    }
}
