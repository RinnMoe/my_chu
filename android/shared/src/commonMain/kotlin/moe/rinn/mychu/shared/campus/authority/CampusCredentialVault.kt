package moe.rinn.mychu.shared.campus.authority

import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import moe.rinn.mychu.shared.storage.sha256Hex

/**
 * S1 credential-vault contract.
 *
 * The vault is the only home for campus secrets. Callers receive a
 * [CampusVaultRecord] only through host-internal ports; values redact
 * themselves so an accidental log statement cannot leak the secret.
 *
 * Record identity is intentionally binding-first:
 * `owner + ownerGeneration + accountKey + identityEpoch + kind + serviceId +
 * scopeKey`. A lookup built from a newer owner generation, account, or
 * identity epoch therefore cannot address an older record at all. Changing
 * any binding field is a new logical record, not a rename of the old one.
 *
 * S1 defines the record container and the strict storage contract. Cookie
 * tickets, tombstones, and the full cookie/metadata codec remain S2 work;
 * this contract leaves their transaction boundary intact.
 */
enum class CampusVaultRecordKind {
    ROOT_COOKIE,
    SERVICE_COOKIE,
    TOKEN_ARTIFACT,
    SAVED_LOGIN,
}

data class CampusVaultBinding(
    val owner: CampusAuthorityOwner,
    val ownerGeneration: Long,
    val accountKey: String,
    val identityEpoch: String,
)

data class CampusVaultRecordId(
    val kind: CampusVaultRecordKind,
    val serviceId: String,
    val scopeKey: String = "/",
)

data class CampusVaultKey(
    val binding: CampusVaultBinding,
    val id: CampusVaultRecordId,
) {
    /**
     * Canonical length-prefixed key string. With the default [namespaceTag] of
     * `"campus"` the prefix is byte-identical to the historical
     * `"campus-vault-key-v1"` value; other namespaces use `"$namespaceTag-vault-key-v1"`.
     */
    fun canonicalKey(namespaceTag: String = "campus"): String {
        require(isValidVaultNamespaceTag(namespaceTag)) { "invalid namespace tag" }
        val out = StringBuilder()
        fun append(value: String) {
            out.append(value.length).append(':').append(value).append('|')
        }
        append("$namespaceTag-vault-key-v1")
        append(binding.owner.name)
        append(binding.ownerGeneration.toString())
        append(binding.accountKey)
        append(binding.identityEpoch)
        append(id.kind.name)
        append(id.serviceId)
        append(id.scopeKey)
        return out.toString()
    }
}

private val VAULT_NAMESPACE_TAG_REGEX = Regex("[a-z0-9_-]+")

internal fun isValidVaultNamespaceTag(tag: String): Boolean =
    tag.isNotEmpty() && tag.length <= 64 && VAULT_NAMESPACE_TAG_REGEX.matches(tag)

data class CampusVaultRecord(
    val key: CampusVaultKey,
    val secret: String,
) {
    fun payloadDigest(): String = sha256Hex(secret)

    override fun toString(): String =
        "CampusVaultRecord(key=$key, secret=<redacted>)"
}

const val CAMPUS_ROOT_SERVICE_ID = "unified-identity"
const val CAMPUS_ROOT_SCOPE_KEY = "/"

fun campusRootVaultKey(
    owner: CampusAuthorityOwner,
    ownerGeneration: Long,
    accountKey: String,
    identityEpoch: String,
    rootServiceId: String = CAMPUS_ROOT_SERVICE_ID,
): CampusVaultKey = CampusVaultKey(
    binding = CampusVaultBinding(owner, ownerGeneration, accountKey, identityEpoch),
    id = CampusVaultRecordId(
        kind = CampusVaultRecordKind.ROOT_COOKIE,
        serviceId = rootServiceId,
        scopeKey = CAMPUS_ROOT_SCOPE_KEY,
    ),
)

sealed interface CampusVaultWriteResult {
    data object Stored : CampusVaultWriteResult
    data class Failed(val code: String) : CampusVaultWriteResult
}

sealed interface CampusVaultReadResult {
    data class Found(val record: CampusVaultRecord) : CampusVaultReadResult
    data object Missing : CampusVaultReadResult
    data class Failed(val code: String) : CampusVaultReadResult
}

sealed interface CampusVaultDurabilityResult {
    data object Confirmed : CampusVaultDurabilityResult
    data object Missing : CampusVaultDurabilityResult
    data class Failed(val code: String) : CampusVaultDurabilityResult
}

sealed interface CampusVaultDeleteResult {
    data object Deleted : CampusVaultDeleteResult
    data object Missing : CampusVaultDeleteResult
    data class Failed(val code: String) : CampusVaultDeleteResult
}

data class CampusVaultDeleteAllResult(
    val verified: Boolean,
    val deletedCount: Int = 0,
    val code: String? = null,
)

/**
 * Platform secure-storage port. Implementations must fail closed on
 * encryption, authentication, readback, or deletion-verification failure.
 * There is no plaintext fallback path in this contract.
 *
 * S1 wires no implementation into a production container or credential
 * owner. The Android file-backed implementation is compiled and its
 * container logic is tested with an injected test cipher; actual Android
 * Keystore/KeyMint semantics are a separate, unverified platform boundary.
 */
interface CampusCredentialVault {
    /**
     * Returns [CampusVaultWriteResult.Stored] only after the implementation
     * confirms content and directory-entry durability. A Failed result can
     * still leave a visible file; callers must treat visibility as
     * unconfirmed until [confirmDurable] succeeds.
     */
    suspend fun put(record: CampusVaultRecord): CampusVaultWriteResult
    suspend fun get(key: CampusVaultKey): CampusVaultReadResult

    /**
     * Revalidates the exact visible record and performs a fresh durability
     * barrier for its content and directory entries. A readback or visible
     * file alone is not enough: recovery must call this barrier before it
     * finalizes a pending transaction or performs destructive old-credential
     * cleanup. Implementations fail closed if the record is missing,
     * mismatched, unreadable, or any required sync cannot be confirmed.
     */
    suspend fun confirmDurable(
        key: CampusVaultKey,
        expectedPayloadDigest: String,
    ): CampusVaultDurabilityResult

    suspend fun delete(key: CampusVaultKey): CampusVaultDeleteResult

    /**
     * Deletes every campus-vault record and verifies that none remains.
     * A result with `verified == false` must be treated as a failed cleanup.
     */
    suspend fun deleteAll(): CampusVaultDeleteAllResult

    /**
     * Deletes every record except the explicit keys in [keep], then verifies
     * that no unkept record remains. Used by an account switch to remove all
     * prior-account root/service cookie, token, and saved-login records after
     * the new root has been staged. `verified == false` means enumeration,
     * deletion, or durable directory confirmation failed.
     */
    suspend fun deleteAllExcept(keep: Set<CampusVaultKey>): CampusVaultDeleteAllResult
}

internal fun CampusVaultKey.canonicalString(): String = canonicalKey("campus")

internal fun CampusVaultKey.toJournalJson(): JsonObject = buildJsonObject {
    put("owner", binding.owner.name)
    put("ownerGeneration", binding.ownerGeneration)
    put("accountKey", binding.accountKey)
    put("identityEpoch", binding.identityEpoch)
    put("kind", id.kind.name)
    put("serviceId", id.serviceId)
    put("scopeKey", id.scopeKey)
}

internal fun CampusVaultRecord.toPlaintextJson(): JsonObject = buildJsonObject {
    put("formatVersion", 1)
    put("owner", key.binding.owner.name)
    put("ownerGeneration", key.binding.ownerGeneration)
    put("accountKey", key.binding.accountKey)
    put("identityEpoch", key.binding.identityEpoch)
    put("kind", key.id.kind.name)
    put("serviceId", key.id.serviceId)
    put("scopeKey", key.id.scopeKey)
    put("secret", secret)
}

internal fun parseCampusVaultKey(value: JsonElement?): CampusVaultKey? {
    val obj = value as? JsonObject ?: return null
    val owner = parseEnum<CampusAuthorityOwner>(obj.requiredStringOrNull("owner")) ?: return null
    val ownerGeneration = obj.requiredLongOrNull("ownerGeneration") ?: return null
    val accountKey = obj.requiredStringOrNull("accountKey") ?: return null
    val identityEpoch = obj.requiredStringOrNull("identityEpoch") ?: return null
    val kind = parseEnum<CampusVaultRecordKind>(obj.requiredStringOrNull("kind")) ?: return null
    val serviceId = obj.requiredStringOrNull("serviceId") ?: return null
    val scopeKey = obj.requiredStringOrNull("scopeKey") ?: return null
    return CampusVaultKey(
        binding = CampusVaultBinding(owner, ownerGeneration, accountKey, identityEpoch),
        id = CampusVaultRecordId(kind, serviceId, scopeKey),
    )
}

internal fun parseCampusVaultRecordPlaintext(raw: String): CampusVaultRecord? {
    val obj = try {
        CampusAuthorityJson.parseToJsonElement(raw) as? JsonObject
    } catch (_: Exception) {
        null
    } ?: return null
    val version = obj.requiredLongOrNull("formatVersion") ?: return null
    if (version != 1L) return null
    val owner = parseEnum<CampusAuthorityOwner>(obj.requiredStringOrNull("owner")) ?: return null
    val ownerGeneration = obj.requiredLongOrNull("ownerGeneration") ?: return null
    val accountKey = obj.requiredStringOrNull("accountKey") ?: return null
    val identityEpoch = obj.requiredStringOrNull("identityEpoch") ?: return null
    val kind = parseEnum<CampusVaultRecordKind>(obj.requiredStringOrNull("kind")) ?: return null
    val serviceId = obj.requiredStringOrNull("serviceId") ?: return null
    val scopeKey = obj.requiredStringOrNull("scopeKey") ?: return null
    val secret = obj.requiredStringOrNull("secret") ?: return null
    return CampusVaultRecord(
        key = CampusVaultKey(
            binding = CampusVaultBinding(owner, ownerGeneration, accountKey, identityEpoch),
            id = CampusVaultRecordId(kind, serviceId, scopeKey),
        ),
        secret = secret,
    )
}

internal fun validateVaultBinding(binding: CampusVaultBinding): Boolean =
    binding.ownerGeneration >= 1 &&
        binding.accountKey.isNotBlank() &&
        binding.identityEpoch.isNotBlank()

internal fun validateVaultKey(key: CampusVaultKey): Boolean =
    validateVaultBinding(key.binding) &&
        key.id.serviceId.isNotBlank() &&
        key.id.scopeKey.isNotBlank()

private fun JsonObject.requiredStringOrNull(key: String): String? {
    val value = this[key]
    if (value !is JsonPrimitive || value is JsonNull || !value.isString) return null
    return value.content
}

private fun JsonObject.requiredLongOrNull(key: String): Long? {
    val value = this[key]
    if (value !is JsonPrimitive || value is JsonNull || value.isString) return null
    return value.content.toLongOrNull()
}

private inline fun <reified E : Enum<E>> parseEnum(name: String?): E? =
    name?.let { candidate -> enumValues<E>().firstOrNull { it.name == candidate } }
