package moe.rinn.mychu.typed

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import moe.rinn.mychu.HostEngineLifecycle
import moe.rinn.mychu.PendingReplyRegistry
import moe.rinn.mychu.shared.storage.CourseRecordCodes
import moe.rinn.mychu.shared.storage.CourseRecordMutation
import moe.rinn.mychu.shared.storage.CourseRecordNoteRecord
import moe.rinn.mychu.shared.storage.CourseRecordPilotService
import moe.rinn.mychu.shared.storage.CourseRecordReadResult
import moe.rinn.mychu.shared.storage.CourseRecordScopeLease
import moe.rinn.mychu.shared.storage.CourseRecordStorageStatus
import moe.rinn.mychu.shared.storage.CourseRecordWriteResult

/**
 * Engine-bound typed adapter for the Debug-only, synthetic-only CourseRecordStore
 * pilot. It never resolves a request against the current active lease: the
 * request's lease id is checked against the native lease record and binding.
 */
internal class CourseRecordPilotTypedAdapter(
    private val service: CourseRecordPilotService,
    private val lifecycle: HostEngineLifecycle,
    private val binding: HostEngineLifecycle.Binding,
    private val replies: PendingReplyRegistry,
    private val workerScope: CoroutineScope,
    private val revocationScope: CoroutineScope,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val engineBindingNonce: String,
) : CourseRecordPilotHostApi {
    private data class Request(
        val job: Job,
        val complete: (Throwable?) -> Unit,
    )

    private val lock = Any()
    private val requests = mutableMapOf<Long, Request>()
    private var closed = false

    private fun isCurrent(): Boolean = synchronized(lock) {
        !closed && lifecycle.isCurrent(binding)
    }

    override fun grantPilotScope(
        requestId: Long,
        protocolVersion: Long,
        syntheticAccountKey: String?,
        callback: (Result<CourseRecordPilotScopeDto?>) -> Unit,
    ) {
        if (!validateEnvelope(requestId, protocolVersion, callback)) return
        submit<CourseRecordPilotScopeDto?>(
            requestId,
            callback,
        ) {
            if (syntheticAccountKey != null &&
                !syntheticAccountKey.startsWith(CourseRecordPilotService.SYNTHETIC_ACCOUNT_PREFIX)
            ) {
                return@submit Result.failure(error(CourseRecordCodes.PILOT_SCOPE_FORBIDDEN))
            }
            val grant = service.transitionTo(syntheticAccountKey, engineBindingNonce)
            if (!grant.accepted) {
                Result.failure(error(grant.code ?: CourseRecordCodes.PILOT_INVALID_REQUEST))
            } else {
                Result.success(grant.lease?.toDto())
            }
        }
    }

    override fun revokePilotScope(
        requestId: Long,
        protocolVersion: Long,
        callback: (Result<Boolean>) -> Unit,
    ) {
        if (!validateEnvelope(requestId, protocolVersion, callback)) return
        submit<Boolean>(requestId, callback) {
            val grant = service.transitionTo(null, engineBindingNonce)
            if (grant.accepted) {
                Result.success(true)
            } else {
                Result.failure(error(grant.code ?: CourseRecordCodes.PILOT_INVALID_REQUEST))
            }
        }
    }

    override fun listNotes(
        requestId: Long,
        protocolVersion: Long,
        leaseId: String,
        callback: (Result<CourseRecordPilotReadResultDto>) -> Unit,
    ) {
        if (!validateEnvelope(requestId, protocolVersion, callback)) return
        submit(requestId, callback) {
            val result = service.listNotes(leaseId, engineBindingNonce)
            Result.success(result.toDto())
        }
    }

    override fun saveNote(
        requestId: Long,
        protocolVersion: Long,
        leaseId: String,
        operationId: String,
        retryOfUnknown: Boolean,
        expectedRevision: Long?,
        note: CourseRecordPilotNoteDto,
        callback: (Result<CourseRecordPilotWriteResultDto>) -> Unit,
    ) {
        if (!validateEnvelope(requestId, protocolVersion, callback)) return
        submit(requestId, callback) {
            val copied = CourseRecordPilotNoteDto(
                id = note.id,
                courseKey = note.courseKey,
                dayKey = note.dayKey,
                text = note.text,
                createdAtUtcMicros = note.createdAtUtcMicros,
                legacyCreatedAtText = null,
                tags = note.tags,
                lessonId = note.lessonId,
                positionMs = note.positionMs,
            )
            val result = service.mutate(
                leaseId = leaseId,
                engineBindingNonce = engineBindingNonce,
                operationId = operationId,
                retryOfUnknown = retryOfUnknown,
                expectedRevision = expectedRevision,
                mutation = CourseRecordMutation.Save(copied.toRecord()),
            )
            Result.success(result.toDto())
        }
    }

    override fun moveNote(
        requestId: Long,
        protocolVersion: Long,
        leaseId: String,
        operationId: String,
        retryOfUnknown: Boolean,
        expectedRevision: Long?,
        noteId: String,
        courseKey: String,
        dayKey: String,
        callback: (Result<CourseRecordPilotWriteResultDto>) -> Unit,
    ) {
        if (!validateEnvelope(requestId, protocolVersion, callback)) return
        submit(requestId, callback) {
            val result = service.mutate(
                leaseId = leaseId,
                engineBindingNonce = engineBindingNonce,
                operationId = operationId,
                retryOfUnknown = retryOfUnknown,
                expectedRevision = expectedRevision,
                mutation = CourseRecordMutation.Move(noteId, courseKey, dayKey),
            )
            Result.success(result.toDto())
        }
    }

    override fun deleteNote(
        requestId: Long,
        protocolVersion: Long,
        leaseId: String,
        operationId: String,
        retryOfUnknown: Boolean,
        expectedRevision: Long?,
        noteId: String,
        callback: (Result<CourseRecordPilotWriteResultDto>) -> Unit,
    ) {
        if (!validateEnvelope(requestId, protocolVersion, callback)) return
        submit(requestId, callback) {
            val result = service.mutate(
                leaseId = leaseId,
                engineBindingNonce = engineBindingNonce,
                operationId = operationId,
                retryOfUnknown = retryOfUnknown,
                expectedRevision = expectedRevision,
                mutation = CourseRecordMutation.Delete(noteId),
            )
            Result.success(result.toDto())
        }
    }

    override fun importLegacySynthetic(
        requestId: Long,
        protocolVersion: Long,
        leaseId: String,
        operationId: String,
        legacyRaw: String?,
        localOffsetMinutes: Long,
        callback: (Result<CourseRecordPilotWriteResultDto>) -> Unit,
    ) {
        if (!validateEnvelope(requestId, protocolVersion, callback)) return
        if (localOffsetMinutes !in -14 * 60L..14 * 60L) {
            callback(Result.failure(error(CourseRecordCodes.PILOT_INVALID_REQUEST)))
            return
        }
        submit(requestId, callback) {
            val result = service.importLegacySynthetic(
                leaseId = leaseId,
                engineBindingNonce = engineBindingNonce,
                operationId = operationId,
                legacyRaw = legacyRaw,
                localOffsetMinutes = localOffsetMinutes.toInt(),
            )
            Result.success(result.toDto())
        }
    }

    fun close() {
        val pending = synchronized(lock) {
            if (closed) return
            closed = true
            val copy = requests.values.toList()
            requests.clear()
            copy
        }
        // Synchronous fence: the old engine/binding is unusable immediately.
        // Lease cleanup and the commit-gate barrier run off the caller thread.
        service.detachEngineBinding(engineBindingNonce)
        for (request in pending) {
            request.complete(error(CourseRecordCodes.PILOT_ENGINE_DETACHED))
            request.job.cancel()
        }
        revocationScope.launch {
            service.revokeEngineLease(engineBindingNonce)
        }
    }

    private fun <T> validateEnvelope(
        requestId: Long,
        protocolVersion: Long,
        callback: (Result<T>) -> Unit,
    ): Boolean {
        if (!isCurrent()) {
            callback(Result.failure(error(CourseRecordCodes.PILOT_ENGINE_DETACHED)))
            return false
        }
        if (protocolVersion != PROTOCOL_VERSION) {
            callback(Result.failure(error(CourseRecordCodes.PILOT_PROTOCOL_MISMATCH)))
            return false
        }
        if (requestId <= 0L) {
            callback(Result.failure(error(CourseRecordCodes.PILOT_INVALID_REQUEST)))
            return false
        }
        if (synchronized(lock) { requests.containsKey(requestId) || requests.size >= MAX_PENDING }) {
            callback(Result.failure(error(CourseRecordCodes.PILOT_INVALID_REQUEST)))
            return false
        }
        return true
    }

    private fun <T> submit(
        requestId: Long,
        callback: (Result<T>) -> Unit,
        block: suspend () -> Result<T>,
    ) {
        var outcome: Result<T>? = null
        val complete = replies.register { failure ->
            if (isCurrent()) {
                val result = outcome
                if (failure == null && result != null) {
                    callback(result)
                } else {
                    callback(Result.failure(failure ?: error(CourseRecordCodes.PILOT_INVALID_REQUEST)))
                }
            }
        }
        val job = workerScope.launch(start = CoroutineStart.LAZY) {
            try {
                outcome = withContext(ioDispatcher) { block() }
                complete(null)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                outcome = Result.failure(error(CourseRecordCodes.IO_FAILURE))
                complete(null)
            } finally {
                synchronized(lock) {
                    requests.remove(requestId)
                }
            }
        }
        val request = Request(job, complete)
        synchronized(lock) {
            if (closed) {
                complete(error(CourseRecordCodes.PILOT_ENGINE_DETACHED))
                job.cancel()
                return
            }
            requests[requestId] = request
        }
        job.start()
    }

    private fun error(code: String) = FlutterError(code, null, null)

    private fun CourseRecordScopeLease.toDto() = CourseRecordPilotScopeDto(
        leaseId = leaseId,
        scopeGeneration = scopeGeneration,
        accountHash = accountHash,
    )

    private fun CourseRecordPilotNoteDto.toRecord() = CourseRecordNoteRecord(
        id = id,
        courseKey = courseKey,
        dayKey = dayKey,
        text = text,
        createdAtUtcMicros = createdAtUtcMicros,
        legacyCreatedAtText = null,
        tags = tags,
        lessonId = lessonId,
        positionMs = positionMs,
        legacyExtensions = null,
    )

    private fun CourseRecordReadResult.toDto() = CourseRecordPilotReadResultDto(
        status = status.toPigeon(),
        code = code,
        revision = revision,
        notes = notes.map { note ->
            CourseRecordPilotNoteDto(
                id = note.id,
                courseKey = note.courseKey,
                dayKey = note.dayKey,
                text = note.text,
                createdAtUtcMicros = note.createdAtUtcMicros,
                legacyCreatedAtText = null,
                tags = note.tags,
                lessonId = note.lessonId,
                positionMs = note.positionMs,
            )
        },
    )

    private fun CourseRecordWriteResult.toDto() = CourseRecordPilotWriteResultDto(
        status = status.toPigeon(),
        code = code,
        revision = revision,
        operationId = operationId,
        migratedCount = migratedCount.toLong(),
        rejectedCount = rejectedCount.toLong(),
    )

    private fun CourseRecordStorageStatus.toPigeon(): CourseRecordPilotStatusDto =
        when (this) {
            CourseRecordStorageStatus.OK -> CourseRecordPilotStatusDto.OK
            CourseRecordStorageStatus.COMMITTED -> CourseRecordPilotStatusDto.COMMITTED
            CourseRecordStorageStatus.NOT_COMMITTED -> CourseRecordPilotStatusDto.NOT_COMMITTED
            CourseRecordStorageStatus.OUTCOME_UNKNOWN -> CourseRecordPilotStatusDto.OUTCOME_UNKNOWN
            CourseRecordStorageStatus.SCOPE_UNAVAILABLE -> CourseRecordPilotStatusDto.SCOPE_UNAVAILABLE
            CourseRecordStorageStatus.SCOPE_REVOKED -> CourseRecordPilotStatusDto.SCOPE_REVOKED
            CourseRecordStorageStatus.STORAGE_CORRUPT -> CourseRecordPilotStatusDto.STORAGE_CORRUPT
            CourseRecordStorageStatus.UNSUPPORTED_SCHEMA -> CourseRecordPilotStatusDto.UNSUPPORTED_SCHEMA
            CourseRecordStorageStatus.CONFLICT -> CourseRecordPilotStatusDto.CONFLICT
            CourseRecordStorageStatus.INVALID_REQUEST -> CourseRecordPilotStatusDto.INVALID_REQUEST
        }

    private companion object {
        const val PROTOCOL_VERSION = 1L
        const val MAX_PENDING = 16
    }
}
