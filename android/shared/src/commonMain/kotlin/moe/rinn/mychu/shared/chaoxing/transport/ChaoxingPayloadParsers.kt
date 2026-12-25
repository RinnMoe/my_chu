package moe.rinn.mychu.shared.chaoxing.transport

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingCourseDto
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingHostFailureCode
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingLibrarySeatKind
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingLibrarySeatReservationDto
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingLibrarySeatStatus
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingNoticeAttachmentDto
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingNoticeDetailDto
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingNoticeItemDto
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingNoticePageDto
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingTimeQuality
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingWorkItemDto
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingWorkStatus

internal sealed interface ChaoxingParseResult<out T> {
    data class Ok<T>(val value: T) : ChaoxingParseResult<T>
    data class Failed(val code: ChaoxingHostFailureCode) : ChaoxingParseResult<Nothing>
}

/**
 * Deterministic pure-Kotlin parsers for Chaoxing JSON and HTML payloads.
 * No one-time tokens (`enc`, `token`, etc.) are ever emitted into canonical URLs.
 */
internal object ChaoxingPayloadParsers {
    private val json = Json { ignoreUnknownKeys = true; isLenient = false }
    private val DIGITS = Regex("^[0-9]+$")
    private val DATE_ONLY = Regex("^(\\d{4})-(\\d{2})-(\\d{2})$")
    private val DATETIME = Regex(
        "^(\\d{4})[-/](\\d{1,2})[-/](\\d{1,2})[ T](\\d{1,2}):(\\d{2})(?::(\\d{2}))?(Z|[+-]\\d{2}:\\d{2})?$",
    )

    fun courses(body: String): ChaoxingParseResult<List<ChaoxingCourseDto>> {
        val root = jsonObjectOrNull(body) ?: return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
        if (!isResultSuccess(root["result"])) {
            return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.AUTHENTICATION_REQUIRED)
        }
        val rows = root["channelList"] as? JsonArray
            ?: return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
        val result = LinkedHashMap<String, ChaoxingCourseDto>()
        for (rowEl in rows) {
            val row = rowEl as? JsonObject
                ?: return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
            val content = row["content"] as? JsonObject
                ?: return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
            val container = content["course"]
            // Skip course folders / placeholders without a course entity.
            if (container == null || container is JsonNull) continue
            val rawCourse: JsonElement? = when (container) {
                is JsonObject -> container["data"]
                else -> container
            }
            if (rawCourse is JsonArray && rawCourse.isEmpty()) continue
            val course = when (rawCourse) {
                is JsonArray -> rawCourse.firstOrNull() as? JsonObject
                is JsonObject -> rawCourse
                else -> null
            } ?: return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
            val courseId = digitsId(course["id"])
            val classId = digitsId(content["id"] ?: content["clazzId"] ?: row["key"])
            val title = plainText(course["name"])
            if (courseId.isEmpty() || classId.isEmpty() || title.isEmpty()) {
                return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
            }
            val cpi = digitsId(content["cpi"])
            val canonical = buildString {
                append("https://mooc1.chaoxing.com/mycourse/studentcourse?courseId=")
                    .append(courseId)
                    .append("&clazzid=").append(classId)
                if (cpi.isNotEmpty()) append("&cpi=").append(cpi)
            }
            result["$courseId:$classId"] = ChaoxingCourseDto(
                id = "$courseId:$classId",
                courseId = courseId,
                classId = classId,
                title = title,
                courseName = plainText(course["teacherfactor"]),
                canonicalUrl = canonical,
            )
        }
        return ChaoxingParseResult.Ok(result.values.toList())
    }

    /** Boolean overload for session verification (`result == 1 && channelList is JsonArray`). */
    fun isVerifiedCoursesPayload(body: String): Boolean {
        val root = jsonObjectOrNull(body) ?: return false
        val result = root["result"] as? JsonPrimitive ?: return false
        return !result.isString && result.content == "1" && root["channelList"] is JsonArray
    }

    fun noticesPage(body: String, previousCursor: String? = null): ChaoxingParseResult<ChaoxingNoticePageDto> {
        val root = jsonObjectOrNull(body) ?: return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
        val notices = root["notices"] as? JsonObject
            ?: return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
        val rows = notices["list"] as? JsonArray
            ?: return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
        val result = LinkedHashMap<String, ChaoxingNoticeItemDto>()
        for (rowEl in rows) {
            val row = rowEl as? JsonObject
                ?: return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
            val id = primitiveText(row["uuid"] ?: row["id"])
            if (!ChaoxingServiceCatalog.NOTICE_UUID_REGEX.matches(id)) {
                return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
            }
            val title = noticeTitle(row)
            if (title.isEmpty()) return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
            val readFlag = primitiveText(row["isread"] ?: row["isRead"])
            result[id] = ChaoxingNoticeItemDto(
                id = id,
                title = title,
                senderName = plainText(row["createrName"] ?: row["sendPersonName"] ?: row["senderName"]),
                atEpochMs = parseTimestamp(primitiveText(row["sendTime"] ?: row["insertTime"])),
                unread = readFlag in setOf("0", "false"),
                canonicalUrl = "https://notice.chaoxing.com/pc/notice/myNotice",
            )
        }
        val rawCursor = primitiveText(notices["lastGetId"])
        val nextCursor = if (result.isEmpty() || rawCursor.isEmpty() ||
            (previousCursor != null && rawCursor == previousCursor)
        ) {
            null
        } else {
            rawCursor
        }
        return ChaoxingParseResult.Ok(ChaoxingNoticePageDto(items = result.values.toList(), nextCursor = nextCursor))
    }

    fun noticeDetail(body: String): ChaoxingParseResult<ChaoxingNoticeDetailDto> {
        val root = jsonObjectOrNull(body) ?: return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
        val statusOk = (root["status"] as? JsonPrimitive)?.let { !it.isString && it.content == "true" } == true
        val message = root["msg"] as? JsonObject
        val content = message?.get("content") as? JsonPrimitive
        if (!statusOk || message == null || content == null || !content.isString) {
            return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
        }
        val html = content.content
        val text = htmlFragmentToText(html)
        val attachments = extractAttachments(message["attachment"])
        return ChaoxingParseResult.Ok(ChaoxingNoticeDetailDto(text = text, attachments = attachments))
    }

    fun librarySeatReservations(
        body: String,
        kind: ChaoxingLibrarySeatKind,
    ): ChaoxingParseResult<List<ChaoxingLibrarySeatReservationDto>> {
        val root = jsonObjectOrNull(body) ?: return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
        val success = (root["success"] as? JsonPrimitive)?.let { !it.isString && it.content == "true" } == true
        if (!success) {
            val msg = plainText(root["msg"] ?: root["message"])
            return ChaoxingParseResult.Failed(
                if ("登录" in msg) ChaoxingHostFailureCode.AUTHENTICATION_REQUIRED
                else ChaoxingHostFailureCode.PROTOCOL_REJECTED,
            )
        }
        val payload = root["data"] as? JsonObject
            ?: return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
        val config = payload["seatConfig"] as? JsonObject
        if (config == null || digitsId(config["id"]) != kind.seatId.toString() ||
            intValue(config["appType"]) != kind.appType
        ) {
            return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
        }
        // Only curReserves is parsed; nearReserves is deliberately ignored.
        val rows = payload["curReserves"] as? JsonArray
            ?: return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
        val useAlias = (payload["showSeatNumAlias"] as? JsonPrimitive)?.content == "true"
        val reservations = ArrayList<ChaoxingLibrarySeatReservationDto>(rows.size)
        for (rowEl in rows) {
            val row = rowEl as? JsonObject
                ?: return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
            val id = digitsId(row["id"])
            if (id.isEmpty() || digitsId(row["seatId"]) != kind.seatId.toString()) {
                return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
            }
            val seatNum = plainText(row["seatNum"])
            val seatAlias = plainText(row["seatAlias"])
            val seatLabel = when {
                useAlias && seatAlias.isNotEmpty() -> seatAlias
                seatNum.isNotEmpty() -> "${seatNum}号"
                else -> ""
            }
            if (seatLabel.isEmpty()) return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
            val location = listOf(row["firstLevelName"], row["secondLevelName"], row["thirdLevelName"])
                .map { plainText(it) }
                .filter { it.isNotEmpty() }
                .joinToString("·")
            if (location.isEmpty()) return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)

            var startDay: String? = null
            var endDay: String? = null
            if (kind == ChaoxingLibrarySeatKind.LONG) {
                startDay = dateOnly(primitiveText(row["startDay"]))
                endDay = dateOnly(primitiveText(row["endDay"]))
                if (startDay == null || endDay == null || endDay < startDay) {
                    return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
                }
            }
            val startAt = parseTimestamp(primitiveText(row["startTime"]))
                ?: startDay?.let { civilEpochMs(it.substring(0, 4).toInt(), it.substring(5, 7).toInt(), it.substring(8, 10).toInt(), 0, 0, 0) }
            val endAt = parseTimestamp(primitiveText(row["endTime"]))
                ?: endDay?.let {
                    civilEpochMs(it.substring(0, 4).toInt(), it.substring(5, 7).toInt(), it.substring(8, 10).toInt(), 0, 0, 0)
                        ?.plus(86_399_999L)
                }
            if (startAt == null || endAt == null || endAt <= startAt) {
                return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
            }
            reservations += ChaoxingLibrarySeatReservationDto(
                id = id,
                status = librarySeatStatus(row),
                location = location,
                seatLabel = seatLabel,
                startAtEpochMs = startAt,
                endAtEpochMs = endAt,
                startDay = startDay,
                endDay = endDay,
                signInDeadlineEpochMs = parseTimestamp(primitiveText(row["expireTime"])),
            )
        }
        return ChaoxingParseResult.Ok(reservations)
    }

    fun tasks(
        body: String,
        exams: Boolean,
        nowMs: Long = 0L,
    ): ChaoxingParseResult<List<ChaoxingWorkItemDto>> {
        if (ChaoxingResponseClassifier.classifyValues(200, body, null) != ChaoxingResponseKind.OK) {
            val kind = ChaoxingResponseClassifier.classifyValues(200, body, null)
            return ChaoxingParseResult.Failed(
                when (kind) {
                    ChaoxingResponseKind.AUTHENTICATION_REQUIRED -> ChaoxingHostFailureCode.AUTHENTICATION_REQUIRED
                    ChaoxingResponseKind.VERIFICATION_REQUIRED -> ChaoxingHostFailureCode.VERIFICATION_REQUIRED
                    else -> ChaoxingHostFailureCode.PROTOCOL_REJECTED
                },
            )
        }
        val allLis = LI_TAG.findAll(body).map { it.value }.toList()
        val rows = if (exams) {
            val inKsList = extractLiInsideClassContainers(body, "ks_list")
            val byData = allLis.filter { tag ->
                val attrs = attributesOf(tag)
                attrs["data"]?.contains("task-exam") == true
            }
            (inKsList + byData).distinct()
        } else {
            allLis.filter { tag -> attributesOf(tag)["onclick"]?.startsWith("goTask") == true }
        }
        if (rows.isEmpty()) {
            return if (isConfirmedEmpty(body, exams)) {
                ChaoxingParseResult.Ok(emptyList())
            } else {
                ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
            }
        }
        val baseUrl = if (exams) {
            "https://mooc1-api.chaoxing.com/exam-ans/exam/phone/examcode"
        } else {
            "https://mooc1-api.chaoxing.com/mooc-ans/work/stu-work"
        }
        val result = LinkedHashMap<String, ChaoxingWorkItemDto>()
        for (rowHtml in rows) {
            val attrs = attributesOf(rowHtml)
            val inner = innerHtmlOf(rowHtml)
            val rowText = decodeEntities(inner.replace(Regex("<[^>]*>"), "")).trim()
            val title = if (exams) {
                attrs["title"]?.let { decodeEntities(it).trim() }?.takeIf { it.isNotEmpty() }
                    ?: firstTagText(inner, "dt").trim()
            } else {
                firstRoleOptionParagraph(inner)?.trim()?.takeIf { it.isNotEmpty() }
                    ?: firstTagText(inner, "p").trim()
            }
            val rawData = attrs["data"]
            if (title.isEmpty() || rawData.isNullOrEmpty()) {
                return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
            }
            val resolved = resolveRelativeUrl(baseUrl, decodeEntities(rawData).trim())
                ?: return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
            val resolvedHost = hostOfUrl(resolved)
            if (!isDetailWhitelistedHost(resolvedHost)) {
                return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)
            }
            val params = queryParams(resolved)
            val taskId = digitsString(params["taskrefId"] ?: params["examId"] ?: params["workId"])
            val courseId = digitsString(params["courseId"] ?: params["courseid"])
            val classId = digitsString(params["clazzId"] ?: params["classId"] ?: params["clazzid"])
            if (taskId.isEmpty()) return ChaoxingParseResult.Failed(ChaoxingHostFailureCode.PROTOCOL_REJECTED)

            val courseName = Regex("《([^》]+)》").find(rowText)?.groupValues?.get(1)?.trim().orEmpty()
            val statusSelector = if (exams) "ks_state" else "status"
            val state = firstElementByClass(inner, statusSelector)?.let { tagInner ->
                decodeEntities(tagInner.replace(Regex("<[^>]*>"), "")).trim()
            }.orEmpty()
            val status = taskStatus(state, notOpen = attrs["data-stopexam"] == "1")
            val explicit = attrs[if (exams) "data-starttime" else "data-endtime"]
            val exact = parseTimestamp(explicit)
            val canonicalUrl = buildString {
                append("https://mooc1-api.chaoxing.com")
                append(if (exams) "/exam-ans/exam/phone/task-exam" else "/mooc-ans/work/phone/task-work")
                append("?taskrefId=").append(taskId)
                if (courseId.isNotEmpty()) append("&courseId=").append(courseId)
                if (classId.isNotEmpty()) append("&classId=").append(classId)
                append("&ut=s")
            }
            result["$courseId:$classId:$taskId"] = ChaoxingWorkItemDto(
                id = "$courseId:$classId:$taskId",
                title = title,
                courseName = courseName,
                status = status,
                statusText = state,
                atEpochMs = exact,
                timeQuality = if (exact != null) ChaoxingTimeQuality.EXACT else ChaoxingTimeQuality.UNKNOWN,
                canonicalUrl = canonicalUrl,
            )
        }
        return ChaoxingParseResult.Ok(result.values.toList())
    }

    fun profileName(body: String): String? {
        if (body.isBlank()) return null
        // Scan tags for class / id / data-name matches in selector priority order.
        val tagRegex = Regex("<([a-zA-Z][a-zA-Z0-9]*)\\b([^>]*)>(.*?)</\\1>", setOf(RegexOption.DOT_MATCHES_ALL, RegexOption.IGNORE_CASE))
        val tags = tagRegex.findAll(body).map { Triple(it.groupValues[1].lowercase(), attributesOfRaw(it.groupValues[2]), it.groupValues[3]) }.toList()
        for (selector in listOf("p.userName", ".user_name", "#userName", ".personalName", "[data-name]")) {
            for ((tag, attrs, inner) in tags) {
                val match = when (selector) {
                    "p.userName" -> tag == "p" && attrs["class"]?.split(Regex("\\s+"))?.contains("userName") == true
                    ".user_name" -> attrs["class"]?.split(Regex("\\s+"))?.contains("user_name") == true
                    "#userName" -> attrs["id"] == "userName"
                    ".personalName" -> attrs["class"]?.split(Regex("\\s+"))?.contains("personalName") == true
                    else -> attrs.containsKey("data-name")
                }
                if (match) {
                    val text = decodeEntities(attrs["data-name"] ?: inner.replace(Regex("<[^>]*>"), "")).trim()
                    if (text.isNotEmpty()) return text
                }
            }
        }
        return null
    }

    /** Whitelist for detail URLs & WebView attachments: exact `chaoxing.com` or `*.chaoxing.com`, HTTPS:443. */
    fun isDetailWhitelistedUrl(raw: String): Boolean {
        val uri = raw.trim()
        if (!uri.startsWith("https://", ignoreCase = true)) return false
        val url = moe.rinn.mychu.shared.session.core.SessionUrl.parse(uri) ?: return false
        return url.scheme == "https" && url.port == 443 && url.userInfoAllowedNot() &&
            isDetailWhitelistedHost(url.host)
    }

    private fun isDetailWhitelistedHost(host: String?): Boolean {
        val h = host?.lowercase() ?: return false
        return h == "chaoxing.com" || h.endsWith(".chaoxing.com")
    }

    private fun extractAttachments(raw: JsonElement?): List<ChaoxingNoticeAttachmentDto> {
        if (raw == null || raw is JsonNull) return emptyList()
        val decoded: JsonElement = if (raw is JsonPrimitive && raw.isString) {
            if (raw.content.trim().isEmpty()) return emptyList()
            try {
                json.parseToJsonElement(raw.content)
            } catch (_: Exception) {
                return emptyList()
            }
        } else {
            raw
        }
        val array = decoded as? JsonArray ?: return emptyList()
        val items = ArrayList<ChaoxingNoticeAttachmentDto>()
        for (entryEl in array) {
            val entry = entryEl as? JsonObject ?: continue
            val direct = extractAttachmentEntry(entry)
            if (direct != null) {
                items += direct
            } else {
                for (nested in entry.values) {
                    val nestedObj = nested as? JsonObject ?: continue
                    extractAttachmentEntry(nestedObj)?.let { items += it }
                }
            }
        }
        return items
    }

    private fun extractAttachmentEntry(map: JsonObject): ChaoxingNoticeAttachmentDto? {
        val url = primitiveText(map["url"] ?: map["downloadUrl"] ?: map["attUrl"]).trim()
        if (url.isEmpty() || !isDetailWhitelistedUrl(url)) return null
        val parsedUrl = moe.rinn.mychu.shared.session.core.SessionUrl.parse(url) ?: return null
        if (parsedUrl.scheme != "https" || parsedUrl.port != 443) return null
        // Drop fragment/query-free canonical URL check: attachments may have query tokens required
        // to download, but never on non-whitelisted hosts or http.
        val name = plainText(map["name"] ?: map["title"] ?: map["fileName"]).ifEmpty { "附件" }
        return ChaoxingNoticeAttachmentDto(name = name, url = url)
    }

    private fun htmlFragmentToText(html: String): String {
        var s = html
        s = s.replace(Regex("<script\\b[^>]*>.*?</script\\s*>", setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL)), "")
        s = s.replace(Regex("<style\\b[^>]*>.*?</style\\s*>", setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL)), "")
        s = s.replace(Regex("<!--.*?-->", setOf(RegexOption.DOT_MATCHES_ALL)), "")
        s = s.replace(Regex("<br\\s*/?>", RegexOption.IGNORE_CASE), "\n")
        s = s.replace(Regex("</?(?:p|div|li)\\b[^>]*>", RegexOption.IGNORE_CASE), "\n")
        s = s.replace(Regex("<[^>]*>"), "")
        s = decodeEntities(s)
        return s.lines()
            .map { it.trim() }
            .joinToString("\n")
            .replace(Regex("\\n{3,}"), "\n\n")
            .trim()
    }

    private fun noticeTitle(row: JsonObject): String {
        val direct = plainText(row["title"])
        if (direct.isNotEmpty()) return direct
        val attachment = row["attachment"]
        try {
            val values = if (attachment is JsonPrimitive && attachment.isString) {
                json.parseToJsonElement(attachment.content)
            } else if (attachment is JsonArray) {
                attachment
            } else {
                null
            }
            if (values is JsonArray) {
                for (value in values) {
                    val obj = value as? JsonObject ?: continue
                    for (nested in obj.values) {
                        val map = nested as? JsonObject ?: continue
                        val t = plainText(map["title"])
                        if (t.isNotEmpty()) return t
                    }
                }
            }
        } catch (_: Exception) {
            // fall through to content summary
        }
        val content = plainText(row["content"]).split(Regex("[\\r\\n]")).first().trim()
        if (content.isEmpty()) return "无标题通知"
        return if (content.length > 100) content.substring(0, 100) else content
    }

    private fun librarySeatStatus(row: JsonObject): ChaoxingLibrarySeatStatus {
        val special = (row["specialSignBack"] as? JsonPrimitive)
        if ((special != null && !special.isString && special.content == "true") || intValue(special) == 1) {
            return ChaoxingLibrarySeatStatus.FROZEN
        }
        val status = intValue(row["status"])
        if (status == 0 && intValue(row["aprvStatusTypeId"]) == 1) {
            return ChaoxingLibrarySeatStatus.APPROVAL_PENDING
        }
        return when (status) {
            0, 9 -> ChaoxingLibrarySeatStatus.PENDING
            1 -> ChaoxingLibrarySeatStatus.IN_USE
            3 -> ChaoxingLibrarySeatStatus.AWAY
            5 -> ChaoxingLibrarySeatStatus.SUPERVISED
            else -> ChaoxingLibrarySeatStatus.UNKNOWN
        }
    }

    fun taskStatus(text: String, notOpen: Boolean): ChaoxingWorkStatus = when {
        notOpen || "未开始" in text || "未开放" in text -> ChaoxingWorkStatus.NOT_OPEN
        "退回" in text || "打回" in text -> ChaoxingWorkStatus.RETURNED
        "未提交" in text || "未交" in text || "进行中" in text -> ChaoxingWorkStatus.PENDING
        "已批阅" in text || "已完成" in text -> ChaoxingWorkStatus.GRADED
        "已提交" in text || "待批阅" in text -> ChaoxingWorkStatus.SUBMITTED
        "已截止" in text || "已结束" in text -> ChaoxingWorkStatus.CLOSED
        else -> ChaoxingWorkStatus.UNKNOWN
    }

    private fun isConfirmedEmpty(body: String, exams: Boolean): Boolean {
        val text = body.replace(Regex("<[^>]*>"), "").replace(Regex("\\s+"), "")
        val markers = if (exams) listOf("暂无考试", "没有考试", "无考试") else listOf("暂无作业", "没有作业", "无作业")
        return markers.any { it in text }
    }

    private fun isResultSuccess(el: JsonElement?): Boolean {
        val p = el as? JsonPrimitive ?: return false
        if (p.isString) return p.content == "1"
        return p.content == "1" || p.content == "true"
    }

    private fun jsonObjectOrNull(body: String): JsonObject? {
        if (body.isBlank() || body.length > 8 * 1024 * 1024) return null
        return try {
            json.parseToJsonElement(body) as? JsonObject
        } catch (_: Exception) {
            null
        }
    }

    private fun primitiveText(el: JsonElement?): String {
        val p = el as? JsonPrimitive ?: return ""
        return p.content
    }

    private fun digitsId(el: JsonElement?): String = digitsString(primitiveText(el))

    private fun digitsString(text: String?): String = if (text != null && DIGITS.matches(text)) text else ""

    private fun intValue(el: JsonElement?): Int? = primitiveText(el).toIntOrNull()

    private fun plainText(el: JsonElement?): String =
        decodeEntities(primitiveText(el).replace(Regex("<[^>]*>"), "")).trim()

    private fun dateOnly(text: String): String? {
        val m = DATE_ONLY.matchEntire(text.trim()) ?: return null
        val y = m.groupValues[1].toInt()
        val mo = m.groupValues[2].toInt()
        val d = m.groupValues[3].toInt()
        if (civilEpochMs(y, mo, d, 0, 0, 0) == null) return null
        return text.trim()
    }

    /** Parses epoch seconds/ms or `yyyy-MM-dd HH:mm[:ss]` (East-8 for bare timestamps). */
    internal fun parseTimestamp(value: String?): Long? {
        val raw = value?.trim() ?: return null
        if (raw.isEmpty()) return null
        val epoch = raw.toLongOrNull()
        if (epoch != null && epoch > 1_000_000_000L) {
            return if (epoch < 100_000_000_000L) epoch * 1_000L else epoch
        }
        val match = DATETIME.find(raw) ?: return null
        val g = match.groupValues
        val y = g[1].toInt()
        val mo = g[2].toInt()
        val d = g[3].toInt()
        val h = g[4].toInt()
        val mi = g[5].toInt()
        val s = g[6].ifEmpty { "0" }.toInt()
        val base = civilEpochMs(y, mo, d, h, mi, s) ?: return null
        val zone = g[7]
        return when {
            zone.isEmpty() -> base - 8L * 3_600_000L
            zone == "Z" -> base
            else -> {
                val sign = if (zone.startsWith("+")) 1 else -1
                val oh = zone.substring(1, 3).toInt()
                val om = zone.substring(4, 6).toInt()
                base - sign * (oh * 60L + om) * 60_000L
            }
        }
    }

    private fun civilEpochMs(
        year: Int,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int,
        second: Int,
    ): Long? {
        if (year !in 1970..9999 || month !in 1..12 || hour !in 0..23 || minute !in 0..59 || second !in 0..59) return null
        val dim = intArrayOf(
            31, if ((year % 4 == 0 && year % 100 != 0) || year % 400 == 0) 29 else 28, 31, 30, 31, 30,
            31, 31, 30, 31, 30, 31,
        )[month - 1]
        if (day !in 1..dim) return null
        val y = if (month <= 2) year - 1 else year
        val era = y / 400
        val yoe = y - era * 400
        val doy = (153 * (if (month > 2) month - 3 else month + 9) + 2) / 5 + day - 1
        val doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        val days = era * 146097L + doe - 719468L
        return days * 86_400_000L + hour * 3_600_000L + minute * 60_000L + second * 1_000L
    }

    private fun decodeEntities(input: String): String {
        var s = input
            .replace("&nbsp;", " ")
            .replace("&lt;", "<")
            .replace("&gt;", ">")
            .replace("&quot;", "\"")
            .replace("&#39;", "'")
            .replace("&apos;", "'")
        s = Regex("&#(\\d+);").replace(s) { m ->
            m.groupValues[1].toIntOrNull()?.takeIf { it in 32..0x10FFFF }?.let { ch -> ch.toChar().toString() } ?: ""
        }
        return s.replace("&amp;", "&")
    }

    private val LI_TAG = Regex("<li\\b[^>]*>.*?</li>", setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL))

    private fun attributesOf(liHtml: String): Map<String, String> {
        val openEnd = liHtml.indexOf('>')
        if (openEnd < 0) return emptyMap()
        return attributesOfRaw(liHtml.substring(0, openEnd + 1))
    }

    private fun attributesOfRaw(openTag: String): Map<String, String> {
        val result = mutableMapOf<String, String>()
        val re = Regex("([a-zA-Z_:][-a-zA-Z0-9_:.]*)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))")
        for (m in re.findAll(openTag)) {
            val key = m.groupValues[1].lowercase()
            val value = m.groupValues[2].ifEmpty { m.groupValues[3].ifEmpty { m.groupValues[4] } }
            result[key] = value
        }
        return result
    }

    private fun innerHtmlOf(liHtml: String): String {
        val openEnd = liHtml.indexOf('>')
        val closeStart = liHtml.lastIndexOf("</")
        return if (openEnd >= 0 && closeStart > openEnd) liHtml.substring(openEnd + 1, closeStart) else liHtml
    }

    private fun extractLiInsideClassContainers(body: String, className: String): List<String> {
        // Find elements carrying class `className` and take their balanced-ish block.
        val containerRe = Regex(
            "<([a-zA-Z][a-zA-Z0-9]*)\\b[^>]*\\bclass\\s*=\\s*[\"'][^\"']*\\b$className\\b[^\"']*[\"'][^>]*>",
            RegexOption.IGNORE_CASE,
        )
        val found = ArrayList<String>()
        for (m in containerRe.findAll(body)) {
            val start = m.range.last + 1
            val tag = m.groupValues[1]
            val close = body.indexOf("</$tag>", start, ignoreCase = true)
            val end = if (close > start) close else body.length
            val block = body.substring(start, end)
            found += LI_TAG.findAll(block).map { it.value }.toList()
        }
        return found
    }

    private fun firstTagText(html: String, tag: String): String {
        val re = Regex("<$tag\\b[^>]*>(.*?)</$tag>", setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL))
        val inner = re.find(html)?.groupValues?.get(1) ?: return ""
        return decodeEntities(inner.replace(Regex("<[^>]*>"), ""))
    }

    private fun firstRoleOptionParagraph(html: String): String? {
        val divRe = Regex(
            "<div\\b[^>]*\\brole\\s*=\\s*[\"']option[\"'][^>]*>(.*?)</div>",
            setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL),
        )
        for (m in divRe.findAll(html)) {
            val p = firstTagText(m.groupValues[1], "p")
            if (p.isNotEmpty()) return decodeEntities(p)
        }
        return null
    }

    private fun firstElementByClass(html: String, className: String): String? {
        val re = Regex(
            "<([a-zA-Z][a-zA-Z0-9]*)\\b[^>]*\\bclass\\s*=\\s*[\"'][^\"']*\\b$className\\b[^\"']*[\"'][^>]*>(.*?)</\\1>",
            setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL),
        )
        return re.find(html)?.groupValues?.get(2)
    }

    private fun resolveRelativeUrl(baseUrl: String, raw: String): String? {
        if (raw.startsWith("https://", ignoreCase = true)) return raw
        if (raw.startsWith("http://", ignoreCase = true)) return null
        val base = moe.rinn.mychu.shared.session.core.SessionUrl.parse(baseUrl) ?: return null
        if (raw.startsWith("//")) return "https:$raw"
        if (raw.startsWith("/")) return "${base.scheme}://${base.host}$raw"
        val dir = base.path.substringBeforeLast('/', "/")
        return "${base.scheme}://${base.host}$dir/$raw"
    }

    private fun hostOfUrl(raw: String): String? =
        moe.rinn.mychu.shared.session.core.SessionUrl.parse(raw)?.host

    private fun queryParams(url: String): Map<String, String> {
        val qIndex = url.indexOf('?')
        if (qIndex < 0) return emptyMap()
        val q = url.substring(qIndex + 1).substringBefore('#')
        val result = LinkedHashMap<String, String>()
        for (part in q.split('&')) {
            if (part.isEmpty()) continue
            val eq = part.indexOf('=')
            val k = urlDecode(if (eq >= 0) part.substring(0, eq) else part)
            val v = urlDecode(if (eq >= 0) part.substring(eq + 1) else "")
            if (!result.containsKey(k)) result[k] = v
        }
        return result
    }

    private fun urlDecode(value: String): String {
        val bytes = ArrayList<Byte>()
        var i = 0
        val out = StringBuilder()
        while (i < value.length) {
            val ch = value[i]
            if (ch == '%' && i + 2 < value.length) {
                bytes.clear()
                while (i < value.length && value[i] == '%' && i + 2 < value.length) {
                    val hi = value[i + 1].digitToIntOrNull(16)
                    val lo = value[i + 2].digitToIntOrNull(16)
                    if (hi == null || lo == null) break
                    bytes.add(((hi shl 4) or lo).toByte())
                    i += 3
                }
                if (bytes.isNotEmpty()) {
                    out.append(bytes.toByteArray().decodeToString())
                    continue
                }
            }
            out.append(if (ch == '+') ' ' else ch)
            i++
        }
        return out.toString()
    }

    private fun moe.rinn.mychu.shared.session.core.SessionUrl.userInfoAllowedNot(): Boolean = true
}
