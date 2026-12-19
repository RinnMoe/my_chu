package moe.rinn.mychu.shared.storage

import kotlin.time.Clock
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/**
 * Isolated Debug pilot owner for the CourseRecordStore business slice.
 *
 * The service combines the host-granted scope lease registry with a single-writer
 * immutable-revision file engine. It accepts only synthetic account keys and is
 * never wired into the production Dart CourseRecordStore path.
 */
class CourseRecordPilotService(
    private val port: CourseRecordFilePort,
    private val tokens: ScopeTokenSource = DefaultScopeTokenSource(),
    private val nowMicros: () -> Long = ::defaultNowMicros,
    private val maxDocumentBytes: Int = MAX_DOCUMENT_BYTES,
    private val maxNotes: Int = MAX_NOTES,
    private val maxReceipts: Int = MAX_RECEIPTS,
) {
    private enum class LeaseState { ACTIVE, REVOKED }

    private data class LeaseRecord(
        val leaseId: String,
        val scopeGeneration: Long,
        val accountHash: String,
        val accountKey: String,
        val engineBindingNonce: String,
        val processNonce: String,
        val synthetic: Boolean,
        var state: LeaseState,
    )

    private data class LeaseView(
        val leaseId: String,
        val accountHash: String,
        val synthetic: Boolean,
    )

    private sealed interface Loaded {
        data class Valid(val document: CourseRecordDocument) : Loaded
        data class None(val maxRevision: Long = 0) : Loaded
        data class Invalid(val code: String) : Loaded
        data class Unsupported(val code: String) : Loaded
    }

    private sealed interface CommitResult {
        data class Committed(val revision: Long) : CommitResult
        data class NotCommitted(val code: String) : CommitResult
        data class OutcomeUnknown(val code: String) : CommitResult
        data class Corrupt(val code: String) : CommitResult
    }

    private val processNonce = tokens.nextHex(16)
    private val stateGate = createPilotStateLock()
    private val commitMutex = Mutex()
    private val accountMutexGuard = Mutex()
    private val accountMutexes = mutableMapOf<String, Mutex>()
    private val leases = mutableMapOf<String, LeaseRecord>()
    private val detachedEngineBindings = mutableSetOf<String>()
    private var activeLeaseId: String? = null
    private var transitionEpoch: Long = 0L
    private var transitioning: Boolean = false
    private var currentTicketEngineNonce: String? = null
    private var nextScopeGeneration: Long = 0L

    // ---------------------------------------------------------------------
    // Host-owned scope lease lifecycle
    // ---------------------------------------------------------------------

    suspend fun beginTransition(engineBindingNonce: String): CourseRecordTransitionTicket? {
        if (stateGate.withLock { engineBindingNonce in detachedEngineBindings }) return null
        // Lease mutation is ordered by the same commit gate as file commits:
        // a commit that already owns the gate finishes before revocation; a
        // commit waiting behind this transition observes REVOKED.
        return commitMutex.withLock {
            stateGate.withLock {
                if (engineBindingNonce in detachedEngineBindings) return@withLock null
                transitionEpoch += 1
                transitioning = true
                currentTicketEngineNonce = engineBindingNonce
                activeLeaseId?.let { id -> leases.remove(id)?.state = LeaseState.REVOKED }
                activeLeaseId = null
                CourseRecordTransitionTicket(transitionEpoch, engineBindingNonce)
            }
        }
    }

    suspend fun completeGrant(
        ticket: CourseRecordTransitionTicket,
        syntheticAccountKey: String?,
        engineBindingNonce: String,
    ): CourseRecordGrantResult {
        val rejectedBeforePreparation = stateGate.withLock {
            grantValidationErrorLocked(ticket, syntheticAccountKey, engineBindingNonce)
        }
        if (rejectedBeforePreparation != null) return rejectedBeforePreparation
        // SecureRandom token generation and hashing of an arbitrary-length
        // synthetic key may block or take non-fixed time; prepare them outside
        // the synchronous gate shared with adapter teardown.
        val preparedLeaseId = if (syntheticAccountKey != null) tokens.nextHex(32) else null
        val preparedAccountHash = if (syntheticAccountKey != null) {
            sha256Hex(syntheticAccountKey)
        } else {
            null
        }
        return stateGate.withLock {
            val rejected = grantValidationErrorLocked(ticket, syntheticAccountKey, engineBindingNonce)
            if (rejected != null) return@withLock rejected
            transitioning = false
            currentTicketEngineNonce = null
            if (syntheticAccountKey == null) {
                return@withLock CourseRecordGrantResult(accepted = true, lease = null)
            }
            nextScopeGeneration += 1
            val leaseId = checkNotNull(preparedLeaseId)
            val record = LeaseRecord(
                leaseId = leaseId,
                scopeGeneration = nextScopeGeneration,
                accountHash = checkNotNull(preparedAccountHash),
                accountKey = syntheticAccountKey,
                engineBindingNonce = engineBindingNonce,
                processNonce = processNonce,
                synthetic = true,
                state = LeaseState.ACTIVE,
            )
            leases[leaseId] = record
            activeLeaseId = leaseId
            CourseRecordGrantResult(
                accepted = true,
                lease = CourseRecordScopeLease(
                    leaseId = record.leaseId,
                    scopeGeneration = record.scopeGeneration,
                    accountHash = record.accountHash,
                    engineBindingNonce = record.engineBindingNonce,
                ),
            )
        }
    }

    /** Caller must hold [stateGate]. Pure bounded in-memory checks. */
    private fun grantValidationErrorLocked(
        ticket: CourseRecordTransitionTicket,
        syntheticAccountKey: String?,
        engineBindingNonce: String,
    ): CourseRecordGrantResult? {
        val detached = engineBindingNonce in detachedEngineBindings ||
            ticket.engineBindingNonce in detachedEngineBindings
        if (detached) {
            return CourseRecordGrantResult(
                accepted = false,
                code = CourseRecordCodes.PILOT_ENGINE_DETACHED,
            )
        }
        if (ticket.engineBindingNonce != engineBindingNonce ||
            !transitioning ||
            ticket.epoch != transitionEpoch ||
            currentTicketEngineNonce != engineBindingNonce
        ) {
            return CourseRecordGrantResult(
                accepted = false,
                code = CourseRecordCodes.STALE_TRANSITION,
            )
        }
        if (syntheticAccountKey != null &&
            !syntheticAccountKey.startsWith(SYNTHETIC_ACCOUNT_PREFIX)
        ) {
            return CourseRecordGrantResult(
                accepted = false,
                code = CourseRecordCodes.PILOT_SCOPE_FORBIDDEN,
            )
        }
        if (activeLeaseId != null) {
            return CourseRecordGrantResult(
                accepted = false,
                code = CourseRecordCodes.STALE_TRANSITION,
            )
        }
        return null
    }

    suspend fun transitionTo(
        syntheticAccountKey: String?,
        engineBindingNonce: String,
    ): CourseRecordGrantResult {
        val ticket = beginTransition(engineBindingNonce)
            ?: return CourseRecordGrantResult(
                accepted = false,
                code = CourseRecordCodes.PILOT_ENGINE_DETACHED,
            )
        return completeGrant(ticket, syntheticAccountKey, engineBindingNonce)
    }

    suspend fun revokeEngineLease(engineBindingNonce: String) {
        commitMutex.withLock {
            stateGate.withLock {
                // At most one lease is ACTIVE and it is exactly activeLeaseId;
                // superseded leases are pruned when their transition begins.
                val activeId = activeLeaseId
                val activeLease = activeId?.let { leases[it] }
                if (activeId != null &&
                    activeLease != null &&
                    activeLease.engineBindingNonce == engineBindingNonce &&
                    activeLease.state == LeaseState.ACTIVE
                ) {
                    activeLease.state = LeaseState.REVOKED
                    leases.remove(activeId)
                    activeLeaseId = null
                }
                if (transitioning && currentTicketEngineNonce == engineBindingNonce) {
                    transitionEpoch += 1
                    transitioning = false
                    currentTicketEngineNonce = null
                }
            }
        }
    }

    /**
     * Synchronously fences an engine binding without waiting for the commit gate.
     * Any request admitted afterwards is rejected; an already linearized commit
     * still finishes and the asynchronous revoke barrier orders lease cleanup.
     */
    fun detachEngineBinding(engineBindingNonce: String) {
        stateGate.withLock {
            detachedEngineBindings.add(engineBindingNonce)
            if (transitioning && currentTicketEngineNonce == engineBindingNonce) {
                transitionEpoch += 1
                transitioning = false
                currentTicketEngineNonce = null
            }
        }
    }

    private suspend fun authorizeRequest(
        leaseId: String,
        engineBindingNonce: String,
    ): LeaseView? = stateGate.withLock {
        val record = leases[leaseId] ?: return@withLock null
        if (activeLeaseId != leaseId ||
            record.state != LeaseState.ACTIVE ||
            record.engineBindingNonce != engineBindingNonce ||
            record.processNonce != processNonce ||
            engineBindingNonce in detachedEngineBindings
        ) {
            return@withLock null
        }
        LeaseView(record.leaseId, record.accountHash, record.synthetic)
    }

    private suspend fun leaseIsActive(
        leaseId: String,
        engineBindingNonce: String,
        accountHash: String,
    ): Boolean = stateGate.withLock {
        val record = leases[leaseId] ?: return@withLock false
        activeLeaseId == leaseId &&
            record.state == LeaseState.ACTIVE &&
            record.engineBindingNonce == engineBindingNonce &&
            record.processNonce == processNonce &&
            record.accountHash == accountHash &&
            engineBindingNonce !in detachedEngineBindings
    }

    private suspend fun accountMutex(accountHash: String): Mutex =
        accountMutexGuard.withLock {
            accountMutexes.getOrPut(accountHash) { Mutex() }
        }

    // ---------------------------------------------------------------------
    // Business operations (all require a lease bound at request initiation)
    // ---------------------------------------------------------------------

    suspend fun listNotes(
        leaseId: String,
        engineBindingNonce: String,
    ): CourseRecordReadResult {
        val lease = authorizeRequest(leaseId, engineBindingNonce)
            ?: return scopeErrorRead()
        val lock = accountMutex(lease.accountHash)
        val result = lock.withLock {
            if (!leaseIsActive(lease.leaseId, engineBindingNonce, lease.accountHash)) {
                return@withLock scopeErrorRead()
            }
            when (val loaded = loadCurrent(lease.accountHash)) {
                is Loaded.Valid -> {
                    if (!leaseIsActive(lease.leaseId, engineBindingNonce, lease.accountHash)) {
                        scopeErrorRead()
                    } else {
                        CourseRecordReadResult(
                            status = CourseRecordStorageStatus.OK,
                            revision = loaded.document.revision,
                            notes = loaded.document.notes,
                        )
                    }
                }
                is Loaded.None -> {
                    if (!leaseIsActive(lease.leaseId, engineBindingNonce, lease.accountHash)) {
                        scopeErrorRead()
                    } else {
                        CourseRecordReadResult(status = CourseRecordStorageStatus.OK)
                    }
                }
                is Loaded.Unsupported -> CourseRecordReadResult(
                    status = CourseRecordStorageStatus.UNSUPPORTED_SCHEMA,
                    code = loaded.code,
                )
                is Loaded.Invalid -> CourseRecordReadResult(
                    status = CourseRecordStorageStatus.STORAGE_CORRUPT,
                    code = loaded.code,
                )
            }
        }
        if (!leaseIsActive(lease.leaseId, engineBindingNonce, lease.accountHash)) {
            return scopeErrorRead()
        }
        return result
    }

    suspend fun mutate(
        leaseId: String,
        engineBindingNonce: String,
        operationId: String,
        retryOfUnknown: Boolean,
        expectedRevision: Long?,
        mutation: CourseRecordMutation,
    ): CourseRecordWriteResult {
        val lease = authorizeRequest(leaseId, engineBindingNonce)
            ?: return scopeErrorWrite()
        if (!isValidOperationId(operationId)) return invalidWrite()
        val normalizedMutation = normalizeMutation(mutation)
        if (normalizedMutation == null) {
            return writeResult(CourseRecordStorageStatus.NOT_COMMITTED, CourseRecordCodes.INVALID_NOTE)
        }
        val fingerprint = mutationFingerprint(normalizedMutation)
        val lock = accountMutex(lease.accountHash)
        return lock.withLock {
            if (!leaseIsActive(lease.leaseId, engineBindingNonce, lease.accountHash)) {
                return@withLock scopeErrorWrite()
            }
            val loaded = loadCurrent(lease.accountHash)
            val current: CourseRecordDocument?
            when (loaded) {
                is Loaded.Invalid -> return@withLock writeResult(
                    CourseRecordStorageStatus.STORAGE_CORRUPT,
                    loaded.code,
                )
                is Loaded.Unsupported -> return@withLock writeResult(
                    CourseRecordStorageStatus.UNSUPPORTED_SCHEMA,
                    loaded.code,
                )
                is Loaded.Valid -> current = loaded.document
                is Loaded.None -> current = null
            }
            val baseRevision = current?.revision ?: 0L
            val existingReceipt = current?.recentReceipts?.firstOrNull {
                it.operationId == operationId
            }
            if (existingReceipt != null) {
                if (existingReceipt.mutationFingerprint != fingerprint) {
                    return@withLock writeResult(
                        CourseRecordStorageStatus.NOT_COMMITTED,
                        CourseRecordCodes.OPERATION_ID_CONFLICT,
                    )
                }
                return@withLock CourseRecordWriteResult(
                    status = CourseRecordStorageStatus.COMMITTED,
                    code = CourseRecordCodes.ALREADY_COMMITTED,
                    revision = existingReceipt.revision,
                    operationId = operationId,
                )
            }
            if (retryOfUnknown) {
                return@withLock CourseRecordWriteResult(
                    status = CourseRecordStorageStatus.OUTCOME_UNKNOWN,
                    code = CourseRecordCodes.OPERATION_RECEIPT_EVICTED,
                    operationId = operationId,
                )
            }
            if (expectedRevision != null && expectedRevision != baseRevision) {
                return@withLock writeResult(
                    CourseRecordStorageStatus.NOT_COMMITTED,
                    CourseRecordCodes.REVISION_CONFLICT,
                )
            }
            val oldNotes = current?.notes.orEmpty()
            val newNotes: List<CourseRecordNoteRecord>
            when (normalizedMutation) {
                is CourseRecordMutation.Save -> {
                    val old = oldNotes.firstOrNull { it.id == normalizedMutation.note.id }
                    val saved = normalizedMutation.note.copy(
                        legacyExtensions = old?.legacyExtensions,
                        legacyCreatedAtText = if (old?.createdAtUtcMicros ==
                            normalizedMutation.note.createdAtUtcMicros
                        ) {
                            old.legacyCreatedAtText
                        } else {
                            null
                        },
                    )
                    newNotes = oldNotes.filterNot { it.id == saved.id } + saved
                }
                is CourseRecordMutation.Move -> {
                    val index = oldNotes.indexOfFirst { it.id == normalizedMutation.noteId }
                    if (index < 0) {
                        return@withLock writeResult(
                            CourseRecordStorageStatus.NOT_COMMITTED,
                            CourseRecordCodes.NOTE_NOT_FOUND,
                        )
                    }
                    val existing = oldNotes[index]
                    if (existing.courseKey == normalizedMutation.courseKey &&
                        existing.dayKey == normalizedMutation.dayKey
                    ) {
                        return@withLock writeResult(
                            CourseRecordStorageStatus.NOT_COMMITTED,
                            CourseRecordCodes.NO_CHANGE,
                        )
                    }
                    val moved = existing.copy(
                        courseKey = normalizedMutation.courseKey,
                        dayKey = normalizedMutation.dayKey,
                        lessonId = null,
                        positionMs = null,
                    )
                    newNotes = oldNotes.toMutableList().also { it[index] = moved }
                }
                is CourseRecordMutation.Delete -> {
                    if (oldNotes.none { it.id == normalizedMutation.noteId }) {
                        return@withLock writeResult(
                            CourseRecordStorageStatus.NOT_COMMITTED,
                            CourseRecordCodes.NOTE_NOT_FOUND,
                        )
                    }
                    newNotes = oldNotes.filterNot { it.id == normalizedMutation.noteId }
                }
            }
            if (newNotes.size > maxNotes) {
                return@withLock writeResult(
                    CourseRecordStorageStatus.NOT_COMMITTED,
                    CourseRecordCodes.SIZE_EXCEEDED,
                )
            }
            val newRevision = baseRevision + 1
            val receipt = CourseRecordReceipt(operationId, newRevision, fingerprint)
            val receipts = (current?.recentReceipts.orEmpty() + receipt).takeLast(maxReceipts)
            val document = CourseRecordDocument(
                accountHash = lease.accountHash,
                revision = newRevision,
                operationId = operationId,
                committedAtUtcMicros = nowMicros(),
                origin = current?.origin ?: ORIGIN_FRESH,
                legacyBaselineState = current?.legacyBaselineState ?: BASELINE_ABSENT,
                legacyBaselineDigest = current?.legacyBaselineDigest,
                notes = newNotes,
                recentReceipts = receipts,
            ).withChecksum()
            when (val committed = commitPrepared(
                lease = lease,
                engineBindingNonce = engineBindingNonce,
                baseRevision = baseRevision,
                document = document,
            )) {
                is CommitResult.Committed -> CourseRecordWriteResult(
                    status = CourseRecordStorageStatus.COMMITTED,
                    revision = committed.revision,
                    operationId = operationId,
                )
                is CommitResult.NotCommitted -> writeResult(
                    CourseRecordStorageStatus.NOT_COMMITTED,
                    committed.code,
                    operationId = operationId,
                )
                is CommitResult.OutcomeUnknown -> writeResult(
                    CourseRecordStorageStatus.OUTCOME_UNKNOWN,
                    committed.code,
                    operationId = operationId,
                )
                is CommitResult.Corrupt -> writeResult(
                    CourseRecordStorageStatus.STORAGE_CORRUPT,
                    committed.code,
                    operationId = operationId,
                )
            }
        }
    }

    suspend fun importLegacySynthetic(
        leaseId: String,
        engineBindingNonce: String,
        operationId: String,
        legacyRaw: String?,
        localOffsetMinutes: Int,
    ): CourseRecordWriteResult {
        val lease = authorizeRequest(leaseId, engineBindingNonce)
            ?: return scopeErrorWrite()
        if (!lease.synthetic) return scopeErrorWrite()
        if (!isValidOperationId(operationId)) return invalidWrite()
        val lock = accountMutex(lease.accountHash)
        return lock.withLock {
            if (!leaseIsActive(lease.leaseId, engineBindingNonce, lease.accountHash)) {
                return@withLock scopeErrorWrite()
            }
            val loaded = loadCurrent(lease.accountHash)
            when (loaded) {
                is Loaded.Valid -> {
                    val fingerprint = migrationFingerprint(legacyRaw, localOffsetMinutes)
                    val existingReceipt = loaded.document.recentReceipts.firstOrNull {
                        it.operationId == operationId
                    }
                    if (existingReceipt != null) {
                        if (existingReceipt.mutationFingerprint != fingerprint) {
                            return@withLock CourseRecordWriteResult(
                                status = CourseRecordStorageStatus.NOT_COMMITTED,
                                code = CourseRecordCodes.OPERATION_ID_CONFLICT,
                                revision = loaded.document.revision,
                                operationId = operationId,
                            )
                        }
                        return@withLock CourseRecordWriteResult(
                            status = CourseRecordStorageStatus.COMMITTED,
                            code = CourseRecordCodes.MIGRATION_ALREADY_COMMITTED,
                            revision = existingReceipt.revision,
                            operationId = operationId,
                        )
                    }
                    return@withLock CourseRecordWriteResult(
                        status = CourseRecordStorageStatus.NOT_COMMITTED,
                        code = CourseRecordCodes.MIGRATION_ALREADY_PRESENT,
                        revision = loaded.document.revision,
                    )
                }
                is Loaded.Invalid -> return@withLock writeResult(
                    CourseRecordStorageStatus.STORAGE_CORRUPT,
                    loaded.code,
                )
                is Loaded.Unsupported -> return@withLock writeResult(
                    CourseRecordStorageStatus.UNSUPPORTED_SCHEMA,
                    loaded.code,
                )
                is Loaded.None -> Unit
            }
            val decoded = CourseRecordLegacyDecoder.decode(legacyRaw, localOffsetMinutes)
            val notes: List<CourseRecordNoteRecord>
            val code: String
            val migratedCount: Int
            val rejectedCount: Int
            when (decoded) {
                LegacyDecodeResult.Absent -> return@withLock writeResult(
                    CourseRecordStorageStatus.NOT_COMMITTED,
                    CourseRecordCodes.LEGACY_ABSENT,
                )
                is LegacyDecodeResult.Rejected -> return@withLock CourseRecordWriteResult(
                    status = CourseRecordStorageStatus.NOT_COMMITTED,
                    code = decoded.code,
                    operationId = operationId,
                    rejectedCount = decoded.invalidCount,
                )
                is LegacyDecodeResult.Converted -> {
                    if (decoded.notes.size > maxNotes) {
                        return@withLock writeResult(
                            CourseRecordStorageStatus.NOT_COMMITTED,
                            CourseRecordCodes.SIZE_EXCEEDED,
                        )
                    }
                    notes = decoded.notes
                    migratedCount = notes.size
                    rejectedCount = 0
                    code = if (decoded.empty) {
                        CourseRecordCodes.LEGACY_EMPTY_MIGRATED
                    } else {
                        CourseRecordCodes.LEGACY_MIGRATED
                    }
                }
            }
            val digest = sha256Hex(legacyRaw ?: "")
            val fingerprint = migrationFingerprint(legacyRaw, localOffsetMinutes)
            val receipt = CourseRecordReceipt(operationId, 1L, fingerprint)
            val document = CourseRecordDocument(
                accountHash = lease.accountHash,
                revision = 1L,
                operationId = operationId,
                committedAtUtcMicros = nowMicros(),
                origin = ORIGIN_LEGACY_MIGRATED,
                legacyBaselineState = BASELINE_PRESENT,
                legacyBaselineDigest = digest,
                notes = notes,
                recentReceipts = listOf(receipt),
            ).withChecksum()
            when (val committed = commitPrepared(
                lease = lease,
                engineBindingNonce = engineBindingNonce,
                baseRevision = 0L,
                document = document,
            )) {
                is CommitResult.Committed -> CourseRecordWriteResult(
                    status = CourseRecordStorageStatus.COMMITTED,
                    code = code,
                    revision = committed.revision,
                    operationId = operationId,
                    migratedCount = migratedCount,
                    rejectedCount = rejectedCount,
                )
                is CommitResult.NotCommitted -> writeResult(
                    CourseRecordStorageStatus.NOT_COMMITTED,
                    committed.code,
                    operationId = operationId,
                    migratedCount = migratedCount,
                    rejectedCount = rejectedCount,
                )
                is CommitResult.OutcomeUnknown -> writeResult(
                    CourseRecordStorageStatus.OUTCOME_UNKNOWN,
                    committed.code,
                    operationId = operationId,
                    migratedCount = migratedCount,
                    rejectedCount = rejectedCount,
                )
                is CommitResult.Corrupt -> writeResult(
                    CourseRecordStorageStatus.STORAGE_CORRUPT,
                    committed.code,
                    operationId = operationId,
                    migratedCount = migratedCount,
                    rejectedCount = rejectedCount,
                )
            }
        }
    }

    // ---------------------------------------------------------------------
    // File engine: immutable revisions, fail-closed recovery
    // ---------------------------------------------------------------------

    private suspend fun commitPrepared(
        lease: LeaseView,
        engineBindingNonce: String,
        baseRevision: Long,
        document: CourseRecordDocument,
    ): CommitResult {
        val finalRevision = document.revision
        val finalName = revisionFileName(finalRevision)
        val tempName = tempFileName(finalRevision, tokens.nextHex(8))
        val bytes = try {
            document.toJsonObject().toString().encodeToByteArray()
        } catch (_: Exception) {
            return CommitResult.NotCommitted(CourseRecordCodes.IO_FAILURE)
        }
        if (bytes.size > maxDocumentBytes) {
            return CommitResult.NotCommitted(CourseRecordCodes.SIZE_EXCEEDED)
        }
        try {
            port.writeTempSynced(lease.accountHash, tempName, bytes)
        } catch (_: Exception) {
            cleanupTemp(lease.accountHash, tempName)
            return CommitResult.NotCommitted(CourseRecordCodes.IO_FAILURE)
        }
        val tempReadback = try {
            port.readBytes(lease.accountHash, tempName)
        } catch (_: Exception) {
            null
        }
        if (tempReadback == null || !tempReadback.contentEquals(bytes)) {
            cleanupTemp(lease.accountHash, tempName)
            return CommitResult.NotCommitted(CourseRecordCodes.IO_FAILURE)
        }
        return commitMutex.withLock {
            if (!leaseIsActive(lease.leaseId, engineBindingNonce, lease.accountHash)) {
                cleanupTemp(lease.accountHash, tempName)
                return@withLock CommitResult.NotCommitted(CourseRecordCodes.SCOPE_REVOKED)
            }
            val names = try {
                port.listFileNames(lease.accountHash)
            } catch (_: Exception) {
                cleanupTemp(lease.accountHash, tempName)
                return@withLock CommitResult.NotCommitted(CourseRecordCodes.IO_FAILURE)
            }
            if (port.exists(lease.accountHash, finalName)) {
                cleanupTemp(lease.accountHash, tempName)
                return@withLock CommitResult.NotCommitted(CourseRecordCodes.TARGET_EXISTS)
            }
            val existingMax = maxRevision(names)
            if (existingMax != baseRevision) {
                cleanupTemp(lease.accountHash, tempName)
                return@withLock CommitResult.NotCommitted(CourseRecordCodes.REVISION_CONFLICT)
            }
            val rename = try {
                port.renameNoReplace(lease.accountHash, tempName, finalName)
            } catch (_: Exception) {
                RenameOutcome.FAILED
            }
            when (rename) {
                RenameOutcome.TARGET_EXISTS -> {
                    cleanupTemp(lease.accountHash, tempName)
                    CommitResult.NotCommitted(CourseRecordCodes.TARGET_EXISTS)
                }
                RenameOutcome.FAILED -> {
                    cleanupTemp(lease.accountHash, tempName)
                    CommitResult.NotCommitted(CourseRecordCodes.IO_FAILURE)
                }
                RenameOutcome.RENAMED -> {
                    // The rename is the commit linearization point.
                    val readback = try {
                        port.readBytes(lease.accountHash, finalName)
                    } catch (_: Exception) {
                        null
                    }
                    val parsed = if (readback == null) {
                        Loaded.Invalid(CourseRecordCodes.READBACK_FAILED)
                    } else {
                        validateFile(readback, lease.accountHash, finalRevision)
                    }
                    when (parsed) {
                        is Loaded.Valid -> {
                            pruneOlderRevisions(lease.accountHash, finalRevision)
                            CommitResult.Committed(finalRevision)
                        }
                        is Loaded.Invalid -> CommitResult.OutcomeUnknown(CourseRecordCodes.READBACK_FAILED)
                        is Loaded.Unsupported -> CommitResult.OutcomeUnknown(CourseRecordCodes.UNSUPPORTED_SCHEMA)
                        is Loaded.None -> CommitResult.OutcomeUnknown(CourseRecordCodes.READBACK_FAILED)
                    }
                }
            }
        }
    }

    private suspend fun loadCurrent(accountHash: String): Loaded {
        val names = try {
            port.listFileNames(accountHash)
        } catch (_: Exception) {
            return Loaded.Invalid(CourseRecordCodes.IO_FAILURE)
        }
        for (name in names) {
            if (name.endsWith(".tmp") && name.startsWith("course_records.")) {
                cleanupTemp(accountHash, name)
            }
        }
        val revisions = names.mapNotNull { name ->
            parseRevisionFileName(name)?.let { revision -> revision to name }
        }
        if (revisions.isEmpty()) return Loaded.None()
        val highestRevision = revisions.maxOf { it.first }
        val highestName = revisions.first { it.first == highestRevision }.second
        val bytes = try {
            port.readBytes(accountHash, highestName)
        } catch (_: Exception) {
            return Loaded.Invalid(CourseRecordCodes.IO_FAILURE)
        } ?: return Loaded.Invalid(CourseRecordCodes.STORAGE_CORRUPT)
        val loaded = validateFile(bytes, accountHash, highestRevision)
        if (loaded is Loaded.Valid) {
            pruneOlderRevisions(accountHash, highestRevision)
        }
        return loaded
    }

    private fun validateFile(
        bytes: ByteArray,
        accountHash: String,
        expectedRevision: Long,
    ): Loaded {
        if (bytes.size > maxDocumentBytes) {
            return Loaded.Invalid(CourseRecordCodes.SIZE_EXCEEDED)
        }
        val text = try {
            bytes.decodeToString(throwOnInvalidSequence = true)
        } catch (_: Exception) {
            return Loaded.Invalid(CourseRecordCodes.STORAGE_CORRUPT)
        }
        val document = try {
            parseCourseRecordDocument(text)
        } catch (_: Exception) {
            null
        } ?: return Loaded.Invalid(CourseRecordCodes.STORAGE_CORRUPT)
        if (document.formatVersion > 1 || document.schemaVersion > 1) {
            return Loaded.Unsupported(CourseRecordCodes.UNSUPPORTED_SCHEMA)
        }
        if (document.formatVersion != 1 ||
            document.schemaVersion != 1 ||
            document.kind != KIND ||
            document.accountHash != accountHash ||
            document.revision != expectedRevision ||
            document.revision <= 0L ||
            document.operationId.isBlank() ||
            document.notes.size > maxNotes ||
            document.recentReceipts.size > maxReceipts
        ) {
            return Loaded.Invalid(CourseRecordCodes.STORAGE_CORRUPT)
        }
        val expectedChecksum = document.checksum
        if (expectedChecksum.length != 64) {
            return Loaded.Invalid(CourseRecordCodes.STORAGE_CORRUPT)
        }
        val actualChecksum = sha256Hex(document.copy(checksum = "").toJsonObject().toString())
        if (actualChecksum != expectedChecksum) {
            return Loaded.Invalid(CourseRecordCodes.STORAGE_CORRUPT)
        }
        val ids = HashSet<String>()
        for (note in document.notes) {
            if (note.id.isBlank() || !ids.add(note.id)) {
                return Loaded.Invalid(CourseRecordCodes.STORAGE_CORRUPT)
            }
        }
        return Loaded.Valid(document)
    }

    private fun pruneOlderRevisions(accountHash: String, currentRevision: Long) {
        val names = try {
            port.listFileNames(accountHash)
        } catch (_: Exception) {
            return
        }
        for (name in names) {
            val revision = parseRevisionFileName(name) ?: continue
            if (revision < currentRevision) {
                try {
                    port.delete(accountHash, name)
                } catch (_: Exception) {
                    // Cleanup is retried on the next successful load.
                }
            }
        }
    }

    private fun cleanupTemp(accountHash: String, name: String) {
        try {
            port.delete(accountHash, name)
        } catch (_: Exception) {
            // Temp files are ignored by all reads; retry cleanup on open.
        }
    }

    private fun normalizeMutation(mutation: CourseRecordMutation): CourseRecordMutation? {
        return when (mutation) {
            is CourseRecordMutation.Save -> {
                val normalized = normalizeNewNote(mutation.note) ?: return null
                CourseRecordMutation.Save(normalized)
            }
            is CourseRecordMutation.Move -> {
                val noteId = mutation.noteId.trim()
                val courseKey = mutation.courseKey.trim()
                val dayKey = mutation.dayKey.trim()
                if (noteId.isEmpty() || courseKey.isEmpty() || dayKey.isEmpty() ||
                    noteId.length > MAX_ID_CHARS ||
                    courseKey.length > MAX_COURSE_KEY_CHARS ||
                    dayKey.length > MAX_DAY_KEY_CHARS
                ) {
                    null
                } else {
                    CourseRecordMutation.Move(noteId, courseKey, dayKey)
                }
            }
            is CourseRecordMutation.Delete -> {
                val noteId = mutation.noteId.trim()
                if (noteId.isEmpty() || noteId.length > MAX_ID_CHARS) {
                    null
                } else {
                    CourseRecordMutation.Delete(noteId)
                }
            }
        }
    }

    private fun normalizeNewNote(note: CourseRecordNoteRecord): CourseRecordNoteRecord? {
        val id = note.id.trim()
        val courseKey = note.courseKey.trim()
        val dayKey = note.dayKey.trim()
        val text = note.text.trim()
        if (id.isEmpty() || courseKey.isEmpty() || dayKey.isEmpty() || text.isEmpty() ||
            id.length > MAX_ID_CHARS ||
            courseKey.length > MAX_COURSE_KEY_CHARS ||
            dayKey.length > MAX_DAY_KEY_CHARS ||
            text.length > MAX_TEXT_CHARS
        ) {
            return null
        }
        if ((note.lessonId?.length ?: 0) > MAX_LESSON_CHARS) return null
        if (note.tags.size > MAX_TAGS || note.tags.any { it.length > MAX_TAG_CHARS }) return null
        val tags = ArrayList<String>()
        val seen = HashSet<String>()
        for (tag in note.tags) {
            val trimmed = tag.trim()
            if (trimmed.isNotEmpty() && seen.add(trimmed)) tags.add(trimmed)
        }
        return note.copy(
            id = id,
            courseKey = courseKey,
            dayKey = dayKey,
            text = text,
            tags = tags,
            legacyCreatedAtText = null,
            legacyExtensions = null,
        )
    }

    private fun mutationFingerprint(mutation: CourseRecordMutation): String {
        val payload = buildJsonObject {
            when (mutation) {
                is CourseRecordMutation.Save -> {
                    put("type", "save")
                    put("note", mutation.note.toJsonObject())
                }
                is CourseRecordMutation.Move -> {
                    put("type", "move")
                    put("noteId", mutation.noteId)
                    put("courseKey", mutation.courseKey)
                    put("dayKey", mutation.dayKey)
                }
                is CourseRecordMutation.Delete -> {
                    put("type", "delete")
                    put("noteId", mutation.noteId)
                }
            }
        }
        return sha256Hex(payload.toString())
    }

    private fun CourseRecordDocument.withChecksum(): CourseRecordDocument {
        val withoutChecksum = copy(checksum = "")
        val checksum = sha256Hex(withoutChecksum.toJsonObject().toString())
        return withoutChecksum.copy(checksum = checksum)
    }

    private fun currentMaxRevision(names: List<String>): Long = maxRevision(names)

    private fun maxRevision(names: List<String>): Long {
        var max = 0L
        for (name in names) {
            val revision = parseRevisionFileName(name) ?: continue
            if (revision > max) max = revision
        }
        return max
    }

    private fun isValidOperationId(operationId: String): Boolean =
        operationId.isNotBlank() &&
            operationId.length <= 128 &&
            operationId.all { it.isLetterOrDigit() || it in "._:-" }

    private fun migrationFingerprint(legacyRaw: String?, localOffsetMinutes: Int): String {
        val digest = sha256Hex(legacyRaw ?: "")
        return sha256Hex("migrate:$digest:$localOffsetMinutes")
    }

    private fun scopeErrorRead() = CourseRecordReadResult(
        status = CourseRecordStorageStatus.SCOPE_UNAVAILABLE,
        code = CourseRecordCodes.SCOPE_UNAVAILABLE,
    )

    private fun scopeErrorWrite() = CourseRecordWriteResult(
        status = CourseRecordStorageStatus.SCOPE_REVOKED,
        code = CourseRecordCodes.SCOPE_REVOKED,
    )

    private fun invalidWrite() = CourseRecordWriteResult(
        status = CourseRecordStorageStatus.INVALID_REQUEST,
        code = CourseRecordCodes.PILOT_INVALID_REQUEST,
    )

    private fun writeResult(
        status: CourseRecordStorageStatus,
        code: String,
        operationId: String? = null,
        migratedCount: Int = 0,
        rejectedCount: Int = 0,
    ) = CourseRecordWriteResult(
        status = status,
        code = code,
        operationId = operationId,
        migratedCount = migratedCount,
        rejectedCount = rejectedCount,
    )

    private fun parseRevisionFileName(name: String): Long? {
        val match = REVISION_FILE.matchEntire(name) ?: return null
        val value = match.groupValues[1].toLongOrNull() ?: return null
        return value.takeIf { it > 0L }
    }

    private fun revisionFileName(revision: Long): String = "course_records.$revision.json"

    private fun tempFileName(revision: Long, nonce: String): String =
        "course_records.$revision.$nonce.tmp"

    companion object {
        const val SYNTHETIC_ACCOUNT_PREFIX = "synthetic:rin30:"
        const val KIND = "course_records"
        const val ORIGIN_FRESH = "fresh"
        const val ORIGIN_LEGACY_MIGRATED = "legacy_migrated"
        const val BASELINE_ABSENT = "absent"
        const val BASELINE_PRESENT = "present"
        const val MAX_DOCUMENT_BYTES = 512 * 1024
        const val MAX_NOTES = 500
        const val MAX_RECEIPTS = 8
        const val MAX_ID_CHARS = 256
        const val MAX_COURSE_KEY_CHARS = 512
        const val MAX_DAY_KEY_CHARS = 128
        const val MAX_TEXT_CHARS = 20_000
        const val MAX_LESSON_CHARS = 512
        const val MAX_TAGS = 64
        const val MAX_TAG_CHARS = 128
        private val REVISION_FILE = Regex("^course_records\\.([1-9][0-9]*)\\.json$")
    }
}

private fun defaultNowMicros(): Long {
    val now = Clock.System.now()
    return now.epochSeconds * 1_000_000L + now.nanosecondsOfSecond / 1000
}
