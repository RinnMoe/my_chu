package moe.rinn.mychu.shared.campus.authority

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import moe.rinn.mychu.shared.storage.StorageSha256
import kotlin.time.Clock

private const val CAMPUS_VAULT_WRITE_UNCONFIRMED = "VAULT_WRITE_UNCONFIRMED"

/**
 * Isolated S1 authority core.
 *
 * This class is the single writer for the journal-backed owner state, vault
 * writes, privacy block, fences, leases, and shared read flights. It is not
 * registered in SharedAppContainer/AppContainer and has no Dart, network,
 * WebView, Pigeon, or production-storage dependency.
 *
 * Concurrency contract:
 *  - the mailbox mutex only guards short, non-suspending state checks and
 *    journal CAS/vault-key computations; no network, port, vault, or scoped
 *    store call is awaited while it is held except [scopedPort] whose write is
 *    deliberately part of the same linearization point as guard validation;
 *  - cleanup and vault I/O run outside the mailbox; progress is persisted in
 *    the journal before/after each step so a crash resumes from disk;
 *  - every mutable generation is advanced only through a successful journal
 *    CAS. A CAS conflict or unavailable journal makes this instance fail
 *    closed for the rest of its lifetime.
 */
class CampusSessionAuthority(
    private val journalStore: CampusAuthorityJournalStore,
    private val vault: CampusCredentialVault,
    private val legacyProbe: CampusLegacyNamespaceProbe = UnverifiedCampusLegacyNamespaceProbe,
    private val switchPort: CampusAuthoritySwitchPort = UnverifiedCampusAuthoritySwitchPort,
    private val privacyPort: CampusPrivacyCleanupPort = UnverifiedCampusPrivacyCleanupPort,
    private val scopedPort: CampusScopedStorePort = UnavailableCampusScopedStorePort,
    private val leasePort: CampusAuthorityLeasePort = UnavailableCampusAuthorityLeasePort,
    private val ids: CampusAuthorityIdSource = DefaultCampusAuthorityIdSource(),
    private val nowMs: () -> Long = ::campusDefaultNowMs,
    private val rootServiceId: String = CAMPUS_ROOT_SERVICE_ID,
    private val namespaceTag: String = "campus",
) {
    init {
        require(rootServiceId.isNotBlank()) { "rootServiceId must not be blank" }
        require(isValidVaultNamespaceTag(namespaceTag)) { "invalid namespaceTag" }
    }

    private data class LeaseRecord(
        val leaseId: String,
        val guard: CampusScopeGuard,
        val engineBindingId: String?,
        val expiresAtEpochMs: Long?,
    )

    private data class FlightWaiter(
        val waiterId: String,
        val fence: CampusOperationFence,
    )

    private data class FlightRecord(
        val flightId: String,
        val key: CampusFlightKey,
        val completionToken: String,
        val waiters: MutableMap<String, FlightWaiter>,
    )

    private val mailbox = Mutex()
    private val recoveryGate = Mutex()
    private val activeEngines = mutableSetOf<String>()
    private val retiredEngines = mutableSetOf<String>()
    private val issuedScopes = mutableSetOf<Pair<String, String>>()
    private val leases = mutableMapOf<String, LeaseRecord>()
    private val flights = mutableMapOf<String, FlightRecord>()
    private val closedFlights = mutableMapOf<String, CampusAuthorityCode>()
    private var journal: CampusAuthorityJournal? = null
    private var opened = false
    private var closing = false
    private var leaseHeld = false
    private var fatalBlock: CampusAuthorityCode? = null

    /** Single authority-owned scoped store facade; no second writer exists. */
    val scopedStore: CampusScopedStore = CampusScopedStore(this)

    /**
     * Process-instance boot id. It is intentionally not persisted: all
     * in-memory leases/flights from an earlier process are invalid after
     * restart even if the journal is otherwise unchanged.
     */
    val processBootId: String = ids.nextHex(16)
    private val leaseId: String = ids.nextHex(16)

    // ------------------------------------------------------------------
    // Open / bootstrap / recovery
    // ------------------------------------------------------------------

    suspend fun open(): CampusAuthorityOpenResult {
        mailbox.withLock { openLocked() }
        val recoveryCode = recoverInternal()
        val code = fatalBlock ?: recoveryCode
        return CampusAuthorityOpenResult(code, snapshot())
    }

    private fun openLocked() {
        if (closing) {
            if (fatalBlock == null || fatalBlock == CampusAuthorityCode.AUTHORITY_LEASE_HELD) {
                fatalBlock = CampusAuthorityCode.AUTHORITY_CLOSING
            }
            return
        }
        if (opened) return
        if (fatalBlock != null && fatalBlock != CampusAuthorityCode.AUTHORITY_LEASE_HELD) return
        val acquired = try {
            leasePort.tryAcquire(leaseId)
        } catch (_: Exception) {
            false
        }
        if (!acquired) {
            fatalBlock = CampusAuthorityCode.AUTHORITY_LEASE_HELD
            leaseHeld = false
            return
        }
        fatalBlock = null
        leaseHeld = true
        opened = true
        val read = try {
            journalStore.read()
        } catch (_: Exception) {
            CampusAuthorityJournalRead.Unavailable("JOURNAL_READ_EXCEPTION")
        }
        when (read) {
            CampusAuthorityJournalRead.Missing -> bootstrapLocked()
            is CampusAuthorityJournalRead.Present -> {
                val validation = CampusAuthorityJournalCodec.validate(read.journal, rootServiceId)
                if (validation != null) {
                    fatalBlock = CampusAuthorityCode.JOURNAL_CORRUPT
                    journal = null
                    return
                }
                journal = read.journal
                if (read.journal.phase == CampusAuthorityPhase.BLOCKED &&
                    read.journal.targetOwner == null &&
                    read.journal.cleanup?.kind == null &&
                    read.journal.pendingTransaction == null &&
                    read.journal.privacy.cleanup == null
                ) {
                    // Legacy/unknown-namespace refusal is deliberately terminal:
                    // only a future explicit recovery design may release it.
                    fatalBlock = CampusAuthorityCode.LEGACY_NAMESPACE_UNPROVEN
                }
            }
            is CampusAuthorityJournalRead.Invalid -> {
                fatalBlock = CampusAuthorityCode.JOURNAL_CORRUPT
                journal = null
            }
            is CampusAuthorityJournalRead.Unsupported -> {
                fatalBlock = CampusAuthorityCode.JOURNAL_UNSUPPORTED_SCHEMA
                journal = null
            }
            is CampusAuthorityJournalRead.Unavailable -> {
                fatalBlock = CampusAuthorityCode.JOURNAL_UNAVAILABLE
                journal = null
            }
        }
    }

    private fun bootstrapLocked() {
        val probe = try {
            legacyProbe.observe()
        } catch (_: Exception) {
            CampusLegacyNamespaceState.UNKNOWN
        }
        val allowBootstrap = probe == CampusLegacyNamespaceState.FRESH ||
            probe == CampusLegacyNamespaceState.LEGACY_DART_ONLY
        val initial = if (allowBootstrap) {
            CampusAuthorityJournal(
                journalSeq = 1,
                owner = CampusAuthorityOwner.DART,
                phase = CampusAuthorityPhase.ACTIVE,
                ownerGeneration = 1,
                requiresRelogin = true,
                privacy = CampusPrivacyJournal(
                    state = CampusPrivacyState.RE_CONSENT_REQUIRED,
                    privacyEpoch = 0,
                ),
            )
        } else {
            CampusAuthorityJournal(
                journalSeq = 1,
                owner = CampusAuthorityOwner.DART,
                phase = CampusAuthorityPhase.BLOCKED,
                ownerGeneration = 1,
                requiresRelogin = true,
                privacy = CampusPrivacyJournal(
                    state = CampusPrivacyState.RE_CONSENT_REQUIRED,
                    privacyEpoch = 0,
                ),
                cleanup = CampusCleanupJournal(
                    lastErrorCode = "LEGACY_NAMESPACE_${probe.name}",
                ),
            )
        }
        when (journalStore.compareAndSwap(0, initial)) {
            CampusAuthorityJournalWrite.APPLIED -> {
                journal = initial
                if (!allowBootstrap) fatalBlock = CampusAuthorityCode.LEGACY_NAMESPACE_UNPROVEN
            }
            CampusAuthorityJournalWrite.CONFLICT -> fatalBlock = CampusAuthorityCode.STALE_AUTHORITY
            CampusAuthorityJournalWrite.IO_FAILED -> fatalBlock = CampusAuthorityCode.JOURNAL_UNAVAILABLE
        }
    }

    /**
     * Persists a journal transition with an atomic CAS and advances
     * journalSeq. The transform must not change journalSeq itself.
     */
    private fun commitLocked(transform: (CampusAuthorityJournal) -> CampusAuthorityJournal): Boolean {
        val current = journal
        if (current == null) {
            if (fatalBlock == null) fatalBlock = CampusAuthorityCode.NOT_OPENED
            return false
        }
        if (fatalBlock != null) return false
        if (syncLeaseLocked() != null) return false
        val next = transform(current).copy(journalSeq = current.journalSeq + 1)
        if (CampusAuthorityJournalCodec.validate(next, rootServiceId) != null) {
            fatalBlock = CampusAuthorityCode.INVALID_STATE
            return false
        }
        val result = try {
            journalStore.compareAndSwap(current.journalSeq, next)
        } catch (_: Exception) {
            CampusAuthorityJournalWrite.IO_FAILED
        }
        return when (result) {
            CampusAuthorityJournalWrite.APPLIED -> {
                journal = next
                true
            }
            CampusAuthorityJournalWrite.CONFLICT -> {
                fatalBlock = CampusAuthorityCode.STALE_AUTHORITY
                false
            }
            CampusAuthorityJournalWrite.IO_FAILED -> {
                fatalBlock = CampusAuthorityCode.JOURNAL_UNAVAILABLE
                false
            }
        }
    }

    /**
     * Runs pending-transaction or owner-switch cleanup recovery, and converges
     * legacy privacy-withdrawal cleanup journals to RE_CONSENT_REQUIRED without
     * deleting credentials. Serialized by recoveryGate; port/vault calls run
     * outside the mailbox and each step is persisted before continuing.
     */
    private suspend fun recoverInternal(): CampusAuthorityCode {
        recoveryGate.lock()
        try {
            return recoverInternalLocked()
        } finally {
            recoveryGate.unlock()
        }
    }

    /**
     * Recovery/transaction body for callers that already hold recoveryGate.
     * Privacy cleanup is prioritized so a persisted withdrawal cannot be
     * resurrected by a switch or staged credential transaction.
     */
    private suspend fun recoverInternalLocked(): CampusAuthorityCode {
        var last = CampusAuthorityCode.OK
        repeat(8) {
            val current = mailbox.withLock { journal }
            if (current == null) return fatalBlock ?: CampusAuthorityCode.NOT_OPENED
            val leaseError = mailbox.withLock { syncLeaseLocked() }
            if (leaseError != null) return leaseError
            if (fatalBlock != null) return fatalBlock!!
            val legacyPrivacyPending = isLegacyPrivacyCleanup(current.privacy)
            val code = when {
                legacyPrivacyPending -> convergeLegacyPrivacyWithdrawal()
                current.cleanup?.kind == CampusCleanupKind.ACCOUNT_SIGN_OUT &&
                    current.phase == CampusAuthorityPhase.BLOCKED &&
                    current.targetOwner == null &&
                    current.pendingTransaction == null -> runAccountSignOutCleanup()
                current.pendingTransaction != null -> resolvePendingTransaction()
                current.cleanup?.kind == CampusCleanupKind.OWNER_SWITCH &&
                    current.targetOwner != null &&
                    (current.phase == CampusAuthorityPhase.SWITCHING ||
                        current.phase == CampusAuthorityPhase.BLOCKED) -> runOwnerSwitch()
                else -> return if (current.phase == CampusAuthorityPhase.BLOCKED) {
                    CampusAuthorityCode.BLOCKED
                } else {
                    CampusAuthorityCode.OK
                }
            }
            if (code != CampusAuthorityCode.OK) {
                return code
            }
            last = code
        }
        return last
    }

    private fun isLegacyPrivacyCleanup(privacy: CampusPrivacyJournal): Boolean =
        privacy.state == CampusPrivacyState.WITHDRAWN_CLEANUP_PENDING ||
            privacy.state == CampusPrivacyState.CLEANUP_FAILED ||
            privacy.cleanup?.kind == CampusCleanupKind.PRIVACY_WITHDRAWAL

    /**
     * Backward-compatible convergence for legacy withdrawal-cleanup journals.
     * Never deletes vault records, profile data, or caches and never requires
     * a re-login when the account record is still present.
     */
    private suspend fun convergeLegacyPrivacyWithdrawal(): CampusAuthorityCode = mailbox.withLock {
        val cur = journal ?: return@withLock (fatalBlock ?: CampusAuthorityCode.NOT_OPENED)
        if (!isLegacyPrivacyCleanup(cur.privacy)) return@withLock CampusAuthorityCode.OK
        val next = cur.copy(
            privacy = cur.privacy.copy(
                state = CampusPrivacyState.RE_CONSENT_REQUIRED,
                consentVersion = null,
                consentHash = null,
                cleanup = null,
            ),
        )
        if (!commitLocked { next }) fatalBlock ?: CampusAuthorityCode.STALE_AUTHORITY
        else CampusAuthorityCode.OK
    }

    suspend fun recover(): CampusAuthorityCommandResult {
        val closingCode = mailbox.withLock {
            if (closing) fatalBlock ?: CampusAuthorityCode.AUTHORITY_CLOSING else null
        }
        if (closingCode != null) return CampusAuthorityCommandResult(closingCode)
        return CampusAuthorityCommandResult(recoverInternal())
    }

    /**
     * Drains this authority before releasing its exclusive lease.
     *
     * Setting [closing] under the mailbox immediately stops new admissions,
     * including new scoped-store writes. Any operation that already passed
     * admission either holds the mailbox (and therefore finishes before
     * closing is set) or runs under [recoveryGate]. We wait for that gate to
     * become free before releasing the OS lease, so a successor cannot open,
     * withdraw, or delete while an old vault put / cleanup / scoped write is
     * still in flight. Cancellation while waiting for the gate leaves the
     * lease held and closing set; a later close() can finish the drain.
     */
    suspend fun close() {
        mailbox.withLock { closing = true }
        recoveryGate.lock()
        try {
            val releaseLease = mailbox.withLock {
                val hadLease = leaseHeld
                leaseHeld = false
                if (fatalBlock == null ||
                    fatalBlock == CampusAuthorityCode.AUTHORITY_LEASE_HELD ||
                    fatalBlock == CampusAuthorityCode.AUTHORITY_CLOSING
                ) {
                    fatalBlock = CampusAuthorityCode.AUTHORITY_LEASE_LOST
                }
                hadLease
            }
            if (releaseLease) {
                try {
                    leasePort.release(leaseId)
                } catch (_: Exception) {
                    // The fatal block above already fences this instance; a
                    // failed release leaves the lease fail-closed.
                }
            }
        } finally {
            recoveryGate.unlock()
        }
    }

    // ------------------------------------------------------------------
    // Lifecycle commands
    // ------------------------------------------------------------------

    suspend fun grantConsent(version: String, hash: String): CampusAuthorityCommandResult =
        mailbox.withLock {
            val j = journal ?: return@withLock CampusAuthorityCommandResult(
                fatalBlock ?: CampusAuthorityCode.NOT_OPENED,
            )
            if (!opened) return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.NOT_OPENED)
            if (fatalBlock != null) return@withLock CampusAuthorityCommandResult(fatalBlock!!)
            syncLeaseLocked()?.let { return@withLock CampusAuthorityCommandResult(it) }
            if (closing) return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.AUTHORITY_CLOSING)
            if (version.isBlank() || hash.isBlank()) {
                return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.INVALID_ARGUMENT)
            }
            if (j.phase != CampusAuthorityPhase.ACTIVE || j.pendingTransaction != null) {
                return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.INVALID_STATE)
            }
            if (j.privacy.state == CampusPrivacyState.GRANTED) {
                return@withLock if (j.privacy.consentVersion == version && j.privacy.consentHash == hash) {
                    CampusAuthorityCommandResult(CampusAuthorityCode.OK)
                } else {
                    CampusAuthorityCommandResult(CampusAuthorityCode.INVALID_STATE)
                }
            }
            // Local gate only: restore GRANTED with fresh epoch/version/hash. Retains the
            // account record and existing requiresRelogin value (no forced re-login),
            // and is never blocked by external WebView cleanup failures.
            val next = j.copy(
                privacy = CampusPrivacyJournal(
                    state = CampusPrivacyState.GRANTED,
                    privacyEpoch = j.privacy.privacyEpoch + 1,
                    consentVersion = version,
                    consentHash = hash,
                    cleanup = null,
                ),
            )
            CampusAuthorityCommandResult(
                if (commitLocked { next }) CampusAuthorityCode.OK else (fatalBlock ?: CampusAuthorityCode.STALE_AUTHORITY),
            )
        }

    /**
     * In-place consent version upgrade while already in [CampusPrivacyState.GRANTED].
     * Updates [version]/[hash] and bumps `privacyEpoch`, preserving the active account
     * and `requiresRelogin` (no forced re-login). Does not alter [grantConsent].
     */
    suspend fun upgradeConsent(version: String, hash: String): CampusAuthorityCommandResult =
        mailbox.withLock {
            val j = journal ?: return@withLock CampusAuthorityCommandResult(
                fatalBlock ?: CampusAuthorityCode.NOT_OPENED,
            )
            if (!opened) return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.NOT_OPENED)
            if (fatalBlock != null) return@withLock CampusAuthorityCommandResult(fatalBlock!!)
            syncLeaseLocked()?.let { return@withLock CampusAuthorityCommandResult(it) }
            if (closing) return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.AUTHORITY_CLOSING)
            if (version.isBlank() || hash.isBlank()) {
                return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.INVALID_ARGUMENT)
            }
            if (j.phase != CampusAuthorityPhase.ACTIVE || j.pendingTransaction != null) {
                return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.INVALID_STATE)
            }
            if (j.privacy.state != CampusPrivacyState.GRANTED) {
                return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.INVALID_STATE)
            }
            if (j.privacy.consentVersion == version && j.privacy.consentHash == hash) {
                return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.OK)
            }
            val next = j.copy(
                privacy = CampusPrivacyJournal(
                    state = CampusPrivacyState.GRANTED,
                    privacyEpoch = j.privacy.privacyEpoch + 1,
                    consentVersion = version,
                    consentHash = hash,
                    cleanup = null,
                ),
            )
            CampusAuthorityCommandResult(
                if (commitLocked { next }) CampusAuthorityCode.OK else (fatalBlock ?: CampusAuthorityCode.STALE_AUTHORITY),
            )
        }

    /**
     * Starts a whole-account owner switch. The phase and generation are
     * persisted before any cleanup. Until every cleanup step is verified the
     * journal is SWITCHING/BLOCKED and both owners are refused admission.
     */
    suspend fun switchOwner(targetOwner: CampusAuthorityOwner): CampusAuthorityCommandResult {
        val start = mailbox.withLock {
            val j = journal ?: return@withLock CampusAuthorityCommandResult(
                fatalBlock ?: CampusAuthorityCode.NOT_OPENED,
            )
            if (!opened) return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.NOT_OPENED)
            if (fatalBlock != null) return@withLock CampusAuthorityCommandResult(fatalBlock!!)
            syncLeaseLocked()?.let { return@withLock CampusAuthorityCommandResult(it) }
            if (closing) return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.AUTHORITY_CLOSING)
            if (j.phase != CampusAuthorityPhase.ACTIVE) {
                return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.BLOCKED)
            }
            if (j.pendingTransaction != null) {
                return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.PENDING_TRANSACTION)
            }
            if (j.privacy.state != CampusPrivacyState.GRANTED) {
                return@withLock CampusAuthorityCommandResult(
                    if (j.privacy.state == CampusPrivacyState.RE_CONSENT_REQUIRED) {
                        CampusAuthorityCode.PRIVACY_NOT_GRANTED
                    } else {
                        CampusAuthorityCode.PRIVACY_CLEANUP_PENDING
                    },
                )
            }
            if (j.owner == targetOwner) {
                return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.OWNER_ALREADY_ACTIVE)
            }
            val switchId = ids.nextHex(16)
            val accountEpoch = j.account?.identityEpoch
            val usedIdentityEpochs = if (accountEpoch != null && accountEpoch !in j.usedIdentityEpochs) {
                j.usedIdentityEpochs + accountEpoch
            } else {
                j.usedIdentityEpochs
            }
            val next = j.copy(
                phase = CampusAuthorityPhase.SWITCHING,
                targetOwner = targetOwner,
                switchId = switchId,
                ownerGeneration = j.ownerGeneration + 1,
                academicRoute = CampusAcademicRoute.OFFLINE,
                routeGeneration = j.routeGeneration + 1,
                cacheGeneration = j.cacheGeneration + 1,
                requiresRelogin = true,
                account = null,
                serviceGenerations = emptyList(),
                usedIdentityEpochs = usedIdentityEpochs,
                cleanup = CampusCleanupJournal(
                    kind = CampusCleanupKind.OWNER_SWITCH,
                    id = switchId,
                    stepsDone = 0,
                    startedAtEpochMs = nowMs(),
                    lastErrorCode = null,
                    accountKey = null,
                ),
            )
            if (!commitLocked { next }) {
                return@withLock CampusAuthorityCommandResult(fatalBlock ?: CampusAuthorityCode.STALE_AUTHORITY)
            }
            revokeAllRuntimeLocked(CampusAuthorityCode.FLIGHT_STALE)
            CampusAuthorityCommandResult(CampusAuthorityCode.OK)
        }
        if (start.code != CampusAuthorityCode.OK) return start
        return CampusAuthorityCommandResult(recoverInternal())
    }

    /**
     * Minimal local privacy gate: atomically persists RE_CONSENT_REQUIRED with
     * a bumped privacyEpoch and cleared consent fields, and revokes in-memory
     * leases/flights so every protected operation fails closed immediately.
     * Never deletes vault credentials, account records, profile or caches,
     * never sets requiresRelogin = true, and performs no cleanup port I/O.
     */
    suspend fun beginPrivacyWithdrawal(): CampusAuthorityCommandResult = mailbox.withLock {
        val j = journal ?: return@withLock CampusAuthorityCommandResult(fatalBlock ?: CampusAuthorityCode.NOT_OPENED)
        if (!opened) return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.NOT_OPENED)
        if (closing) return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.AUTHORITY_CLOSING)
        if (fatalBlock != null && fatalBlock != CampusAuthorityCode.LEGACY_NAMESPACE_UNPROVEN) {
            return@withLock CampusAuthorityCommandResult(fatalBlock!!)
        }
        if (!leaseHeld) {
            fatalBlock = CampusAuthorityCode.AUTHORITY_LEASE_LOST
            return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.AUTHORITY_LEASE_LOST)
        }
        val stillHeld = try {
            leasePort.isHeld(leaseId)
        } catch (_: Exception) {
            false
        }
        if (!stillHeld) {
            leaseHeld = false
            fatalBlock = CampusAuthorityCode.AUTHORITY_LEASE_LOST
            return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.AUTHORITY_LEASE_LOST)
        }
        if (j.phase == CampusAuthorityPhase.SWITCHING) {
            return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.BLOCKED)
        }
        if (j.privacy.state == CampusPrivacyState.RE_CONSENT_REQUIRED && j.privacy.cleanup == null) {
            return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.OK)
        }
        val next = j.copy(
            privacy = CampusPrivacyJournal(
                state = CampusPrivacyState.RE_CONSENT_REQUIRED,
                privacyEpoch = j.privacy.privacyEpoch + 1L,
                consentVersion = null,
                consentHash = null,
                cleanup = null,
            ),
            cacheGeneration = j.cacheGeneration + 1L,
            academicRoute = CampusAcademicRoute.OFFLINE,
            routeGeneration = j.routeGeneration + 1L,
        )
        val wasLegacyBlocked = fatalBlock == CampusAuthorityCode.LEGACY_NAMESPACE_UNPROVEN
        if (wasLegacyBlocked) fatalBlock = null
        return@withLock try {
            if (!commitLocked { next }) {
                CampusAuthorityCommandResult(fatalBlock ?: CampusAuthorityCode.STALE_AUTHORITY)
            } else {
                revokeAllRuntimeLocked(CampusAuthorityCode.FLIGHT_STALE)
                CampusAuthorityCommandResult(CampusAuthorityCode.OK)
            }
        } finally {
            if (wasLegacyBlocked && fatalBlock == null) {
                fatalBlock = CampusAuthorityCode.LEGACY_NAMESPACE_UNPROVEN
            }
        }
    }

    /**
     * Explicit single-account sign-out as a recoverable WAL transaction:
     *  1. Durably persists `phase = BLOCKED` + `cleanup(kind = ACCOUNT_SIGN_OUT)`
     *     with `account = null` and bumped generations before touching the vault;
     *  2. Outside the mailbox (still under `recoveryGate`), deletes and verifies
     *     vault records, then commits `phase = ACTIVE, cleanup = null`.
     *
     * Failures in `vault.deleteAll()` never set `fatalBlock`: the persisted WAL
     * marker remains retryable via `recover()`, `signOutAccount()`, or restart
     * `open()`. Unlike [beginPrivacyWithdrawal], this method deletes credentials
     * and does NOT change `privacy` state. Never touches `OWNER_SWITCH` journals.
     */
    suspend fun signOutAccount(): CampusAuthorityCommandResult {
        recoveryGate.lock()
        try {
            val start: Pair<CampusAuthorityCode, Boolean> = mailbox.withLock {
                val j = journal ?: return@withLock Pair(
                    fatalBlock ?: CampusAuthorityCode.NOT_OPENED,
                    false,
                )
                if (!opened) return@withLock Pair(CampusAuthorityCode.NOT_OPENED, false)
                if (closing) return@withLock Pair(CampusAuthorityCode.AUTHORITY_CLOSING, false)
                if (fatalBlock != null) return@withLock Pair(fatalBlock!!, false)
                syncLeaseLocked()?.let { return@withLock Pair(it, false) }
                if (!leaseHeld) return@withLock Pair(CampusAuthorityCode.AUTHORITY_LEASE_LOST, false)

                // Retry an already persisted sign-out WAL marker.
                if (j.phase == CampusAuthorityPhase.BLOCKED &&
                    j.cleanup?.kind == CampusCleanupKind.ACCOUNT_SIGN_OUT
                ) {
                    return@withLock Pair(CampusAuthorityCode.OK, true)
                }
                if (j.pendingTransaction != null) {
                    return@withLock Pair(CampusAuthorityCode.PENDING_TRANSACTION, false)
                }
                if (j.phase != CampusAuthorityPhase.ACTIVE || j.cleanup != null) {
                    return@withLock Pair(CampusAuthorityCode.BLOCKED, false)
                }
                if (j.owner != CampusAuthorityOwner.KMP) {
                    return@withLock Pair(CampusAuthorityCode.NOT_OWNER, false)
                }
                if (j.privacy.state != CampusPrivacyState.GRANTED) {
                    return@withLock Pair(CampusAuthorityCode.PRIVACY_NOT_GRANTED, false)
                }
                // Idempotent when already signed out with no residual cleanup.
                if (j.account == null) {
                    return@withLock Pair(CampusAuthorityCode.OK, false)
                }

                val next = j.copy(
                    phase = CampusAuthorityPhase.BLOCKED,
                    account = null,
                    serviceGenerations = emptyList(),
                    requiresRelogin = true,
                    cacheGeneration = j.cacheGeneration + 1L,
                    academicRoute = CampusAcademicRoute.OFFLINE,
                    routeGeneration = j.routeGeneration + 1L,
                    cleanup = CampusCleanupJournal(
                        kind = CampusCleanupKind.ACCOUNT_SIGN_OUT,
                        id = ids.nextHex(16),
                        stepsDone = 0,
                        startedAtEpochMs = nowMs(),
                        lastErrorCode = null,
                        accountKey = j.account.accountKey,
                        nonRebuildablePolicyPending = false,
                    ),
                )
                if (!commitLocked { next }) {
                    return@withLock Pair(fatalBlock ?: CampusAuthorityCode.STALE_AUTHORITY, false)
                }
                revokeAllRuntimeLocked(CampusAuthorityCode.FLIGHT_STALE)
                Pair(CampusAuthorityCode.OK, true)
            }
            if (start.first != CampusAuthorityCode.OK || !start.second) {
                return CampusAuthorityCommandResult(start.first)
            }
            return CampusAuthorityCommandResult(runAccountSignOutCleanup())
        } finally {
            recoveryGate.unlock()
        }
    }

    /** Caller must hold [recoveryGate]. Runs outside the mailbox. */
    private suspend fun runAccountSignOutCleanup(): CampusAuthorityCode {
        mailbox.withLock { syncLeaseLocked() }?.let { return it }
        val cur = mailbox.withLock { journal } ?: return CampusAuthorityCode.NOT_OPENED
        if (cur.cleanup?.kind != CampusCleanupKind.ACCOUNT_SIGN_OUT ||
            cur.phase != CampusAuthorityPhase.BLOCKED
        ) {
            return CampusAuthorityCode.BLOCKED
        }
        val cleanup = try {
            vault.deleteAll()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            CampusVaultDeleteAllResult(verified = false, code = "SIGN_OUT_DELETE_ALL_EXCEPTION")
        }
        if (!cleanup.verified) {
            val persisted = mailbox.withLock {
                commitLocked { latest ->
                    val c = latest.cleanup
                    if (c == null || c.kind != CampusCleanupKind.ACCOUNT_SIGN_OUT) {
                        latest
                    } else {
                        latest.copy(
                            cleanup = c.copy(
                                lastErrorCode = cleanup.code ?: "VAULT_DELETE_ALL_UNVERIFIED",
                            ),
                        )
                    }
                }
            }
            if (!persisted) return fatalBlock ?: CampusAuthorityCode.STALE_AUTHORITY
            return CampusAuthorityCode.VAULT_FAILED
        }
        return mailbox.withLock {
            val latest = journal ?: return@withLock (fatalBlock ?: CampusAuthorityCode.NOT_OPENED)
            val c = latest.cleanup ?: return@withLock CampusAuthorityCode.OK
            if (c.kind != CampusCleanupKind.ACCOUNT_SIGN_OUT) return@withLock CampusAuthorityCode.OK
            val next = latest.copy(phase = CampusAuthorityPhase.ACTIVE, cleanup = null)
            if (!commitLocked { next }) {
                return@withLock (fatalBlock ?: CampusAuthorityCode.STALE_AUTHORITY)
            }
            revokeAllRuntimeLocked(CampusAuthorityCode.FLIGHT_STALE)
            CampusAuthorityCode.OK
        }
    }

    // ------------------------------------------------------------------
    // Journal + vault staged transactions
    // ------------------------------------------------------------------

    /**
     * Root refresh is a lifecycle CAS on `expectedAccountRevision`. The
     * pending journal record is durable before the vault write; old fences
     * and flights are revoked immediately. Recovery reads the vault: a new
     * record matching the pending digest finalizes revision+1, a missing
     * record rolls back with a fresh cache generation, and an ambiguous read
     * keeps the authority BLOCKED until it can be verified.
     */
    suspend fun applyRootRefresh(
        expectedAccountRevision: Long,
        newRootRecord: CampusVaultRecord,
    ): CampusAuthorityCommandResult {
        recoveryGate.lock()
        try {
            var targetRevision: Long? = null
            var pendingTxnId: String? = null
            val start = mailbox.withLock {
                val j = journal ?: return@withLock CampusAuthorityCommandResult(
                    fatalBlock ?: CampusAuthorityCode.NOT_OPENED,
                )
                if (fatalBlock != null) return@withLock CampusAuthorityCommandResult(fatalBlock!!)
                if (!opened) return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.NOT_OPENED)
                val base = operationalErrorLocked(j, needAccount = true)
                if (base != CampusAuthorityCode.OK) return@withLock CampusAuthorityCommandResult(base)
                val account = checkNotNull(j.account)
                if (account.accountRevision != expectedAccountRevision) {
                    return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.ACCOUNT_REVISION_CONFLICT)
                }
                val expectedKey = campusRootVaultKey(
                    owner = j.owner,
                    ownerGeneration = j.ownerGeneration,
                    accountKey = account.accountKey,
                    identityEpoch = account.identityEpoch,
                    rootServiceId = rootServiceId,
                )
                if (newRootRecord.key != expectedKey || newRootRecord.secret.isBlank()) {
                    return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.INVALID_ARGUMENT)
                }
                val target = expectedAccountRevision + 1L
                val pending = CampusPendingTransaction(
                    kind = CampusPendingTransactionKind.ROOT_REFRESH,
                    id = ids.nextHex(16),
                    startedAtEpochMs = nowMs(),
                    owner = j.owner,
                    ownerGeneration = j.ownerGeneration,
                    expectedAccountKey = account.accountKey,
                    expectedIdentityEpoch = account.identityEpoch,
                    expectedAccountRevision = expectedAccountRevision,
                    targetAccountKey = account.accountKey,
                    targetIdentityEpoch = account.identityEpoch,
                    targetAccountRevision = target,
                    rootRecordKey = expectedKey,
                    rootRecordDigest = newRootRecord.payloadDigest(),
                )
                if (!commitLocked { current -> current.copy(pendingTransaction = pending) }) {
                    return@withLock CampusAuthorityCommandResult(fatalBlock ?: CampusAuthorityCode.STALE_AUTHORITY)
                }
                revokeAllRuntimeLocked(CampusAuthorityCode.FLIGHT_STALE)
                targetRevision = target
                pendingTxnId = pending.id
                CampusAuthorityCommandResult(CampusAuthorityCode.OK)
            }
            if (start.code != CampusAuthorityCode.OK) return start
            mailbox.withLock { syncLeaseLocked() }?.let { return CampusAuthorityCommandResult(it) }
            val writeResult = try {
                vault.put(newRootRecord)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                CampusVaultWriteResult.Failed("VAULT_WRITE_EXCEPTION")
            }
            if (writeResult !is CampusVaultWriteResult.Stored) {
                // Never let a visible-but-unconfirmed record participate in
                // recovery/finalize. Keep the intent blocked for an explicit
                // later durability confirmation (or safe rollback).
                return CampusAuthorityCommandResult(
                    handleUnconfirmedVaultWrite(checkNotNull(pendingTxnId)),
                )
            }
            // Still under the same exclusive gate: a concurrent recover/open
            // must wait rather than misread a live writer as a crashed one.
            val recoveryCode = recoverInternalLocked()
            val snap = snapshot()
            val committed = snap.pendingTransactionKind == null &&
                snap.accountRevision == targetRevision
            return when {
                committed && recoveryCode == CampusAuthorityCode.OK -> {
                    CampusAuthorityCommandResult(CampusAuthorityCode.OK)
                }
                recoveryCode != CampusAuthorityCode.OK -> CampusAuthorityCommandResult(recoveryCode)
                else -> CampusAuthorityCommandResult(CampusAuthorityCode.VAULT_VERIFY_FAILED)
            }
        } finally {
            recoveryGate.unlock()
        }
    }

    /**
     * Installs the active account in a staged transaction: journal intent,
     * new-binding vault write, verification, journal finalize. A crash before
     * verification rolls back to the previous account (or remains blocked if
     * the vault read is ambiguous). Old records are not imported or rewritten;
     * the new identityEpoch/account binding makes them unaddressable.
     */
    suspend fun installAccount(
        accountKey: String,
        identityEpoch: String,
        rootRecord: CampusVaultRecord,
    ): CampusAuthorityCommandResult {
        recoveryGate.lock()
        try {
            var pendingTxnId: String? = null
            val start = mailbox.withLock {
                val j = journal ?: return@withLock CampusAuthorityCommandResult(
                    fatalBlock ?: CampusAuthorityCode.NOT_OPENED,
                )
                if (fatalBlock != null) return@withLock CampusAuthorityCommandResult(fatalBlock!!)
                if (!opened) return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.NOT_OPENED)
                val base = operationalErrorLocked(j, needAccount = false)
                if (base != CampusAuthorityCode.OK) return@withLock CampusAuthorityCommandResult(base)
                if (accountKey.isBlank() || identityEpoch.isBlank()) {
                    return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.INVALID_ARGUMENT)
                }
                val previous = j.account
                if (identityEpoch in j.usedIdentityEpochs) {
                    return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.IDENTITY_EPOCH_REUSED)
                }
                val expectedKey = campusRootVaultKey(
                    owner = j.owner,
                    ownerGeneration = j.ownerGeneration,
                    accountKey = accountKey,
                    identityEpoch = identityEpoch,
                    rootServiceId = rootServiceId,
                )
                if (rootRecord.key != expectedKey || rootRecord.secret.isBlank()) {
                    return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.INVALID_ARGUMENT)
                }
                // Reserve the target epoch in the same CAS that records the
                // intent; even a later rollback never releases that epoch.
                val reservedEpochs = j.usedIdentityEpochs +
                    (previous?.identityEpoch?.takeIf { it !in j.usedIdentityEpochs }?.let { listOf(it) } ?: emptyList()) +
                    listOf(identityEpoch)
                val pending = CampusPendingTransaction(
                    kind = CampusPendingTransactionKind.ACCOUNT_INSTALL,
                    id = ids.nextHex(16),
                    startedAtEpochMs = nowMs(),
                    owner = j.owner,
                    ownerGeneration = j.ownerGeneration,
                    expectedAccountKey = previous?.accountKey,
                    expectedIdentityEpoch = previous?.identityEpoch,
                    expectedAccountRevision = previous?.accountRevision,
                    targetAccountKey = accountKey,
                    targetIdentityEpoch = identityEpoch,
                    targetAccountRevision = 1L,
                    rootRecordKey = expectedKey,
                    rootRecordDigest = rootRecord.payloadDigest(),
                )
                if (!commitLocked { current ->
                        current.copy(
                            pendingTransaction = pending,
                            usedIdentityEpochs = reservedEpochs.distinct(),
                        )
                    }
                ) {
                    return@withLock CampusAuthorityCommandResult(fatalBlock ?: CampusAuthorityCode.STALE_AUTHORITY)
                }
                revokeAllRuntimeLocked(CampusAuthorityCode.FLIGHT_STALE)
                pendingTxnId = pending.id
                CampusAuthorityCommandResult(CampusAuthorityCode.OK)
            }
            if (start.code != CampusAuthorityCode.OK) return start
            mailbox.withLock { syncLeaseLocked() }?.let { return CampusAuthorityCommandResult(it) }
            val writeResult = try {
                vault.put(rootRecord)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                CampusVaultWriteResult.Failed("VAULT_WRITE_EXCEPTION")
            }
            if (writeResult !is CampusVaultWriteResult.Stored) {
                return CampusAuthorityCommandResult(
                    handleUnconfirmedVaultWrite(checkNotNull(pendingTxnId)),
                )
            }
            // Same exclusive gate covers the vault.put and the cleanup /
            // verification / finalize path.
            val recoveryCode = recoverInternalLocked()
            val snap = snapshot()
            val committed = snap.pendingTransactionKind == null &&
                snap.accountKey == accountKey &&
                snap.identityEpoch == identityEpoch &&
                snap.accountRevision == 1L
            return when {
                committed && recoveryCode == CampusAuthorityCode.OK -> {
                    CampusAuthorityCommandResult(CampusAuthorityCode.OK)
                }
                recoveryCode != CampusAuthorityCode.OK -> CampusAuthorityCommandResult(recoveryCode)
                else -> CampusAuthorityCommandResult(CampusAuthorityCode.VAULT_VERIFY_FAILED)
            }
        } finally {
            recoveryGate.unlock()
        }
    }

    private suspend fun resolvePendingTransaction(): CampusAuthorityCode {
        mailbox.withLock { syncLeaseLocked() }?.let { return it }
        val j = mailbox.withLock { journal } ?: return CampusAuthorityCode.NOT_OPENED
        val txn = j.pendingTransaction ?: return CampusAuthorityCode.OK
        val key = txn.rootRecordKey
        val digest = txn.rootRecordDigest
        if (key == null || digest.isNullOrBlank()) {
            return blockPending(txn.id, "PENDING_TRANSACTION_MALFORMED", CampusAuthorityCode.INVALID_STATE)
        }
        val read = try {
            vault.get(key)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            CampusVaultReadResult.Failed("VAULT_READ_EXCEPTION")
        }
        return when (read) {
            is CampusVaultReadResult.Found -> {
                val record = read.record
                if (record.key == key &&
                    record.key.id.kind == CampusVaultRecordKind.ROOT_COOKIE &&
                    record.payloadDigest() == digest
                ) {
                    // A visible file is not yet a committed credential. Every
                    // normal and restart-recovery finalize/cleanup must cross
                    // this fresh durable barrier first.
                    val durability = try {
                        vault.confirmDurable(key, digest)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (_: Exception) {
                        CampusVaultDurabilityResult.Failed("VAULT_CONFIRM_DURABLE_EXCEPTION")
                    }
                    when (durability) {
                        CampusVaultDurabilityResult.Confirmed -> {
                            if (txn.kind == CampusPendingTransactionKind.ACCOUNT_INSTALL) {
                                val pendingStillActive = mailbox.withLock {
                                    journal?.pendingTransaction?.id == txn.id
                                }
                                if (!pendingStillActive) {
                                    CampusAuthorityCode.STALE_AUTHORITY
                                } else {
                                    completeAccountInstallCleanup(txn, key, digest)
                                }
                            } else {
                                finalizePending(txn.id)
                            }
                        }
                        CampusVaultDurabilityResult.Missing -> resolveMissingPending(txn, j)
                        is CampusVaultDurabilityResult.Failed -> blockPending(
                            txn.id,
                            durability.code,
                            CampusAuthorityCode.VAULT_FAILED,
                        )
                    }
                } else {
                    blockPending(txn.id, "VAULT_VERIFY_FAILED", CampusAuthorityCode.VAULT_VERIFY_FAILED)
                }
            }
            CampusVaultReadResult.Missing -> resolveMissingPending(txn, j)
            is CampusVaultReadResult.Failed -> blockPending(
                txn.id,
                "VAULT_READ_FAILED",
                CampusAuthorityCode.VAULT_VERIFY_FAILED,
            )
        }
    }

    private suspend fun resolveMissingPending(
        txn: CampusPendingTransaction,
        j: CampusAuthorityJournal,
    ): CampusAuthorityCode {
        if (txn.kind == CampusPendingTransactionKind.ROOT_REFRESH) {
            // Root refresh overwrites the old root key in place. A missing
            // record no longer proves the old root is intact, so rolling back
            // to the old revision would be a half-state. Keep it pending.
            return blockPending(
                txn.id,
                "ROOT_REFRESH_RECOVERY_AMBIGUOUS",
                CampusAuthorityCode.VAULT_VERIFY_FAILED,
            )
        }
        val writeWasNeverConfirmed =
            txn.lastErrorCode == CAMPUS_VAULT_WRITE_UNCONFIRMED
        if ((j.phase == CampusAuthorityPhase.BLOCKED || txn.lastErrorCode != null) &&
            !writeWasNeverConfirmed
        ) {
            // Cleanup may already have removed part of the old account. Do not
            // silently revive it; keep blocked until an explicit resolution is
            // possible.
            return blockPending(
                txn.id,
                "ACCOUNT_INSTALL_RECOVERY_AMBIGUOUS",
                CampusAuthorityCode.VAULT_VERIFY_FAILED,
            )
        }
        return rollbackPending(txn.id)
    }

    /**
     * Called after vault.put returned Failed while this gate holder still
     * owns the transaction. Do not invoke pending resolution: the visible
     * record may lack a durable directory entry. Persist a blocked pending
     * marker instead. If a priority withdrawal superseded the transaction in
     * the meantime, run that cleanup before returning failure.
     */
    private suspend fun handleUnconfirmedVaultWrite(txnId: String): CampusAuthorityCode {
        val blocked = blockPending(
            txnId,
            CAMPUS_VAULT_WRITE_UNCONFIRMED,
            CampusAuthorityCode.VAULT_FAILED,
        )
        if (blocked != CampusAuthorityCode.STALE_AUTHORITY) return blocked
        val recoveryCode = recoverInternalLocked()
        return if (recoveryCode == CampusAuthorityCode.OK) {
            CampusAuthorityCode.VAULT_FAILED
        } else {
            recoveryCode
        }
    }

    /**
     * A new root has been verified in the vault. Before publishing the new
     * account, remove every record except that new root (old root, service
     * cookies, tokens, saved logins) and require the vault's verified
     * enumeration/durability result plus an explicit absence check for the
     * previous account's root. Failure keeps the pending intent BLOCKED for
     * recovery; nothing is published half-switched.
     */
    private suspend fun completeAccountInstallCleanup(
        txn: CampusPendingTransaction,
        key: CampusVaultKey,
        digest: String,
    ): CampusAuthorityCode {
        mailbox.withLock { syncLeaseLocked() }?.let { return it }
        val stillPending = mailbox.withLock { journal?.pendingTransaction?.id == txn.id }
        if (!stillPending) return CampusAuthorityCode.STALE_AUTHORITY
        val cleanup = try {
            vault.deleteAllExcept(setOf(key))
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            CampusVaultDeleteAllResult(
                verified = false,
                code = "ACCOUNT_VAULT_CLEANUP_EXCEPTION",
            )
        }
        if (!cleanup.verified) {
            return blockPending(
                txn.id,
                cleanup.code ?: "ACCOUNT_VAULT_CLEANUP_UNVERIFIED",
                CampusAuthorityCode.VAULT_FAILED,
            )
        }
        val newRoot = try {
            vault.get(key)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            CampusVaultReadResult.Failed("VAULT_READ_EXCEPTION")
        }
        val newRootValid = newRoot is CampusVaultReadResult.Found &&
            newRoot.record.key == key &&
            newRoot.record.payloadDigest() == digest
        if (!newRootValid) {
            return blockPending(txn.id, "NEW_ROOT_VERIFY_FAILED", CampusAuthorityCode.VAULT_VERIFY_FAILED)
        }
        val oldEpoch = txn.expectedIdentityEpoch
        val oldAccountKey = txn.expectedAccountKey
        if (oldEpoch != null && oldAccountKey != null) {
            val oldRootKey = campusRootVaultKey(
                txn.owner,
                txn.ownerGeneration,
                oldAccountKey,
                oldEpoch,
                rootServiceId,
            )
            val oldRoot = try {
                vault.get(oldRootKey)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                CampusVaultReadResult.Failed("VAULT_READ_EXCEPTION")
            }
            if (oldRoot !is CampusVaultReadResult.Missing) {
                return blockPending(
                    txn.id,
                    "OLD_ACCOUNT_CREDENTIALS_REMAIN",
                    CampusAuthorityCode.VAULT_VERIFY_FAILED,
                )
            }
        }
        return finalizePending(txn.id)
    }

    private suspend fun finalizePending(txnId: String): CampusAuthorityCode = mailbox.withLock {
        val j = journal ?: return@withLock CampusAuthorityCode.NOT_OPENED
        if (fatalBlock != null) return@withLock fatalBlock!!
        if (!opened) return@withLock CampusAuthorityCode.NOT_OPENED
        val txn = j.pendingTransaction ?: return@withLock CampusAuthorityCode.OK
        if (txn.id != txnId) return@withLock CampusAuthorityCode.STALE_AUTHORITY
        val next = when (txn.kind) {
            CampusPendingTransactionKind.ROOT_REFRESH -> {
                val account = j.account ?: return@withLock CampusAuthorityCode.INVALID_STATE
                if (account.accountKey != txn.targetAccountKey ||
                    account.identityEpoch != txn.targetIdentityEpoch ||
                    txn.expectedAccountRevision == null ||
                    account.accountRevision != txn.expectedAccountRevision
                ) {
                    return@withLock CampusAuthorityCode.ACCOUNT_REVISION_CONFLICT
                }
                j.copy(
                    phase = CampusAuthorityPhase.ACTIVE,
                    account = account.copy(accountRevision = txn.targetAccountRevision),
                    pendingTransaction = null,
                )
            }
            CampusPendingTransactionKind.ACCOUNT_INSTALL -> j.copy(
                phase = CampusAuthorityPhase.ACTIVE,
                account = CampusAccountState(
                    accountKey = txn.targetAccountKey,
                    identityEpoch = txn.targetIdentityEpoch,
                    accountRevision = txn.targetAccountRevision,
                ),
                serviceGenerations = emptyList(),
                cacheGeneration = j.cacheGeneration + 1,
                requiresRelogin = false,
                pendingTransaction = null,
            )
        }
        if (!commitLocked { next }) {
            return@withLock fatalBlock ?: CampusAuthorityCode.STALE_AUTHORITY
        }
        CampusAuthorityCode.OK
    }

    private suspend fun rollbackPending(txnId: String): CampusAuthorityCode = mailbox.withLock {
        val j = journal ?: return@withLock CampusAuthorityCode.NOT_OPENED
        if (fatalBlock != null) return@withLock fatalBlock!!
        if (!opened) return@withLock CampusAuthorityCode.NOT_OPENED
        val txn = j.pendingTransaction ?: return@withLock CampusAuthorityCode.OK
        if (txn.id != txnId) return@withLock CampusAuthorityCode.STALE_AUTHORITY
        val next = j.copy(
            phase = if (j.phase == CampusAuthorityPhase.BLOCKED) {
                CampusAuthorityPhase.ACTIVE
            } else {
                j.phase
            },
            cacheGeneration = j.cacheGeneration + 1,
            pendingTransaction = null,
        )
        if (!commitLocked { next }) {
            return@withLock fatalBlock ?: CampusAuthorityCode.STALE_AUTHORITY
        }
        CampusAuthorityCode.OK
    }

    private suspend fun blockPending(
        txnId: String,
        error: String,
        code: CampusAuthorityCode,
    ): CampusAuthorityCode = mailbox.withLock {
        val j = journal ?: return@withLock CampusAuthorityCode.NOT_OPENED
        if (fatalBlock != null) return@withLock fatalBlock!!
        val txn = j.pendingTransaction
        if (txn == null || txn.id != txnId) return@withLock CampusAuthorityCode.STALE_AUTHORITY
        val next = j.copy(
            phase = CampusAuthorityPhase.BLOCKED,
            pendingTransaction = txn.copy(lastErrorCode = error),
        )
        if (!commitLocked { next }) {
            return@withLock fatalBlock ?: CampusAuthorityCode.STALE_AUTHORITY
        }
        revokeAllRuntimeLocked(CampusAuthorityCode.FLIGHT_STALE)
        code
    }

    // ------------------------------------------------------------------
    // Owner-switch cleanup step machine
    // ------------------------------------------------------------------

    private suspend fun runOwnerSwitch(): CampusAuthorityCode {
        val initial = mailbox.withLock { journal } ?: return CampusAuthorityCode.NOT_OPENED
        val cleanupId = initial.cleanup?.id ?: return CampusAuthorityCode.INVALID_STATE
        val oldOwner = initial.owner
        val targetOwner = initial.targetOwner ?: return CampusAuthorityCode.INVALID_STATE
        val targetGeneration = initial.ownerGeneration
        for (step in CampusOwnerSwitchStep.values()) {
            val state = mailbox.withLock { journal } ?: return CampusAuthorityCode.NOT_OPENED
            val leaseError = mailbox.withLock { syncLeaseLocked() }
            if (leaseError != null) return leaseError
            if (state.cleanup?.kind != CampusCleanupKind.OWNER_SWITCH || state.cleanup.id != cleanupId) {
                return CampusAuthorityCode.OK
            }
            if ((state.cleanup.stepsDone and step.bit) != 0) continue
            val outcome = try {
                when (step) {
                    CampusOwnerSwitchStep.CLEAR_PLATFORM_WEB_STATE -> switchPort.clearPlatformWebState()
                    CampusOwnerSwitchStep.DELETE_OLD_OWNER_NAMESPACE -> switchPort.deleteOwnerNamespace(oldOwner)
                    CampusOwnerSwitchStep.INITIALIZE_TARGET_NAMESPACE ->
                        switchPort.initializeOwnerNamespace(targetOwner, targetGeneration)
                    CampusOwnerSwitchStep.VERIFY_FINAL_STATE ->
                        switchPort.verifyFinalState(targetOwner, targetGeneration)
                }
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                CampusCleanupOutcome.Failed("CLEANUP_EXCEPTION")
            }
            if (outcome !is CampusCleanupOutcome.Verified) {
                val (code, error) = cleanupFailureCodes(outcome)
                markOwnerSwitchFailed(cleanupId, error)
                return code
            }
            val persisted = mailbox.withLock {
                val cur = journal ?: return@withLock false
                if (cur.cleanup?.kind != CampusCleanupKind.OWNER_SWITCH || cur.cleanup.id != cleanupId) {
                    return@withLock true
                }
                commitLocked { latest ->
                    val cleanup = latest.cleanup
                    if (cleanup == null) {
                        latest
                    } else {
                        latest.copy(
                            cleanup = cleanup.copy(
                                stepsDone = cleanup.stepsDone or step.bit,
                                lastErrorCode = null,
                            ),
                        )
                    }
                }
            }
            if (!persisted) return fatalBlock ?: CampusAuthorityCode.STALE_AUTHORITY
        }
        return mailbox.withLock {
            val cur = journal ?: return@withLock CampusAuthorityCode.NOT_OPENED
            if (fatalBlock != null) return@withLock fatalBlock!!
            if (cur.cleanup?.kind != CampusCleanupKind.OWNER_SWITCH || cur.cleanup.id != cleanupId) {
                return@withLock CampusAuthorityCode.OK
            }
            if (cur.cleanup.stepsDone and CAMPUS_OWNER_SWITCH_ALL_STEPS != CAMPUS_OWNER_SWITCH_ALL_STEPS) {
                return@withLock CampusAuthorityCode.BLOCKED
            }
            val target = cur.targetOwner ?: return@withLock CampusAuthorityCode.INVALID_STATE
            val next = cur.copy(
                phase = CampusAuthorityPhase.ACTIVE,
                owner = target,
                targetOwner = null,
                switchId = null,
                cleanup = null,
                requiresRelogin = true,
            )
            if (!commitLocked { next }) {
                return@withLock fatalBlock ?: CampusAuthorityCode.STALE_AUTHORITY
            }
            CampusAuthorityCode.OK
        }
    }

    private suspend fun markOwnerSwitchFailed(cleanupId: String, error: String) {
        mailbox.withLock {
            val cur = journal ?: return@withLock
            if (cur.cleanup?.id != cleanupId) return@withLock
            commitLocked { latest ->
                latest.copy(
                    phase = CampusAuthorityPhase.BLOCKED,
                    cleanup = latest.cleanup?.copy(lastErrorCode = error),
                )
            }
        }
    }

    private fun cleanupFailureCodes(outcome: CampusCleanupOutcome): Pair<CampusAuthorityCode, String> {
        return when (outcome) {
            is CampusCleanupOutcome.Unverified -> CampusAuthorityCode.CLEANUP_UNVERIFIED to outcome.code
            is CampusCleanupOutcome.Failed -> CampusAuthorityCode.CLEANUP_FAILED to outcome.code
            CampusCleanupOutcome.Verified -> CampusAuthorityCode.OK to ""
        }
    }

    // ------------------------------------------------------------------
    // Fence, guard, engine, and lease operations
    // ------------------------------------------------------------------

    suspend fun captureFence(
        serviceId: String,
        scopeKey: String = "/",
        engineBindingId: String? = null,
        leaseId: String? = null,
    ): CampusFenceCaptureResult = mailbox.withLock {
        captureFenceLocked(serviceId, scopeKey, engineBindingId, leaseId)
    }

    private fun captureFenceLocked(
        serviceId: String,
        scopeKey: String,
        engineBindingId: String?,
        leaseId: String?,
    ): CampusFenceCaptureResult {
        val j = journal ?: return CampusFenceCaptureResult(
            fatalBlock ?: CampusAuthorityCode.NOT_OPENED,
        )
        val base = operationalErrorLocked(j, needAccount = true)
        if (base != CampusAuthorityCode.OK) return CampusFenceCaptureResult(base)
        if (!validServiceScope(serviceId, scopeKey)) {
            return CampusFenceCaptureResult(CampusAuthorityCode.INVALID_ARGUMENT)
        }
        if (engineBindingId != null) {
            val engineCode = engineErrorLocked(engineBindingId)
            if (engineCode != CampusAuthorityCode.OK) return CampusFenceCaptureResult(engineCode)
        }
        val guard = buildGuardLocked(j, serviceId, scopeKey)
        if (leaseId != null) {
            val lease = leases[leaseId] ?: return CampusFenceCaptureResult(CampusAuthorityCode.LEASE_NOT_FOUND)
            if (leaseExpiredLocked(lease)) {
                leases.remove(leaseId)
                return CampusFenceCaptureResult(CampusAuthorityCode.LEASE_EXPIRED)
            }
            if (lease.guard != guard ||
                (engineBindingId != null && lease.engineBindingId != engineBindingId)
            ) {
                return CampusFenceCaptureResult(CampusAuthorityCode.STALE_FENCE)
            }
        }
        issuedScopes.add(serviceId to scopeKey)
        return CampusFenceCaptureResult(
            CampusAuthorityCode.OK,
            CampusOperationFence(guard, engineBindingId, leaseId),
        )
    }

    suspend fun isGuardCurrent(guard: CampusScopeGuard): Boolean = mailbox.withLock {
        val j = journal ?: return@withLock false
        guardCurrentLocked(guard, j)
    }

    suspend fun isFenceCurrent(fence: CampusOperationFence): Boolean = mailbox.withLock {
        val j = journal ?: return@withLock false
        fenceValidityLocked(fence, j) == CampusAuthorityCode.OK
    }

    suspend fun registerEngine(engineBindingId: String): CampusAuthorityCommandResult = mailbox.withLock {
        if (fatalBlock != null) return@withLock CampusAuthorityCommandResult(fatalBlock!!)
        if (!opened) return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.NOT_OPENED)
        syncLeaseLocked()?.let { return@withLock CampusAuthorityCommandResult(it) }
        if (closing) return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.AUTHORITY_CLOSING)
        if (engineBindingId.isBlank() || engineBindingId.length > 256) {
            return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.INVALID_ARGUMENT)
        }
        if (engineBindingId in activeEngines) {
            return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.ENGINE_ALREADY_BOUND)
        }
        if (engineBindingId in retiredEngines) {
            return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.ENGINE_DETACHED)
        }
        activeEngines.add(engineBindingId)
        CampusAuthorityCommandResult(CampusAuthorityCode.OK)
    }

    suspend fun detachEngine(engineBindingId: String): CampusEngineDetachResult = mailbox.withLock {
        if (fatalBlock != null) return@withLock CampusEngineDetachResult(fatalBlock!!)
        if (!opened) return@withLock CampusEngineDetachResult(CampusAuthorityCode.NOT_OPENED)
        syncLeaseLocked()?.let { return@withLock CampusEngineDetachResult(it) }
        if (closing) return@withLock CampusEngineDetachResult(CampusAuthorityCode.AUTHORITY_CLOSING)
        if (engineBindingId !in activeEngines) {
            val code = if (engineBindingId in retiredEngines) {
                CampusAuthorityCode.ENGINE_DETACHED
            } else {
                CampusAuthorityCode.ENGINE_NOT_BOUND
            }
            return@withLock CampusEngineDetachResult(code)
        }
        activeEngines.remove(engineBindingId)
        retiredEngines.add(engineBindingId)
        var removedWaiters = 0
        var cancelledFlights = 0
        val emptyFlights = mutableListOf<String>()
        for ((flightId, flight) in flights) {
            val iterator = flight.waiters.entries.iterator()
            while (iterator.hasNext()) {
                if (iterator.next().value.fence.engineBindingId == engineBindingId) {
                    iterator.remove()
                    removedWaiters += 1
                }
            }
            if (flight.waiters.isEmpty()) {
                emptyFlights.add(flightId)
                cancelledFlights += 1
            }
        }
        for (flightId in emptyFlights) {
            flights.remove(flightId)
            closedFlights[flightId] = CampusAuthorityCode.FLIGHT_CANCELLED
        }
        val revokedLeases = leases.keys.filter { leases[it]?.engineBindingId == engineBindingId }
        for (leaseId in revokedLeases) leases.remove(leaseId)
        CampusEngineDetachResult(
            code = CampusAuthorityCode.OK,
            removedWaiters = removedWaiters,
            cancelledFlights = cancelledFlights,
            revokedLeases = revokedLeases.size,
        )
    }

    suspend fun createLease(
        serviceId: String,
        scopeKey: String = "/",
        engineBindingId: String? = null,
        ttlMs: Long? = null,
    ): CampusLeaseResult = mailbox.withLock {
        if (ttlMs != null && ttlMs <= 0L) {
            return@withLock CampusLeaseResult(CampusAuthorityCode.INVALID_ARGUMENT)
        }
        val base = captureFenceLocked(serviceId, scopeKey, engineBindingId, leaseId = null)
        if (base.code != CampusAuthorityCode.OK || base.fence == null) {
            return@withLock CampusLeaseResult(base.code)
        }
        val leaseId = ids.nextHex(16)
        val guard = base.fence.guard
        leases[leaseId] = LeaseRecord(
            leaseId = leaseId,
            guard = guard,
            engineBindingId = engineBindingId,
            expiresAtEpochMs = ttlMs?.let { nowMs() + it },
        )
        CampusLeaseResult(
            CampusAuthorityCode.OK,
            CampusLeaseHandle(leaseId, base.fence.copy(leaseId = leaseId)),
        )
    }

    suspend fun revokeLease(leaseId: String): CampusAuthorityCommandResult = mailbox.withLock {
        if (!opened) return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.NOT_OPENED)
        syncLeaseLocked()?.let { return@withLock CampusAuthorityCommandResult(it) }
        if (closing) return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.AUTHORITY_CLOSING)
        if (leases.remove(leaseId) != null) {
            CampusAuthorityCommandResult(CampusAuthorityCode.OK)
        } else {
            CampusAuthorityCommandResult(CampusAuthorityCode.LEASE_NOT_FOUND)
        }
    }

    suspend fun isLeaseActive(leaseId: String): Boolean = mailbox.withLock {
        if (!opened) return@withLock false
        if (syncLeaseLocked() != null) return@withLock false
        if (closing) return@withLock false
        val lease = leases[leaseId] ?: return@withLock false
        if (leaseExpiredLocked(lease)) {
            leases.remove(leaseId)
            return@withLock false
        }
        val j = journal ?: return@withLock false
        fenceValidityLocked(
            CampusOperationFence(lease.guard, lease.engineBindingId, leaseId),
            j,
        ) == CampusAuthorityCode.OK
    }

    // ------------------------------------------------------------------
    // Shared read flights and waiter cancellation
    // ------------------------------------------------------------------

    suspend fun beginOrJoinFlight(
        fence: CampusOperationFence,
        operationId: String,
        normalizedParameters: String,
    ): CampusFlightAdmission = mailbox.withLock {
        if (fatalBlock != null) return@withLock CampusFlightAdmission(fatalBlock!!)
        if (!opened) return@withLock CampusFlightAdmission(CampusAuthorityCode.NOT_OPENED)
        syncLeaseLocked()?.let { return@withLock CampusFlightAdmission(it) }
        if (closing) return@withLock CampusFlightAdmission(CampusAuthorityCode.AUTHORITY_CLOSING)
        val j = journal ?: return@withLock CampusFlightAdmission(CampusAuthorityCode.NOT_OPENED)
        if (operationId.isBlank() || operationId.length > 128 || normalizedParameters.length > 4096) {
            return@withLock CampusFlightAdmission(CampusAuthorityCode.INVALID_ARGUMENT)
        }
        if (fence.engineBindingId == null) {
            return@withLock CampusFlightAdmission(CampusAuthorityCode.ENGINE_REQUIRED)
        }
        val validity = fenceValidityLocked(fence, j)
        if (validity != CampusAuthorityCode.OK) {
            return@withLock CampusFlightAdmission(validity)
        }
        val key = CampusFlightKey(fence.guard, operationId, normalizedParameters)
        val waiterId = ids.nextHex(16)
        val existing = flights.values.firstOrNull { it.key == key }
        if (existing != null) {
            existing.waiters[waiterId] = FlightWaiter(waiterId, fence)
            CampusFlightAdmission(
                code = CampusAuthorityCode.OK,
                ticket = CampusFlightTicket(existing.flightId, waiterId, fence, key),
                joinedExisting = true,
                completionToken = null,
            )
        } else {
            val flightId = ids.nextHex(16)
            val completionToken = ids.nextHex(24)
            val record = FlightRecord(
                flightId = flightId,
                key = key,
                completionToken = completionToken,
                waiters = mutableMapOf(waiterId to FlightWaiter(waiterId, fence)),
            )
            flights[flightId] = record
            CampusFlightAdmission(
                code = CampusAuthorityCode.OK,
                ticket = CampusFlightTicket(flightId, waiterId, fence, key),
                joinedExisting = false,
                completionToken = CampusFlightCompletionToken(flightId, completionToken),
            )
        }
    }

    suspend fun cancelWaiter(ticket: CampusFlightTicket): CampusFlightCancelResult = mailbox.withLock {
        if (!opened) return@withLock CampusFlightCancelResult(CampusAuthorityCode.NOT_OPENED)
        syncLeaseLocked()?.let { return@withLock CampusFlightCancelResult(it) }
        if (closing) return@withLock CampusFlightCancelResult(CampusAuthorityCode.AUTHORITY_CLOSING)
        val record = flights[ticket.flightId]
            ?: return@withLock CampusFlightCancelResult(
                closedFlights[ticket.flightId] ?: CampusAuthorityCode.FLIGHT_NOT_FOUND,
            )
        if (record.key != ticket.key) {
            return@withLock CampusFlightCancelResult(CampusAuthorityCode.FLIGHT_STALE)
        }
        if (record.waiters.remove(ticket.waiterId) == null) {
            return@withLock CampusFlightCancelResult(CampusAuthorityCode.WAITER_NOT_FOUND)
        }
        if (record.waiters.isEmpty()) {
            flights.remove(ticket.flightId)
            closedFlights[ticket.flightId] = CampusAuthorityCode.FLIGHT_CANCELLED
            return@withLock CampusFlightCancelResult(CampusAuthorityCode.OK, flightCancelled = true)
        }
        CampusFlightCancelResult(CampusAuthorityCode.OK, flightCancelled = false)
    }

    /**
     * Completes a physical flight using the non-transferable completion token
     * issued only to the creator. Waiter cancellation of the creator does not
     * revoke this token while other waiters keep the flight alive; last-waiter
     * cancellation removes the flight and rejects the token.
     *
     * The optional [publication] is written through the authority-owned
     * scoped store in the same mailbox critical section that checks live
     * waiters and completes the flight. It is the business result-publication
     * path; guard/fence-only writes are explicitly host maintenance only.
     */
    suspend fun completeFlight(
        token: CampusFlightCompletionToken,
        publication: CampusFlightCachePublication? = null,
    ): CampusFlightCompletion = mailbox.withLock {
        if (!opened) return@withLock CampusFlightCompletion(CampusAuthorityCode.NOT_OPENED)
        if (fatalBlock != null) return@withLock CampusFlightCompletion(fatalBlock!!)
        syncLeaseLocked()?.let { return@withLock CampusFlightCompletion(it) }
        if (closing) return@withLock CampusFlightCompletion(CampusAuthorityCode.AUTHORITY_CLOSING)
        val j = journal ?: return@withLock CampusFlightCompletion(CampusAuthorityCode.NOT_OPENED)
        val record = flights[token.flightId]
            ?: return@withLock CampusFlightCompletion(
                closedFlights[token.flightId] ?: CampusAuthorityCode.FLIGHT_NOT_FOUND,
            )
        if (record.completionToken != token.token) {
            return@withLock CampusFlightCompletion(CampusAuthorityCode.FLIGHT_STALE)
        }
        if (!guardCurrentLocked(record.key.guard, j)) {
            cancelFlightLocked(token.flightId, CampusAuthorityCode.FLIGHT_STALE)
            return@withLock CampusFlightCompletion(CampusAuthorityCode.FLIGHT_STALE)
        }
        val liveWaiters = record.waiters.values
            .filter { fenceValidityLocked(it.fence, j) == CampusAuthorityCode.OK }
        if (liveWaiters.isEmpty()) {
            cancelFlightLocked(token.flightId, CampusAuthorityCode.FLIGHT_STALE)
            return@withLock CampusFlightCompletion(CampusAuthorityCode.FLIGHT_STALE)
        }
        var cacheWritten = false
        if (publication != null) {
            if (publication.key.isBlank() ||
                publication.key.length > 512 ||
                publication.value.length > 1_048_576
            ) {
                return@withLock CampusFlightCompletion(CampusAuthorityCode.INVALID_ARGUMENT)
            }
            // The cache write, live-waiter check, and flight removal are one
            // linearized commit under the same authority mailbox lock.
            val stored = try {
                scopedPort.write(
                    campusScopedStorageKey(record.key.guard, publication.key, namespaceTag),
                    publication.value,
                )
            } catch (_: Exception) {
                false
            }
            if (!stored) {
                return@withLock CampusFlightCompletion(CampusAuthorityCode.SCOPED_STORE_FAILED)
            }
            cacheWritten = true
        }
        flights.remove(token.flightId)
        CampusFlightCompletion(
            code = CampusAuthorityCode.OK,
            deliveredWaiterIds = liveWaiters.map { it.waiterId },
            cacheWritten = cacheWritten,
        )
    }

    // ------------------------------------------------------------------
    // Service invalidation, route/cache generations, scoped store
    // ------------------------------------------------------------------

    suspend fun invalidateService(
        serviceId: String,
        scopeKey: String = "/",
    ): CampusAuthorityCommandResult = mailbox.withLock {
        val j = journal ?: return@withLock CampusAuthorityCommandResult(
            fatalBlock ?: CampusAuthorityCode.NOT_OPENED,
        )
        if (fatalBlock != null) return@withLock CampusAuthorityCommandResult(fatalBlock!!)
        if (!opened) return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.NOT_OPENED)
        val base = operationalErrorLocked(j, needAccount = true)
        if (base != CampusAuthorityCode.OK) return@withLock CampusAuthorityCommandResult(base)
        if (!validServiceScope(serviceId, scopeKey)) {
            return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.INVALID_ARGUMENT)
        }
        val nextGeneration = generationFor(j, serviceId, scopeKey) + 1L
        val next = j.copy(
            serviceGenerations = j.serviceGenerations.filterNot {
                it.serviceId == serviceId && it.scopeKey == scopeKey
            } + CampusServiceScopeGeneration(serviceId, scopeKey, nextGeneration),
        )
        if (!commitLocked { next }) {
            return@withLock CampusAuthorityCommandResult(fatalBlock ?: CampusAuthorityCode.STALE_AUTHORITY)
        }
        val flightIds = flights.values
            .filter { it.key.guard.serviceId == serviceId && it.key.guard.scopeKey == scopeKey }
            .map { it.flightId }
        for (flightId in flightIds) {
            flights.remove(flightId)
            closedFlights[flightId] = CampusAuthorityCode.FLIGHT_STALE
        }
        val leaseIds = leases.values
            .filter { it.guard.serviceId == serviceId && it.guard.scopeKey == scopeKey }
            .map { it.leaseId }
        for (leaseId in leaseIds) leases.remove(leaseId)
        CampusAuthorityCommandResult(CampusAuthorityCode.OK)
    }

    suspend fun advanceCacheGeneration(): CampusAuthorityCommandResult = mailbox.withLock {
        val j = journal ?: return@withLock CampusAuthorityCommandResult(
            fatalBlock ?: CampusAuthorityCode.NOT_OPENED,
        )
        if (fatalBlock != null) return@withLock CampusAuthorityCommandResult(fatalBlock!!)
        val base = operationalErrorLocked(j, needAccount = true)
        if (base != CampusAuthorityCode.OK) return@withLock CampusAuthorityCommandResult(base)
        val next = j.copy(cacheGeneration = j.cacheGeneration + 1L)
        if (!commitLocked { next }) {
            return@withLock CampusAuthorityCommandResult(fatalBlock ?: CampusAuthorityCode.STALE_AUTHORITY)
        }
        revokeAllRuntimeLocked(CampusAuthorityCode.FLIGHT_STALE)
        CampusAuthorityCommandResult(CampusAuthorityCode.OK)
    }

    suspend fun setAcademicRoute(route: CampusAcademicRoute): CampusAuthorityCommandResult =
        mailbox.withLock {
            val j = journal ?: return@withLock CampusAuthorityCommandResult(
                fatalBlock ?: CampusAuthorityCode.NOT_OPENED,
            )
            if (fatalBlock != null) return@withLock CampusAuthorityCommandResult(fatalBlock!!)
            val base = operationalErrorLocked(j, needAccount = true)
            if (base != CampusAuthorityCode.OK) return@withLock CampusAuthorityCommandResult(base)
            if (j.academicRoute == route) {
                return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.OK)
            }
            val next = j.copy(
                academicRoute = route,
                routeGeneration = j.routeGeneration + 1L,
            )
            if (!commitLocked { next }) {
                return@withLock CampusAuthorityCommandResult(fatalBlock ?: CampusAuthorityCode.STALE_AUTHORITY)
            }
            revokeAllRuntimeLocked(CampusAuthorityCode.FLIGHT_STALE)
            CampusAuthorityCommandResult(CampusAuthorityCode.OK)
        }

    suspend fun scopedPutAsTrustedHost(
        guard: CampusScopeGuard,
        key: String,
        value: String,
    ): CampusAuthorityCommandResult = scopedPutInternal(
        guard = guard,
        livenessFence = null,
        key = key,
        value = value,
    )

    suspend fun scopedPutAsTrustedHost(
        fence: CampusOperationFence,
        key: String,
        value: String,
    ): CampusAuthorityCommandResult = scopedPutInternal(
        guard = fence.guard,
        livenessFence = fence,
        key = key,
        value = value,
    )

    private suspend fun scopedPutInternal(
        guard: CampusScopeGuard,
        livenessFence: CampusOperationFence?,
        key: String,
        value: String,
    ): CampusAuthorityCommandResult = mailbox.withLock {
        if (fatalBlock != null) return@withLock CampusAuthorityCommandResult(fatalBlock!!)
        if (!opened) return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.NOT_OPENED)
        syncLeaseLocked()?.let { return@withLock CampusAuthorityCommandResult(it) }
        if (closing) return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.AUTHORITY_CLOSING)
        val j = journal ?: return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.NOT_OPENED)
        if (key.isBlank() || key.length > 512 || value.length > 1_048_576) {
            return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.INVALID_ARGUMENT)
        }
        if (!guardCurrentLocked(guard, j)) {
            return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.STALE_GUARD)
        }
        if (livenessFence != null && fenceValidityLocked(livenessFence, j) != CampusAuthorityCode.OK) {
            return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.STALE_FENCE)
        }
        // Validation and the storage write share this mailbox critical section:
        // a lifecycle transition cannot interleave between check and publish.
        val storageKey = campusScopedStorageKey(guard, key, namespaceTag)
        val stored = try {
            scopedPort.write(storageKey, value)
        } catch (_: Exception) {
            false
        }
        CampusAuthorityCommandResult(
            if (stored) CampusAuthorityCode.OK else CampusAuthorityCode.SCOPED_STORE_FAILED,
        )
    }

    suspend fun scopedGet(
        guard: CampusScopeGuard,
        key: String,
    ): CampusScopedReadResult = mailbox.withLock {
        if (fatalBlock != null) return@withLock CampusScopedReadResult(fatalBlock!!)
        if (!opened) return@withLock CampusScopedReadResult(CampusAuthorityCode.NOT_OPENED)
        syncLeaseLocked()?.let { return@withLock CampusScopedReadResult(it) }
        if (closing) return@withLock CampusScopedReadResult(CampusAuthorityCode.AUTHORITY_CLOSING)
        val j = journal ?: return@withLock CampusScopedReadResult(CampusAuthorityCode.NOT_OPENED)
        if (key.isBlank() || key.length > 512) {
            return@withLock CampusScopedReadResult(CampusAuthorityCode.INVALID_ARGUMENT)
        }
        if (!guardCurrentLocked(guard, j)) {
            return@withLock CampusScopedReadResult(CampusAuthorityCode.STALE_GUARD)
        }
        val value = try {
            scopedPort.read(campusScopedStorageKey(guard, key, namespaceTag))
        } catch (_: Exception) {
            null
        }
        CampusScopedReadResult(CampusAuthorityCode.OK, value)
    }

    suspend fun scopedRemove(
        guard: CampusScopeGuard,
        key: String,
    ): CampusAuthorityCommandResult = mailbox.withLock {
        if (fatalBlock != null) return@withLock CampusAuthorityCommandResult(fatalBlock!!)
        if (!opened) return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.NOT_OPENED)
        syncLeaseLocked()?.let { return@withLock CampusAuthorityCommandResult(it) }
        if (closing) return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.AUTHORITY_CLOSING)
        val j = journal ?: return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.NOT_OPENED)
        if (key.isBlank() || key.length > 512) {
            return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.INVALID_ARGUMENT)
        }
        if (!guardCurrentLocked(guard, j)) {
            return@withLock CampusAuthorityCommandResult(CampusAuthorityCode.STALE_GUARD)
        }
        val removed = try {
            scopedPort.delete(campusScopedStorageKey(guard, key, namespaceTag))
        } catch (_: Exception) {
            false
        }
        CampusAuthorityCommandResult(
            if (removed) CampusAuthorityCode.OK else CampusAuthorityCode.SCOPED_STORE_FAILED,
        )
    }

    // ------------------------------------------------------------------
    // Snapshot and shared validation helpers
    // ------------------------------------------------------------------

    /**
     * Verifies that this instance still owns the exclusive authority lease.
     * Any lost lease permanently fails this instance closed; a new instance
     * may only acquire the lease after the old holder released or its process
     * died. Called from every guard/registry read path and before any CAS.
     */
    private fun syncLeaseLocked(): CampusAuthorityCode? {
        if (!opened) return null
        fatalBlock?.let { return it }
        if (!leaseHeld) {
            fatalBlock = CampusAuthorityCode.AUTHORITY_LEASE_LOST
            return fatalBlock
        }
        val held = try {
            leasePort.isHeld(leaseId)
        } catch (_: Exception) {
            false
        }
        if (!held) {
            leaseHeld = false
            fatalBlock = CampusAuthorityCode.AUTHORITY_LEASE_LOST
        }
        return fatalBlock
    }

    suspend fun snapshot(): CampusAuthoritySnapshot = mailbox.withLock { snapshotLocked() }

    private fun snapshotLocked(): CampusAuthoritySnapshot {
        val j = journal
        if (j == null) {
            return CampusAuthoritySnapshot(
                lifecycle = if (fatalBlock != null) {
                    CampusAuthorityLifecycle.BLOCKED
                } else {
                    CampusAuthorityLifecycle.UNINITIALIZED
                },
                admissionBlocked = true,
                blockedReason = fatalBlock ?: if (opened) CampusAuthorityCode.JOURNAL_CORRUPT else CampusAuthorityCode.NOT_OPENED,
            )
        }
        val lifecycle = when (j.phase) {
            CampusAuthorityPhase.ACTIVE -> if (j.owner == CampusAuthorityOwner.DART) {
                CampusAuthorityLifecycle.DART_ACTIVE
            } else {
                CampusAuthorityLifecycle.KMP_ACTIVE
            }
            CampusAuthorityPhase.SWITCHING -> if (j.targetOwner == CampusAuthorityOwner.KMP) {
                CampusAuthorityLifecycle.SWITCHING_TO_KMP
            } else {
                CampusAuthorityLifecycle.SWITCHING_TO_DART
            }
            CampusAuthorityPhase.BLOCKED -> CampusAuthorityLifecycle.BLOCKED
        }
        val blocked = admissionBlockCodeLocked(j)
        val privacyCleanup = j.privacy.cleanup
        val ownerCleanup = j.cleanup
        val primaryCleanup = if (j.privacy.state == CampusPrivacyState.WITHDRAWN_CLEANUP_PENDING ||
            j.privacy.state == CampusPrivacyState.CLEANUP_FAILED
        ) {
            privacyCleanup ?: ownerCleanup
        } else {
            ownerCleanup ?: privacyCleanup
        }
        return CampusAuthoritySnapshot(
            lifecycle = lifecycle,
            admissionBlocked = blocked != null,
            blockedReason = blocked,
            journalSeq = j.journalSeq,
            owner = j.owner,
            phase = j.phase,
            targetOwner = j.targetOwner,
            ownerGeneration = j.ownerGeneration,
            academicRoute = j.academicRoute,
            routeGeneration = j.routeGeneration,
            cacheGeneration = j.cacheGeneration,
            requiresRelogin = j.requiresRelogin,
            accountKey = j.account?.accountKey,
            identityEpoch = j.account?.identityEpoch,
            accountRevision = j.account?.accountRevision,
            privacyState = j.privacy.state,
            privacyEpoch = j.privacy.privacyEpoch,
            cleanupKind = primaryCleanup?.kind,
            cleanupStepsDone = primaryCleanup?.stepsDone ?: 0,
            cleanupErrorCode = primaryCleanup?.lastErrorCode ?: j.pendingTransaction?.lastErrorCode,
            pendingTransactionKind = j.pendingTransaction?.kind,
            nonRebuildablePolicyPending = privacyCleanup?.nonRebuildablePolicyPending ?: false,
            privacyCleanupStepsDone = privacyCleanup?.stepsDone ?: 0,
            ownerSwitchCleanupStepsDone = ownerCleanup?.stepsDone ?: 0,
            usedIdentityEpochs = j.usedIdentityEpochs,
        )
    }

    private fun admissionBlockCodeLocked(j: CampusAuthorityJournal): CampusAuthorityCode? {
        syncLeaseLocked()?.let { return it }
        if (!opened) return CampusAuthorityCode.NOT_OPENED
        if (closing) return CampusAuthorityCode.AUTHORITY_CLOSING
        if (j.phase != CampusAuthorityPhase.ACTIVE) return CampusAuthorityCode.BLOCKED
        if (j.pendingTransaction != null) return CampusAuthorityCode.PENDING_TRANSACTION
        when (j.privacy.state) {
            CampusPrivacyState.GRANTED -> Unit
            CampusPrivacyState.WITHDRAWN_CLEANUP_PENDING,
            CampusPrivacyState.CLEANUP_FAILED,
            -> return CampusAuthorityCode.PRIVACY_CLEANUP_PENDING
            CampusPrivacyState.RE_CONSENT_REQUIRED -> return CampusAuthorityCode.PRIVACY_NOT_GRANTED
        }
        if (j.owner != CampusAuthorityOwner.KMP) return CampusAuthorityCode.NOT_OWNER
        if (j.account == null) return CampusAuthorityCode.NO_ACTIVE_ACCOUNT
        return null
    }

    private fun operationalErrorLocked(
        j: CampusAuthorityJournal,
        needAccount: Boolean,
    ): CampusAuthorityCode {
        if (!opened) return CampusAuthorityCode.NOT_OPENED
        if (fatalBlock != null) return fatalBlock!!
        syncLeaseLocked()?.let { return it }
        if (closing) return CampusAuthorityCode.AUTHORITY_CLOSING
        if (j.phase != CampusAuthorityPhase.ACTIVE) return CampusAuthorityCode.BLOCKED
        if (j.pendingTransaction != null) return CampusAuthorityCode.PENDING_TRANSACTION
        when (j.privacy.state) {
            CampusPrivacyState.GRANTED -> Unit
            CampusPrivacyState.WITHDRAWN_CLEANUP_PENDING,
            CampusPrivacyState.CLEANUP_FAILED,
            -> return CampusAuthorityCode.PRIVACY_CLEANUP_PENDING
            CampusPrivacyState.RE_CONSENT_REQUIRED -> return CampusAuthorityCode.PRIVACY_NOT_GRANTED
        }
        if (j.owner != CampusAuthorityOwner.KMP) return CampusAuthorityCode.NOT_OWNER
        if (needAccount && j.account == null) return CampusAuthorityCode.NO_ACTIVE_ACCOUNT
        return CampusAuthorityCode.OK
    }

    private fun buildGuardLocked(
        j: CampusAuthorityJournal,
        serviceId: String,
        scopeKey: String,
    ): CampusScopeGuard {
        val account = checkNotNull(j.account)
        return CampusScopeGuard(
            processBootId = processBootId,
            owner = j.owner,
            ownerGeneration = j.ownerGeneration,
            accountKey = account.accountKey,
            identityEpoch = account.identityEpoch,
            accountRevision = account.accountRevision,
            serviceId = serviceId,
            scopeKey = scopeKey,
            serviceGeneration = generationFor(j, serviceId, scopeKey),
            privacyEpoch = j.privacy.privacyEpoch,
            routeGeneration = j.routeGeneration,
            cacheGeneration = j.cacheGeneration,
        )
    }

    private fun guardCurrentLocked(guard: CampusScopeGuard, j: CampusAuthorityJournal): Boolean {
        if (!opened) return false
        if (syncLeaseLocked() != null) return false
        if (closing) return false
        if (j.phase != CampusAuthorityPhase.ACTIVE || j.pendingTransaction != null) return false
        if (j.owner != CampusAuthorityOwner.KMP || j.privacy.state != CampusPrivacyState.GRANTED) return false
        val account = j.account ?: return false
        if (!validServiceScope(guard.serviceId, guard.scopeKey)) return false
        if ((guard.serviceId to guard.scopeKey) !in issuedScopes) return false
        return guard.processBootId == processBootId &&
            guard.owner == j.owner &&
            guard.ownerGeneration == j.ownerGeneration &&
            guard.accountKey == account.accountKey &&
            guard.identityEpoch == account.identityEpoch &&
            guard.accountRevision == account.accountRevision &&
            guard.serviceGeneration == generationFor(j, guard.serviceId, guard.scopeKey) &&
            guard.privacyEpoch == j.privacy.privacyEpoch &&
            guard.routeGeneration == j.routeGeneration &&
            guard.cacheGeneration == j.cacheGeneration
    }

    private fun fenceValidityLocked(
        fence: CampusOperationFence,
        j: CampusAuthorityJournal,
    ): CampusAuthorityCode {
        if (!guardCurrentLocked(fence.guard, j)) return CampusAuthorityCode.STALE_FENCE
        fence.engineBindingId?.let { engine ->
            val engineCode = engineErrorLocked(engine)
            if (engineCode != CampusAuthorityCode.OK) return engineCode
        }
        fence.leaseId?.let { leaseId ->
            val lease = leases[leaseId] ?: return CampusAuthorityCode.LEASE_NOT_FOUND
            if (leaseExpiredLocked(lease)) {
                leases.remove(leaseId)
                return CampusAuthorityCode.LEASE_EXPIRED
            }
            if (lease.guard != fence.guard) return CampusAuthorityCode.STALE_FENCE
            if (fence.engineBindingId != null && lease.engineBindingId != fence.engineBindingId) {
                return CampusAuthorityCode.STALE_FENCE
            }
        }
        return CampusAuthorityCode.OK
    }

    private fun engineErrorLocked(engineBindingId: String): CampusAuthorityCode {
        if (engineBindingId in retiredEngines) return CampusAuthorityCode.ENGINE_DETACHED
        if (engineBindingId !in activeEngines) return CampusAuthorityCode.ENGINE_NOT_BOUND
        return CampusAuthorityCode.OK
    }

    private fun generationFor(
        j: CampusAuthorityJournal,
        serviceId: String,
        scopeKey: String,
    ): Long = j.serviceGenerations.firstOrNull {
        it.serviceId == serviceId && it.scopeKey == scopeKey
    }?.generation ?: 1L

    private fun leaseExpiredLocked(lease: LeaseRecord): Boolean {
        val expires = lease.expiresAtEpochMs ?: return false
        return nowMs() >= expires
    }

    private fun validServiceScope(serviceId: String, scopeKey: String): Boolean =
        serviceId.isNotBlank() &&
            serviceId.length <= 256 &&
            scopeKey.isNotBlank() &&
            scopeKey.length <= 1024

    private fun revokeAllRuntimeLocked(code: CampusAuthorityCode) {
        for (flightId in flights.keys) closedFlights[flightId] = code
        flights.clear()
        leases.clear()
    }

    private fun cancelFlightLocked(flightId: String, code: CampusAuthorityCode) {
        if (flights.remove(flightId) != null) closedFlights[flightId] = code
    }
}

private class DefaultCampusAuthorityIdSource : CampusAuthorityIdSource {
    override fun nextHex(byteCount: Int): String {
        val bytes = ByteArray(byteCount)
        kotlin.random.Random.Default.nextBytes(bytes)
        return StorageSha256.hex(bytes)
    }
}

private fun campusDefaultNowMs(): Long {
    val now = Clock.System.now()
    return now.epochSeconds * 1000L + now.nanosecondsOfSecond / 1_000_000L
}
