package moe.rinn.mychu.shared.core

/**
 * 跨平台共享的失败原因，语义对齐 lib/services/failure_details.dart。
 *
 * @property key 稳定的序列化键，跨平台、日志与埋点共用。
 * @property kind 失败分类，用于 UI 提示与重试策略分组。
 */
enum class SharedFailureReason(val key: String, val kind: String) {
    UNEXPECTED("unexpected", "unexpected"),
    TIMEOUT("timeout", "timeout"),
    TLS("tls", "tls"),
    CONNECTION("connection", "network"),
    HTTP_TRANSPORT("http_transport", "http_transport"),
    HTTP_AUTHENTICATION("http_authentication", "authentication"),
    HTTP_NOT_FOUND("http_not_found", "http_client"),
    HTTP_RATE_LIMITED("http_rate_limited", "http_client"),
    HTTP_CLIENT("http_client", "http_client"),
    HTTP_SERVER("http_server", "server"),
    MALFORMED_RESPONSE("malformed_response", "malformed_response"),
    CANCELLED("request_cancelled", "cancelled"),
}

/**
 * 按 HTTP 状态码归类失败原因，与 lib/services/failure_details.dart 的判定顺序一致：
 * 401/403 → 认证失败，404 → 资源不存在，429 → 限流，5xx → 服务端错误，
 * 其余 4xx → 客户端错误；其余状态码（含 null）不归类。
 */
fun classifyHttpFailure(status: Int?): SharedFailureReason? {
    if (status == null) return null
    return when (status) {
        401, 403 -> SharedFailureReason.HTTP_AUTHENTICATION
        404 -> SharedFailureReason.HTTP_NOT_FOUND
        429 -> SharedFailureReason.HTTP_RATE_LIMITED
        in 500..599 -> SharedFailureReason.HTTP_SERVER
        in 400..499 -> SharedFailureReason.HTTP_CLIENT
        else -> null
    }
}
