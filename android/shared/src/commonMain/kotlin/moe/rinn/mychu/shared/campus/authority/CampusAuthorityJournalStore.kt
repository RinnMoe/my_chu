package moe.rinn.mychu.shared.campus.authority

sealed interface CampusAuthorityJournalRead {
    data object Missing : CampusAuthorityJournalRead
    data class Present(val journal: CampusAuthorityJournal) : CampusAuthorityJournalRead
    data class Invalid(val code: String) : CampusAuthorityJournalRead
    data class Unsupported(val code: String) : CampusAuthorityJournalRead
    data class Unavailable(val code: String) : CampusAuthorityJournalRead
}

enum class CampusAuthorityJournalWrite {
    APPLIED,
    CONFLICT,
    IO_FAILED,
}

/**
 * Persistent owner-journal port with a mandatory compare-and-swap.
 *
 * `expectedJournalSeq == 0` means "create only if no journal exists".
 * Otherwise the backing store must atomically check that the current journal
 * sequence equals the expectation and write `next` (whose `journalSeq` is
 * `expectedJournalSeq + 1`). A losing writer must return CONFLICT and must not
 * modify the winning value.
 *
 * This CAS protects cross-process/cross-instance mutation of the owner state.
 * It does not make journal + vault + platform cleanup a single storage
 * transaction: those are coordinated by the persisted phase/cleanup/pending
 * records in the journal and recovered by CampusSessionAuthority.
 */
interface CampusAuthorityJournalStore {
    fun read(): CampusAuthorityJournalRead
    fun compareAndSwap(
        expectedJournalSeq: Long,
        next: CampusAuthorityJournal,
    ): CampusAuthorityJournalWrite
}
