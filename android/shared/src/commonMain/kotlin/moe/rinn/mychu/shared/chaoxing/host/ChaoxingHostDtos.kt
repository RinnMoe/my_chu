package moe.rinn.mychu.shared.chaoxing.host

/**
 * Sanitized business DTOs for the Chaoxing typed host surface. None of these
 * types carries a Cookie, Authorization header, session token, vault key,
 * providerId, raw request URL or exception stack trace. `canonicalUrl` values
 * are constructed from fixed hosts/paths and numeric identifiers only.
 */

enum class ChaoxingLibrarySeatKind(
    val seatId: Int,
    val appType: Int,
    val seatIdEnc: String,
) {
    SHORT(seatId = 4306, appType = 0, seatIdEnc = "b614b807a049ce8c"),
    LONG(seatId = 4314, appType = 1, seatIdEnc = "501541cfa57b2551"),
    ;

    companion object {
        fun fromSeatId(seatId: Int): ChaoxingLibrarySeatKind? = entries.firstOrNull { it.seatId == seatId }
    }
}

data class ChaoxingCourseDto(
    val id: String,
    val courseId: String,
    val classId: String,
    val title: String,
    val courseName: String,
    val canonicalUrl: String,
)

enum class ChaoxingWorkStatus {
    NOT_OPEN,
    PENDING,
    SUBMITTED,
    GRADED,
    RETURNED,
    CLOSED,
    UNKNOWN,
}

enum class ChaoxingTimeQuality {
    EXACT,
    ESTIMATED,
    UNKNOWN,
}

data class ChaoxingWorkItemDto(
    val id: String,
    val title: String,
    val courseName: String,
    val status: ChaoxingWorkStatus,
    val statusText: String,
    val atEpochMs: Long?,
    val timeQuality: ChaoxingTimeQuality,
    val canonicalUrl: String,
)

data class ChaoxingNoticeItemDto(
    val id: String,
    val title: String,
    val senderName: String,
    val atEpochMs: Long?,
    val unread: Boolean,
    val canonicalUrl: String,
)

data class ChaoxingNoticePageDto(
    val items: List<ChaoxingNoticeItemDto>,
    val nextCursor: String?,
)

data class ChaoxingNoticeAttachmentDto(
    val name: String,
    val url: String,
)

data class ChaoxingNoticeDetailDto(
    val text: String,
    val attachments: List<ChaoxingNoticeAttachmentDto>,
)

enum class ChaoxingLibrarySeatStatus {
    PENDING,
    APPROVAL_PENDING,
    IN_USE,
    AWAY,
    SUPERVISED,
    FROZEN,
    UNKNOWN,
}

data class ChaoxingLibrarySeatReservationDto(
    val id: String,
    val status: ChaoxingLibrarySeatStatus,
    val location: String,
    val seatLabel: String,
    val startAtEpochMs: Long,
    val endAtEpochMs: Long,
    val startDay: String?,
    val endDay: String?,
    val signInDeadlineEpochMs: Long?,
)

data class ChaoxingLibrarySeatSummaryDto(
    val kind: ChaoxingLibrarySeatKind,
    val reservations: List<ChaoxingLibrarySeatReservationDto>,
)

enum class ChaoxingHostFailureCode {
    INVALID_ARGUMENT,
    NOT_SIGNED_IN,
    AUTHENTICATION_REQUIRED,
    VERIFICATION_REQUIRED,
    PROTOCOL_REJECTED,
    UNAVAILABLE,
    PRIVACY_BLOCKED,
    STALE_GUARD,
    REDIRECT_REJECTED,
    WRITE_FORBIDDEN_USE_WEBVIEW,
    HOST_DISABLED,
}

sealed interface ChaoxingTypedReadResult {
    data class Courses(val items: List<ChaoxingCourseDto>) : ChaoxingTypedReadResult
    data class Assignments(val items: List<ChaoxingWorkItemDto>) : ChaoxingTypedReadResult
    data class Exams(val items: List<ChaoxingWorkItemDto>) : ChaoxingTypedReadResult
    data class NoticesPage(val page: ChaoxingNoticePageDto) : ChaoxingTypedReadResult
    data class NoticeDetail(val detail: ChaoxingNoticeDetailDto) : ChaoxingTypedReadResult
    data class LibrarySeatSummary(
        val summary: ChaoxingLibrarySeatSummaryDto,
    ) : ChaoxingTypedReadResult

    data class Failed(val code: ChaoxingHostFailureCode) : ChaoxingTypedReadResult {
        override fun toString(): String = "ChaoxingTypedReadResult.Failed(code=$code)"
    }
}
