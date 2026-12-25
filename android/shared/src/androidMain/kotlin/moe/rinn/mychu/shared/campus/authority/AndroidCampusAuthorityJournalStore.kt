package moe.rinn.mychu.shared.campus.authority

import java.io.File

/**
 * Android file-backed journal store for the isolated S1 core.
 *
 * The caller supplies a dedicated directory; this class never derives a
 * production path and is not registered by any container. The file is framed
 * by an envelope with an envelope version, SHA-256 checksum, and the canonical
 * journal JSON. Writes go to a same-directory temp file, are fsynced, then
 * atomically replace the target. CAS is checked under an OS file lock and by
 * journalSeq; a failed CAS never modifies the winner.
 *
 * A malformed/unsupported journal is returned as Invalid/Unsupported and is
 * never overwritten by this store or by the authority's recovery path.
 */
class AndroidCampusAuthorityJournalStore(
    private val isolatedDirectory: File,
    private val maxJournalBytes: Int = 512 * 1024,
    private val directorySync: CampusDirectorySync = CampusAuthorityFileIo.defaultDirectorySync,
    private val expectedRootServiceId: String = CAMPUS_ROOT_SERVICE_ID,
) : CampusAuthorityJournalStore {
    private val journalFile = File(isolatedDirectory, JOURNAL_FILE_NAME)

    override fun read(): CampusAuthorityJournalRead {
        if (!journalFile.exists()) return CampusAuthorityJournalRead.Missing
        return try {
            if (journalFile.length() > maxJournalBytes.toLong()) {
                return CampusAuthorityJournalRead.Invalid("JOURNAL_TOO_LARGE")
            }
            val bytes = journalFile.readBytes()
            if (bytes.size > maxJournalBytes) {
                return CampusAuthorityJournalRead.Invalid("JOURNAL_TOO_LARGE")
            }
            val raw = try {
                bytes.decodeToString(throwOnInvalidSequence = true)
            } catch (_: Exception) {
                return CampusAuthorityJournalRead.Invalid("JOURNAL_NOT_UTF8")
            }
            when (val decoded = decodeCampusAuthorityJournalEnvelope(raw, expectedRootServiceId)) {
                is CampusAuthorityJournalDecodeResult.Valid ->
                    CampusAuthorityJournalRead.Present(decoded.journal)
                is CampusAuthorityJournalDecodeResult.Invalid ->
                    CampusAuthorityJournalRead.Invalid(decoded.code)
                is CampusAuthorityJournalDecodeResult.Unsupported ->
                    CampusAuthorityJournalRead.Unsupported(decoded.code)
            }
        } catch (_: Exception) {
            CampusAuthorityJournalRead.Unavailable("JOURNAL_READ_FAILED")
        }
    }

    override fun compareAndSwap(
        expectedJournalSeq: Long,
        next: CampusAuthorityJournal,
    ): CampusAuthorityJournalWrite {
        if (expectedJournalSeq < 0L ||
            next.journalSeq != expectedJournalSeq + 1L ||
            next.schemaVersion != CAMPUS_AUTHORITY_SCHEMA_VERSION
        ) {
            return CampusAuthorityJournalWrite.IO_FAILED
        }
        return try {
            CampusAuthorityFileIo.withDirectoryLock(isolatedDirectory) {
                val current = read()
                val matches = when {
                    expectedJournalSeq == 0L -> current is CampusAuthorityJournalRead.Missing
                    current is CampusAuthorityJournalRead.Present ->
                        current.journal.journalSeq == expectedJournalSeq
                    current is CampusAuthorityJournalRead.Unavailable -> {
                        return@withDirectoryLock CampusAuthorityJournalWrite.IO_FAILED
                    }
                    else -> false
                }
                if (!matches) {
                    return@withDirectoryLock CampusAuthorityJournalWrite.CONFLICT
                }
                val encoded = encodeCampusAuthorityJournalEnvelope(next).encodeToByteArray()
                if (encoded.size > maxJournalBytes) {
                    return@withDirectoryLock CampusAuthorityJournalWrite.IO_FAILED
                }
                if (CampusAuthorityFileIo.writeAtomic(journalFile, encoded, directorySync)) {
                    CampusAuthorityJournalWrite.APPLIED
                } else {
                    CampusAuthorityJournalWrite.IO_FAILED
                }
            }
        } catch (_: Exception) {
            CampusAuthorityJournalWrite.IO_FAILED
        }
    }

    companion object {
        internal const val JOURNAL_FILE_NAME: String = "campus-authority-journal.v1.json"
    }
}
