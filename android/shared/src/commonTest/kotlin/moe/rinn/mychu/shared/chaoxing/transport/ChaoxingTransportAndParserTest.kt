package moe.rinn.mychu.shared.chaoxing.transport

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.runBlocking
import moe.rinn.mychu.shared.chaoxing.authority.ChaoxingSessionProvider
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingHostFailureCode
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingLibrarySeatKind
import moe.rinn.mychu.shared.session.core.SessionCookieJar
import moe.rinn.mychu.shared.session.core.SessionCookieCommitResult
import moe.rinn.mychu.shared.session.core.SessionCookieIdentity
import moe.rinn.mychu.shared.session.core.SessionCookieRejectReason
import moe.rinn.mychu.shared.session.core.SessionHttpHeader
import moe.rinn.mychu.shared.session.core.SessionHttpMethod
import moe.rinn.mychu.shared.session.core.SessionHttpResponse
import moe.rinn.mychu.shared.session.core.SessionNetworkDecision
import moe.rinn.mychu.shared.session.core.SessionNetworkRejectReason
import moe.rinn.mychu.shared.session.core.SessionOperationContract
import moe.rinn.mychu.shared.session.core.SessionOperationEffect
import moe.rinn.mychu.shared.session.core.SessionReadClassification
import moe.rinn.mychu.shared.session.core.SessionReadOperation
import moe.rinn.mychu.shared.session.core.SessionReadOutcome
import moe.rinn.mychu.shared.session.core.SessionRequestFailureReason
import moe.rinn.mychu.shared.session.core.SessionScopeGuard
import moe.rinn.mychu.shared.session.core.SessionSetCookieEvent
import moe.rinn.mychu.shared.session.core.SessionTransportOutcome
import moe.rinn.mychu.shared.session.core.SessionUrl
import moe.rinn.mychu.shared.session.core.AtomicGuardAuthority
import moe.rinn.mychu.shared.session.core.ScriptedTransport
import moe.rinn.mychu.shared.session.core.SessionConcurrencyGovernor
import moe.rinn.mychu.shared.session.core.SessionReconciliationLedger
import moe.rinn.mychu.shared.session.core.SessionRequestEngine

class ChaoxingTransportAndParserTest {
    private fun guard(
        serviceId: String,
        scopeKey: String = "/",
        accountKey: String = "chaoxing-uid:123456",
    ) = SessionScopeGuard(
        providerId = ChaoxingSessionProvider.id,
        processBootId = "boot",
        ownerTag = "KMP",
        ownerGeneration = 1L,
        accountKey = accountKey,
        identityEpoch = "epoch-1",
        accountRevision = 1L,
        privacyEpoch = 0L,
        serviceId = serviceId,
        scopeKey = scopeKey,
        serviceGeneration = 1L,
        routeGeneration = 0L,
        cacheGeneration = 0L,
    )

    @Test
    fun catalogHasZeroExceptionsZeroWritesAndReadOnlyPostRules() = runBlocking {
        val policy = ChaoxingServiceCatalog.networkPolicy()
        assertEquals(16, ChaoxingServiceCatalog.NOTICE_LIST_FORM_FIELD_COUNT)
        val fields = ChaoxingServiceCatalog.buildNoticeListFormFields("cur-1", 2026)
        assertEquals(16, fields.size)
        assertEquals("2", fields["type"])
        assertEquals("cur-1", fields["lastValue"])
        assertEquals("2026", fields["year"])
        assertEquals("0", fields["queryFolderNoticePrevYear"])
        val bodyText = ChaoxingServiceCatalog.buildNoticeListFormBody(null, 2026).decodeToString()
        assertEquals(15, bodyText.count { it == '&' })
        assertTrue(bodyText.contains("lastValue="))

        // Notices POST is read-only but never auth-replayed.
        val postGuard = guard("chaoxing-notices")
        val postContract = ChaoxingServiceCatalog.contractFor(
            ChaoxingOperationId.NOTICES_PAGE,
            postGuard,
            ChaoxingServiceCatalog.noticesPageUrl,
        )
        assertEquals(SessionOperationEffect.READ_ONLY, postContract.effect)
        assertEquals(SessionHttpMethod.POST, postContract.method)
        assertTrue(postContract.allowReadOnlyPost)
        assertFalse(postContract.allowAuthRecoveryForReadOnlyPost)

        // Read-only POST without allowReadOnlyPost is rejected by S2 contract.
        assertFailsWith<IllegalArgumentException> {
            SessionOperationContract(
                key = postGuard.operationKey,
                effect = SessionOperationEffect.READ_ONLY,
                method = SessionHttpMethod.POST,
                target = ChaoxingServiceCatalog.noticesPageUrl,
                allowReadOnlyPost = false,
                allowAuthRecoveryForReadOnlyPost = false,
            )
        }
        // Backward compatibility: old callers passing only allowAuthRecoveryForReadOnlyPost=true still work.
        val legacyPost = SessionOperationContract(
            key = postGuard.operationKey,
            effect = SessionOperationEffect.READ_ONLY,
            method = SessionHttpMethod.POST,
            target = ChaoxingServiceCatalog.noticesPageUrl,
            allowAuthRecoveryForReadOnlyPost = true,
        )
        assertTrue(legacyPost.allowReadOnlyPost)

        // Plaintext HTTP has zero exceptions.
        val httpUrl = SessionUrl.parse("http://mooc1-api.chaoxing.com/mycourse/backclazzdata")!!
        assertEquals(
            SessionNetworkDecision.Rejected(SessionNetworkRejectReason.HTTPS_REQUIRED),
            policy.evaluate(httpUrl, SessionHttpMethod.GET, ChaoxingServiceId.COURSES.value),
        )
        // Zero write methods in targets and zero submit/cancel/reserve mutation paths.
        for (method in listOf(SessionHttpMethod.POST, SessionHttpMethod.PUT, SessionHttpMethod.DELETE)) {
            assertTrue(
                policy.evaluate(
                    SessionUrl.parse("https://reserve.chaoxing.com/data/apps/seatengine/index")!!,
                    method,
                    ChaoxingServiceId.LIBRARY_SEAT.value,
                ) is SessionNetworkDecision.Rejected,
            )
            assertTrue(
                policy.evaluate(
                    SessionUrl.parse("https://mooc1-api.chaoxing.com/mycourse/backclazzdata")!!,
                    method,
                    ChaoxingServiceId.COURSES.value,
                ) is SessionNetworkDecision.Rejected,
            )
        }

        // End-to-end engine evidence: POST noticesPage is sent ONCE on 401 and 3xx is hard rejected.
        val jar = SessionCookieJar(ChaoxingSessionProvider.id, rootCookieDomains = emptySet())
        val transport = ScriptedTransport()
        transport.handler = { SessionTransportOutcome.Response(SessionHttpResponse(401, emptyList(), byteArrayOf())) }
        val engine = SessionRequestEngine(
            providerId = ChaoxingSessionProvider.id,
            dispatchAuthority = AtomicGuardAuthority(postGuard),
            networkPolicy = policy,
            cookieJar = jar,
            governor = SessionConcurrencyGovernor(),
            transport = transport,
            reconciliationLedger = SessionReconciliationLedger(ChaoxingSessionProvider.id),
        )
        val outcome401 = engine.executeRead(
            SessionReadOperation(postContract),
            materialize = { _, _ ->
                moe.rinn.mychu.shared.session.core.SessionReadAttempt(
                    guard = postGuard,
                    request = moe.rinn.mychu.shared.session.core.SessionHttpRequest(
                        providerId = postGuard.providerId,
                        serviceId = postGuard.serviceId,
                        scopeKey = postGuard.scopeKey,
                        method = SessionHttpMethod.POST,
                        url = ChaoxingServiceCatalog.noticesPageUrl,
                        body = ChaoxingServiceCatalog.buildNoticeListFormBody(null, 2026),
                    ),
                )
            },
            classifyResponse = { ChaoxingResponseClassifier.classify(it) },
        )
        assertEquals(SessionReadOutcome.Failed(SessionRequestFailureReason.AUTHENTICATION_REQUIRED, 1), outcome401)
        assertEquals(1, transport.requests.size)

        transport.requests.clear()
        transport.handler = {
            SessionTransportOutcome.Response(
                SessionHttpResponse(302, listOf(SessionHttpHeader("Location", "https://passport2.chaoxing.com/login")), byteArrayOf()),
            )
        }
        val outcome302 = engine.executeRead(
            SessionReadOperation(postContract),
            materialize = { _, _ ->
                moe.rinn.mychu.shared.session.core.SessionReadAttempt(
                    guard = postGuard,
                    request = moe.rinn.mychu.shared.session.core.SessionHttpRequest(
                        providerId = postGuard.providerId,
                        serviceId = postGuard.serviceId,
                        scopeKey = postGuard.scopeKey,
                        method = SessionHttpMethod.POST,
                        url = ChaoxingServiceCatalog.noticesPageUrl,
                    ),
                )
            },
            classifyResponse = { ChaoxingResponseClassifier.classify(it) },
        )
        assertEquals(SessionReadOutcome.Failed(SessionRequestFailureReason.REDIRECT_REJECTED, 1), outcome302)
        assertEquals(1, transport.requests.size)

        // Notice ID regex & seat ID validation.
        assertTrue(ChaoxingServiceCatalog.isValidNoticeId("a_b\$123-XYZ"))
        assertFalse(ChaoxingServiceCatalog.isValidNoticeId("bad/id"))
        assertNull(ChaoxingServiceCatalog.noticeDetailUrl("../../evil"))
        assertTrue(ChaoxingServiceCatalog.librarySeatSummaryUrl(ChaoxingLibrarySeatKind.SHORT).toUriString().contains("seatId=4306"))
        assertTrue(ChaoxingServiceCatalog.librarySeatSummaryUrl(ChaoxingLibrarySeatKind.LONG).toUriString().contains("seatIdEnc=501541cfa57b2551"))
    }

    @Test
    fun setCookieParserProtectsCoreNamesAllowsBusinessDomainAndRejectsChd() = runBlocking {
        assertEquals(13, ChaoxingSetCookieParser.PROTECTED_ROOT_AUTH_COOKIE_NAMES.size)
        val url = SessionUrl.parse("https://reserve.chaoxing.com/front/apps/seatengine/index")!!
        val headers = listOf(
            SessionHttpHeader("Set-Cookie", "_uid=evil; Domain=.chaoxing.com; Path=/; Secure"),
            SessionHttpHeader("Set-Cookie", "vc3=evil; Domain=.chaoxing.com; Path=/"),
            SessionHttpHeader("Set-Cookie", "UID=evil; Domain=.chaoxing.com"),
            SessionHttpHeader("Set-Cookie", "uf=evil"),
            SessionHttpHeader("Set-Cookie", "_d=evil"),
            SessionHttpHeader("Set-Cookie", "fid=evil"),
            SessionHttpHeader("Set-Cookie", "DSSTASH_LOG=evil"),
            SessionHttpHeader("Set-Cookie", "xxtenc=evil"),
            SessionHttpHeader("Set-Cookie", "lv=evil"),
            SessionHttpHeader("Set-Cookie", "sso_puid=evil"),
            SessionHttpHeader("Set-Cookie", "source=evil"),
            SessionHttpHeader("Set-Cookie", "cx_p_token=evil"),
            SessionHttpHeader("Set-Cookie", "p_auth_token=evil"),
            // Non-core .chaoxing.com business cookies must pass.
            SessionHttpHeader("Set-Cookie", "JSESSIONID=abc123; Path=/front/apps/seatengine"),
            SessionHttpHeader("Set-Cookie", "oa_uid=123456; Domain=.chaoxing.com; Path=/; Max-Age=3600"),
            SessionHttpHeader("Set-Cookie", "oa_enc=deadbeef; Domain=.chaoxing.com; Path=/"),
            // Tombstone: Max-Age=0 wins over future Expires.
            SessionHttpHeader("Set-Cookie", "old_cookie=gone; Domain=.chaoxing.com; Max-Age=0; Expires=Sun, 06 Nov 2094 08:49:37 GMT"),
            // Tombstone: empty value.
            SessionHttpHeader("Set-Cookie", "empty_cookie=; Path=/"),
            // chd.edu.cn and external / cross-site cookies rejected.
            SessionHttpHeader("Set-Cookie", "sso=evil; Domain=.chd.edu.cn"),
            SessionHttpHeader("Set-Cookie", "cas=evil; Domain=ids.chd.edu.cn"),
            SessionHttpHeader("Set-Cookie", "ext=evil; Domain=.evil.com"),
            SessionHttpHeader("Set-Cookie", "cross=evil; Domain=.other.chaoxing.com"),
        )
        val result = ChaoxingSetCookieParser.parse(headers, url)
        assertEquals(13, result.rejectedProtectedNames.size)
        assertEquals(13, ChaoxingSetCookieParser.PROTECTED_ROOT_AUTH_COOKIE_NAMES.size)
        assertTrue(result.acceptedEvents.none { it.identity.name in ChaoxingSetCookieParser.PROTECTED_ROOT_AUTH_COOKIE_NAMES })
        val names = result.acceptedEvents.map { it.identity.name }
        assertTrue("JSESSIONID" in names)
        assertTrue("oa_uid" in names)
        assertTrue("oa_enc" in names)
        assertFalse("old_cookie" in names && result.acceptedEvents.first { it.identity.name == "old_cookie" }.value != "gone")

        val tombstoneMaxAge = result.acceptedEvents.first { it.identity.name == "old_cookie" }
        assertTrue(tombstoneMaxAge.delete)
        assertEquals(0L, tombstoneMaxAge.maxAgeSeconds)
        val tombstoneEmpty = result.acceptedEvents.first { it.identity.name == "empty_cookie" }
        assertTrue(tombstoneEmpty.delete)
        assertTrue(result.rejectedInvalidCount >= 4)

        // Commit into jar with empty rootCookieDomains -> never ROOT_COOKIE_REQUIRES_ROOT_REFRESH.
        val jar = SessionCookieJar(ChaoxingSessionProvider.id, rootCookieDomains = emptySet())
        val g = guard(ChaoxingServiceId.LIBRARY_SEAT.value)
        val req = moe.rinn.mychu.shared.session.core.SessionHttpRequest(
            providerId = g.providerId,
            serviceId = g.serviceId,
            scopeKey = g.scopeKey,
            method = SessionHttpMethod.GET,
            url = url,
        )
        val ticket = jar.issueDispatchTicket(g, req)
        val commit = jar.commit(ticket, g, result.acceptedEvents, nowMs = 1_700_000_000_000L)
        assertIs<SessionCookieCommitResult.Applied>(commit)

        // Expires RFC 1123 parsing.
        val expiresEvent = ChaoxingSetCookieParser.parseRaw(
            listOf("session_x=v; Expires=Sun, 06 Nov 1994 08:49:37 GMT; Path=/"),
            url,
        ).acceptedEvents.single()
        assertEquals(784_111_777_000L, expiresEvent.expiresAtEpochMs)

        // Out-of-order ticket is discarded by jar.
        val jar2 = SessionCookieJar(ChaoxingSessionProvider.id, rootCookieDomains = emptySet())
        val t1 = jar2.issueDispatchTicket(g, req)
        val t2 = jar2.issueDispatchTicket(g, req)
        val eventNew = SessionSetCookieEvent(SessionCookieIdentity("chaoxing.com", false, "/", "fresh"), "new")
        val eventOld = SessionSetCookieEvent(SessionCookieIdentity("chaoxing.com", false, "/", "fresh"), "old")
        assertIs<SessionCookieCommitResult.Applied>(jar2.commit(t2, g, listOf(eventNew), 1000L))
        val staleCommit = jar2.commit(t1, g, listOf(eventOld), 1001L)
        assertIs<SessionCookieCommitResult.Applied>(staleCommit)
        assertEquals(1, staleCommit.ignoredOlderCount)
        assertEquals("new", jar2.cookieValueFor(g, req, "fresh", 1002L))
    }

    @Test
    fun responseClassifierAndPayloadParsersCoverReviewedShapes() {
        val anti = SessionHttpResponse(202, emptyList(), "请完成访问验证".encodeToByteArray())
        assertEquals(
            SessionReadClassification.Fatal(SessionRequestFailureReason.PROTOCOL_REJECTED),
            ChaoxingResponseClassifier.classify(anti),
        )
        val spiderLoc = SessionHttpResponse(
            302,
            listOf(SessionHttpHeader("Location", "https://mooc1.chaoxing.com/antispider/showverifypassport")),
            byteArrayOf(),
        )
        assertEquals(ChaoxingResponseKind.VERIFICATION_REQUIRED, ChaoxingResponseClassifier.classifyKind(spiderLoc))
        assertEquals(
            SessionReadClassification.AuthenticationRequired,
            ChaoxingResponseClassifier.classify(SessionHttpResponse(403, emptyList(), byteArrayOf())),
        )
        assertEquals(
            ChaoxingResponseKind.AUTHENTICATION_REQUIRED,
            ChaoxingResponseClassifier.classifyKind(
                SessionHttpResponse(302, listOf(SessionHttpHeader("Location", "https://passport2.chaoxing.com/login")), byteArrayOf()),
            ),
        )
        assertEquals(
            ChaoxingResponseKind.AUTHENTICATION_REQUIRED,
            ChaoxingResponseClassifier.classifyKind(
                SessionHttpResponse(200, emptyList(), "<form id=\"loginForm\"><input id=\"phone\"><input id=\"pwd\"></form>".encodeToByteArray()),
            ),
        )
        assertEquals(
            ChaoxingResponseKind.UNAVAILABLE,
            ChaoxingResponseClassifier.classifyKind(SessionHttpResponse(500, emptyList(), byteArrayOf())),
        )

        // Courses: result==1, skip folders, canonical URL without tokens.
        val coursesBody = """
            {"result":1,"channelList":[
              {"key":"111","content":{"id":111,"cpi":"99","course":{"data":[{"id":"22","name":"数据结构","teacherfactor":"王老师"}],"enc":"secret"}}},
              {"key":"333","content":{"id":333,"course":null}},
              {"key":"444","content":{"id":444,"course":{"data":[]}}}
            ]}
        """.trimIndent()
        val courses = assertIs<ChaoxingParseResult.Ok<List<moe.rinn.mychu.shared.chaoxing.host.ChaoxingCourseDto>>>(
            ChaoxingPayloadParsers.courses(coursesBody),
        )
        assertEquals(1, courses.value.size)
        assertEquals("https://mooc1.chaoxing.com/mycourse/studentcourse?courseId=22&clazzid=111&cpi=99", courses.value.single().canonicalUrl)
        assertFalse(courses.value.single().canonicalUrl.contains("secret"))
        assertTrue(ChaoxingPayloadParsers.isVerifiedCoursesPayload(coursesBody))
        assertFalse(ChaoxingPayloadParsers.isVerifiedCoursesPayload("""{"result":"1","channelList":[]}"""))

        // Notices page & detail.
        val noticeBody = buildString {
            append("""{"notices":{"list":[{"uuid":"${'$'}fid${'$'}abc-1_2","title":"Title","isread":"0"}],"lastGetId":"cursor2"}}""")
        }
        val noticePage = ChaoxingPayloadParsers.noticesPage(noticeBody, previousCursor = "cursor1")
        val okPage = assertIs<ChaoxingParseResult.Ok<moe.rinn.mychu.shared.chaoxing.host.ChaoxingNoticePageDto>>(noticePage)
        assertEquals("cursor2", okPage.value.nextCursor)
        assertTrue(okPage.value.items.single().unread)
        assertTrue(ChaoxingPayloadParsers.noticesPage("""{"notices":{"list":[{"uuid":"bad id","title":"x"}]}}""") is ChaoxingParseResult.Failed)

        val detail = ChaoxingPayloadParsers.noticeDetail(
            """{"status":true,"msg":{"content":"<p>Hello</p><script>alert(1)</script><style>.a{}</style><div>World</div>","attachment":"[{\"url\":\"https://notice.chaoxing.com/file/1.pdf\",\"name\":\"doc\"},{\"url\":\"https://evil.com/a.pdf\"}]"}}""",
        )
        val okDetail = assertIs<ChaoxingParseResult.Ok<moe.rinn.mychu.shared.chaoxing.host.ChaoxingNoticeDetailDto>>(detail)
        assertTrue("Hello" in okDetail.value.text && "World" in okDetail.value.text)
        assertFalse("alert" in okDetail.value.text || ".a{" in okDetail.value.text)
        assertEquals(1, okDetail.value.attachments.size)
        assertEquals("https://notice.chaoxing.com/file/1.pdf", okDetail.value.attachments.single().url)

        // Library seat ignores nearReserves and verifies seatConfig.
        val libBody = """
            {"success":true,"data":{"seatConfig":{"id":"4306","appType":0},"showSeatNumAlias":false,
             "curReserves":[{"id":"501","seatId":"4306","seatNum":"A01","firstLevelName":"Library","status":1,
               "startTime":1700000000,"endTime":1700010000}],
             "nearReserves":[{"id":"999"}]}}
        """.trimIndent()
        val lib = ChaoxingPayloadParsers.librarySeatReservations(libBody, ChaoxingLibrarySeatKind.SHORT)
        val okLib = assertIs<ChaoxingParseResult.Ok<List<moe.rinn.mychu.shared.chaoxing.host.ChaoxingLibrarySeatReservationDto>>>(lib)
        assertEquals(1, okLib.value.size)
        assertEquals("A01号", okLib.value.single().seatLabel)
        assertEquals(moe.rinn.mychu.shared.chaoxing.host.ChaoxingLibrarySeatStatus.IN_USE, okLib.value.single().status)
        val wrongKind = ChaoxingPayloadParsers.librarySeatReservations(libBody, ChaoxingLibrarySeatKind.LONG)
        assertIs<ChaoxingParseResult.Failed>(wrongKind)

        // Assignments/exams: confirmed empty vs parse failure; one-time token stripped from canonical URL.
        val emptyHtml = "<html><body><p>暂无作业</p></body></html>"
        val emptyTasks = ChaoxingPayloadParsers.tasks(emptyHtml, exams = false)
        assertEquals(0, assertIs<ChaoxingParseResult.Ok<List<moe.rinn.mychu.shared.chaoxing.host.ChaoxingWorkItemDto>>>(emptyTasks).value.size)
        val brokenHtml = "<html><body><p>改版后的未知页面</p></body></html>"
        assertIs<ChaoxingParseResult.Failed>(ChaoxingPayloadParsers.tasks(brokenHtml, exams = false))
        assertIs<ChaoxingParseResult.Failed>(ChaoxingPayloadParsers.tasks(brokenHtml, exams = true))

        val examHtml = """
            <html><body><div class="ks_list"><ul>
              <li class="item" data="/exam-ans/exam/phone/task-exam?examId=789&courseId=22&classId=111&enc=secret-token" data-starttime="2026-12-25 10:00:00">
                <dt>操作系统期末</dt><span class="ks_state">进行中</span>
              </li>
            </ul></div></body></html>
        """.trimIndent()
        val exams = assertIs<ChaoxingParseResult.Ok<List<moe.rinn.mychu.shared.chaoxing.host.ChaoxingWorkItemDto>>>(
            ChaoxingPayloadParsers.tasks(examHtml, exams = true),
        )
        assertEquals(1, exams.value.size)
        assertFalse(exams.value.single().canonicalUrl.contains("secret-token"))
        assertTrue(exams.value.single().canonicalUrl.contains("taskrefId=789"))
    }
}
