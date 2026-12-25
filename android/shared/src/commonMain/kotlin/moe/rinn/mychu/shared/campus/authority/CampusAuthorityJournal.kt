package moe.rinn.mychu.shared.campus.authority

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import moe.rinn.mychu.shared.storage.sha256Hex

const val CAMPUS_AUTHORITY_SCHEMA_VERSION: Int = 1

internal val CampusAuthorityJson = Json {
    ignoreUnknownKeys = false
    isLenient = false
}

/** The only credential owners. There is never a per-service owner. */
enum class CampusAuthorityOwner {
    DART,
    KMP,
}

enum class CampusAuthorityPhase {
    ACTIVE,
    SWITCHING,
    BLOCKED,
}

/**
 * Orthogonal RIN-40 route state. S1 never enables a route; it is kept in the
 * journal so a route change can monotonically invalidate ScopeGuards without
 * changing the credential owner.
 */
enum class CampusAcademicRoute {
    OFFLINE,
    T1_READ_ONLY,
    T2_KMP_HOST,
}

enum class CampusPrivacyState {
    GRANTED,
    WITHDRAWN_CLEANUP_PENDING,
    CLEANUP_FAILED,
    RE_CONSENT_REQUIRED,
}

data class CampusPrivacyJournal(
    val state: CampusPrivacyState = CampusPrivacyState.RE_CONSENT_REQUIRED,
    val privacyEpoch: Long = 0,
    val consentVersion: String? = null,
    val consentHash: String? = null,
    /**
     * Privacy-withdrawal cleanup progress is kept separately from the owner
     * switch cleanup so a withdrawal can persist priority even while a switch
     * or staged transaction is in flight.
     */
    val cleanup: CampusCleanupJournal? = null,
)

enum class CampusCleanupKind {
    OWNER_SWITCH,
    PRIVACY_WITHDRAWAL,
    ACCOUNT_SIGN_OUT,
}

/**
 * Persistent progress for a staged cross-store operation. The journal is
 * written before a destructive step, and each verified step is recorded
 * before the next one starts. Restart recovery continues from this record.
 */
data class CampusCleanupJournal(
    val kind: CampusCleanupKind? = null,
    val id: String? = null,
    val stepsDone: Int = 0,
    val startedAtEpochMs: Long? = null,
    val lastErrorCode: String? = null,
    val accountKey: String? = null,
    /** Non-rebuildable user records stay quarantined until a separate policy decides. */
    val nonRebuildablePolicyPending: Boolean = false,
)

enum class CampusOwnerSwitchStep(val bit: Int) {
    CLEAR_PLATFORM_WEB_STATE(1 shl 0),
    DELETE_OLD_OWNER_NAMESPACE(1 shl 1),
    INITIALIZE_TARGET_NAMESPACE(1 shl 2),
    VERIFY_FINAL_STATE(1 shl 3),
}

val CAMPUS_OWNER_SWITCH_ALL_STEPS: Int =
    CampusOwnerSwitchStep.values().fold(0) { acc, step -> acc or step.bit }

enum class CampusPrivacyCleanupStep(val bit: Int) {
    CLEAR_PLATFORM_WEB_STATE(1 shl 0),
    DELETE_ALL_VAULT_CREDENTIALS(1 shl 1),
    CLEAR_ACCOUNT_PROFILE(1 shl 2),
    CLEAR_REBUILDABLE_CACHES(1 shl 3),
    ISOLATE_NON_REBUILDABLE_RECORDS(1 shl 4),
    VERIFY_FINAL_STATE(1 shl 5),
}

val CAMPUS_PRIVACY_CLEANUP_ALL_STEPS: Int =
    CampusPrivacyCleanupStep.values().fold(0) { acc, step -> acc or step.bit }

data class CampusAccountState(
    val accountKey: String,
    val identityEpoch: String,
    val accountRevision: Long,
)

data class CampusServiceScopeGeneration(
    val serviceId: String,
    val scopeKey: String,
    val generation: Long,
)

enum class CampusPendingTransactionKind {
    ROOT_REFRESH,
    ACCOUNT_INSTALL,
}

/**
 * Write-ahead record for a journal/vault transaction. The secret itself is
 * never stored here; only the target key and its digest are persisted.
 * Resolution reads the vault and then either finalizes or rolls back the
 * journal in a short mailbox transaction.
 */
data class CampusPendingTransaction(
    val kind: CampusPendingTransactionKind,
    val id: String,
    val startedAtEpochMs: Long,
    val owner: CampusAuthorityOwner,
    val ownerGeneration: Long,
    val expectedAccountKey: String?,
    val expectedIdentityEpoch: String?,
    val expectedAccountRevision: Long?,
    val targetAccountKey: String,
    val targetIdentityEpoch: String,
    val targetAccountRevision: Long,
    val rootRecordKey: CampusVaultKey?,
    val rootRecordDigest: String?,
    val lastErrorCode: String? = null,
)

data class CampusAuthorityJournal(
    val schemaVersion: Int = CAMPUS_AUTHORITY_SCHEMA_VERSION,
    val journalSeq: Long = 1,
    val owner: CampusAuthorityOwner,
    val phase: CampusAuthorityPhase = CampusAuthorityPhase.ACTIVE,
    val targetOwner: CampusAuthorityOwner? = null,
    val switchId: String? = null,
    val ownerGeneration: Long = 1,
    val academicRoute: CampusAcademicRoute = CampusAcademicRoute.OFFLINE,
    val routeGeneration: Long = 0,
    val cacheGeneration: Long = 0,
    val requiresRelogin: Boolean = true,
    val account: CampusAccountState? = null,
    val serviceGenerations: List<CampusServiceScopeGeneration> = emptyList(),
    val privacy: CampusPrivacyJournal = CampusPrivacyJournal(),
    val cleanup: CampusCleanupJournal? = null,
    val pendingTransaction: CampusPendingTransaction? = null,
    /**
     * Every identityEpoch ever used by an account-install attempt. Epochs are
     * never removed or reused; old account epochs stay here after a switch.
     */
    val usedIdentityEpochs: List<String> = emptyList(),
)

sealed interface CampusAuthorityJournalDecodeResult {
    data class Valid(val journal: CampusAuthorityJournal) : CampusAuthorityJournalDecodeResult
    data class Invalid(val code: String) : CampusAuthorityJournalDecodeResult
    data class Unsupported(val code: String) : CampusAuthorityJournalDecodeResult
}

object CampusAuthorityJournalCodec {
    fun encode(journal: CampusAuthorityJournal): String = journal.toJsonObject().toString()

    fun decode(
        raw: String,
        expectedRootServiceId: String = CAMPUS_ROOT_SERVICE_ID,
    ): CampusAuthorityJournalDecodeResult {
        val root = try {
            CampusAuthorityJson.parseToJsonElement(raw) as? JsonObject
        } catch (_: Exception) {
            null
        } ?: return CampusAuthorityJournalDecodeResult.Invalid("JOURNAL_MALFORMED")

        val schemaVersion = root.intValue("schemaVersion")
            ?: return CampusAuthorityJournalDecodeResult.Invalid("JOURNAL_MALFORMED")
        if (schemaVersion != CAMPUS_AUTHORITY_SCHEMA_VERSION) {
            return CampusAuthorityJournalDecodeResult.Unsupported("JOURNAL_SCHEMA_UNSUPPORTED")
        }
        val journal = try {
            parseJournal(root)
        } catch (_: Exception) {
            null
        } ?: return CampusAuthorityJournalDecodeResult.Invalid("JOURNAL_MALFORMED")
        validate(journal, expectedRootServiceId)?.let {
            return CampusAuthorityJournalDecodeResult.Invalid(it)
        }
        return CampusAuthorityJournalDecodeResult.Valid(journal)
    }

    /**
     * Checks invariants that must hold for any journal this build will use.
     * Returns null when valid, or a stable non-secret reason code.
     */
    fun validate(
        journal: CampusAuthorityJournal,
        expectedRootServiceId: String = CAMPUS_ROOT_SERVICE_ID,
    ): String? {
        if (journal.journalSeq < 1L) return "JOURNAL_SEQ_INVALID"
        if (journal.ownerGeneration < 1L) return "OWNER_GENERATION_INVALID"
        if (journal.routeGeneration < 0L || journal.cacheGeneration < 0L) return "GENERATION_INVALID"
        if (journal.privacy.privacyEpoch < 0L) return "PRIVACY_EPOCH_INVALID"
        when (journal.phase) {
            CampusAuthorityPhase.ACTIVE -> {
                if (journal.targetOwner != null || journal.switchId != null) {
                    return "ACTIVE_SWITCH_FIELDS_PRESENT"
                }
            }
            CampusAuthorityPhase.SWITCHING -> {
                val target = journal.targetOwner ?: return "SWITCHING_TARGET_MISSING"
                if (target == journal.owner) return "SWITCHING_TARGET_IS_OWNER"
                val switchId = journal.switchId ?: return "SWITCHING_ID_MISSING"
                val cleanup = journal.cleanup ?: return "SWITCHING_CLEANUP_MISSING"
                if (cleanup.kind != CampusCleanupKind.OWNER_SWITCH || cleanup.id != switchId) {
                    return "SWITCHING_CLEANUP_MISMATCH"
                }
                if (journal.pendingTransaction != null) return "SWITCHING_PENDING_TRANSACTION"
            }
            CampusAuthorityPhase.BLOCKED -> {
                if (journal.targetOwner == journal.owner) return "BLOCKED_TARGET_IS_OWNER"
            }
        }

        journal.cleanup?.let { cleanup ->
            if (cleanup.stepsDone < 0) return "CLEANUP_STEPS_INVALID"
            if (cleanup.id != null && cleanup.kind == null) return "CLEANUP_KIND_MISSING"
            if (cleanup.kind == CampusCleanupKind.ACCOUNT_SIGN_OUT) {
                if (journal.phase != CampusAuthorityPhase.BLOCKED ||
                    journal.targetOwner != null ||
                    journal.switchId != null ||
                    journal.account != null ||
                    journal.pendingTransaction != null
                ) {
                    return "SIGN_OUT_CLEANUP_STATE_INVALID"
                }
                if (cleanup.id.isNullOrBlank()) return "SIGN_OUT_CLEANUP_ID_MISSING"
                if (cleanup.stepsDone != 0) return "CLEANUP_STEPS_INVALID"
            } else {
                if (cleanup.kind != null && cleanup.kind != CampusCleanupKind.OWNER_SWITCH) {
                    return "CLEANUP_KIND_INVALID"
                }
                if ((cleanup.stepsDone and CAMPUS_OWNER_SWITCH_ALL_STEPS.inv()) != 0) {
                    return "CLEANUP_STEPS_INVALID"
                }
            }
        }
        journal.privacy.cleanup?.let { cleanup ->
            if (cleanup.stepsDone < 0) return "CLEANUP_STEPS_INVALID"
            if (cleanup.kind != CampusCleanupKind.PRIVACY_WITHDRAWAL || cleanup.id == null) {
                return "PRIVACY_CLEANUP_MISMATCH"
            }
            if ((cleanup.stepsDone and CAMPUS_PRIVACY_CLEANUP_ALL_STEPS.inv()) != 0) {
                return "CLEANUP_STEPS_INVALID"
            }
        }

        when (journal.privacy.state) {
            CampusPrivacyState.GRANTED -> {
                if (journal.privacy.consentVersion.isNullOrBlank() ||
                    journal.privacy.consentHash.isNullOrBlank()
                ) {
                    return "PRIVACY_CONSENT_MISSING"
                }
            }
            CampusPrivacyState.WITHDRAWN_CLEANUP_PENDING,
            CampusPrivacyState.CLEANUP_FAILED,
            -> {
                val cleanup = journal.privacy.cleanup ?: return "PRIVACY_CLEANUP_MISSING"
                if (cleanup.kind != CampusCleanupKind.PRIVACY_WITHDRAWAL ||
                    cleanup.id == null
                ) {
                    return "PRIVACY_CLEANUP_MISMATCH"
                }
                if (journal.account != null) return "PRIVACY_ACCOUNT_NOT_CLEARED"
            }
            CampusPrivacyState.RE_CONSENT_REQUIRED -> Unit
        }

        journal.account?.let { account ->
            if (account.accountKey.isBlank() ||
                account.identityEpoch.isBlank() ||
                account.accountRevision < 1L
            ) {
                return "ACCOUNT_STATE_INVALID"
            }
            if (account.identityEpoch !in journal.usedIdentityEpochs) {
                return "ACCOUNT_IDENTITY_EPOCH_UNTRACKED"
            }
        }
        val seenEpochs = HashSet<String>()
        for (epoch in journal.usedIdentityEpochs) {
            if (epoch.isBlank()) return "USED_IDENTITY_EPOCH_INVALID"
            if (!seenEpochs.add(epoch)) return "USED_IDENTITY_EPOCH_DUPLICATE"
        }
        val seenScopes = HashSet<String>()
        for (generation in journal.serviceGenerations) {
            if (generation.serviceId.isBlank() ||
                generation.scopeKey.isBlank() ||
                generation.generation < 1L
            ) {
                return "SERVICE_GENERATION_INVALID"
            }
            if (!seenScopes.add(generation.serviceId + "\u0000" + generation.scopeKey)) {
                return "SERVICE_GENERATION_DUPLICATE"
            }
        }

        journal.pendingTransaction?.let { txn ->
            if (txn.id.isBlank() ||
                txn.targetAccountKey.isBlank() ||
                txn.targetIdentityEpoch.isBlank() ||
                txn.targetAccountRevision < 1L
            ) {
                return "PENDING_TRANSACTION_INVALID"
            }
            if (txn.owner != journal.owner ||
                txn.ownerGeneration != journal.ownerGeneration
            ) {
                return "PENDING_TRANSACTION_BINDING_STALE"
            }
            if (journal.phase == CampusAuthorityPhase.SWITCHING) {
                return "PENDING_TRANSACTION_IN_SWITCH"
            }
            if (txn.kind == CampusPendingTransactionKind.ROOT_REFRESH) {
                val expectedRevision = txn.expectedAccountRevision
                    ?: return "PENDING_TRANSACTION_INVALID"
                if (txn.targetAccountRevision != expectedRevision + 1L) {
                    return "PENDING_TRANSACTION_INVALID"
                }
            }
            if (txn.kind == CampusPendingTransactionKind.ACCOUNT_INSTALL &&
                txn.targetIdentityEpoch !in journal.usedIdentityEpochs
            ) {
                return "PENDING_TRANSACTION_EPOCH_NOT_RESERVED"
            }
            val rootKey = txn.rootRecordKey
            val digest = txn.rootRecordDigest
            if (rootKey != null) {
                if (!validateVaultKey(rootKey) ||
                    rootKey.id.kind != CampusVaultRecordKind.ROOT_COOKIE ||
                    rootKey.id.serviceId != expectedRootServiceId ||
                    rootKey.id.scopeKey != CAMPUS_ROOT_SCOPE_KEY
                ) {
                    return "PENDING_TRANSACTION_ROOT_INVALID"
                }
                val binding = rootKey.binding
                if (binding.owner != txn.owner ||
                    binding.ownerGeneration != txn.ownerGeneration ||
                    binding.accountKey != txn.targetAccountKey ||
                    binding.identityEpoch != txn.targetIdentityEpoch
                ) {
                    return "PENDING_TRANSACTION_ROOT_BINDING"
                }
                if (digest.isNullOrBlank()) return "PENDING_TRANSACTION_DIGEST_MISSING"
            }
        }
        return null
    }

    private fun parseJournal(obj: JsonObject): CampusAuthorityJournal? {
        val schemaVersion = obj.intValue("schemaVersion") ?: return null
        val journalSeq = obj.longValue("journalSeq") ?: return null
        val owner = parseEnum<CampusAuthorityOwner>(obj.stringValue("owner")) ?: return null
        val phase = parseEnum<CampusAuthorityPhase>(obj.stringValue("phase")) ?: return null
        val targetOwner = obj.nullableStringOrThrow("targetOwner")?.let {
            parseEnum<CampusAuthorityOwner>(it) ?: return null
        }
        val switchId = obj.nullableStringOrThrow("switchId")
        val ownerGeneration = obj.longValue("ownerGeneration") ?: return null
        val academicRoute = parseEnum<CampusAcademicRoute>(obj.stringValue("academicRoute")) ?: return null
        val routeGeneration = obj.longValue("routeGeneration") ?: return null
        val cacheGeneration = obj.longValue("cacheGeneration") ?: return null
        val requiresRelogin = obj.boolValue("requiresRelogin") ?: return null
        val account = when (val element = obj["account"]) {
            null, is JsonNull -> null
            is JsonObject -> parseAccount(element) ?: return null
            else -> return null
        }
        val serviceGenerations = when (val element = obj["serviceGenerations"]) {
            is JsonArray -> {
                val parsed = ArrayList<CampusServiceScopeGeneration>(element.size)
                for (item in element) {
                    val itemObj = item as? JsonObject ?: return null
                    parsed.add(parseServiceGeneration(itemObj) ?: return null)
                }
                parsed
            }
            else -> return null
        }
        val usedIdentityEpochs = when (val element = obj["usedIdentityEpochs"]) {
            is JsonArray -> {
                val parsed = ArrayList<String>(element.size)
                for (item in element) {
                    val text = (item as? JsonPrimitive)?.takeIf { it.isString }?.content
                        ?: return null
                    parsed.add(text)
                }
                parsed
            }
            else -> return null
        }
        val privacy = (obj["privacy"] as? JsonObject)?.let { parsePrivacy(it) } ?: return null
        val cleanup = when (val element = obj["cleanup"]) {
            null, is JsonNull -> null
            is JsonObject -> parseCleanup(element) ?: return null
            else -> return null
        }
        val pending = when (val element = obj["pendingTransaction"]) {
            null, is JsonNull -> null
            is JsonObject -> parsePendingTransaction(element) ?: return null
            else -> return null
        }
        return CampusAuthorityJournal(
            schemaVersion = schemaVersion,
            journalSeq = journalSeq,
            owner = owner,
            phase = phase,
            targetOwner = targetOwner,
            switchId = switchId,
            ownerGeneration = ownerGeneration,
            academicRoute = academicRoute,
            routeGeneration = routeGeneration,
            cacheGeneration = cacheGeneration,
            requiresRelogin = requiresRelogin,
            account = account,
            serviceGenerations = serviceGenerations,
            privacy = privacy,
            cleanup = cleanup,
            pendingTransaction = pending,
            usedIdentityEpochs = usedIdentityEpochs,
        )
    }

    private fun parseAccount(obj: JsonObject): CampusAccountState? {
        val accountKey = obj.stringValue("accountKey") ?: return null
        val identityEpoch = obj.stringValue("identityEpoch") ?: return null
        val accountRevision = obj.longValue("accountRevision") ?: return null
        return CampusAccountState(accountKey, identityEpoch, accountRevision)
    }

    private fun parseServiceGeneration(obj: JsonObject): CampusServiceScopeGeneration? {
        val serviceId = obj.stringValue("serviceId") ?: return null
        val scopeKey = obj.stringValue("scopeKey") ?: return null
        val generation = obj.longValue("generation") ?: return null
        return CampusServiceScopeGeneration(serviceId, scopeKey, generation)
    }

    private fun parsePrivacy(obj: JsonObject): CampusPrivacyJournal? {
        val state = parseEnum<CampusPrivacyState>(obj.stringValue("state")) ?: return null
        val privacyEpoch = obj.longValue("privacyEpoch") ?: return null
        val version = obj.nullableStringOrThrow("consentVersion")
        val hash = obj.nullableStringOrThrow("consentHash")
        val cleanup = when (val element = obj["cleanup"]) {
            null, is JsonNull -> null
            is JsonObject -> parseCleanup(element) ?: return null
            else -> return null
        }
        return CampusPrivacyJournal(state, privacyEpoch, version, hash, cleanup)
    }

    private fun parseCleanup(obj: JsonObject): CampusCleanupJournal? {
        val kind = obj.nullableStringOrThrow("kind")?.let {
            parseEnum<CampusCleanupKind>(it) ?: return null
        }
        val id = obj.nullableStringOrThrow("id")
        val stepsDone = obj.intValue("stepsDone") ?: return null
        val startedAt = obj.nullableLongOrThrow("startedAtEpochMs")
        val errorCode = obj.nullableStringOrThrow("lastErrorCode")
        val accountKey = obj.nullableStringOrThrow("accountKey")
        val policyPending = obj.boolValue("nonRebuildablePolicyPending") ?: return null
        return CampusCleanupJournal(kind, id, stepsDone, startedAt, errorCode, accountKey, policyPending)
    }

    private fun parsePendingTransaction(obj: JsonObject): CampusPendingTransaction? {
        val kind = parseEnum<CampusPendingTransactionKind>(obj.stringValue("kind")) ?: return null
        val id = obj.stringValue("id") ?: return null
        val startedAt = obj.longValue("startedAtEpochMs") ?: return null
        val owner = parseEnum<CampusAuthorityOwner>(obj.stringValue("owner")) ?: return null
        val ownerGeneration = obj.longValue("ownerGeneration") ?: return null
        val expectedAccountKey = obj.nullableStringOrThrow("expectedAccountKey")
        val expectedIdentityEpoch = obj.nullableStringOrThrow("expectedIdentityEpoch")
        val expectedAccountRevision = obj.nullableLongOrThrow("expectedAccountRevision")
        val targetAccountKey = obj.stringValue("targetAccountKey") ?: return null
        val targetIdentityEpoch = obj.stringValue("targetIdentityEpoch") ?: return null
        val targetAccountRevision = obj.longValue("targetAccountRevision") ?: return null
        val rootKey = when (val element = obj["rootRecordKey"]) {
            null, is JsonNull -> null
            is JsonObject -> parseCampusVaultKey(element) ?: return null
            else -> return null
        }
        val digest = obj.nullableStringOrThrow("rootRecordDigest")
        val error = obj.nullableStringOrThrow("lastErrorCode")
        return CampusPendingTransaction(
            kind = kind,
            id = id,
            startedAtEpochMs = startedAt,
            owner = owner,
            ownerGeneration = ownerGeneration,
            expectedAccountKey = expectedAccountKey,
            expectedIdentityEpoch = expectedIdentityEpoch,
            expectedAccountRevision = expectedAccountRevision,
            targetAccountKey = targetAccountKey,
            targetIdentityEpoch = targetIdentityEpoch,
            targetAccountRevision = targetAccountRevision,
            rootRecordKey = rootKey,
            rootRecordDigest = digest,
            lastErrorCode = error,
        )
    }
}

/**
 * Persisted-file framing shared by the Android adapter and tests. The
 * checksum covers the canonical journal JSON, not the envelope. Missing,
 * non-UTF-8, checksum-mismatched, or schema-unknown content must be rejected
 * by the store and never silently replaced.
 */
internal fun encodeCampusAuthorityJournalEnvelope(journal: CampusAuthorityJournal): String {
    val body = CampusAuthorityJournalCodec.encode(journal)
    val bodyElement = CampusAuthorityJson.parseToJsonElement(body)
    return buildJsonObject {
        put("envelopeVersion", 1)
        put("checksum", sha256Hex(body))
        put("journal", bodyElement)
    }.toString()
}

internal fun decodeCampusAuthorityJournalEnvelope(
    raw: String,
    expectedRootServiceId: String = CAMPUS_ROOT_SERVICE_ID,
): CampusAuthorityJournalDecodeResult {
    val root = try {
        CampusAuthorityJson.parseToJsonElement(raw) as? JsonObject
    } catch (_: Exception) {
        null
    } ?: return CampusAuthorityJournalDecodeResult.Invalid("JOURNAL_ENVELOPE_MALFORMED")
    if (root.intValue("envelopeVersion") != 1) {
        return CampusAuthorityJournalDecodeResult.Invalid("JOURNAL_ENVELOPE_VERSION")
    }
    val checksum = root.stringValue("checksum")
        ?: return CampusAuthorityJournalDecodeResult.Invalid("JOURNAL_CHECKSUM_MISSING")
    val journalElement = root["journal"] as? JsonObject
        ?: return CampusAuthorityJournalDecodeResult.Invalid("JOURNAL_BODY_MISSING")
    val body = journalElement.toString()
    if (sha256Hex(body) != checksum) {
        return CampusAuthorityJournalDecodeResult.Invalid("JOURNAL_CHECKSUM_MISMATCH")
    }
    return CampusAuthorityJournalCodec.decode(body, expectedRootServiceId)
}

private fun CampusAuthorityJournal.toJsonObject(): JsonObject = buildJsonObject {
    put("schemaVersion", schemaVersion)
    put("journalSeq", journalSeq)
    put("owner", owner.name)
    put("phase", phase.name)
    put("targetOwner", targetOwner?.name)
    put("switchId", switchId)
    put("ownerGeneration", ownerGeneration)
    put("academicRoute", academicRoute.name)
    put("routeGeneration", routeGeneration)
    put("cacheGeneration", cacheGeneration)
    put("requiresRelogin", requiresRelogin)
    put("account", account?.let {
        buildJsonObject {
            put("accountKey", it.accountKey)
            put("identityEpoch", it.identityEpoch)
            put("accountRevision", it.accountRevision)
        }
    } ?: JsonNull)
    put("serviceGenerations", buildJsonArray {
        serviceGenerations.forEach { generation ->
            add(
                buildJsonObject {
                    put("serviceId", generation.serviceId)
                    put("scopeKey", generation.scopeKey)
                    put("generation", generation.generation)
                },
            )
        }
    })
    put("usedIdentityEpochs", buildJsonArray {
        usedIdentityEpochs.forEach { add(JsonPrimitive(it)) }
    })
    put("privacy", buildJsonObject {
        put("state", privacy.state.name)
        put("privacyEpoch", privacy.privacyEpoch)
        put("consentVersion", privacy.consentVersion)
        put("consentHash", privacy.consentHash)
        put("cleanup", privacy.cleanup?.toJournalJson() ?: JsonNull)
    })
    put("cleanup", cleanup?.toJournalJson() ?: JsonNull)
    put("pendingTransaction", pendingTransaction?.let {
        buildJsonObject {
            put("kind", it.kind.name)
            put("id", it.id)
            put("startedAtEpochMs", it.startedAtEpochMs)
            put("owner", it.owner.name)
            put("ownerGeneration", it.ownerGeneration)
            put("expectedAccountKey", it.expectedAccountKey)
            put("expectedIdentityEpoch", it.expectedIdentityEpoch)
            put("expectedAccountRevision", it.expectedAccountRevision)
            put("targetAccountKey", it.targetAccountKey)
            put("targetIdentityEpoch", it.targetIdentityEpoch)
            put("targetAccountRevision", it.targetAccountRevision)
            put("rootRecordKey", it.rootRecordKey?.toJournalJson() ?: JsonNull)
            put("rootRecordDigest", it.rootRecordDigest)
            put("lastErrorCode", it.lastErrorCode)
        }
    } ?: JsonNull)
}

private fun CampusCleanupJournal.toJournalJson(): JsonObject = buildJsonObject {
    put("kind", kind?.name)
    put("id", id)
    put("stepsDone", stepsDone)
    put("startedAtEpochMs", startedAtEpochMs)
    put("lastErrorCode", lastErrorCode)
    put("accountKey", accountKey)
    put("nonRebuildablePolicyPending", nonRebuildablePolicyPending)
}

private fun JsonObject.stringValue(key: String): String? {
    val value = this[key]
    if (value !is JsonPrimitive || value is JsonNull || !value.isString) return null
    return value.content
}

private fun JsonObject.intValue(key: String): Int? = longValue(key)?.toInt()

private fun JsonObject.longValue(key: String): Long? {
    val value = this[key]
    if (value !is JsonPrimitive || value is JsonNull || value.isString) return null
    return value.content.toLongOrNull()
}

private fun JsonObject.boolValue(key: String): Boolean? {
    val value = this[key]
    if (value !is JsonPrimitive || value is JsonNull || value.isString) return null
    return when (value.content) {
        "true" -> true
        "false" -> false
        else -> null
    }
}

private fun JsonObject.nullableStringOrThrow(key: String): String? {
    require(containsKey(key)) { "missing field $key" }
    val element = this[key]
    if (element is JsonNull) return null
    require(element is JsonPrimitive && element.isString) { "invalid string field $key" }
    return element.content
}

private fun JsonObject.nullableLongOrThrow(key: String): Long? {
    require(containsKey(key)) { "missing field $key" }
    val element = this[key]
    if (element is JsonNull) return null
    require(element is JsonPrimitive && !element.isString) { "invalid long field $key" }
    return element.content.toLongOrNull() ?: error("invalid long field $key")
}

private inline fun <reified E : Enum<E>> parseEnum(name: String?): E? =
    name?.let { candidate -> enumValues<E>().firstOrNull { it.name == candidate } }
