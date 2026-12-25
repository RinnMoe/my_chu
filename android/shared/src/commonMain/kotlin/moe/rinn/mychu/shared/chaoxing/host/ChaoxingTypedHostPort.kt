package moe.rinn.mychu.shared.chaoxing.host

/**
 * Default-off registration gate for Chaoxing typed host bridge. Not wired into
 * SharedAppContainer/AppContainer/MainActivity in this batch.
 */
object ChaoxingSessionHostGate {
    const val DEFAULT_ENABLED: Boolean = false
    const val PROTOCOL_VERSION: Long = 1L

    fun isRegistrationAllowed(enabled: Boolean, buildType: String): Boolean =
        enabled && buildType == "debug"
}

/**
 * Public typed Chaoxing read port. Methods expose only domain-level parameters;
 * never `providerId`, URL, HTTP method, headers, Cookie, JS or file paths.
 * All writes are forbidden (must use interactive WebView UI).
 */
interface ChaoxingTypedHostPort {
    suspend fun courses(): ChaoxingTypedReadResult
    suspend fun assignments(): ChaoxingTypedReadResult
    suspend fun exams(): ChaoxingTypedReadResult
    suspend fun noticesPage(cursor: String? = null): ChaoxingTypedReadResult
    suspend fun noticeDetail(noticeId: String): ChaoxingTypedReadResult
    suspend fun librarySeatSummary(seatKind: ChaoxingLibrarySeatKind): ChaoxingTypedReadResult

    /** Always rejected with zero network traffic on every implementation. */
    suspend fun executeWrite(): ChaoxingHostFailureCode =
        ChaoxingHostFailureCode.WRITE_FORBIDDEN_USE_WEBVIEW
}

/** Default-off port used whenever the Chaoxing host gate is not explicitly enabled. */
object DisabledChaoxingTypedHostPort : ChaoxingTypedHostPort {
    override suspend fun courses(): ChaoxingTypedReadResult =
        ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.HOST_DISABLED)

    override suspend fun assignments(): ChaoxingTypedReadResult =
        ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.HOST_DISABLED)

    override suspend fun exams(): ChaoxingTypedReadResult =
        ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.HOST_DISABLED)

    override suspend fun noticesPage(cursor: String?): ChaoxingTypedReadResult =
        ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.HOST_DISABLED)

    override suspend fun noticeDetail(noticeId: String): ChaoxingTypedReadResult =
        ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.HOST_DISABLED)

    override suspend fun librarySeatSummary(seatKind: ChaoxingLibrarySeatKind): ChaoxingTypedReadResult =
        ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.HOST_DISABLED)

    override suspend fun executeWrite(): ChaoxingHostFailureCode =
        ChaoxingHostFailureCode.WRITE_FORBIDDEN_USE_WEBVIEW
}
