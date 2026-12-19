package moe.rinn.mychu.shared.storage

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlin.random.Random

internal val StorageJson = Json {
    ignoreUnknownKeys = false
    isLenient = false
}

data class CourseRecordNoteRecord(
    val id: String,
    val courseKey: String,
    val dayKey: String,
    val text: String,
    val createdAtUtcMicros: Long,
    val legacyCreatedAtText: String? = null,
    val tags: List<String> = emptyList(),
    val lessonId: String? = null,
    val positionMs: Long? = null,
    /** Bounded raw JSON object text for unknown legacy fields; internal evidence only. */
    val legacyExtensions: String? = null,
)

data class CourseRecordReceipt(
    val operationId: String,
    val revision: Long,
    val mutationFingerprint: String,
)

data class CourseRecordDocument(
    val formatVersion: Int = 1,
    val schemaVersion: Int = 1,
    val kind: String = "course_records",
    val accountHash: String,
    val revision: Long,
    val operationId: String,
    val committedAtUtcMicros: Long,
    val origin: String,
    val legacyBaselineState: String,
    val legacyBaselineDigest: String? = null,
    val notes: List<CourseRecordNoteRecord>,
    val recentReceipts: List<CourseRecordReceipt> = emptyList(),
    val checksum: String = "",
)

internal fun CourseRecordNoteRecord.toJsonObject(): JsonObject = buildJsonObject {
    put("id", id)
    put("courseKey", courseKey)
    put("dayKey", dayKey)
    put("text", text)
    put("createdAtUtcMicros", createdAtUtcMicros)
    put("legacyCreatedAtText", legacyCreatedAtText)
    put("tags", buildJsonArray { tags.forEach { add(JsonPrimitive(it)) } })
    put("lessonId", lessonId)
    put("positionMs", positionMs)
    put("legacyExtensions", legacyExtensions)
}

private fun CourseRecordReceipt.toJsonObject(): JsonObject = buildJsonObject {
    put("operationId", operationId)
    put("revision", revision)
    put("mutationFingerprint", mutationFingerprint)
}

fun CourseRecordDocument.toJsonObject(): JsonObject = buildJsonObject {
    put("formatVersion", formatVersion)
    put("schemaVersion", schemaVersion)
    put("kind", kind)
    put("accountHash", accountHash)
    put("revision", revision)
    put("operationId", operationId)
    put("committedAtUtcMicros", committedAtUtcMicros)
    put("origin", origin)
    put("legacyBaselineState", legacyBaselineState)
    put("legacyBaselineDigest", legacyBaselineDigest)
    put("notes", buildJsonArray { notes.forEach { add(it.toJsonObject()) } })
    put(
        "recentReceipts",
        buildJsonArray { recentReceipts.forEach { add(it.toJsonObject()) } },
    )
    put("checksum", checksum)
}

private fun JsonObject.requiredString(key: String): String? {
    val value = this[key]
    return if (value is JsonPrimitive && value !is JsonNull && value.isString) {
        value.content
    } else {
        null
    }
}

private fun JsonObject.requiredLong(key: String): Long? {
    val value = this[key]
    if (value !is JsonPrimitive || value is JsonNull || value.isString) return null
    return value.content.toLongOrNull()
}

private fun JsonObject.optionalString(key: String): String? {
    val value = this[key] ?: return null
    if (value is JsonNull) return null
    return if (value is JsonPrimitive && value.isString) value.content else null
}

private fun JsonObject.optionalLong(key: String): Long? {
    val value = this[key] ?: return null
    if (value is JsonNull) return null
    if (value !is JsonPrimitive || value.isString) return null
    return value.content.toLongOrNull()
}

private fun parseNote(value: JsonElement?): CourseRecordNoteRecord? {
    val obj = value as? JsonObject ?: return null
    val id = obj.requiredString("id") ?: return null
    val courseKey = obj.requiredString("courseKey") ?: return null
    val dayKey = obj.requiredString("dayKey") ?: return null
    val text = obj.requiredString("text") ?: return null
    val createdAt = obj.requiredLong("createdAtUtcMicros") ?: return null
    val legacyText = obj["legacyCreatedAtText"].let { raw ->
        if (raw == null || raw is JsonNull) null
        else if (raw is JsonPrimitive && raw.isString) raw.content
        else return null
    }
    val tagsValue = obj["tags"] as? JsonArray ?: return null
    val tags = ArrayList<String>(tagsValue.size)
    for (item in tagsValue) {
        if (item !is JsonPrimitive || item is JsonNull || !item.isString) return null
        tags.add(item.content)
    }
    val lessonValue = obj["lessonId"]
    val lessonId = when {
        lessonValue == null || lessonValue is JsonNull -> null
        lessonValue is JsonPrimitive && lessonValue.isString -> lessonValue.content
        else -> return null
    }
    val positionValue = obj["positionMs"]
    val positionMs = when {
        positionValue == null || positionValue is JsonNull -> null
        positionValue is JsonPrimitive && !positionValue.isString ->
            positionValue.content.toLongOrNull() ?: return null
        else -> return null
    }
    val extensions = obj.optionalString("legacyExtensions")
    return CourseRecordNoteRecord(
        id = id,
        courseKey = courseKey,
        dayKey = dayKey,
        text = text,
        createdAtUtcMicros = createdAt,
        legacyCreatedAtText = legacyText,
        tags = tags,
        lessonId = lessonId,
        positionMs = positionMs,
        legacyExtensions = extensions,
    )
}

private fun parseReceipt(value: JsonElement?): CourseRecordReceipt? {
    val obj = value as? JsonObject ?: return null
    val operationId = obj.requiredString("operationId") ?: return null
    val revision = obj.requiredLong("revision") ?: return null
    val fingerprint = obj.requiredString("mutationFingerprint") ?: return null
    return CourseRecordReceipt(operationId, revision, fingerprint)
}

fun parseCourseRecordDocument(raw: String): CourseRecordDocument? {
    val obj = StorageJson.parseToJsonElement(raw) as? JsonObject ?: return null
    val formatVersion = obj.requiredLong("formatVersion")?.toInt() ?: return null
    val schemaVersion = obj.requiredLong("schemaVersion")?.toInt() ?: return null
    val kind = obj.requiredString("kind") ?: return null
    val accountHash = obj.requiredString("accountHash") ?: return null
    val revision = obj.requiredLong("revision") ?: return null
    val operationId = obj.requiredString("operationId") ?: return null
    val committedAt = obj.requiredLong("committedAtUtcMicros") ?: return null
    val origin = obj.requiredString("origin") ?: return null
    val baselineState = obj.requiredString("legacyBaselineState") ?: return null
    val baselineDigest = obj["legacyBaselineDigest"].let { raw ->
        if (raw == null || raw is JsonNull) null
        else if (raw is JsonPrimitive && raw.isString) raw.content
        else return null
    }
    val rawNotes = obj["notes"] as? JsonArray ?: return null
    val notes = ArrayList<CourseRecordNoteRecord>(rawNotes.size)
    for (item in rawNotes) {
        notes.add(parseNote(item) ?: return null)
    }
    val rawReceipts = obj["recentReceipts"] as? JsonArray ?: return null
    val receipts = ArrayList<CourseRecordReceipt>(rawReceipts.size)
    for (item in rawReceipts) {
        receipts.add(parseReceipt(item) ?: return null)
    }
    val checksum = obj.requiredString("checksum") ?: return null
    return CourseRecordDocument(
        formatVersion = formatVersion,
        schemaVersion = schemaVersion,
        kind = kind,
        accountHash = accountHash,
        revision = revision,
        operationId = operationId,
        committedAtUtcMicros = committedAt,
        origin = origin,
        legacyBaselineState = baselineState,
        legacyBaselineDigest = baselineDigest,
        notes = notes,
        recentReceipts = receipts,
        checksum = checksum,
    )
}

enum class CourseRecordStorageStatus {
    OK,
    COMMITTED,
    NOT_COMMITTED,
    OUTCOME_UNKNOWN,
    SCOPE_UNAVAILABLE,
    SCOPE_REVOKED,
    STORAGE_CORRUPT,
    UNSUPPORTED_SCHEMA,
    CONFLICT,
    INVALID_REQUEST,
}

object CourseRecordCodes {
    const val PILOT_SCOPE_FORBIDDEN = "PILOT_SCOPE_FORBIDDEN"
    const val PILOT_PROTOCOL_MISMATCH = "PILOT_PROTOCOL_MISMATCH"
    const val PILOT_ENGINE_DETACHED = "TYPED_ENGINE_DETACHED"
    const val PILOT_INVALID_REQUEST = "PILOT_INVALID_REQUEST"
    const val SCOPE_REVOKED = "SCOPE_REVOKED"
    const val SCOPE_UNAVAILABLE = "SCOPE_UNAVAILABLE"
    const val STORAGE_CORRUPT = "STORAGE_CORRUPT"
    const val UNSUPPORTED_SCHEMA = "UNSUPPORTED_SCHEMA"
    const val REVISION_CONFLICT = "REVISION_CONFLICT"
    const val OPERATION_ID_CONFLICT = "OPERATION_ID_CONFLICT"
    const val OPERATION_RECEIPT_EVICTED = "OPERATION_RECEIPT_EVICTED"
    const val ALREADY_COMMITTED = "ALREADY_COMMITTED"
    const val NOTE_NOT_FOUND = "NOTE_NOT_FOUND"
    const val NO_CHANGE = "NO_CHANGE"
    const val INVALID_NOTE = "INVALID_NOTE"
    const val SIZE_EXCEEDED = "SIZE_EXCEEDED"
    const val IO_FAILURE = "IO_FAILURE"
    const val TARGET_EXISTS = "TARGET_EXISTS"
    const val READBACK_FAILED = "READBACK_FAILED"
    const val STALE_TRANSITION = "STALE_TRANSITION"
    const val LEGACY_ABSENT = "LEGACY_ABSENT"
    const val LEGACY_EMPTY_MIGRATED = "LEGACY_EMPTY_MIGRATED"
    const val LEGACY_MIGRATED = "LEGACY_MIGRATED"
    const val LEGACY_CORRUPT = "LEGACY_CORRUPT"
    const val LEGACY_PARTIAL_INVALID = "LEGACY_PARTIAL_INVALID"
    const val LEGACY_AMBIGUOUS_DUPLICATE_IDS = "LEGACY_AMBIGUOUS_DUPLICATE_IDS"
    const val LEGACY_UNSUPPORTED_SHAPE = "LEGACY_UNSUPPORTED_SHAPE"
    const val MIGRATION_ALREADY_PRESENT = "MIGRATION_ALREADY_PRESENT"
    const val MIGRATION_ALREADY_COMMITTED = "MIGRATION_ALREADY_COMMITTED"
}

data class CourseRecordReadResult(
    val status: CourseRecordStorageStatus,
    val code: String? = null,
    val revision: Long? = null,
    val notes: List<CourseRecordNoteRecord> = emptyList(),
)

data class CourseRecordWriteResult(
    val status: CourseRecordStorageStatus,
    val code: String? = null,
    val revision: Long? = null,
    val operationId: String? = null,
    val migratedCount: Int = 0,
    val rejectedCount: Int = 0,
)

data class CourseRecordScopeLease(
    val leaseId: String,
    val scopeGeneration: Long,
    val accountHash: String,
    val engineBindingNonce: String,
)

data class CourseRecordTransitionTicket(
    val epoch: Long,
    val engineBindingNonce: String,
)

data class CourseRecordGrantResult(
    val accepted: Boolean,
    val lease: CourseRecordScopeLease? = null,
    val code: String? = null,
)

sealed interface CourseRecordMutation {
    data class Save(val note: CourseRecordNoteRecord) : CourseRecordMutation
    data class Move(val noteId: String, val courseKey: String, val dayKey: String) : CourseRecordMutation
    data class Delete(val noteId: String) : CourseRecordMutation
}

enum class RenameOutcome {
    RENAMED,
    TARGET_EXISTS,
    FAILED,
}

interface CourseRecordFilePort {
    fun listFileNames(accountHash: String): List<String>
    fun readBytes(accountHash: String, fileName: String): ByteArray?
    fun writeTempSynced(accountHash: String, tempName: String, bytes: ByteArray)
    fun exists(accountHash: String, fileName: String): Boolean
    fun renameNoReplace(accountHash: String, tempName: String, targetName: String): RenameOutcome
    fun delete(accountHash: String, fileName: String): Boolean
}

fun interface ScopeTokenSource {
    fun nextHex(byteCount: Int): String
}

class DefaultScopeTokenSource(private val random: Random = Random.Default) : ScopeTokenSource {
    override fun nextHex(byteCount: Int): String {
        val bytes = ByteArray(byteCount)
        random.nextBytes(bytes)
        return StorageSha256.hex(bytes)
    }
}
