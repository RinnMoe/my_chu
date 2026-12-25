package moe.rinn.mychu.shared.chaoxing.transport

import moe.rinn.mychu.shared.session.core.SessionHttpHeader
import moe.rinn.mychu.shared.session.core.SessionHttpResponse
import moe.rinn.mychu.shared.session.core.SessionReadClassification
import moe.rinn.mychu.shared.session.core.SessionRequestFailureReason

internal enum class ChaoxingResponseKind {
    OK,
    VERIFICATION_REQUIRED,
    AUTHENTICATION_REQUIRED,
    UNAVAILABLE,
}

/**
 * Pure Kotlin response classifier mirroring `ChaoxingParser.checkResponse`.
 *
 * - `202` / `antispider` / 访问验证 / 安全验证 -> VERIFICATION_REQUIRED ->
 *   `SessionReadClassification.Fatal(PROTOCOL_REJECTED)` (never blindly retried).
 * - `401` / `403` / passport2 redirect / login form -> AUTHENTICATION_REQUIRED
 *   (`SessionReadClassification.AuthenticationRequired`; the S2 engine only
 *   replays read-safe GET, and POST noticesPage has allowAuthRecoveryForReadOnlyPost=false).
 * - Other non-200 -> UNAVAILABLE.
 */
internal object ChaoxingResponseClassifier {
    const val MAX_SCAN_CHARS: Int = 512 * 1024

    fun classify(response: SessionHttpResponse): SessionReadClassification {
        return when (classifyKind(response)) {
            ChaoxingResponseKind.OK -> SessionReadClassification.Success
            ChaoxingResponseKind.AUTHENTICATION_REQUIRED -> SessionReadClassification.AuthenticationRequired
            ChaoxingResponseKind.VERIFICATION_REQUIRED ->
                SessionReadClassification.Fatal(SessionRequestFailureReason.PROTOCOL_REJECTED)
            ChaoxingResponseKind.UNAVAILABLE ->
                SessionReadClassification.Fatal(SessionRequestFailureReason.HTTP_ERROR)
        }
    }

    fun classifyKind(response: SessionHttpResponse): ChaoxingResponseKind {
        val location = response.headers
            .firstOrNull { it.name.equals("Location", ignoreCase = true) }
            ?.value
        return classifyValues(
            statusCode = response.statusCode,
            body = response.body.decodeToString(),
            location = location,
        )
    }

    fun classifyValues(statusCode: Int, body: String, location: String?): ChaoxingResponseKind {
        val scan = if (body.length > MAX_SCAN_CHARS) body.substring(0, MAX_SCAN_CHARS) else body
        val lower = scan.lowercase()
        val redirect = location?.lowercase().orEmpty()

        if (statusCode == 202 ||
            "antispider" in redirect ||
            "antispider" in lower ||
            "访问验证" in scan ||
            "安全验证" in scan
        ) {
            return ChaoxingResponseKind.VERIFICATION_REQUIRED
        }
        if (statusCode == 401 || statusCode == 403 ||
            "passport2" in redirect ||
            "passport2.chaoxing.com/login" in lower ||
            "id=\"loginform\"" in lower ||
            "id='loginform'" in lower ||
            ("id=\"phone\"" in lower && "id=\"pwd\"" in lower)
        ) {
            return ChaoxingResponseKind.AUTHENTICATION_REQUIRED
        }
        if (statusCode != 200) return ChaoxingResponseKind.UNAVAILABLE
        return ChaoxingResponseKind.OK
    }

    fun locationHeader(response: SessionHttpResponse): String? =
        response.headers.firstOrNull { it.name.equals("Location", ignoreCase = true) }?.value

    fun headerValue(headers: List<SessionHttpHeader>, name: String): String? =
        headers.firstOrNull { it.name.equals(name, ignoreCase = true) }?.value
}
