package moe.rinn.mychu.shared.campus.s3

import moe.rinn.mychu.shared.campus.transport.CampusSessionProvider
import moe.rinn.mychu.shared.session.core.SessionHttpMethod
import moe.rinn.mychu.shared.session.core.SessionNetworkTarget
import moe.rinn.mychu.shared.session.core.SessionOperationContract
import moe.rinn.mychu.shared.session.core.SessionOperationEffect
import moe.rinn.mychu.shared.session.core.SessionScopeGuard
import moe.rinn.mychu.shared.session.core.SessionUrl

/** Stable campus service identity; matches `lib/services/campus_service_id.dart`. */
@JvmInline
internal value class CampusServiceId(val value: String)

internal object CampusServices {
    val unifiedIdentity = CampusServiceId("unified-identity")
    val informationPortal = CampusServiceId("information-portal")
    val courseOnline = CampusServiceId("course-online")
    val tronclassMobile = CampusServiceId("tronclass-mobile")
    val classroomRecording = CampusServiceId("classroom-recording")
    val sportsPortal = CampusServiceId("sports-portal")
    val experimentCourseSelection = CampusServiceId("experiment-course-selection")
    val academicAffairs = CampusServiceId("academic-affairs")
    val graduateAcademicAffairs = CampusServiceId("graduate-academic-affairs")
    val campusApp = CampusServiceId("campus-app")
    val roomReservation = CampusServiceId("room-reservation")
    val roomisSchedule = CampusServiceId("roomis-schedule")
    val libraryOpac = CampusServiceId("library-opac")
    val qualityAssurance = CampusServiceId("quality-assurance")
    val mobileCampus = CampusServiceId("mobile-campus")
    val commuterBus = CampusServiceId("commuter-bus")
    val networkSelfService = CampusServiceId("network-self-service")
    val serviceHall = CampusServiceId("service-hall")

    val all: List<CampusServiceId> = listOf(
        unifiedIdentity,
        informationPortal,
        courseOnline,
        tronclassMobile,
        classroomRecording,
        sportsPortal,
        experimentCourseSelection,
        academicAffairs,
        graduateAcademicAffairs,
        campusApp,
        roomReservation,
        roomisSchedule,
        libraryOpac,
        qualityAssurance,
        mobileCampus,
        commuterBus,
        networkSelfService,
        serviceHall,
    )
}

internal enum class CampusServiceAvailability(val code: String) {
    OFFLINE_TYPED_IMPLEMENTED("offline-typed-implemented"),
    OFFLINE_WEBVIEW_IMPLEMENTED("offline-webview-implemented"),
    HOST_ROOT_IDENTITY_ONLY("host-root-identity-only"),
    UNAVAILABLE("unavailable"),
}

internal enum class CampusAuthKind {
    ROOT_PUBLIC,
    CAS,
    OIDC,
    BROWSER_RELAY,
    SAVED_PASSWORD,
    CUSTOM_BOOTSTRAP,
}

internal enum class CampusWebViewBootstrapMode {
    SERVICE_SESSION,
    BROWSER_RELAY,
    SESSION_URL,
}

internal sealed interface CampusAuthMaterializationRule {
    data object Cookie : CampusAuthMaterializationRule
    data class HeaderFromCookie(
        val headerName: String,
        val cookieName: String,
        val fallbackCookieName: String? = null,
    ) : CampusAuthMaterializationRule
    data class BearerToken(val headerName: String = "Authorization", val prefix: String = "Bearer ") :
        CampusAuthMaterializationRule
    data class JsonTokenField(
        val headerName: String,
        val path: List<String>,
    ) : CampusAuthMaterializationRule
    data class WebViewStorageSeed(
        val storageKey: String,
        val tokenField: String,
    ) : CampusAuthMaterializationRule
    data object WebViewSessionUrl : CampusAuthMaterializationRule
    data class CustomBootstrap(val id: String) : CampusAuthMaterializationRule
}

internal enum class CampusFixedScriptId {
    ROOT_IDENTITY_COOKIE_SEED,
    SERVICE_SESSION_BOOTSTRAP,
    CLASSROOM_SESSION_STORAGE_SEED,
}

internal data class CampusNavigationRuleSpec(
    val host: String,
    val pathPrefix: String,
    val schemes: Set<String> = setOf("https"),
    val port: Int = 443,
    val exact: Boolean = false,
)

internal data class CampusTypedOperationDescriptor(
    val id: String,
    val serviceId: CampusServiceId,
    val scopeKey: String,
    val method: SessionHttpMethod,
    val url: SessionUrl,
    val effect: SessionOperationEffect = SessionOperationEffect.READ_ONLY,
    val allowAuthRecoveryForReadOnlyPost: Boolean = false,
    val requestBody: String? = null,
    val fixtureOnly: Boolean = false,
    val label: String,
) {
    init {
        require(id.isNotBlank())
        require(scopeKey.startsWith("/"))
        require(effect == SessionOperationEffect.READ_ONLY) {
            "S3 catalog exposes only reviewed read operations; writes need a dedicated approved write descriptor"
        }
        require(effect == SessionOperationEffect.NON_IDEMPOTENT_WRITE || method.isReadSafeMethod ||
            (method == SessionHttpMethod.POST && fixtureOnly && !allowAuthRecoveryForReadOnlyPost))
        require(!allowAuthRecoveryForReadOnlyPost) {
            "read-only POST auth replay is not approved in this batch"
        }
    }
}

internal data class CampusServiceDescriptor(
    val id: CampusServiceId,
    val label: String,
    val hosts: List<String>,
    val port: Int? = null,
    val scheme: String = "https",
    val scopeKey: String = "/",
    val additionalScopeKeys: Set<String> = emptySet(),
    val exactExchangePaths: Set<String> = emptySet(),
    val sessionRefreshAfterMs: Long? = null,
    val routeIdentitySpecific: Boolean = false,
    val authKind: CampusAuthKind,
    val bootstrapMode: CampusWebViewBootstrapMode? = null,
    val webViewEntryUrl: SessionUrl? = null,
    val materializations: List<CampusAuthMaterializationRule> = listOf(CampusAuthMaterializationRule.Cookie),
    val serializationKey: String? = null,
    val closeConnection: Boolean = false,
    val postExchangeSettleMs: Long = 0L,
    val replaySafePostPaths: Set<String> = emptySet(),
    val availability: CampusServiceAvailability,
    val unavailableReason: String? = null,
    val operations: List<CampusTypedOperationDescriptor> = emptyList(),
    val navigationRules: List<CampusNavigationRuleSpec> = emptyList(),
    val fixedScripts: List<CampusFixedScriptId> = emptyList(),
) {
    init {
        require(hosts.isNotEmpty())
        require(hosts.all { it == it.lowercase() && it.endsWith(".chd.edu.cn") })
        require(hosts.none { it.endsWith("chaoxing.com") })
        require(scopeKey.startsWith("/"))
        require(additionalScopeKeys.all { it.startsWith("/") })
        require(exactExchangePaths.all { it.startsWith("/") })
        require(sessionRefreshAfterMs == null || sessionRefreshAfterMs > 0L)
        require(availability != CampusServiceAvailability.UNAVAILABLE || unavailableReason != null)
        require(operations.all { op -> op.serviceId == id && (scheme == "https" || op.url.scheme != "https") })
    }

    fun allowsScopeKey(scopeKey: String): Boolean =
        scopeKey == this.scopeKey || scopeKey in additionalScopeKeys
}

internal data class CampusAvailabilityRow(
    val serviceId: CampusServiceId,
    val label: String,
    val availability: CampusServiceAvailability,
    val reason: String?,
    val operationIds: List<String>,
)

/**
 * S3's first reviewed batch. All 18 Dart services are explicitly classified;
 * only services whose offline typed/auth fixture has been reviewed are
 * executable. Plaintext endpoints are deliberately not approved even when
 * Dart used them; they stay unavailable until a separate host-approved policy
 * exists.
 */
internal object CampusServiceCatalog {
    private fun url(raw: String): SessionUrl =
        requireNotNull(SessionUrl.parse(raw)) { "invalid campus catalog URL: $raw" }

    private fun read(
        id: String,
        service: CampusServiceId,
        scope: String,
        method: SessionHttpMethod,
        rawUrl: String,
        label: String,
        allowAuthRecoveryForReadOnlyPost: Boolean = false,
        fixtureOnly: Boolean = false,
    ) = CampusTypedOperationDescriptor(
        id = id,
        serviceId = service,
        scopeKey = scope,
        method = method,
        url = url(rawUrl),
        allowAuthRecoveryForReadOnlyPost = allowAuthRecoveryForReadOnlyPost,
        fixtureOnly = fixtureOnly,
        label = label,
    )

    private val rootAuthNavigation = listOf(
        CampusNavigationRuleSpec("ids.chd.edu.cn", "/authserver/"),
        CampusNavigationRuleSpec("identity.chd.edu.cn", "/auth/realms/chd/"),
    )

    val all: List<CampusServiceDescriptor> = listOf(
        CampusServiceDescriptor(
            id = CampusServices.unifiedIdentity,
            label = "统一身份认证",
            hosts = listOf("ids.chd.edu.cn", "identity.chd.edu.cn"),
            authKind = CampusAuthKind.ROOT_PUBLIC,
            bootstrapMode = CampusWebViewBootstrapMode.BROWSER_RELAY,
            webViewEntryUrl = url("https://ids.chd.edu.cn/authserver/"),
            navigationRules = rootAuthNavigation,
            fixedScripts = emptyList(),
            availability = CampusServiceAvailability.HOST_ROOT_IDENTITY_ONLY,
            unavailableReason = "root identity is host-owned by S1/CAS-OIDC host; no business HTTP operation",
        ),
        CampusServiceDescriptor(
            id = CampusServices.informationPortal,
            label = "信息门户",
            hosts = listOf("portal.chd.edu.cn"),
            additionalScopeKeys = setOf("/qljfwapp/"),
            exactExchangePaths = setOf("/qljfwapp/"),
            sessionRefreshAfterMs = 24L * 60L * 60L * 1_000L,
            routeIdentitySpecific = true,
            authKind = CampusAuthKind.CAS,
            operations = listOf(
                read(
                    "information-portal.current-user",
                    CampusServices.informationPortal,
                    "/",
                    SessionHttpMethod.GET,
                    "https://portal.chd.edu.cn/getLoginUser",
                    "当前登录用户",
                ),
            ),
            availability = CampusServiceAvailability.OFFLINE_TYPED_IMPLEMENTED,
        ),
        CampusServiceDescriptor(
            id = CampusServices.courseOnline,
            label = "畅课",
            hosts = listOf("course-online.chd.edu.cn"),
            authKind = CampusAuthKind.CAS,
            materializations = listOf(
                CampusAuthMaterializationRule.Cookie,
                CampusAuthMaterializationRule.HeaderFromCookie(
                    headerName = "x-session-id",
                    cookieName = "sessionid",
                    fallbackCookieName = "session_id",
                ),
            ),
            replaySafePostPaths = setOf("/api/my-courses"),
            operations = listOf(
                read(
                    "course-online.profile",
                    CampusServices.courseOnline,
                    "/",
                    SessionHttpMethod.GET,
                    "https://course-online.chd.edu.cn/api/profile",
                    "个人信息",
                ),
                read(
                    "course-online.my-courses",
                    CampusServices.courseOnline,
                    "/",
                    SessionHttpMethod.POST,
                    "https://course-online.chd.edu.cn/api/my-courses",
                    "我的课程（只读 POST）",
                    fixtureOnly = true,
                ),
            ),
            availability = CampusServiceAvailability.OFFLINE_TYPED_IMPLEMENTED,
        ),
        CampusServiceDescriptor(
            id = CampusServices.tronclassMobile,
            label = "畅课移动端",
            hosts = listOf("mobile2.chd.edu.cn"),
            authKind = CampusAuthKind.BROWSER_RELAY,
            bootstrapMode = CampusWebViewBootstrapMode.BROWSER_RELAY,
            webViewEntryUrl = url("https://mobile2.chd.edu.cn/"),
            materializations = emptyList(),
            availability = CampusServiceAvailability.OFFLINE_WEBVIEW_IMPLEMENTED,
            navigationRules = listOf(CampusNavigationRuleSpec("mobile2.chd.edu.cn", "/", exact = true)),
            fixedScripts = listOf(CampusFixedScriptId.ROOT_IDENTITY_COOKIE_SEED),
        ),
        CampusServiceDescriptor(
            id = CampusServices.classroomRecording,
            label = "课堂实录",
            hosts = listOf("zlb.chd.edu.cn"),
            authKind = CampusAuthKind.CAS,
            materializations = listOf(
                CampusAuthMaterializationRule.Cookie,
                CampusAuthMaterializationRule.JsonTokenField("jwt-token", listOf("result", "jwt_token")),
                CampusAuthMaterializationRule.WebViewStorageSeed(
                    "jy-mobile-resourcemanage-ui_UserState",
                    "token",
                ),
            ),
            availability = CampusServiceAvailability.UNAVAILABLE,
            unavailableReason = "offline token-exchange and WebView storage seed fixture not implemented in this batch",
        ),
        CampusServiceDescriptor(
            id = CampusServices.sportsPortal,
            label = "长大体育",
            hosts = listOf("stuh5.chd.edu.cn"),
            authKind = CampusAuthKind.BROWSER_RELAY,
            bootstrapMode = CampusWebViewBootstrapMode.BROWSER_RELAY,
            webViewEntryUrl = url("https://stuh5.chd.edu.cn/"),
            materializations = emptyList(),
            availability = CampusServiceAvailability.OFFLINE_WEBVIEW_IMPLEMENTED,
            navigationRules = listOf(CampusNavigationRuleSpec("stuh5.chd.edu.cn", "/", exact = true)),
            fixedScripts = listOf(CampusFixedScriptId.ROOT_IDENTITY_COOKIE_SEED),
        ),
        CampusServiceDescriptor(
            id = CampusServices.experimentCourseSelection,
            label = "实验选课",
            hosts = listOf("chdsyxk.chd.edu.cn"),
            port = 8088,
            scheme = "http",
            authKind = CampusAuthKind.BROWSER_RELAY,
            bootstrapMode = CampusWebViewBootstrapMode.BROWSER_RELAY,
            webViewEntryUrl = url("http://chdsyxk.chd.edu.cn:8088/apk/App/Customer/index/index.html"),
            materializations = emptyList(),
            availability = CampusServiceAvailability.UNAVAILABLE,
            unavailableReason = "Dart endpoint is plaintext HTTP :8088; no HTTP exception is approved",
        ),
        CampusServiceDescriptor(
            id = CampusServices.academicAffairs,
            label = "本科教务",
            hosts = listOf("bkjw.chd.edu.cn"),
            scheme = "http",
            routeIdentitySpecific = true,
            authKind = CampusAuthKind.CAS,
            serializationKey = "academic-affairs",
            closeConnection = true,
            postExchangeSettleMs = 1_200L,
            availability = CampusServiceAvailability.UNAVAILABLE,
            unavailableReason = "Dart endpoint is plaintext HTTP bkjw.chd.edu.cn; no HTTP exception is approved",
        ),
        CampusServiceDescriptor(
            id = CampusServices.graduateAcademicAffairs,
            label = "研究生教务",
            hosts = listOf("yjs.chd.edu.cn"),
            scopeKey = "/py",
            sessionRefreshAfterMs = 3L * 60L * 60L * 1_000L,
            routeIdentitySpecific = true,
            authKind = CampusAuthKind.CAS,
            serializationKey = "graduate-academic-affairs",
            closeConnection = true,
            postExchangeSettleMs = 1_200L,
            operations = listOf(
                read(
                    "graduate-academic.schedule",
                    CampusServices.graduateAcademicAffairs,
                    "/py",
                    SessionHttpMethod.GET,
                    "https://yjs.chd.edu.cn/py/page/student/grkcb.htm",
                    "研究生课表",
                ),
                read(
                    "graduate-academic.exams",
                    CampusServices.graduateAcademicAffairs,
                    "/py",
                    SessionHttpMethod.GET,
                    "https://yjs.chd.edu.cn/py/page/student/grksap.htm",
                    "研究生考试",
                ),
                read(
                    "graduate-academic.grades",
                    CampusServices.graduateAcademicAffairs,
                    "/py",
                    SessionHttpMethod.GET,
                    "https://yjs.chd.edu.cn/py/page/student/cjgrcx.htm",
                    "研究生成绩",
                ),
            ),
            availability = CampusServiceAvailability.OFFLINE_TYPED_IMPLEMENTED,
        ),
        CampusServiceDescriptor(
            id = CampusServices.campusApp,
            label = "移动校园应用",
            hosts = listOf("gwwzxy.chd.edu.cn"),
            authKind = CampusAuthKind.CAS,
            materializations = listOf(
                CampusAuthMaterializationRule.Cookie,
                CampusAuthMaterializationRule.HeaderFromCookie("JWSESSION", "JWSESSION"),
            ),
            replaySafePostPaths = setOf("/basicinfo/mobile/home/getHomeApps"),
            operations = listOf(
                read(
                    "campus-app.home-apps",
                    CampusServices.campusApp,
                    "/",
                    SessionHttpMethod.POST,
                    "https://gwwzxy.chd.edu.cn/basicinfo/mobile/home/getHomeApps?env=0",
                    "首页应用（只读 POST）",
                    fixtureOnly = true,
                ),
            ),
            availability = CampusServiceAvailability.UNAVAILABLE,
            unavailableReason = "only reviewed operation is a read-only POST; auth replay is not approved and S2 contract cannot mark no-retry POST executable",
        ),
        CampusServiceDescriptor(
            id = CampusServices.roomReservation,
            label = "教室预约",
            hosts = listOf("roomis.chd.edu.cn"),
            authKind = CampusAuthKind.OIDC,
            availability = CampusServiceAvailability.UNAVAILABLE,
            unavailableReason = "OIDC redirect-cookie reservation flow is not implemented in this batch",
        ),
        CampusServiceDescriptor(
            id = CampusServices.roomisSchedule,
            label = "ROOMIS 排程",
            hosts = listOf("roomis-api.chd.edu.cn", "roomis-mobile.chd.edu.cn"),
            sessionRefreshAfterMs = 30L * 60L * 1_000L,
            authKind = CampusAuthKind.OIDC,
            materializations = listOf(CampusAuthMaterializationRule.BearerToken()),
            operations = listOf(
                read(
                    "roomis-schedule.self",
                    CampusServices.roomisSchedule,
                    "/",
                    SessionHttpMethod.GET,
                    "https://roomis-api.chd.edu.cn/api/users/self/schedules",
                    "我的排程",
                ),
            ),
            availability = CampusServiceAvailability.OFFLINE_TYPED_IMPLEMENTED,
        ),
        CampusServiceDescriptor(
            id = CampusServices.libraryOpac,
            label = "图书馆 OPAC",
            hosts = listOf("opac.chd.edu.cn"),
            scheme = "http",
            authKind = CampusAuthKind.CAS,
            availability = CampusServiceAvailability.UNAVAILABLE,
            unavailableReason = "Dart endpoint is plaintext HTTP opac.chd.edu.cn; no HTTP exception is approved",
        ),
        CampusServiceDescriptor(
            id = CampusServices.qualityAssurance,
            label = "教学评价",
            hosts = listOf("jxzlpj.chd.edu.cn"),
            port = 8080,
            authKind = CampusAuthKind.CAS,
            materializations = listOf(CampusAuthMaterializationRule.WebViewSessionUrl),
            bootstrapMode = CampusWebViewBootstrapMode.SESSION_URL,
            availability = CampusServiceAvailability.UNAVAILABLE,
            unavailableReason = "session-URL CAS capture/materialization and host WebView handoff not implemented",
        ),
        CampusServiceDescriptor(
            id = CampusServices.mobileCampus,
            label = "移动校园",
            hosts = listOf("app.chd.edu.cn"),
            authKind = CampusAuthKind.CUSTOM_BOOTSTRAP,
            materializations = listOf(CampusAuthMaterializationRule.CustomBootstrap("mobile-campus-wma-sdk-skiplogin")),
            availability = CampusServiceAvailability.UNAVAILABLE,
            unavailableReason = "WMA/SDK/skipLogin custom token exchange not implemented",
        ),
        CampusServiceDescriptor(
            id = CampusServices.commuterBus,
            label = "教职工班车",
            hosts = listOf("bus.chd.edu.cn"),
            authKind = CampusAuthKind.CAS,
            materializations = listOf(
                CampusAuthMaterializationRule.Cookie,
                CampusAuthMaterializationRule.BearerToken(),
            ),
            bootstrapMode = CampusWebViewBootstrapMode.SESSION_URL,
            availability = CampusServiceAvailability.UNAVAILABLE,
            unavailableReason = "access_token redirect capture and session-URL WebView bootstrap not implemented",
        ),
        CampusServiceDescriptor(
            id = CampusServices.networkSelfService,
            label = "校园网自助服务",
            hosts = listOf("wlfw.chd.edu.cn"),
            port = 8800,
            authKind = CampusAuthKind.SAVED_PASSWORD,
            availability = CampusServiceAvailability.UNAVAILABLE,
            unavailableReason = "saved-password login and local captcha OCR are not implemented; no credentials consumed",
        ),
        CampusServiceDescriptor(
            id = CampusServices.serviceHall,
            label = "办事服务大厅",
            hosts = listOf("service.chd.edu.cn"),
            authKind = CampusAuthKind.BROWSER_RELAY,
            bootstrapMode = CampusWebViewBootstrapMode.BROWSER_RELAY,
            webViewEntryUrl = url("https://service.chd.edu.cn/"),
            materializations = emptyList(),
            availability = CampusServiceAvailability.OFFLINE_WEBVIEW_IMPLEMENTED,
            navigationRules = listOf(
                CampusNavigationRuleSpec("service.chd.edu.cn", "/", exact = true),
                CampusNavigationRuleSpec("service.chd.edu.cn", "/fe/taskCenter/one/application", exact = true),
            ),
            fixedScripts = listOf(CampusFixedScriptId.ROOT_IDENTITY_COOKIE_SEED),
        ),
    )

    private val byId: Map<CampusServiceId, CampusServiceDescriptor> = all.associateBy { it.id }
    private val operationsById: Map<String, Pair<CampusServiceDescriptor, CampusTypedOperationDescriptor>> =
        all.flatMap { service -> service.operations.map { op -> op.id to (service to op) } }.toMap()

    init {
        require(all.map { it.id }.toSet() == CampusServices.all.toSet())
        require(all.size == CampusServices.all.size)
        require(operationsById.size == all.sumOf { it.operations.size })
    }

    fun descriptor(serviceId: CampusServiceId): CampusServiceDescriptor? = byId[serviceId]

    fun descriptorByHost(host: String): CampusServiceDescriptor? =
        all.firstOrNull { service -> host.lowercase() in service.hosts }

    fun operation(id: String): CampusTypedOperationDescriptor? = operationsById[id]?.second

    fun serviceForOperation(id: String): CampusServiceDescriptor? = operationsById[id]?.first

    fun availabilityMatrix(): List<CampusAvailabilityRow> = all.map { service ->
        CampusAvailabilityRow(
            serviceId = service.id,
            label = service.label,
            availability = service.availability,
            reason = service.unavailableReason,
            operationIds = service.operations.map { it.id },
        )
    }

    fun networkTargets(): List<SessionNetworkTarget> = all.flatMap { service ->
        service.operations.filter { it.url.scheme == "https" && !it.fixtureOnly }.groupBy { it.url.host }.flatMap { (_, operations) ->
            operations.groupBy { it.url.path }.map { (path, samePath) ->
                val first = samePath.first()
                SessionNetworkTarget(
                    providerId = CampusSessionProvider.id,
                    serviceId = first.serviceId.value,
                    scheme = "https",
                    host = first.url.host,
                    port = first.url.port,
                    pathPrefix = path,
                    allowedMethods = samePath.map { it.method }.toSet(),
                )
            }
        }
    }

    fun navigationRulesFor(service: CampusServiceDescriptor): List<CampusNavigationRuleSpec> {
        if (service.bootstrapMode == null) return emptyList()
        return (service.navigationRules + rootAuthNavigation).distinctBy { it.host to it.pathPrefix }
    }

    fun contractFor(operationId: String, guard: SessionScopeGuard): SessionOperationContract? {
        val (service, operation) = operationsById[operationId] ?: return null
        if (service.availability == CampusServiceAvailability.UNAVAILABLE || operation.fixtureOnly) return null
        if (operation.serviceId.value != guard.serviceId || operation.scopeKey != guard.scopeKey) return null
        return SessionOperationContract(
            key = guard.operationKey,
            effect = operation.effect,
            method = operation.method,
            target = operation.url,
            allowAuthRecoveryForReadOnlyPost = operation.allowAuthRecoveryForReadOnlyPost,
        )
    }
}
