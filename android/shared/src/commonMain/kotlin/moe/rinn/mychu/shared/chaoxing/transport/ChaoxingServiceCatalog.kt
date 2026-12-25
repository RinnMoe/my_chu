package moe.rinn.mychu.shared.chaoxing.transport

import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingSessionProvider
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingLibrarySeatKind
import moe.rinn.mychu.shared.session.core.SessionHttpMethod
import moe.rinn.mychu.shared.session.core.SessionNetworkHop
import moe.rinn.mychu.shared.session.core.SessionNetworkPolicy
import moe.rinn.mychu.shared.session.core.SessionNetworkTarget
import moe.rinn.mychu.shared.session.core.SessionOperationContract
import moe.rinn.mychu.shared.session.core.SessionOperationEffect
import moe.rinn.mychu.shared.session.core.SessionOrigin
import moe.rinn.mychu.shared.session.core.SessionScopeGuard
import moe.rinn.mychu.shared.session.core.SessionUrl
import moe.rinn.mychu.shared.session.core.sessionNowEpochMs

/**
 * Closed Chaoxing service identities. Completely independent from
 * `CampusServices`; never shares a service bucket namespace with campus.
 */
internal enum class ChaoxingServiceId(val value: String) {
    COURSES("chaoxing-courses"),
    ASSIGNMENTS("chaoxing-assignments"),
    EXAMS("chaoxing-exams"),
    NOTICES("chaoxing-notices"),
    PROFILE("chaoxing-profile"),
    LIBRARY_SEAT("chaoxing-library-seat"),
}

internal enum class ChaoxingOperationId(
    val wireName: String,
    val service: ChaoxingServiceId,
    val method: SessionHttpMethod,
    val scopeKey: String = "/",
) {
    COURSES("courses", ChaoxingServiceId.COURSES, SessionHttpMethod.GET),
    ASSIGNMENTS("assignments", ChaoxingServiceId.ASSIGNMENTS, SessionHttpMethod.GET),
    EXAMS("exams", ChaoxingServiceId.EXAMS, SessionHttpMethod.GET),
    NOTICES_PAGE("noticesPage", ChaoxingServiceId.NOTICES, SessionHttpMethod.POST),
    NOTICE_DETAIL("noticeDetail", ChaoxingServiceId.NOTICES, SessionHttpMethod.GET),
    PROFILE("profile", ChaoxingServiceId.PROFILE, SessionHttpMethod.GET),
    LIBRARY_SEAT_BOOTSTRAP(
        "librarySeatBootstrap",
        ChaoxingServiceId.LIBRARY_SEAT,
        SessionHttpMethod.GET,
    ),
    LIBRARY_SEAT_SUMMARY(
        "librarySeatSummary",
        ChaoxingServiceId.LIBRARY_SEAT,
        SessionHttpMethod.GET,
    ),
}

/**
 * Fixed, read-only Chaoxing operation catalog.
 *
 * Zero compatibility exceptions and zero write operations exist here. The sole
 * POST is the reviewed read-only notice-list query (`READ_ONLY` +
 * `allowReadOnlyPost = true` + `allowAuthRecoveryForReadOnlyPost = false`).
 * No submit/cancel/seat-reservation mutation endpoint is representable.
 */
internal object ChaoxingServiceCatalog {
    const val MOOC_API_HOST = "mooc1-api.chaoxing.com"
    const val NOTICE_HOST = "notice.chaoxing.com"
    const val PROFILE_HOST = "i.chaoxing.com"
    const val RESERVE_HOST = "reserve.chaoxing.com"

    val NOTICE_ID_REGEX: Regex = Regex("^[A-Za-z0-9_$-]{1,128}$")
    val NOTICE_UUID_REGEX: Regex = Regex("^[A-Za-z0-9_$-]+$")

    /** Exact 16 form field names from chaoxing_session.dart:679-696. */
    val NOTICE_LIST_FORM_FIELD_NAMES: List<String> = listOf(
        "type",
        "notice_type",
        "lastValue",
        "sort",
        "folderUUID",
        "kw",
        "startTime",
        "endTime",
        "gKw",
        "gName",
        "year",
        "tag",
        "fidsCode",
        "queryFolderNoticePrevYear",
        "filterSenderPuids",
        "filterTags",
    )

    const val NOTICE_LIST_FORM_FIELD_COUNT: Int = 16
    const val MAX_NOTICE_CURSOR_LENGTH: Int = 256

    val GET_ONLY: Set<SessionHttpMethod> = setOf(SessionHttpMethod.GET)
    val POST_ONLY: Set<SessionHttpMethod> = setOf(SessionHttpMethod.POST)

    fun isValidNoticeId(id: String): Boolean = NOTICE_ID_REGEX.matches(id)

    fun isValidCursor(cursor: String?): Boolean =
        cursor == null || (cursor.length <= MAX_NOTICE_CURSOR_LENGTH &&
            cursor.none { it.code < 0x20 || it.code == 0x7f })

    fun coursesUrl(uid: String? = null): SessionUrl {
        val query = if (uid != null && ChaoxingSessionProvider.isValidUid(uid)) {
            "view=json&mcode=$uid"
        } else {
            "view=json"
        }
        return requireNotNull(
            SessionUrl.parse("https://$MOOC_API_HOST/mycourse/backclazzdata?$query"),
        )
    }

    val assignmentsUrl: SessionUrl
        get() = requireNotNull(
            SessionUrl.parse("https://$MOOC_API_HOST/mooc-ans/work/stu-work"),
        )

    val examsUrl: SessionUrl
        get() = requireNotNull(
            SessionUrl.parse("https://$MOOC_API_HOST/exam-ans/exam/phone/examcode"),
        )

    val noticesPageUrl: SessionUrl
        get() = requireNotNull(
            SessionUrl.parse("https://$NOTICE_HOST/pc/notice/getNoticeList"),
        )

    fun noticeDetailUrl(noticeId: String): SessionUrl? {
        if (!isValidNoticeId(noticeId)) return null
        return SessionUrl.parse(
            "https://$NOTICE_HOST/pc/notice/$noticeId/getNoticeDetail?sendTag=0",
        )
    }

    val profileUrl: SessionUrl
        get() = requireNotNull(SessionUrl.parse("https://$PROFILE_HOST/base"))

    fun librarySeatBootstrapUrl(kind: ChaoxingLibrarySeatKind): SessionUrl =
        requireNotNull(
            SessionUrl.parse(
                "https://$RESERVE_HOST/front/apps/seatengine/index?seatId=${kind.seatId}",
            ),
        )

    fun librarySeatSummaryUrl(kind: ChaoxingLibrarySeatKind): SessionUrl =
        requireNotNull(
            SessionUrl.parse(
                "https://$RESERVE_HOST/data/apps/seatengine/index" +
                    "?seatId=${kind.seatId}&seatIdEnc=${kind.seatIdEnc}",
            ),
        )

    fun defaultUrl(
        operation: ChaoxingOperationId,
        noticeId: String? = null,
        seatKind: ChaoxingLibrarySeatKind? = null,
        uid: String? = null,
    ): SessionUrl? = when (operation) {
        ChaoxingOperationId.COURSES -> coursesUrl(uid)
        ChaoxingOperationId.ASSIGNMENTS -> assignmentsUrl
        ChaoxingOperationId.EXAMS -> examsUrl
        ChaoxingOperationId.NOTICES_PAGE -> noticesPageUrl
        ChaoxingOperationId.NOTICE_DETAIL ->
            noticeId?.let { noticeDetailUrl(it) }
        ChaoxingOperationId.PROFILE -> profileUrl
        ChaoxingOperationId.LIBRARY_SEAT_BOOTSTRAP ->
            seatKind?.let { librarySeatBootstrapUrl(it) }
        ChaoxingOperationId.LIBRARY_SEAT_SUMMARY ->
            seatKind?.let { librarySeatSummaryUrl(it) }
    }

    fun contractFor(
        operation: ChaoxingOperationId,
        guard: SessionScopeGuard,
        target: SessionUrl,
    ): SessionOperationContract {
        require(guard.providerId == ChaoxingSessionProvider.id)
        require(guard.serviceId == operation.service.value && guard.scopeKey == operation.scopeKey) {
            "guard scope must match Chaoxing operation"
        }
        return SessionOperationContract(
            key = guard.operationKey,
            effect = SessionOperationEffect.READ_ONLY,
            method = operation.method,
            target = target,
            allowReadOnlyPost = operation == ChaoxingOperationId.NOTICES_PAGE,
            allowAuthRecoveryForReadOnlyPost = false,
        )
    }

    /**
     * Builds the exact 16-field notice list form. Values are encoded as UTF-8
     * `application/x-www-form-urlencoded` pairs in fixed field order.
     */
    fun buildNoticeListFormFields(cursor: String?, year: Int): LinkedHashMap<String, String> {
        require(isValidCursor(cursor)) { "invalid notice cursor" }
        require(year in 2000..2100) { "invalid notice year" }
        val fields = LinkedHashMap<String, String>(NOTICE_LIST_FORM_FIELD_COUNT)
        fields["type"] = "2"
        fields["notice_type"] = ""
        fields["lastValue"] = cursor.orEmpty()
        fields["sort"] = ""
        fields["folderUUID"] = ""
        fields["kw"] = ""
        fields["startTime"] = ""
        fields["endTime"] = ""
        fields["gKw"] = ""
        fields["gName"] = ""
        fields["year"] = year.toString()
        fields["tag"] = ""
        fields["fidsCode"] = ""
        fields["queryFolderNoticePrevYear"] = "0"
        fields["filterSenderPuids"] = ""
        fields["filterTags"] = ""
        require(fields.size == NOTICE_LIST_FORM_FIELD_COUNT)
        require(fields.keys.toList() == NOTICE_LIST_FORM_FIELD_NAMES)
        return fields
    }

    fun buildNoticeListFormBody(cursor: String?, year: Int): ByteArray =
        buildNoticeListFormFields(cursor, year)
            .entries
            .joinToString("&") { (k, v) -> "${formEncode(k)}=${formEncode(v)}" }
            .encodeToByteArray()

    /** East-8 year used by Dart `_noticeRequestBody`. */
    fun east8YearAt(nowMs: Long): Int {
        val shifted = nowMs + 8L * 3_600_000L
        // Days since 1970-01-01 -> civil year (pure integer arithmetic).
        val days = shifted.floorDiv(86_400_000L)
        var year = 1970L
        var remaining = days
        while (true) {
            val nextYearDays = if (isLeapYear(year)) 366L else 365L
            if (remaining < nextYearDays) break
            remaining -= nextYearDays
            year += 1L
            if (year > 2100L) break
        }
        return year.toInt()
    }

    private fun isLeapYear(y: Long): Boolean = (y % 4L == 0L && y % 100L != 0L) || y % 400L == 0L

    private fun formEncode(value: String): String {
        val bytes = value.encodeToByteArray()
        val sb = StringBuilder(bytes.size)
        val hex = "0123456789ABCDEF"
        for (b in bytes) {
            val c = b.toInt() and 0xFF
            val ch = c.toChar()
            when {
                ch in 'A'..'Z' || ch in 'a'..'z' || ch in '0'..'9' ||
                    ch == '-' || ch == '_' || ch == '.' || ch == '~' -> sb.append(ch)
                ch == ' ' -> sb.append('+')
                else -> sb.append('%').append(hex[c shr 4]).append(hex[c and 0x0F])
            }
        }
        return sb.toString()
    }

    fun networkTargets(): List<SessionNetworkTarget> {
        val provider = ChaoxingSessionProvider.id
        val getMethods = GET_ONLY
        return listOf(
            SessionNetworkTarget(
                providerId = provider,
                serviceId = ChaoxingServiceId.COURSES.value,
                scheme = "https",
                host = MOOC_API_HOST,
                port = 443,
                pathPrefix = "/mycourse/backclazzdata",
                allowedMethods = getMethods,
            ),
            SessionNetworkTarget(
                providerId = provider,
                serviceId = ChaoxingServiceId.ASSIGNMENTS.value,
                scheme = "https",
                host = MOOC_API_HOST,
                port = 443,
                pathPrefix = "/mooc-ans/work/stu-work",
                allowedMethods = getMethods,
            ),
            SessionNetworkTarget(
                providerId = provider,
                serviceId = ChaoxingServiceId.EXAMS.value,
                scheme = "https",
                host = MOOC_API_HOST,
                port = 443,
                pathPrefix = "/exam-ans/exam/phone/examcode",
                allowedMethods = getMethods,
            ),
            SessionNetworkTarget(
                providerId = provider,
                serviceId = ChaoxingServiceId.NOTICES.value,
                scheme = "https",
                host = NOTICE_HOST,
                port = 443,
                pathPrefix = "/pc/notice/getNoticeList",
                allowedMethods = POST_ONLY,
            ),
            SessionNetworkTarget(
                providerId = provider,
                serviceId = ChaoxingServiceId.NOTICES.value,
                scheme = "https",
                host = NOTICE_HOST,
                port = 443,
                pathPrefix = "/pc/notice/",
                allowedMethods = getMethods,
            ),
            SessionNetworkTarget(
                providerId = provider,
                serviceId = ChaoxingServiceId.PROFILE.value,
                scheme = "https",
                host = PROFILE_HOST,
                port = 443,
                pathPrefix = "/base",
                allowedMethods = getMethods,
            ),
            SessionNetworkTarget(
                providerId = provider,
                serviceId = ChaoxingServiceId.LIBRARY_SEAT.value,
                scheme = "https",
                host = RESERVE_HOST,
                port = 443,
                pathPrefix = "/front/apps/seatengine/index",
                allowedMethods = getMethods,
            ),
            SessionNetworkTarget(
                providerId = provider,
                serviceId = ChaoxingServiceId.LIBRARY_SEAT.value,
                scheme = "https",
                host = RESERVE_HOST,
                port = 443,
                pathPrefix = "/data/apps/seatengine/index",
                allowedMethods = getMethods,
            ),
        )
    }

    /** Explicit GET-only hops on the reservation origin (never passport/login). */
    fun networkHops(): List<SessionNetworkHop> {
        val origin = SessionOrigin("https", RESERVE_HOST, 443)
        val serviceId = ChaoxingServiceId.LIBRARY_SEAT.value
        val methods = setOf(SessionHttpMethod.GET)
        val pairs = listOf(
            Triple("front-to-front", "/front/apps/seatengine/index", "/front/apps/seatengine/index"),
            Triple("front-to-data", "/front/apps/seatengine/index", "/data/apps/seatengine/index"),
            Triple("data-to-front", "/data/apps/seatengine/index", "/front/apps/seatengine/index"),
            Triple("data-to-data", "/data/apps/seatengine/index", "/data/apps/seatengine/index"),
        )
        return pairs.map { (id, fromPrefix, toPrefix) ->
            SessionNetworkHop(
                id = "cx-library-$id",
                providerId = ChaoxingSessionProvider.id,
                serviceId = serviceId,
                from = origin,
                fromPathPrefix = fromPrefix,
                to = origin,
                toPathPrefix = toPrefix,
                allowedMethods = methods,
            )
        }
    }

    fun networkPolicy(nowMs: () -> Long = ::sessionNowEpochMs): SessionNetworkPolicy =
        SessionNetworkPolicy(
            providerId = ChaoxingSessionProvider.id,
            targets = networkTargets(),
            exceptions = emptyList(),
            hops = networkHops(),
            nowMs = nowMs,
        )
}
