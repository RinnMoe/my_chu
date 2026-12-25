package moe.rinn.mychu.shared.chaoxing.host

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import moe.rinn.mychu.shared.chaoxing.webview.ChaoxingWebViewAcquireResult
import moe.rinn.mychu.shared.chaoxing.webview.ChaoxingWebViewLeaseHandle
import moe.rinn.mychu.shared.chaoxing.webview.ChaoxingWebViewPageId

enum class ChaoxingBridgeReadKind {
    COURSES,
    ASSIGNMENTS,
    EXAMS,
    NOTICES_PAGE,
    NOTICE_DETAIL,
    LIBRARY_SEAT_SHORT,
    LIBRARY_SEAT_LONG,
}

enum class ChaoxingBridgeWebViewPage {
    LOGIN,
    COURSE_DETAIL,
    NOTICE_DETAIL,
    LIBRARY_SEAT_SHORT,
    LIBRARY_SEAT_LONG,
}

enum class ChaoxingBridgeStatus {
    OK,
    DISABLED,
    ENGINE_DETACHED,
    PROTOCOL_MISMATCH,
    INVALID_REQUEST,
    NOT_SIGNED_IN,
    AUTH_REQUIRED,
    VERIFICATION_REQUIRED,
    PRIVACY_BLOCKED,
    STALE_GUARD,
    REDIRECT_REJECTED,
    WRITE_FORBIDDEN,
    WEBVIEW_UNAVAILABLE,
    FAILED,
}

data class ChaoxingBridgeStatusSummary(
    val enabled: Boolean,
    val privacyBlocked: Boolean,
    val readOperationCount: Int = 6,
    val webViewPageCount: Int = 5,
)

data class ChaoxingBridgeReadSummary(
    val status: ChaoxingBridgeStatus,
    val code: String? = null,
    val readKind: ChaoxingBridgeReadKind,
    val itemCount: Int? = null,
    val hasNextPage: Boolean = false,
)

data class ChaoxingBridgeWebViewLeaseSummary(
    val status: ChaoxingBridgeStatus,
    val code: String? = null,
    val leaseHandle: String? = null,
    val page: ChaoxingBridgeWebViewPage,
)

/**
 * Sanitized platform-facing port consumed by the debug/test-only `:app` Pigeon
 * adapter. Never exposes `providerId`, URLs, headers, Cookies, JS or stack traces.
 */
interface ChaoxingIsolatedPlatformPort {
    val isEnabled: Boolean

    fun statusSummary(): ChaoxingBridgeStatusSummary

    suspend fun executeTypedRead(
        engineBindingId: String,
        kind: ChaoxingBridgeReadKind,
        argument: String? = null,
    ): ChaoxingBridgeReadSummary

    suspend fun acquireWebViewLease(
        engineBindingId: String,
        page: ChaoxingBridgeWebViewPage,
        noticeId: String? = null,
    ): ChaoxingBridgeWebViewLeaseSummary

    suspend fun revokeWebViewLease(
        engineBindingId: String,
        leaseHandle: String,
        page: ChaoxingBridgeWebViewPage,
    ): ChaoxingBridgeWebViewLeaseSummary

    suspend fun detachEngine(engineBindingId: String): Boolean

    suspend fun close(): Boolean
}

object DisabledChaoxingIsolatedPlatformPort : ChaoxingIsolatedPlatformPort {
    override val isEnabled: Boolean = false

    override fun statusSummary(): ChaoxingBridgeStatusSummary = ChaoxingBridgeStatusSummary(
        enabled = false,
        privacyBlocked = false,
    )

    override suspend fun executeTypedRead(
        engineBindingId: String,
        kind: ChaoxingBridgeReadKind,
        argument: String?,
    ): ChaoxingBridgeReadSummary = ChaoxingBridgeReadSummary(
        status = ChaoxingBridgeStatus.DISABLED,
        code = "CHAOXING_SESSION_DISABLED",
        readKind = kind,
    )

    override suspend fun acquireWebViewLease(
        engineBindingId: String,
        page: ChaoxingBridgeWebViewPage,
        noticeId: String?,
    ): ChaoxingBridgeWebViewLeaseSummary = ChaoxingBridgeWebViewLeaseSummary(
        status = ChaoxingBridgeStatus.DISABLED,
        code = "CHAOXING_SESSION_DISABLED",
        page = page,
    )

    override suspend fun revokeWebViewLease(
        engineBindingId: String,
        leaseHandle: String,
        page: ChaoxingBridgeWebViewPage,
    ): ChaoxingBridgeWebViewLeaseSummary = ChaoxingBridgeWebViewLeaseSummary(
        status = ChaoxingBridgeStatus.DISABLED,
        code = "CHAOXING_SESSION_DISABLED",
        page = page,
    )

    override suspend fun detachEngine(engineBindingId: String): Boolean = true

    override suspend fun close(): Boolean = true
}

/**
 * Isolated Chaoxing platform bridge implementing [ChaoxingTypedHostPort] and
 * [ChaoxingIsolatedPlatformPort]. Guarded by [ChaoxingSessionHostGate] (default
 * disabled; only `debug` may enable).
 */
internal class ChaoxingIsolatedPlatformBridge(
    private val composition: ChaoxingIsolatedHostComposition,
    private val enabled: Boolean = ChaoxingSessionHostGate.DEFAULT_ENABLED,
    private val buildType: String = "release",
) : ChaoxingTypedHostPort, ChaoxingIsolatedPlatformPort {
    private val stateMutex = Mutex()
    private val engineLeases = mutableMapOf<String, MutableSet<String>>()

    @kotlin.concurrent.Volatile
    private var closed = false

    override val isEnabled: Boolean =
        ChaoxingSessionHostGate.isRegistrationAllowed(enabled, buildType)

    override fun statusSummary(): ChaoxingBridgeStatusSummary = ChaoxingBridgeStatusSummary(
        enabled = isEnabled && !closed,
        privacyBlocked = composition.webViewLeaseBroker.privacyBlocked,
    )

    override suspend fun courses(): ChaoxingTypedReadResult =
        if (!isEnabled || closed) ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.HOST_DISABLED)
        else composition.courses()

    override suspend fun assignments(): ChaoxingTypedReadResult =
        if (!isEnabled || closed) ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.HOST_DISABLED)
        else composition.assignments()

    override suspend fun exams(): ChaoxingTypedReadResult =
        if (!isEnabled || closed) ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.HOST_DISABLED)
        else composition.exams()

    override suspend fun noticesPage(cursor: String?): ChaoxingTypedReadResult =
        if (!isEnabled || closed) ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.HOST_DISABLED)
        else composition.noticesPage(cursor)

    override suspend fun noticeDetail(noticeId: String): ChaoxingTypedReadResult =
        if (!isEnabled || closed) ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.HOST_DISABLED)
        else composition.noticeDetail(noticeId)

    override suspend fun librarySeatSummary(seatKind: ChaoxingLibrarySeatKind): ChaoxingTypedReadResult =
        if (!isEnabled || closed) ChaoxingTypedReadResult.Failed(ChaoxingHostFailureCode.HOST_DISABLED)
        else composition.librarySeatSummary(seatKind)

    override suspend fun executeTypedRead(
        engineBindingId: String,
        kind: ChaoxingBridgeReadKind,
        argument: String?,
    ): ChaoxingBridgeReadSummary {
        if (!isEnabled) {
            return ChaoxingBridgeReadSummary(
                status = ChaoxingBridgeStatus.DISABLED,
                code = "CHAOXING_SESSION_DISABLED",
                readKind = kind,
            )
        }
        if (closed || engineBindingId.isBlank()) {
            return ChaoxingBridgeReadSummary(
                status = ChaoxingBridgeStatus.ENGINE_DETACHED,
                code = "ENGINE_DETACHED",
                readKind = kind,
            )
        }
        val result = try {
            when (kind) {
                ChaoxingBridgeReadKind.COURSES -> composition.courses()
                ChaoxingBridgeReadKind.ASSIGNMENTS -> composition.assignments()
                ChaoxingBridgeReadKind.EXAMS -> composition.exams()
                ChaoxingBridgeReadKind.NOTICES_PAGE -> composition.noticesPage(argument)
                ChaoxingBridgeReadKind.NOTICE_DETAIL -> {
                    val id = argument ?: return ChaoxingBridgeReadSummary(
                        status = ChaoxingBridgeStatus.INVALID_REQUEST,
                        code = "NOTICE_ID_REQUIRED",
                        readKind = kind,
                    )
                    composition.noticeDetail(id)
                }
                ChaoxingBridgeReadKind.LIBRARY_SEAT_SHORT ->
                    composition.librarySeatSummary(ChaoxingLibrarySeatKind.SHORT)
                ChaoxingBridgeReadKind.LIBRARY_SEAT_LONG ->
                    composition.librarySeatSummary(ChaoxingLibrarySeatKind.LONG)
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: IllegalArgumentException) {
            return ChaoxingBridgeReadSummary(
                status = ChaoxingBridgeStatus.INVALID_REQUEST,
                code = "INVALID_ARGUMENT",
                readKind = kind,
            )
        } catch (_: IllegalStateException) {
            return ChaoxingBridgeReadSummary(
                status = ChaoxingBridgeStatus.FAILED,
                code = "HOST_ERROR",
                readKind = kind,
            )
        }
        return result.toSummary(kind)
    }

    override suspend fun acquireWebViewLease(
        engineBindingId: String,
        page: ChaoxingBridgeWebViewPage,
        noticeId: String?,
    ): ChaoxingBridgeWebViewLeaseSummary {
        if (!isEnabled) {
            return ChaoxingBridgeWebViewLeaseSummary(
                status = ChaoxingBridgeStatus.DISABLED,
                code = "CHAOXING_SESSION_DISABLED",
                page = page,
            )
        }
        if (closed || engineBindingId.isBlank()) {
            return ChaoxingBridgeWebViewLeaseSummary(
                status = ChaoxingBridgeStatus.ENGINE_DETACHED,
                code = "ENGINE_DETACHED",
                page = page,
            )
        }
        if (composition.isGlobalPrivacyBlocked() || composition.webViewLeaseBroker.privacyBlocked) {
            return ChaoxingBridgeWebViewLeaseSummary(
                status = ChaoxingBridgeStatus.PRIVACY_BLOCKED,
                code = "PRIVACY_BLOCKED",
                page = page,
            )
        }
        return when (val acquired = composition.webViewLeaseBroker.acquire(page.toPageId(), noticeId)) {
            is ChaoxingWebViewAcquireResult.Granted -> {
                val registered = stateMutex.withLock {
                    if (closed) {
                        false
                    } else {
                        engineLeases.getOrPut(engineBindingId) { mutableSetOf() }.add(acquired.handle.token)
                        true
                    }
                }
                if (!registered) {
                    withContext(NonCancellable) {
                        composition.webViewLeaseBroker.revoke(acquired.handle)
                    }
                    ChaoxingBridgeWebViewLeaseSummary(
                        status = ChaoxingBridgeStatus.ENGINE_DETACHED,
                        code = "ENGINE_DETACHED",
                        page = page,
                    )
                } else {
                    ChaoxingBridgeWebViewLeaseSummary(
                        status = ChaoxingBridgeStatus.OK,
                        leaseHandle = acquired.handle.token,
                        page = page,
                    )
                }
            }
            is ChaoxingWebViewAcquireResult.Rejected -> {
                val status = if (acquired.code == "PRIVACY_BLOCKED" ||
                    composition.webViewLeaseBroker.privacyBlocked
                ) {
                    ChaoxingBridgeStatus.PRIVACY_BLOCKED
                } else {
                    ChaoxingBridgeStatus.WEBVIEW_UNAVAILABLE
                }
                ChaoxingBridgeWebViewLeaseSummary(
                    status = status,
                    code = acquired.code,
                    page = page,
                )
            }
        }
    }

    override suspend fun revokeWebViewLease(
        engineBindingId: String,
        leaseHandle: String,
        page: ChaoxingBridgeWebViewPage,
    ): ChaoxingBridgeWebViewLeaseSummary {
        if (!isEnabled) {
            return ChaoxingBridgeWebViewLeaseSummary(
                status = ChaoxingBridgeStatus.DISABLED,
                code = "CHAOXING_SESSION_DISABLED",
                page = page,
            )
        }
        val handle = try {
            ChaoxingWebViewLeaseHandle(leaseHandle)
        } catch (_: IllegalArgumentException) {
            return ChaoxingBridgeWebViewLeaseSummary(
                status = ChaoxingBridgeStatus.INVALID_REQUEST,
                code = "INVALID_LEASE_HANDLE",
                page = page,
            )
        }
        val removed = composition.webViewLeaseBroker.revoke(handle)
        stateMutex.withLock {
            engineLeases[engineBindingId]?.remove(handle.token)
        }
        return ChaoxingBridgeWebViewLeaseSummary(
            status = if (removed) ChaoxingBridgeStatus.OK else ChaoxingBridgeStatus.STALE_GUARD,
            code = if (removed) "REVOKED" else "LEASE_NOT_ACTIVE",
            page = page,
        )
    }

    override suspend fun detachEngine(engineBindingId: String): Boolean {
        val tokens = stateMutex.withLock { engineLeases.remove(engineBindingId).orEmpty() }
        var allClean = true
        for (token in tokens) {
            val handle = try {
                ChaoxingWebViewLeaseHandle(token)
            } catch (_: IllegalArgumentException) {
                continue
            }
            val revoked = try {
                composition.webViewLeaseBroker.revoke(handle)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: IllegalStateException) {
                allClean = false
                false
            }
            if (!revoked && composition.webViewLeaseBroker.cleanupFailed) {
                allClean = false
            }
        }
        return allClean
    }

    override suspend fun close(): Boolean {
        val tokens = stateMutex.withLock {
            closed = true
            val all = engineLeases.values.flatten()
            engineLeases.clear()
            all
        }
        for (token in tokens) {
            try {
                composition.webViewLeaseBroker.revoke(ChaoxingWebViewLeaseHandle(token))
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: IllegalArgumentException) {
                // Ignored: validated on acquisition.
            }
        }
        composition.close()
        return !composition.webViewLeaseBroker.cleanupFailed
    }

    private fun ChaoxingTypedReadResult.toSummary(kind: ChaoxingBridgeReadKind): ChaoxingBridgeReadSummary =
        when (this) {
            is ChaoxingTypedReadResult.Courses -> ChaoxingBridgeReadSummary(
                status = ChaoxingBridgeStatus.OK,
                readKind = kind,
                itemCount = items.size,
            )
            is ChaoxingTypedReadResult.Assignments -> ChaoxingBridgeReadSummary(
                status = ChaoxingBridgeStatus.OK,
                readKind = kind,
                itemCount = items.size,
            )
            is ChaoxingTypedReadResult.Exams -> ChaoxingBridgeReadSummary(
                status = ChaoxingBridgeStatus.OK,
                readKind = kind,
                itemCount = items.size,
            )
            is ChaoxingTypedReadResult.NoticesPage -> ChaoxingBridgeReadSummary(
                status = ChaoxingBridgeStatus.OK,
                readKind = kind,
                itemCount = page.items.size,
                hasNextPage = page.nextCursor != null,
            )
            is ChaoxingTypedReadResult.NoticeDetail -> ChaoxingBridgeReadSummary(
                status = ChaoxingBridgeStatus.OK,
                readKind = kind,
                itemCount = detail.attachments.size,
            )
            is ChaoxingTypedReadResult.LibrarySeatSummary -> ChaoxingBridgeReadSummary(
                status = ChaoxingBridgeStatus.OK,
                readKind = kind,
                itemCount = summary.reservations.size,
            )
            is ChaoxingTypedReadResult.Failed -> ChaoxingBridgeReadSummary(
                status = code.toBridgeStatus(),
                code = code.name,
                readKind = kind,
            )
        }

    private fun ChaoxingHostFailureCode.toBridgeStatus(): ChaoxingBridgeStatus = when (this) {
        ChaoxingHostFailureCode.INVALID_ARGUMENT -> ChaoxingBridgeStatus.INVALID_REQUEST
        ChaoxingHostFailureCode.NOT_SIGNED_IN -> ChaoxingBridgeStatus.NOT_SIGNED_IN
        ChaoxingHostFailureCode.AUTHENTICATION_REQUIRED -> ChaoxingBridgeStatus.AUTH_REQUIRED
        ChaoxingHostFailureCode.VERIFICATION_REQUIRED -> ChaoxingBridgeStatus.VERIFICATION_REQUIRED
        ChaoxingHostFailureCode.PROTOCOL_REJECTED -> ChaoxingBridgeStatus.VERIFICATION_REQUIRED
        ChaoxingHostFailureCode.UNAVAILABLE -> ChaoxingBridgeStatus.FAILED
        ChaoxingHostFailureCode.PRIVACY_BLOCKED -> ChaoxingBridgeStatus.PRIVACY_BLOCKED
        ChaoxingHostFailureCode.STALE_GUARD -> ChaoxingBridgeStatus.STALE_GUARD
        ChaoxingHostFailureCode.REDIRECT_REJECTED -> ChaoxingBridgeStatus.REDIRECT_REJECTED
        ChaoxingHostFailureCode.WRITE_FORBIDDEN_USE_WEBVIEW -> ChaoxingBridgeStatus.WRITE_FORBIDDEN
        ChaoxingHostFailureCode.HOST_DISABLED -> ChaoxingBridgeStatus.DISABLED
    }

    private fun ChaoxingBridgeWebViewPage.toPageId(): ChaoxingWebViewPageId = when (this) {
        ChaoxingBridgeWebViewPage.LOGIN -> ChaoxingWebViewPageId.LOGIN
        ChaoxingBridgeWebViewPage.COURSE_DETAIL -> ChaoxingWebViewPageId.COURSE_DETAIL
        ChaoxingBridgeWebViewPage.NOTICE_DETAIL -> ChaoxingWebViewPageId.NOTICE_DETAIL
        ChaoxingBridgeWebViewPage.LIBRARY_SEAT_SHORT -> ChaoxingWebViewPageId.LIBRARY_SEAT_SHORT
        ChaoxingBridgeWebViewPage.LIBRARY_SEAT_LONG -> ChaoxingWebViewPageId.LIBRARY_SEAT_LONG
    }
}
