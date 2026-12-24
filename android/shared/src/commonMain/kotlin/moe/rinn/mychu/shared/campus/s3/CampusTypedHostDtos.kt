package moe.rinn.mychu.shared.campus.s3

import kotlinx.coroutines.CancellationException
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull

internal sealed interface CampusTypedHostDto {
    val operationId: String
}

internal data class CampusPortalUserDto(val displayName: String) : CampusTypedHostDto {
    override val operationId: String = "information-portal.current-user"
}

internal data class CampusCourseProfileDto(val displayName: String) : CampusTypedHostDto {
    override val operationId: String = "course-online.profile"
}

internal data class CampusGraduateScheduleDto(val term: String, val courseCount: Int) : CampusTypedHostDto {
    override val operationId: String = "graduate-academic.schedule"
}

internal data class CampusGraduateExamsDto(val term: String, val examCount: Int) : CampusTypedHostDto {
    override val operationId: String = "graduate-academic.exams"
}

internal data class CampusGraduateGradesDto(val term: String, val gradeCount: Int) : CampusTypedHostDto {
    override val operationId: String = "graduate-academic.grades"
}

internal data class CampusRoomisSchedulesDto(val scheduleCount: Int) : CampusTypedHostDto {
    override val operationId: String = "roomis-schedule.self"
}

internal sealed interface CampusDtoParseResult {
    data class Success(val dto: CampusTypedHostDto) : CampusDtoParseResult
    data object AuthenticationRequired : CampusDtoParseResult
    data class Failed(val code: String) : CampusDtoParseResult
}

internal object CampusTypedHostDtoParser {
    fun parse(operationId: String, body: String): CampusDtoParseResult {
        val trimmed = body.trim()
        if (trimmed.isEmpty()) return CampusDtoParseResult.Failed("EMPTY_RESPONSE")
        val lower = trimmed.lowercase()
        if (trimmed.startsWith("<") || lower.contains("loginform") || lower.contains("j_password") ||
            lower.contains("login-form") || lower.contains("请登录") || lower.contains("登录失效")
        ) {
            return CampusDtoParseResult.AuthenticationRequired
        }
        val element = try {
            Json.parseToJsonElement(trimmed)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Throwable) {
            return CampusDtoParseResult.Failed("NOT_JSON")
        }
        val obj = element as? JsonObject
        if (obj != null && isAuthFailure(obj)) return CampusDtoParseResult.AuthenticationRequired
        if (obj != null && isBusinessFailure(obj)) return CampusDtoParseResult.Failed("BUSINESS_ERROR")
        return when (operationId) {
            "information-portal.current-user" -> name(obj)?.let {
                CampusDtoParseResult.Success(CampusPortalUserDto(it))
            } ?: CampusDtoParseResult.Failed("MISSING_NAME")

            "course-online.profile" -> name(obj)?.let {
                CampusDtoParseResult.Success(CampusCourseProfileDto(it))
            } ?: CampusDtoParseResult.Failed("MISSING_NAME")

            "graduate-academic.schedule" ->
                graduateCollection(obj, "courses", "courseCount", "MISSING_COURSES")?.let {
                    CampusDtoParseResult.Success(CampusGraduateScheduleDto(requiredText(obj, "term")!!, it))
                } ?: CampusDtoParseResult.Failed("INVALID_COURSES")

            "graduate-academic.exams" ->
                graduateCollection(obj, "exams", "examCount", "MISSING_EXAMS")?.let {
                    CampusDtoParseResult.Success(CampusGraduateExamsDto(requiredText(obj, "term")!!, it))
                } ?: CampusDtoParseResult.Failed("INVALID_EXAMS")

            "graduate-academic.grades" ->
                graduateCollection(obj, "grades", "gradeCount", "MISSING_GRADES")?.let {
                    CampusDtoParseResult.Success(CampusGraduateGradesDto(requiredText(obj, "term")!!, it))
                } ?: CampusDtoParseResult.Failed("INVALID_GRADES")

            "roomis-schedule.self" -> roomisCount(element)?.let {
                CampusDtoParseResult.Success(CampusRoomisSchedulesDto(it))
            } ?: CampusDtoParseResult.Failed("INVALID_SCHEDULES")

            else -> CampusDtoParseResult.Failed("NO_TYPED_DTO")
        }
    }

    private fun name(obj: JsonObject?): String? {
        val value = requiredText(obj, "name") ?: requiredText(obj, "displayName") ?: requiredText(obj, "loginName")
        return value?.takeIf { it.isNotBlank() }
    }

    private fun graduateCollection(
        obj: JsonObject?,
        arrayKey: String,
        countKey: String,
        missingCode: String,
    ): Int? {
        if (obj == null || requiredText(obj, "term").isNullOrBlank()) return null
        val array = obj[arrayKey]
        if (array != null) {
            if (array is JsonArray) return array.size
            return null
        }
        val count = obj[countKey] ?: return null
        return nonNegativeInt(count)
    }

    private fun roomisCount(element: JsonElement): Int? {
        if (element is JsonArray) return element.size
        val obj = element as? JsonObject ?: return null
        for (key in listOf("data", "schedules")) {
            val value = obj[key]
            if (value is JsonArray) return value.size
            if (value != null) return null
        }
        val count = obj["scheduleCount"] ?: return null
        return nonNegativeInt(count)
    }

    private fun nonNegativeInt(element: JsonElement): Int? {
        val primitive = element as? JsonPrimitive ?: return null
        if (primitive.isString) return null
        val value = primitive.contentOrNull?.toIntOrNull() ?: return null
        return value.takeIf { it >= 0 }
    }

    private fun requiredText(obj: JsonObject?, key: String): String? {
        val value = obj?.get(key) as? JsonPrimitive ?: return null
        if (!value.isString) return null
        return value.contentOrNull
    }

    private fun isAuthFailure(obj: JsonObject): Boolean {
        val code = (obj["code"] as? JsonPrimitive)?.contentOrNull?.lowercase()
        if (code in setOf("401", "403", "unauthorized", "unauthenticated", "login_required")) return true
        val authenticated = (obj["authenticated"] as? JsonPrimitive)?.booleanOrNull
        if (authenticated == false) return true
        for (key in listOf("error", "message", "msg")) {
            val text = (obj[key] as? JsonPrimitive)?.contentOrNull?.lowercase() ?: continue
            if (text.contains("unauthorized") || text.contains("unauthenticated") ||
                text.contains("login required") || text.contains("session expired") ||
                text.contains("登录") || text.contains("认证失效")
            ) return true
        }
        return false
    }

    private fun isBusinessFailure(obj: JsonObject): Boolean {
        val success = (obj["success"] as? JsonPrimitive)?.booleanOrNull
        if (success == false) return true
        val code = (obj["code"] as? JsonPrimitive)?.contentOrNull?.lowercase()
        if (code != null && code !in setOf("0", "200", "ok", "success")) return true
        val error = obj["error"]
        if (error != null && !(error is JsonPrimitive && error.contentOrNull in setOf(null, "", "null"))) {
            return true
        }
        return false
    }
}
