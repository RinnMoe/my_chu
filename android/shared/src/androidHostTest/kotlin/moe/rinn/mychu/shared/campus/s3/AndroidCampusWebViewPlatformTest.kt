package moe.rinn.mychu.shared.campus.s3

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlin.test.assertFailsWith
import moe.rinn.mychu.shared.campus.authority.CampusLegacyNamespaceState
import moe.rinn.mychu.shared.campus.authority.FakeCredentialVault
import moe.rinn.mychu.shared.campus.authority.FakeOwnerSwitchPort
import moe.rinn.mychu.shared.campus.authority.FakePrivacyPort
import moe.rinn.mychu.shared.campus.authority.InMemoryAuthorityLeaseStore
import moe.rinn.mychu.shared.campus.authority.InMemoryJournalStore
import moe.rinn.mychu.shared.campus.authority.MemoryScopedStorePort
import moe.rinn.mychu.shared.campus.authority.SequentialCampusIds
import moe.rinn.mychu.shared.campus.authority.SyntheticUserDataStore
import moe.rinn.mychu.shared.campus.authority.TEST_ACCOUNT
import moe.rinn.mychu.shared.campus.authority.TEST_CONSENT_HASH
import moe.rinn.mychu.shared.campus.authority.TEST_CONSENT_VERSION
import moe.rinn.mychu.shared.campus.authority.TEST_EPOCH
import moe.rinn.mychu.shared.campus.authority.TEST_ROOT_SECRET
import moe.rinn.mychu.shared.session.core.SessionUrl

private class FakeWebViewDriver(
    override val isolationStatus: CampusWebViewIsolationStatus = CampusWebViewIsolationStatus.ISOLATED_VERIFIED,
    override val namespace: String = "campus-kmp-test-v1",
) : CampusWebViewRuntimeDriver {
    var createResult = true
    var seedResult = true
    var loadResult = true
    var scriptResult = true
    var stopResult = true
    var destroyResult = true
    var clearCookiesResult = true
    var clearStorageResult = true
    var onBeforeApplyScript: (suspend () -> Unit)? = null
    var onClearStorageThrow = false
    var onClearStorageCancel = false
    var clearStorageEntered: CompletableDeferred<Unit>? = null
    var clearStorageGate: CompletableDeferred<Unit>? = null

    val createdInstances = mutableListOf<String>()
    val seededCookies = mutableListOf<CampusWebViewCookieSeed>()
    val loadedEntries = mutableListOf<SessionUrl>()
    val appliedScripts = mutableListOf<CampusFixedScriptId>()
    val stoppedInstances = mutableListOf<String>()
    val destroyedInstances = mutableListOf<String>()
    val clearedCookieInstances = mutableListOf<String>()
    val clearedStorageInstances = mutableListOf<String>()

    override suspend fun createInstance(instanceId: String, namespace: String): Boolean {
        if (!createResult) return false
        createdInstances += instanceId
        return true
    }

    override suspend fun seedCookiesAndVerify(
        instanceId: String,
        cookies: List<CampusWebViewCookieSeed>,
    ): Boolean {
        if (!seedResult) return false
        seededCookies += cookies
        return true
    }

    override suspend fun loadReviewedEntry(
        instanceId: String,
        entryUrl: SessionUrl,
        navigationGeneration: Long,
    ): Boolean {
        if (!loadResult) return false
        loadedEntries += entryUrl
        return true
    }

    override suspend fun applyFixedScript(
        instanceId: String,
        scriptId: CampusFixedScriptId,
        targetUrl: SessionUrl,
        navigationGeneration: Long,
    ): Boolean {
        onBeforeApplyScript?.invoke()
        if (!scriptResult) return false
        appliedScripts += scriptId
        return true
    }

    override suspend fun stopLoading(instanceId: String): Boolean {
        stoppedInstances += instanceId
        return stopResult
    }

    override suspend fun destroyInstance(instanceId: String): Boolean {
        destroyedInstances += instanceId
        return destroyResult
    }

    override suspend fun clearIsolatedCookiesAndVerify(instanceId: String, namespace: String): Boolean {
        clearedCookieInstances += instanceId
        return clearCookiesResult
    }

    override suspend fun clearIsolatedStorageAndVerify(instanceId: String, namespace: String): Boolean {
        clearedStorageInstances += instanceId
        clearStorageEntered?.complete(Unit)
        clearStorageGate?.await()
        if (onClearStorageCancel) throw CancellationException("driver cleanup cancelled")
        if (onClearStorageThrow) throw IllegalStateException("simulated storage wipe failure")
        return clearStorageResult
    }
}

class AndroidCampusWebViewPlatformTest {
    private val validRootSeed = listOf(
        CampusWebViewCookieSeed(
            name = "CASTGC",
            value = "synthetic-tgc-1",
            domain = "ids.chd.edu.cn",
            path = "/",
            hostOnly = true,
            secure = true,
        ),
    )

    private suspend fun newHost(
        seedLoad: CampusWebViewSeedLoad = CampusWebViewSeedLoad.Loaded(validRootSeed),
        clock: () -> Long = { 1_000_000L },
    ): CampusIsolatedHostComposition {
        val vault = FakeCredentialVault()
        val userData = SyntheticUserDataStore()
        val composition = CampusIsolatedHostComposition(
            CampusIsolatedHostConfig(
                journalStore = InMemoryJournalStore(),
                vault = vault,
                legacyProbe = { CampusLegacyNamespaceState.FRESH },
                switchPort = FakeOwnerSwitchPort(vault),
                privacyPort = FakePrivacyPort(userData),
                scopedPort = MemoryScopedStorePort(),
                leasePort = InMemoryAuthorityLeaseStore(),
                ids = SequentialCampusIds(),
                nowMs = clock,
                webViewSeedPort = object : CampusWebViewSeedPort {
                    override suspend fun loadRootIdentitySeed(
                        guard: moe.rinn.mychu.shared.session.core.SessionScopeGuard,
                        allowedDomains: Set<String>,
                    ): CampusWebViewSeedLoad = seedLoad
                },
            ),
        )
        assertEquals(moe.rinn.mychu.shared.campus.authority.CampusAuthorityCode.OK, composition.open().code)
        assertEquals(
            moe.rinn.mychu.shared.campus.authority.CampusAuthorityCode.OK,
            composition.grantConsent(TEST_CONSENT_VERSION, TEST_CONSENT_HASH).code,
        )
        assertTrue(composition.switchOwner(moe.rinn.mychu.shared.campus.authority.CampusAuthorityOwner.KMP).ok)
        assertTrue(composition.installAccount(TEST_ACCOUNT, TEST_EPOCH, TEST_ROOT_SECRET).ok)
        return composition
    }

    private suspend fun bindServiceHall(composition: CampusIsolatedHostComposition, engineId: String = "eng-1"): CampusComposedBinding {
        val result = composition.openStandaloneBinding(
            engineBindingId = engineId,
            serviceId = CampusServices.serviceHall,
            ttlMs = 2L * 60L * 60L * 1_000L,
        )
        return (result as CampusComposedBindingResult.Bound).binding
    }

    @Test
    fun defaultSystemDriverReportsUnverifiedAndFailsClosed() = runBlocking {
        val composition = newHost()
        val controller = AndroidCampusWebViewPlatform.createFailClosed(composition)
        try {
            val binding = bindServiceHall(composition)
            val opened = controller.openSession(
                binding,
                CampusWebViewLeaseRequest(CampusServices.serviceHall, binding.engineBindingId),
            )
            assertFalse(opened.ok)
            assertEquals(CampusWebViewPlatformStatus.ISOLATION_UNVERIFIED, opened.status)
            assertEquals(0, composition.webViewLeaseCountForTest())
        } finally {
            controller.close()
            composition.close()
        }
    }

    @Test
    fun invalidGlobalAndChaoxingNamespacesAreRejected() = runBlocking {
        val composition = newHost()
        try {
            val binding = bindServiceHall(composition)
            for (bad in listOf("", " ", "default", "GLOBAL", "my-chaoxing-store", "../escape", "a/b")) {
                val controller = AndroidCampusWebViewPlatform.createWithDriverForTest(
                    composition,
                    FakeWebViewDriver(namespace = bad),
                )
                val opened = controller.openSession(
                    binding,
                    CampusWebViewLeaseRequest(CampusServices.serviceHall, binding.engineBindingId),
                )
                assertEquals(CampusWebViewPlatformStatus.NAMESPACE_INVALID, opened.status)
                controller.close()
            }
        } finally {
            composition.close()
        }
    }

    @Test
    fun serviceHallHttpsEntrySeedsVerifiedCookiesAndBlocksUnsafeNavigation() = runBlocking {
        val composition = newHost()
        val driver = FakeWebViewDriver()
        val controller = AndroidCampusWebViewPlatform.createWithDriverForTest(composition, driver)
        try {
            val binding = bindServiceHall(composition)
            val opened = controller.openSession(
                binding,
                CampusWebViewLeaseRequest(CampusServices.serviceHall, binding.engineBindingId),
            )
            assertTrue(opened.ok)
            val handle = assertNotNull(opened.handle)
            assertEquals(1, driver.createdInstances.size)
            assertEquals(validRootSeed, driver.seededCookies)
            assertEquals(listOf(SessionUrl.parse("https://service.chd.edu.cn/")!!), driver.loadedEntries)

            // Reviewed HTTPS main-frame navigation allowed
            val allowed = controller.onNavigationRequest(
                handle,
                SessionUrl.parse("https://service.chd.edu.cn/fe/taskCenter/one/application")!!,
                isMainFrame = true,
                navigationGeneration = opened.navigationGeneration,
            )
            assertTrue(allowed.allowed)

            // Subframe blocked
            assertEquals(
                CampusWebViewPlatformStatus.SUBFRAME_BLOCKED,
                controller.onNavigationRequest(
                    handle,
                    SessionUrl.parse("https://service.chd.edu.cn/")!!,
                    isMainFrame = false,
                    navigationGeneration = opened.navigationGeneration,
                ).status,
            )

            // HTTP, wrong port, cross-origin, and unreviewed path blocked
            assertEquals(
                CampusWebViewPlatformStatus.NAVIGATION_BLOCKED,
                controller.onNavigationRequest(
                    handle,
                    SessionUrl.parse("http://service.chd.edu.cn/")!!,
                    isMainFrame = true,
                    navigationGeneration = opened.navigationGeneration,
                ).status,
            )
            assertEquals(
                CampusWebViewPlatformStatus.NAVIGATION_BLOCKED,
                controller.onNavigationRequest(
                    handle,
                    SessionUrl.parse("https://service.chd.edu.cn:8443/")!!,
                    isMainFrame = true,
                    navigationGeneration = opened.navigationGeneration,
                ).status,
            )
            assertEquals(
                CampusWebViewPlatformStatus.NAVIGATION_BLOCKED,
                controller.onNavigationRequest(
                    handle,
                    SessionUrl.parse("https://evil.example.com/")!!,
                    isMainFrame = true,
                    navigationGeneration = opened.navigationGeneration,
                ).status,
            )
            assertEquals(
                CampusWebViewPlatformStatus.NAVIGATION_BLOCKED,
                controller.onNavigationRequest(
                    handle,
                    SessionUrl.parse("https://service.chd.edu.cn/admin/debug")!!,
                    isMainFrame = true,
                    navigationGeneration = opened.navigationGeneration,
                ).status,
            )

            // Stale navigation generation rejected
            val nextGen = assertNotNull(controller.advanceNavigationGenerationForTest(handle))
            assertEquals(
                CampusWebViewPlatformStatus.STALE_NAVIGATION_GENERATION,
                controller.onNavigationRequest(
                    handle,
                    SessionUrl.parse("https://service.chd.edu.cn/")!!,
                    isMainFrame = true,
                    navigationGeneration = nextGen - 1,
                ).status,
            )

            // Release active session first, then verify mismatched service binding is rejected
            // and a matching HTTP/unavailable service binding returns LEASE_UNAVAILABLE
            assertTrue(controller.revokeSession(handle, "release_before_unavailable").cleanupVerified)
            val mismatched = controller.openSession(
                binding,
                CampusWebViewLeaseRequest(CampusServices.experimentCourseSelection, binding.engineBindingId),
            )
            assertEquals(CampusWebViewPlatformStatus.LEASE_REJECTED, mismatched.status)
            val expBinding = (composition.openStandaloneBinding(
                engineBindingId = "eng-exp",
                serviceId = CampusServices.experimentCourseSelection,
                ttlMs = 2L * 60L * 60L * 1_000L,
            ) as CampusComposedBindingResult.Bound).binding
            val unavailable = controller.openSession(
                expBinding,
                CampusWebViewLeaseRequest(CampusServices.experimentCourseSelection, expBinding.engineBindingId),
            )
            assertEquals(CampusWebViewPlatformStatus.LEASE_UNAVAILABLE, unavailable.status)
        } finally {
            controller.close()
            composition.close()
        }
    }

    @Test
    fun revokedDuringInjectionTriggersRealTeardown() = runBlocking {
        val composition = newHost()
        val driver = FakeWebViewDriver()
        val controller = AndroidCampusWebViewPlatform.createWithDriverForTest(composition, driver)
        try {
            val binding = bindServiceHall(composition)
            val opened = controller.openSession(
                binding,
                CampusWebViewLeaseRequest(CampusServices.serviceHall, binding.engineBindingId),
            )
            val handle = assertNotNull(opened.handle)
            driver.onBeforeApplyScript = {
                composition.revokeWebViewLease(handle, "concurrent_revoke")
            }
            val result = controller.applyFixedScripts(
                handle,
                SessionUrl.parse("https://service.chd.edu.cn/")!!,
                isMainFrame = true,
                navigationGeneration = opened.navigationGeneration,
            )
            assertFalse(result.ok)
            assertEquals(CampusWebViewPlatformStatus.REVOKED_DURING_INJECTION, result.status)
            assertTrue(controller.awaitDrained())
            assertEquals(1, driver.stoppedInstances.size)
            assertEquals(1, driver.destroyedInstances.size)
            assertEquals(1, driver.clearedCookieInstances.size)
            assertEquals(1, driver.clearedStorageInstances.size)
            assertEquals(0, controller.activeSessionCountForTest())
        } finally {
            controller.close()
            composition.close()
        }
    }

    @Test
    fun engineDetachAndPrivacyWithdrawalDrainAndCleanupFailureBlocksReopen() = runBlocking {
        val composition = newHost()
        val driver = FakeWebViewDriver()
        val controller = AndroidCampusWebViewPlatform.createWithDriverForTest(composition, driver)
        try {
            val binding = bindServiceHall(composition, "eng-detach")
            val opened = controller.openSession(
                binding,
                CampusWebViewLeaseRequest(CampusServices.serviceHall, "eng-detach"),
            )
            assertTrue(opened.ok)
            assertTrue(composition.detachEngine("eng-detach").drained)
            assertTrue(controller.awaitDrained())
            assertEquals(1, driver.stoppedInstances.size)
            assertEquals(1, driver.destroyedInstances.size)
            assertEquals(1, driver.clearedCookieInstances.size)
            assertEquals(1, driver.clearedStorageInstances.size)
            assertEquals(0, controller.activeSessionCountForTest())

            // Simulate cleanup failure on next revoke -> permanently blocks reopen
            val binding2 = bindServiceHall(composition, "eng-fail")
            val opened2 = controller.openSession(
                binding2,
                CampusWebViewLeaseRequest(CampusServices.serviceHall, "eng-fail"),
            )
            val handle2 = assertNotNull(opened2.handle)
            driver.onClearStorageThrow = true
            val teardown = controller.revokeSession(handle2, "test_wipe_error")
            assertFalse(teardown.cleanupVerified)
            assertEquals(CampusWebViewPlatformStatus.CLEANUP_UNVERIFIED, teardown.status)
            assertTrue(controller.isCleanupFailedForTest())

            val reopen = controller.openSession(
                binding2,
                CampusWebViewLeaseRequest(CampusServices.serviceHall, "eng-fail"),
            )
            assertFalse(reopen.ok)
            assertEquals(CampusWebViewPlatformStatus.CLEANUP_UNVERIFIED, reopen.status)

            // Privacy withdrawal drains physically, while permanent cleanupFailed keeps host gate blocked
            assertFalse(composition.beginPrivacyWithdrawal().drained)
            val status = controller.awaitDrainStatus()
            assertTrue(status.physicallyDrained)
            assertFalse(status.cleanupVerified)
        } finally {
            controller.close()
            composition.close()
        }
    }

    @Test
    fun p1_01_pausedCleanupBlocksUnifiedHostDrainCloseReopenAndCleanupFailurePersists(): Unit = runBlocking {
        val composition = newHost()
        val driver = FakeWebViewDriver()
        val controller = AndroidCampusWebViewPlatform.createWithDriverForTest(composition, driver)
        try {
            val binding = bindServiceHall(composition, "eng-drain")
            val opened = controller.openSession(
                binding,
                CampusWebViewLeaseRequest(CampusServices.serviceHall, "eng-drain"),
            )
            assertTrue(opened.ok)
            val handle = assertNotNull(opened.handle)

            // Shared namespace exclusivity rejects second concurrent open
            val bindingBusy = bindServiceHall(composition, "eng-busy")
            val busy = controller.openSession(
                bindingBusy,
                CampusWebViewLeaseRequest(CampusServices.serviceHall, "eng-busy"),
            )
            assertFalse(busy.ok)
            assertEquals(CampusWebViewPlatformStatus.NAMESPACE_BUSY, busy.status)

            // Pause physical storage cleanup
            val entered = CompletableDeferred<Unit>()
            val gate = CompletableDeferred<Unit>()
            driver.clearStorageEntered = entered
            driver.clearStorageGate = gate

            val detachDeferred = async { composition.detachEngine("eng-drain", drainTimeoutMs = 2_000L) }
            entered.await()

            // Unified host drain, controller revoke, reopen, and close must ALL refuse to report clean/success
            val directRevoke = controller.revokeSession(handle, "dup_revoke", drainTimeoutMs = 80L)
            assertFalse(directRevoke.cleanupVerified)
            assertEquals(CampusWebViewPlatformStatus.CLEANUP_IN_PROGRESS, directRevoke.status)

            assertFalse(composition.awaitDrained(80L))
            assertFalse(controller.awaitDrained(80L))

            val reopenBlocked = controller.openSession(
                bindingBusy,
                CampusWebViewLeaseRequest(CampusServices.serviceHall, "eng-busy"),
            )
            assertFalse(reopenBlocked.ok)
            assertEquals(CampusWebViewPlatformStatus.CLEANUP_IN_PROGRESS, reopenBlocked.status)

            // New binding admission blocked while teardown pending
            val regWhileDraining = composition.openStandaloneBinding("eng-new-blocked", CampusServices.serviceHall)
            assertTrue(regWhileDraining is CampusComposedBindingResult.Rejected)

            // Release cleanup gate -> detach & drain succeed and namespace can reopen
            gate.complete(Unit)
            assertTrue(detachDeferred.await().drained)
            assertTrue(composition.awaitDrained(1_000L))
            val drainOk = controller.awaitDrainStatus(1_000L)
            assertTrue(drainOk.physicallyDrained && drainOk.cleanupVerified)

            // Now reopen works, then simulate non-throwing cleanup failure
            driver.clearStorageEntered = null
            driver.clearStorageGate = null
            driver.clearStorageResult = false
            val reopened = controller.openSession(
                bindingBusy,
                CampusWebViewLeaseRequest(CampusServices.serviceHall, "eng-busy"),
            )
            assertTrue(reopened.ok)
            assertFalse(controller.revokeSession(assertNotNull(reopened.handle), "fail_wipe").cleanupVerified)

            val failedStatus = controller.awaitDrainStatus(1_000L)
            assertTrue(failedStatus.physicallyDrained)
            assertFalse(failedStatus.cleanupVerified)
            assertFalse(composition.awaitDrained(1_000L))
            assertFalse(composition.close(1_000L))
            // S1 authority must NOT have been closed when cleanupVerified == false (lease still held, not fatal)
            assertEquals(
                moe.rinn.mychu.shared.campus.authority.CampusAuthorityPhase.ACTIVE,
                composition.snapshot().phase,
            )
            assertEquals(
                CampusWebViewPlatformStatus.HOST_CLOSED,
                controller.openSession(
                    bindingBusy,
                    CampusWebViewLeaseRequest(CampusServices.serviceHall, "eng-busy"),
                ).status,
            )
            assertTrue(controller.isCleanupFailedForTest())
        } finally {
            driver.clearStorageGate?.complete(Unit)
            controller.close(500L)
            composition.close(500L)
        }
    }

    @Test
    fun p1_02_parentBindingRevokeAndExpiryInvalidateChildWebViewLease(): Unit = runBlocking {
        var nowMs = 1_000_000L
        val composition = newHost(clock = { nowMs })
        val driver = FakeWebViewDriver()
        val controller = AndroidCampusWebViewPlatform.createWithDriverForTest(composition, driver)
        try {
            // Revoke parent binding while engine stays attached
            val parent = (composition.openStandaloneBinding(
                engineBindingId = "eng-parent",
                serviceId = CampusServices.serviceHall,
                ttlMs = 60_000L,
            ) as CampusComposedBindingResult.Bound).binding
            val opened = controller.openSession(
                parent,
                CampusWebViewLeaseRequest(CampusServices.serviceHall, "eng-parent", ttlMs = 120_000L),
            )
            assertTrue(opened.ok)
            val child = assertNotNull(opened.handle)

            assertTrue(composition.revokeBinding(parent).drained)
            assertFalse(controller.isSessionActive(child))
            assertFalse(composition.isWebViewLeaseActive(child))
            assertEquals(
                CampusWebViewPlatformStatus.LEASE_REVOKED,
                controller.onNavigationRequest(
                    child,
                    SessionUrl.parse("https://service.chd.edu.cn/")!!,
                    isMainFrame = true,
                    navigationGeneration = opened.navigationGeneration,
                ).status,
            )
            assertEquals(
                CampusWebViewPlatformStatus.LEASE_REVOKED,
                controller.applyFixedScripts(
                    child,
                    SessionUrl.parse("https://service.chd.edu.cn/")!!,
                    isMainFrame = true,
                    navigationGeneration = opened.navigationGeneration,
                ).status,
            )
            assertEquals(1, driver.destroyedInstances.size)

            // Reusing revoked old binding is rejected atomically while new binding on same engine works
            val rejectedOld = controller.openSession(
                parent,
                CampusWebViewLeaseRequest(CampusServices.serviceHall, "eng-parent"),
            )
            assertEquals(CampusWebViewPlatformStatus.LEASE_REJECTED, rejectedOld.status)

            val freshParent = (composition.openBinding(
                engineBindingId = "eng-parent",
                serviceId = CampusServices.serviceHall,
                ttlMs = 10_000L,
            ) as CampusComposedBindingResult.Bound).binding
            val openedFresh = controller.openSession(
                freshParent,
                CampusWebViewLeaseRequest(CampusServices.serviceHall, "eng-parent", ttlMs = 120_000L),
            )
            assertTrue(openedFresh.ok)
            val freshChild = assertNotNull(openedFresh.handle)

            // Advance clock past parent TTL (child TTL still valid) -> fail closed & teardown
            nowMs += 20_000L
            assertEquals(
                CampusWebViewPlatformStatus.LEASE_REVOKED,
                controller.onNavigationRequest(
                    freshChild,
                    SessionUrl.parse("https://service.chd.edu.cn/")!!,
                    isMainFrame = true,
                    navigationGeneration = openedFresh.navigationGeneration,
                ).status,
            )
            assertTrue(composition.awaitDrained(1_000L))
            assertEquals(2, driver.destroyedInstances.size)
            assertEquals(0, controller.activeSessionCountForTest())
        } finally {
            controller.close()
            composition.close()
        }
    }

    @Test
    fun p1_04_bridgeCancelAndDetachBeforeHandleRegistrationLeaveZeroResources(): Unit = runBlocking {
        val composition = newHost()
        val driver = FakeWebViewDriver()
        val controller = AndroidCampusWebViewPlatform.createWithDriverForTest(composition, driver)
        val bridge = CampusIsolatedPlatformBridge(composition, controller, isEnabled = true)
        try {
            val binding = bindServiceHall(composition, "eng-bridge")
            val entered = CompletableDeferred<Unit>()
            val gate = CompletableDeferred<Unit>()
            bridge.onAfterOpenBeforeRegisterForTest = {
                entered.complete(Unit)
                gate.await()
            }
            val acquireJob = async {
                bridge.acquireWebViewLease(
                    engineBindingId = binding.engineBindingId,
                    bindingLeaseId = binding.hostLeaseId,
                    service = CampusHostWebViewService.SERVICE_HALL,
                )
            }
            entered.await()
            acquireJob.cancel()
            gate.complete(Unit)
            acquireJob.join()
            assertTrue(composition.awaitDrained(1_000L))
            assertEquals(0, bridge.activeHandleCountForTest())
            assertEquals(0, controller.activeSessionCountForTest())
            assertEquals(1, driver.stoppedInstances.size)
            assertEquals(1, driver.destroyedInstances.size)
            assertEquals(1, driver.clearedCookieInstances.size)
            assertEquals(1, driver.clearedStorageInstances.size)

            // Detach during acquire window before handle publication
            val binding2 = bindServiceHall(composition, "eng-bridge-detach")
            val entered2 = CompletableDeferred<Unit>()
            val gate2 = CompletableDeferred<Unit>()
            bridge.onAfterOpenBeforeRegisterForTest = {
                entered2.complete(Unit)
                gate2.await()
            }
            val acquire2 = async {
                bridge.acquireWebViewLease(
                    engineBindingId = binding2.engineBindingId,
                    bindingLeaseId = binding2.hostLeaseId,
                    service = CampusHostWebViewService.SERVICE_HALL,
                )
            }
            entered2.await()
            val detach2 = async(start = kotlinx.coroutines.CoroutineStart.UNDISPATCHED) {
                bridge.detachEngine("eng-bridge-detach")
            }
            gate2.complete(Unit)
            detach2.await()
            val outcome2 = acquire2.await()
            assertTrue(composition.awaitDrained(1_000L))
            assertEquals(CampusHostStatusCode.ENGINE_DETACHED, outcome2.status)
            assertEquals(0, bridge.activeHandleCountForTest())
            assertEquals(0, controller.activeSessionCountForTest())
            assertEquals(2, driver.destroyedInstances.size)
        } finally {
            controller.close()
            composition.close()
        }
    }

    @Test
    fun p1_01_r2_cleanupCancellationExceptionFailsClosedAndSecondControllerHookRejected(): Unit = runBlocking {
        val composition = newHost()
        val driver = FakeWebViewDriver()
        val controller = AndroidCampusWebViewPlatform.createWithDriverForTest(composition, driver)
        try {
            val binding = bindServiceHall(composition, "eng-r2-cancel")
            val opened = controller.openSession(
                binding,
                CampusWebViewLeaseRequest(CampusServices.serviceHall, "eng-r2-cancel"),
            )
            assertTrue(opened.ok)

            // Second controller must NOT overwrite active hook while first controller owns session/cleanup
            assertFailsWith<IllegalStateException> {
                AndroidCampusWebViewPlatform.createWithDriverForTest(composition, FakeWebViewDriver(namespace = "campus-kmp-other-v1"))
            }

            // Driver throws CancellationException during cleanup -> permanently fail closed
            driver.onClearStorageCancel = true
            val detached = composition.detachEngine("eng-r2-cancel", drainTimeoutMs = 1_000L)
            assertFalse(detached.drained)
            val status = controller.awaitDrainStatus(1_000L)
            assertTrue(status.physicallyDrained)
            assertFalse(status.cleanupVerified)
            assertFalse(composition.awaitDrained(1_000L))
            assertFalse(composition.close(1_000L))
            assertEquals(
                moe.rinn.mychu.shared.campus.authority.CampusAuthorityPhase.ACTIVE,
                composition.snapshot().phase,
            )
            assertTrue(controller.isCleanupFailedForTest())

            // Even after failed close, second controller must STILL be rejected because first hook is not clean
            assertFailsWith<IllegalStateException> {
                AndroidCampusWebViewPlatform.createWithDriverForTest(composition, FakeWebViewDriver(namespace = "campus-kmp-other-v2"))
            }
        } finally {
            controller.close(500L)
            composition.close(500L)
        }
    }

    @Test
    fun p1_02_r2_parentExpiryRevokesBrokerAndAuthorityChildLeaseAndPreRegisterCancelLeavesZeroLeases(): Unit = runBlocking {
        var nowMs = 1_000_000L
        val composition = newHost(clock = { nowMs })
        val driver = FakeWebViewDriver()
        val controller = AndroidCampusWebViewPlatform.createWithDriverForTest(composition, driver)
        try {
            val parent = (composition.openStandaloneBinding(
                engineBindingId = "eng-r2-exp",
                serviceId = CampusServices.serviceHall,
                ttlMs = 10_000L,
            ) as CampusComposedBindingResult.Bound).binding
            val opened = controller.openSession(
                parent,
                CampusWebViewLeaseRequest(CampusServices.serviceHall, "eng-r2-exp", ttlMs = 120_000L),
            )
            assertTrue(opened.ok)
            val child = assertNotNull(opened.handle)
            assertEquals(1, composition.webViewLeaseCountForTest())
            assertTrue(composition.isAuthorityLeaseActiveForTest(child.leaseId))

            // Expire parent TTL (child TTL still long), trigger single navigation check
            nowMs += 20_000L
            assertEquals(
                CampusWebViewPlatformStatus.LEASE_REVOKED,
                controller.onNavigationRequest(
                    child,
                    SessionUrl.parse("https://service.chd.edu.cn/")!!,
                    isMainFrame = true,
                    navigationGeneration = opened.navigationGeneration,
                ).status,
            )
            assertTrue(composition.awaitDrained(1_000L))
            // Directly assert broker & authority child lease are gone WITHOUT calling isActive()
            assertEquals(0, composition.webViewLeaseCountForTest())
            assertFalse(composition.isAuthorityLeaseActiveForTest(child.leaseId))
            assertEquals(1, driver.destroyedInstances.size)

            // Grant-to-register cancellation window leaves zero broker/authority/platform resources
            val freshParent = (composition.openBinding(
                engineBindingId = "eng-r2-exp",
                serviceId = CampusServices.serviceHall,
                ttlMs = 60_000L,
            ) as CampusComposedBindingResult.Bound).binding
            var grantedHandle: CampusWebViewLeaseHandle? = null
            val entered = CompletableDeferred<Unit>()
            val gate = CompletableDeferred<Unit>()
            controller.onAfterGrantBeforeRegisterForTest = { handle ->
                grantedHandle = handle
                entered.complete(Unit)
                gate.await()
            }
            val openJob = async {
                controller.openSession(
                    freshParent,
                    CampusWebViewLeaseRequest(CampusServices.serviceHall, "eng-r2-exp"),
                )
            }
            entered.await()
            val captured = assertNotNull(grantedHandle)
            openJob.cancel()
            gate.complete(Unit)
            openJob.join()
            assertTrue(composition.awaitDrained(1_000L))
            assertEquals(0, composition.webViewLeaseCountForTest())
            assertFalse(composition.isAuthorityLeaseActiveForTest(captured.leaseId))
            assertEquals(0, controller.activeSessionCountForTest())
        } finally {
            controller.onAfterGrantBeforeRegisterForTest = null
            controller.close()
            composition.close()
        }
    }

    @Test
    fun p1_04_r2_bridgeDetachPropagatesPausedAndFailedCleanupWithoutLosingHandles(): Unit = runBlocking {
        // Case A: paused cleanup -> detachEngine returns false & retains unverified handle -> release -> returns true
        val comp1 = newHost()
        val driver1 = FakeWebViewDriver()
        val controller1 = AndroidCampusWebViewPlatform.createWithDriverForTest(comp1, driver1)
        val bridge1 = CampusIsolatedPlatformBridge(comp1, controller1, isEnabled = true, detachDrainTimeoutMs = 80L)
        try {
            val binding = bindServiceHall(comp1, "eng-b-pause")
            val acquired = bridge1.acquireWebViewLease(
                binding.engineBindingId,
                binding.hostLeaseId,
                CampusHostWebViewService.SERVICE_HALL,
            )
            assertEquals(CampusHostStatusCode.OK, acquired.status)

            val entered = CompletableDeferred<Unit>()
            val gate = CompletableDeferred<Unit>()
            driver1.clearStorageEntered = entered
            driver1.clearStorageGate = gate

            val firstDetach = async { bridge1.detachEngine("eng-b-pause") }
            entered.await()
            assertFalse(firstDetach.await())
            assertEquals(1, bridge1.unverifiedHandleCountForTest())

            gate.complete(Unit)
            assertTrue(bridge1.detachEngine("eng-b-pause"))
            assertEquals(0, bridge1.unverifiedHandleCountForTest())
            assertEquals(0, bridge1.activeHandleCountForTest())
        } finally {
            driver1.clearStorageGate?.complete(Unit)
            controller1.close(500L)
            comp1.close(500L)
        }

        // Case B: permanent cleanup failure -> detachEngine stays false & retains unverified handle
        val comp2 = newHost()
        val driver2 = FakeWebViewDriver().apply { clearStorageResult = false }
        val controller2 = AndroidCampusWebViewPlatform.createWithDriverForTest(comp2, driver2)
        val bridge2 = CampusIsolatedPlatformBridge(comp2, controller2, isEnabled = true, detachDrainTimeoutMs = 200L)
        try {
            val binding2 = bindServiceHall(comp2, "eng-b-fail")
            val acquired2 = bridge2.acquireWebViewLease(
                binding2.engineBindingId,
                binding2.hostLeaseId,
                CampusHostWebViewService.SERVICE_HALL,
            )
            assertEquals(CampusHostStatusCode.OK, acquired2.status)
            assertFalse(bridge2.detachEngine("eng-b-fail"))
            assertEquals(1, bridge2.unverifiedHandleCountForTest())
            assertFalse(bridge2.detachEngine("eng-b-fail"))
            assertEquals(1, bridge2.unverifiedHandleCountForTest())
        } finally {
            controller2.close(500L)
            comp2.close(500L)
        }
    }
}
