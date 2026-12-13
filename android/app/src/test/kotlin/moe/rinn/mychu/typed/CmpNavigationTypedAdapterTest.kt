package moe.rinn.mychu.typed

import android.app.Activity
import java.lang.ref.WeakReference
import moe.rinn.mychu.HostEngineLifecycle
import moe.rinn.mychu.PendingReplyRegistry
import moe.rinn.mychu.cmp.CmpHostLaunchContract
import moe.rinn.mychu.cmp.CmpNavigationCoordinator
import moe.rinn.mychu.sharedui.theme.EffectivePaletteSnapshot
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class CmpNavigationTypedAdapterTest {

    private class ImmediateMainExecutor : MainExecutor {
        override fun isMain(): Boolean = true
        override fun post(action: () -> Unit) = action()
    }

    private fun sampleTheme(isDark: Boolean = false, pureBlack: Boolean = false): CmpThemeSnapshotDto =
        CmpThemeSnapshotDto(
            isDark = isDark,
            pureBlackDark = pureBlack,
            primary = 0xFF0A5CADL,
            onPrimary = 0xFFFFFFFFL,
            primaryContainer = 0xFFE5EEFFL,
            onPrimaryContainer = 0xFF001E3BL,
            secondary = 0xFF555F71L,
            onSecondary = 0xFFFFFFFFL,
            secondaryContainer = 0xFFD9E3F8L,
            onSecondaryContainer = 0xFF121C2BL,
            tertiary = 0xFF6E5675L,
            onTertiary = 0xFFFFFFFFL,
            tertiaryContainer = 0xFFF8D8FEL,
            onTertiaryContainer = 0xFF28132FL,
            error = 0xFFBA1A1AL,
            onError = 0xFFFFFFFFL,
            errorContainer = 0xFFFFDAD6L,
            onErrorContainer = 0xFF410002L,
            surface = 0xFFF7F6FAL,
            onSurface = 0xFF1A1C1EL,
            surfaceVariant = 0xFFE3E2E6L,
            onSurfaceVariant = 0xFF43474EL,
            surfaceDim = 0xFFDAD9DDL,
            surfaceBright = 0xFFFFFFFFL,
            surfaceContainerLowest = 0xFFFFFFFFL,
            surfaceContainerLow = 0xFFF4F3F7L,
            surfaceContainer = 0xFFEEEDF1L,
            surfaceContainerHigh = 0xFFE9E7EBL,
            surfaceContainerHighest = 0xFFE3E2E6L,
            outline = 0xFF74777FL,
            outlineVariant = 0xFFC4C6CFL,
            inverseSurface = 0xFF2F3033L,
            inverseOnSurface = 0xFFF1F0F4L,
            inversePrimary = 0xFFA9C7F2L,
            scrim = 0xFF000000L,
        )

    private fun sampleRequest(
        requestId: Long = 1L,
        protocolVersion: Long = TypedBridgeContract.PROTOCOL_VERSION,
    ): CmpOpenRouteRequestDto = CmpOpenRouteRequestDto(
        requestId = requestId,
        protocolVersion = protocolVersion,
        route = CmpRouteId.OPEN_SOURCE,
        theme = sampleTheme(),
    )

    @Test
    fun openRouteRoundTripDeliversOutcomesAndSanitizesUrls() {
        val lifecycle = HostEngineLifecycle()
        val coordinator = CmpNavigationCoordinator(processInstanceId = "proc-1")
        val replies = PendingReplyRegistry()
        val binding = lifecycle.attach {}
        val launches = mutableListOf<CmpHostLaunchContract.LaunchPayload>()
        val adapter = CmpNavigationTypedAdapter(
            coordinator = coordinator,
            hostEngineLifecycle = lifecycle,
            binding = binding,
            replies = replies,
            launchActivity = { payload ->
                launches.add(payload)
                true
            },
            mainExecutor = ImmediateMainExecutor(),
        )

        var firstResult: Result<CmpRouteResultDto>? = null
        adapter.openRoute(sampleRequest(requestId = 10L)) { firstResult = it }
        assertEquals(1, launches.size)
        assertTrue(CmpNavigationCoordinator.isCmpRouteRequestCode(launches[0].activityRequestCode))
        assertTrue(coordinator.isActiveSession("proc-1", launches[0].sessionToken, 10L))

        adapter.onDecodedActivityResult(
            launches[0].activityRequestCode,
            Activity.RESULT_OK,
            CmpHostLaunchContract.decodeResultFields(
                hasIdentityExtras = true,
                processInstanceId = "proc-1",
                sessionToken = launches[0].sessionToken,
                requestId = 10L,
                outcomeRaw = CmpRouteOutcome.OPEN_EXTERNAL_URL.raw,
                url = "https://github.com/RinnMoe/my_chu",
            ),
        )
        coordinator.onHostActivityFinished(launches[0].sessionToken)

        val dto = firstResult?.getOrNull()
        assertNotNull(dto)
        assertEquals(10L, dto?.requestId)
        assertEquals(CmpRouteOutcome.OPEN_EXTERNAL_URL, dto?.outcome)
        assertEquals("https://github.com/RinnMoe/my_chu", dto?.url)
        assertFalse(coordinator.hasActiveSession)
        assertEquals(0, replies.pendingCount)

        // Unsafe non-https URL is stripped and downgraded to DISMISSED.
        val unsafeDecoded = CmpHostLaunchContract.decodeResultFields(
            hasIdentityExtras = true,
            processInstanceId = "proc-1",
            sessionToken = 99L,
            requestId = 11L,
            outcomeRaw = CmpRouteOutcome.OPEN_EXTERNAL_URL.raw,
            url = "javascript:alert(1)",
        )
        assertEquals(CmpRouteOutcome.DISMISSED, unsafeDecoded.outcome)
        assertNull(unsafeDecoded.url)

        // Activity.RESULT_CANCELED forces DISMISSED and rotates activityRequestCode.
        var secondResult: Result<CmpRouteResultDto>? = null
        adapter.openRoute(sampleRequest(requestId = 12L)) { secondResult = it }
        assertEquals(launches[0].activityRequestCode + 1, launches[1].activityRequestCode)
        adapter.onDecodedActivityResult(
            launches[1].activityRequestCode,
            Activity.RESULT_CANCELED,
            CmpHostLaunchContract.decodeResultFields(
                hasIdentityExtras = true,
                processInstanceId = "proc-1",
                sessionToken = launches[1].sessionToken,
                requestId = 12L,
                outcomeRaw = CmpRouteOutcome.OPEN_THIRD_PARTY_LICENSES.raw,
                url = null,
            ),
        )
        assertEquals(CmpRouteOutcome.DISMISSED, secondResult?.getOrNull()?.outcome)
    }

    @Test
    fun rapidDuplicateClicksAndActiveSessionAreRejectedWithoutSecondLaunch() {
        val lifecycle = HostEngineLifecycle()
        val coordinator = CmpNavigationCoordinator(processInstanceId = "proc-1")
        val replies = PendingReplyRegistry()
        val binding = lifecycle.attach {}
        var launchCount = 0
        val adapter = CmpNavigationTypedAdapter(
            coordinator = coordinator,
            hostEngineLifecycle = lifecycle,
            binding = binding,
            replies = replies,
            launchActivity = {
                launchCount += 1
                true
            },
            mainExecutor = ImmediateMainExecutor(),
        )

        var firstResult: Result<CmpRouteResultDto>? = null
        var duplicateResult: Result<CmpRouteResultDto>? = null
        var busyResult: Result<CmpRouteResultDto>? = null

        adapter.openRoute(sampleRequest(requestId = 1L)) { firstResult = it }
        adapter.openRoute(sampleRequest(requestId = 1L)) { duplicateResult = it }
        adapter.openRoute(sampleRequest(requestId = 2L)) { busyResult = it }

        assertEquals(1, launchCount)
        assertNull(firstResult)
        assertEquals(
            TypedBridgeContract.CODE_CMP_NAV_DUPLICATE,
            (duplicateResult?.exceptionOrNull() as? FlutterError)?.code,
        )
        assertEquals(
            TypedBridgeContract.CODE_CMP_NAV_BUSY,
            (busyResult?.exceptionOrNull() as? FlutterError)?.code,
        )
    }

    @Test
    fun protocolMismatchDoesNotLaunchActivity() {
        val lifecycle = HostEngineLifecycle()
        val coordinator = CmpNavigationCoordinator(processInstanceId = "proc-1")
        val binding = lifecycle.attach {}
        var launchCount = 0
        val adapter = CmpNavigationTypedAdapter(
            coordinator = coordinator,
            hostEngineLifecycle = lifecycle,
            binding = binding,
            replies = PendingReplyRegistry(),
            launchActivity = {
                launchCount += 1
                true
            },
            mainExecutor = ImmediateMainExecutor(),
        )

        var result: Result<CmpRouteResultDto>? = null
        adapter.openRoute(sampleRequest(requestId = 1L, protocolVersion = 99L)) { result = it }

        assertEquals(0, launchCount)
        assertEquals(
            TypedBridgeContract.CODE_PROTOCOL_MISMATCH,
            (result?.exceptionOrNull() as? FlutterError)?.code,
        )
    }

    @Test
    fun destroyBeforeResultAndResultBeforeDestroySettleOnce() {
        val lifecycle = HostEngineLifecycle()
        val coordinator = CmpNavigationCoordinator(processInstanceId = "proc-1")
        val replies = PendingReplyRegistry()
        val binding = lifecycle.attach {}
        val launches = mutableListOf<CmpHostLaunchContract.LaunchPayload>()
        var scheduledCount = 0
        var cancelledCount = 0
        val adapter = CmpNavigationTypedAdapter(
            coordinator = coordinator,
            hostEngineLifecycle = lifecycle,
            binding = binding,
            replies = replies,
            launchActivity = {
                launches.add(it)
                true
            },
            mainExecutor = ImmediateMainExecutor(),
            delayScheduler = object : CmpNavigationTypedAdapter.DelayScheduler {
                override fun schedule(delayMs: Long, action: () -> Unit): () -> Unit {
                    scheduledCount += 1
                    return { cancelledCount += 1 }
                }
            },
        )

        // 1) Destroy-before-result: CmpHostActivity.onDestroy(isFinishing=true) runs BEFORE onActivityResult.
        var firstCallbacks = 0
        var firstResult: Result<CmpRouteResultDto>? = null
        adapter.openRoute(sampleRequest(requestId = 101L)) {
            firstCallbacks += 1
            firstResult = it
        }
        val firstPayload = launches[0]
        val closer1 = object : CmpNavigationCoordinator.HostCloser {
            override fun closeAsCancelled() {}
        }
        assertTrue(coordinator.attachHost(firstPayload.sessionToken, closer1))
        coordinator.detachHost(firstPayload.sessionToken, closer1)
        coordinator.onHostActivityFinished(firstPayload.sessionToken)

        // Activity instance is finished (cannot re-create), yet coordinator preserves slot for result delivery.
        assertFalse(coordinator.isActiveSession("proc-1", firstPayload.sessionToken, 101L))
        assertTrue(coordinator.hasActiveSession)

        adapter.onDecodedActivityResult(
            firstPayload.activityRequestCode,
            Activity.RESULT_OK,
            CmpHostLaunchContract.decodeResultFields(
                hasIdentityExtras = true,
                processInstanceId = "proc-1",
                sessionToken = firstPayload.sessionToken,
                requestId = 101L,
                outcomeRaw = CmpRouteOutcome.OPEN_THIRD_PARTY_LICENSES.raw,
                url = null,
            ),
        )
        assertEquals(1, firstCallbacks)
        assertEquals(CmpRouteOutcome.OPEN_THIRD_PARTY_LICENSES, firstResult?.getOrNull()?.outcome)
        assertEquals(0, adapter.pendingCount)
        assertEquals(0, replies.pendingCount)
        assertFalse(coordinator.hasActiveSession)

        // 2) Result-before-destroy: onActivityResult arrives before CmpHostActivity.onDestroy().
        var secondCallbacks = 0
        var secondResult: Result<CmpRouteResultDto>? = null
        adapter.openRoute(sampleRequest(requestId = 102L)) {
            secondCallbacks += 1
            secondResult = it
        }
        val secondPayload = launches[1]
        val resultFields = CmpHostLaunchContract.decodeResultFields(
            hasIdentityExtras = true,
            processInstanceId = "proc-1",
            sessionToken = secondPayload.sessionToken,
            requestId = 102L,
            outcomeRaw = CmpRouteOutcome.DISMISSED.raw,
            url = null,
        )
        adapter.onDecodedActivityResult(secondPayload.activityRequestCode, Activity.RESULT_OK, resultFields)
        // Duplicate result before onHostActivityFinished must not settle twice.
        adapter.onDecodedActivityResult(secondPayload.activityRequestCode, Activity.RESULT_OK, resultFields)

        assertEquals(1, secondCallbacks)
        assertEquals(CmpRouteOutcome.DISMISSED, secondResult?.getOrNull()?.outcome)
        assertEquals(0, adapter.pendingCount)
        assertEquals(0, replies.pendingCount)

        // A new session can open immediately even before delayed onHostActivityFinished fires.
        var thirdResult: Result<CmpRouteResultDto>? = null
        adapter.openRoute(sampleRequest(requestId = 103L)) { thirdResult = it }
        assertEquals(3, launches.size)

        // Delayed destroy of secondPayload must NOT evict thirdPayload.
        coordinator.onHostActivityFinished(secondPayload.sessionToken)
        assertTrue(coordinator.isActiveSession("proc-1", launches[2].sessionToken, 103L))
        assertNull(thirdResult)
    }

    @Test
    fun payloadlessCanceledSettlesMatchedLaunchAndStaleCancelDoesNotEvictNewSession() {
        val lifecycle = HostEngineLifecycle()
        val coordinator = CmpNavigationCoordinator(processInstanceId = "proc-1")
        val replies = PendingReplyRegistry()
        val binding = lifecycle.attach {}
        val launches = mutableListOf<CmpHostLaunchContract.LaunchPayload>()
        var scheduledCount = 0
        var cancelledCount = 0
        val adapter = CmpNavigationTypedAdapter(
            coordinator = coordinator,
            hostEngineLifecycle = lifecycle,
            binding = binding,
            replies = replies,
            launchActivity = {
                launches.add(it)
                true
            },
            mainExecutor = ImmediateMainExecutor(),
            delayScheduler = object : CmpNavigationTypedAdapter.DelayScheduler {
                override fun schedule(delayMs: Long, action: () -> Unit): () -> Unit {
                    scheduledCount += 1
                    return { cancelledCount += 1 }
                }
            },
        )

        var firstResult: Result<CmpRouteResultDto>? = null
        adapter.openRoute(sampleRequest(requestId = 201L)) { firstResult = it }
        val payloadlessCancel = CmpHostLaunchContract.decodeResultFields(
            hasIdentityExtras = false,
            processInstanceId = null,
            sessionToken = -1L,
            requestId = -1L,
            outcomeRaw = CmpRouteOutcome.DISMISSED.raw,
            url = null,
        )
        adapter.onDecodedActivityResult(
            launches[0].activityRequestCode,
            Activity.RESULT_CANCELED,
            payloadlessCancel,
        )
        assertEquals(CmpRouteOutcome.DISMISSED, firstResult?.getOrNull()?.outcome)
        assertEquals(201L, firstResult?.getOrNull()?.requestId)
        assertEquals(0, replies.pendingCount)
        coordinator.onHostActivityFinished(launches[0].sessionToken)

        // Start request 202, cancel it, then start request 203.
        adapter.openRoute(sampleRequest(requestId = 202L)) {}
        adapter.cancelRoute(202L)
        var thirdResult: Result<CmpRouteResultDto>? = null
        adapter.openRoute(sampleRequest(requestId = 203L)) { thirdResult = it }
        assertEquals(3, launches.size)
        val reqCodeCancelled = launches[1].activityRequestCode
        val reqCodeActive = launches[2].activityRequestCode

        // Stale payloadless RESULT_CANCELED from reqCodeCancelled must NOT clear active 203,
        // and must release the cancelled reservation for reqCodeCancelled.
        adapter.onDecodedActivityResult(reqCodeCancelled, Activity.RESULT_CANCELED, payloadlessCancel)

        assertNull(thirdResult)
        assertEquals(1, adapter.pendingCount)
        assertEquals(1, coordinator.outstandingRequestCodeCount)
        assertTrue(coordinator.isActiveSession("proc-1", launches[2].sessionToken, 203L))

        // Payloadless RESULT_OK on active requestCode (malformed) fails closed once and frees slot.
        adapter.onDecodedActivityResult(reqCodeActive, Activity.RESULT_OK, payloadlessCancel)
        assertEquals(
            TypedBridgeContract.CODE_CMP_NAV_LAUNCH_FAILED,
            (thirdResult?.exceptionOrNull() as? FlutterError)?.code,
        )
        assertEquals(0, adapter.pendingCount)
        assertEquals(0, replies.pendingCount)
        assertEquals(0, coordinator.outstandingRequestCodeCount)
        coordinator.onHostActivityFinished(launches[2].sessionToken)

        // Next open immediately succeeds after fail-closed settlement.
        var fourthResult: Result<CmpRouteResultDto>? = null
        adapter.openRoute(sampleRequest(requestId = 204L)) { fourthResult = it }
        assertEquals(4, launches.size)
        assertNull(fourthResult)
    }

    @Test
    fun requestCodeReservationSkipsOutstandingCancelledCodeAcrossWrapAround() {
        val lifecycle = HostEngineLifecycle()
        val coordinator = CmpNavigationCoordinator(processInstanceId = "proc-1")
        val replies = PendingReplyRegistry()
        val binding = lifecycle.attach {}
        val launches = mutableListOf<CmpHostLaunchContract.LaunchPayload>()
        var scheduledCount = 0
        var cancelledCount = 0
        val adapter = CmpNavigationTypedAdapter(
            coordinator = coordinator,
            hostEngineLifecycle = lifecycle,
            binding = binding,
            replies = replies,
            launchActivity = {
                launches.add(it)
                true
            },
            mainExecutor = ImmediateMainExecutor(),
            delayScheduler = object : CmpNavigationTypedAdapter.DelayScheduler {
                override fun schedule(delayMs: Long, action: () -> Unit): () -> Unit {
                    scheduledCount += 1
                    return { cancelledCount += 1 }
                }
            },
        )

        adapter.openRoute(sampleRequest(requestId = 1L)) {}
        val cancelledCode = launches[0].activityRequestCode
        adapter.cancelRoute(1L)
        assertEquals(1, coordinator.outstandingRequestCodeCount)

        // Run 260 additional launches (> 256 pool size): cancelledCode must NEVER be reused.
        for (i in 2L..261L) {
            var res: Result<CmpRouteResultDto>? = null
            adapter.openRoute(sampleRequest(requestId = i)) { res = it }
            val payload = launches.last()
            assertFalse(
                "Reserved cancelled requestCode reused at launch $i",
                payload.activityRequestCode == cancelledCode,
            )
            if (i < 261L) {
                adapter.onDecodedActivityResult(
                    payload.activityRequestCode,
                    Activity.RESULT_OK,
                    CmpHostLaunchContract.decodeResultFields(
                        hasIdentityExtras = true,
                        processInstanceId = "proc-1",
                        sessionToken = payload.sessionToken,
                        requestId = i,
                        outcomeRaw = CmpRouteOutcome.DISMISSED.raw,
                        url = null,
                    ),
                )
                coordinator.onHostActivityFinished(payload.sessionToken)
                assertEquals(CmpRouteOutcome.DISMISSED, res?.getOrNull()?.outcome)
            }
        }

        // Launch 261 is active; late payloadless cancel on cancelledCode must NOT settle 261,
        // and must release cancelledCode's reservation.
        val payload261 = launches.last()
        adapter.onDecodedActivityResult(
            cancelledCode,
            Activity.RESULT_CANCELED,
            CmpHostLaunchContract.decodeResultFields(
                hasIdentityExtras = false,
                processInstanceId = null,
                sessionToken = -1L,
                requestId = -1L,
                outcomeRaw = CmpRouteOutcome.DISMISSED.raw,
                url = null,
            ),
        )
        assertEquals(1, adapter.pendingCount)
        assertEquals(1, coordinator.outstandingRequestCodeCount)
        assertTrue(coordinator.isActiveSession("proc-1", payload261.sessionToken, 261L))

        // Settle 261 cleanly, then verify cancelledCode is available for reuse again.
        adapter.onDecodedActivityResult(
            payload261.activityRequestCode,
            Activity.RESULT_OK,
            CmpHostLaunchContract.decodeResultFields(
                hasIdentityExtras = true,
                processInstanceId = "proc-1",
                sessionToken = payload261.sessionToken,
                requestId = 261L,
                outcomeRaw = CmpRouteOutcome.DISMISSED.raw,
                url = null,
            ),
        )
        coordinator.onHostActivityFinished(payload261.sessionToken)
        assertEquals(0, coordinator.outstandingRequestCodeCount)
    }

    @Test
    fun launchCapacityExhaustedFailsClosedWithoutColliding() {
        val lifecycle = HostEngineLifecycle()
        val coordinator = CmpNavigationCoordinator(
            processInstanceId = "proc-1",
            requestCodePoolSize = 2,
        )
        val replies = PendingReplyRegistry()
        val binding = lifecycle.attach {}
        val launches = mutableListOf<CmpHostLaunchContract.LaunchPayload>()
        var scheduledCount = 0
        var cancelledCount = 0
        val adapter = CmpNavigationTypedAdapter(
            coordinator = coordinator,
            hostEngineLifecycle = lifecycle,
            binding = binding,
            replies = replies,
            launchActivity = {
                launches.add(it)
                true
            },
            mainExecutor = ImmediateMainExecutor(),
            delayScheduler = object : CmpNavigationTypedAdapter.DelayScheduler {
                override fun schedule(delayMs: Long, action: () -> Unit): () -> Unit {
                    scheduledCount += 1
                    return { cancelledCount += 1 }
                }
            },
        )

        adapter.openRoute(sampleRequest(requestId = 1L)) {}
        adapter.cancelRoute(1L)
        adapter.openRoute(sampleRequest(requestId = 2L)) {}
        adapter.cancelRoute(2L)
        assertEquals(2, launches.size)
        assertEquals(2, coordinator.outstandingRequestCodeCount)

        // All 2 codes are still reserved awaiting Android callbacks -> fail closed without launch.
        var exhaustedResult: Result<CmpRouteResultDto>? = null
        adapter.openRoute(sampleRequest(requestId = 3L)) { exhaustedResult = it }
        assertEquals(2, launches.size)
        assertEquals(
            TypedBridgeContract.CODE_CMP_NAV_LAUNCH_FAILED,
            (exhaustedResult?.exceptionOrNull() as? FlutterError)?.code,
        )
        assertEquals(0, adapter.pendingCount)
        assertEquals(0, replies.pendingCount)

        // Once Android delivers the stale callback for launch 1, capacity frees for launch 4.
        adapter.onDecodedActivityResult(
            launches[0].activityRequestCode,
            Activity.RESULT_CANCELED,
            CmpHostLaunchContract.decodeResultFields(
                hasIdentityExtras = false,
                processInstanceId = null,
                sessionToken = -1L,
                requestId = -1L,
                outcomeRaw = CmpRouteOutcome.DISMISSED.raw,
                url = null,
            ),
        )
        assertEquals(1, coordinator.outstandingRequestCodeCount)

        var recoveredResult: Result<CmpRouteResultDto>? = null
        adapter.openRoute(sampleRequest(requestId = 4L)) { recoveredResult = it }
        assertEquals(3, launches.size)
        assertEquals(launches[0].activityRequestCode, launches[2].activityRequestCode)
        assertNull(recoveredResult)
    }

    @Test
    fun restoredProcessQuarantinesSavedRequestCodesAgainstStalePayloadlessCancel() {
        val lifecycle1 = HostEngineLifecycle()
        val oldCoordinator = CmpNavigationCoordinator(processInstanceId = "old-proc")
        val oldBinding = lifecycle1.attach {}
        val oldLaunches = mutableListOf<CmpHostLaunchContract.LaunchPayload>()
        val oldAdapter = CmpNavigationTypedAdapter(
            coordinator = oldCoordinator,
            hostEngineLifecycle = lifecycle1,
            binding = oldBinding,
            replies = PendingReplyRegistry(),
            launchActivity = {
                oldLaunches.add(it)
                true
            },
            mainExecutor = ImmediateMainExecutor(),
        )
        oldAdapter.openRoute(sampleRequest(requestId = 1L)) {}
        val quarantinedCode = oldLaunches[0].activityRequestCode
        val savedCodes = oldCoordinator.snapshotOutstandingRequestCodes()

        // New OS process restores saved state and quarantines old outstanding codes.
        val lifecycle2 = HostEngineLifecycle()
        val newCoordinator = CmpNavigationCoordinator(processInstanceId = "new-proc")
        newCoordinator.restoreSavedInstanceState("old-proc", savedCodes)
        assertEquals(1, newCoordinator.quarantinedRequestCodeCount)

        val newBinding = lifecycle2.attach {}
        val newReplies = PendingReplyRegistry()
        val newLaunches = mutableListOf<CmpHostLaunchContract.LaunchPayload>()
        val newAdapter = CmpNavigationTypedAdapter(
            coordinator = newCoordinator,
            hostEngineLifecycle = lifecycle2,
            binding = newBinding,
            replies = newReplies,
            launchActivity = {
                newLaunches.add(it)
                true
            },
            mainExecutor = ImmediateMainExecutor(),
        )

        var newResult: Result<CmpRouteResultDto>? = null
        newAdapter.openRoute(sampleRequest(requestId = 1L)) { newResult = it }
        assertEquals(1, newLaunches.size)
        assertFalse(newLaunches[0].activityRequestCode == quarantinedCode)

        // Late payloadless RESULT_CANCELED on quarantinedCode is discarded and clears quarantine.
        newAdapter.onDecodedActivityResult(
            quarantinedCode,
            Activity.RESULT_CANCELED,
            CmpHostLaunchContract.decodeResultFields(
                hasIdentityExtras = false,
                processInstanceId = null,
                sessionToken = -1L,
                requestId = -1L,
                outcomeRaw = CmpRouteOutcome.DISMISSED.raw,
                url = null,
            ),
        )
        assertEquals(0, newCoordinator.quarantinedRequestCodeCount)
        assertNull(newResult)
        assertTrue(newCoordinator.isActiveSession("new-proc", newLaunches[0].sessionToken, 1L))

        newAdapter.onDecodedActivityResult(
            newLaunches[0].activityRequestCode,
            Activity.RESULT_OK,
            CmpHostLaunchContract.decodeResultFields(
                hasIdentityExtras = true,
                processInstanceId = "new-proc",
                sessionToken = newLaunches[0].sessionToken,
                requestId = 1L,
                outcomeRaw = CmpRouteOutcome.DISMISSED.raw,
                url = null,
            ),
        )
        assertEquals(CmpRouteOutcome.DISMISSED, newResult?.getOrNull()?.outcome)
    }

    @Test
    fun malformedPartialIdentityResultFailsClosedAndAllowsNextOpen() {
        val lifecycle = HostEngineLifecycle()
        val coordinator = CmpNavigationCoordinator(processInstanceId = "proc-1")
        val replies = PendingReplyRegistry()
        val binding = lifecycle.attach {}
        val launches = mutableListOf<CmpHostLaunchContract.LaunchPayload>()
        var scheduledCount = 0
        var cancelledCount = 0
        val adapter = CmpNavigationTypedAdapter(
            coordinator = coordinator,
            hostEngineLifecycle = lifecycle,
            binding = binding,
            replies = replies,
            launchActivity = {
                launches.add(it)
                true
            },
            mainExecutor = ImmediateMainExecutor(),
            delayScheduler = object : CmpNavigationTypedAdapter.DelayScheduler {
                override fun schedule(delayMs: Long, action: () -> Unit): () -> Unit {
                    scheduledCount += 1
                    return { cancelledCount += 1 }
                }
            },
        )

        var firstCallbacks = 0
        var firstResult: Result<CmpRouteResultDto>? = null
        adapter.openRoute(sampleRequest(requestId = 401L)) {
            firstCallbacks += 1
            firstResult = it
        }
        val payload1 = launches[0]

        // Trusted requestCode returned partial identity extras (missing processInstanceId).
        adapter.onDecodedActivityResult(
            payload1.activityRequestCode,
            Activity.RESULT_OK,
            CmpHostLaunchContract.decodeResultFields(
                hasIdentityExtras = true,
                processInstanceId = null,
                sessionToken = payload1.sessionToken,
                requestId = 401L,
                outcomeRaw = CmpRouteOutcome.OPEN_EXTERNAL_URL.raw,
                url = "https://github.com/RinnMoe/my_chu",
            ),
        )
        coordinator.onHostActivityFinished(payload1.sessionToken)

        assertEquals(1, firstCallbacks)
        assertEquals(
            TypedBridgeContract.CODE_CMP_NAV_LAUNCH_FAILED,
            (firstResult?.exceptionOrNull() as? FlutterError)?.code,
        )
        assertEquals(0, adapter.pendingCount)
        assertEquals(0, replies.pendingCount)
        assertFalse(coordinator.hasActiveSession)

        // Next open succeeds cleanly.
        var secondResult: Result<CmpRouteResultDto>? = null
        adapter.openRoute(sampleRequest(requestId = 402L)) { secondResult = it }
        assertEquals(2, launches.size)
        adapter.onDecodedActivityResult(
            launches[1].activityRequestCode,
            Activity.RESULT_OK,
            CmpHostLaunchContract.decodeResultFields(
                hasIdentityExtras = true,
                processInstanceId = "proc-1",
                sessionToken = launches[1].sessionToken,
                requestId = 402L,
                outcomeRaw = CmpRouteOutcome.OPEN_THIRD_PARTY_LICENSES.raw,
                url = null,
            ),
        )
        assertEquals(CmpRouteOutcome.OPEN_THIRD_PARTY_LICENSES, secondResult?.getOrNull()?.outcome)
    }

    @Test
    fun hostFinishedWithoutValidResultSettlesAfterBoundedGraceWithoutTimingOutReading() {
        val lifecycle = HostEngineLifecycle()
        val coordinator = CmpNavigationCoordinator(processInstanceId = "proc-1")
        val replies = PendingReplyRegistry()
        val binding = lifecycle.attach {}
        val launches = mutableListOf<CmpHostLaunchContract.LaunchPayload>()
        val scheduledTasks = mutableListOf<Pair<Long, () -> Unit>>()
        var cancelledGraceCount = 0
        val fakeScheduler = object : CmpNavigationTypedAdapter.DelayScheduler {
            override fun schedule(delayMs: Long, action: () -> Unit): () -> Unit {
                scheduledTasks.add(delayMs to action)
                return { cancelledGraceCount += 1 }
            }
        }
        val adapter = CmpNavigationTypedAdapter(
            coordinator = coordinator,
            hostEngineLifecycle = lifecycle,
            binding = binding,
            replies = replies,
            launchActivity = {
                launches.add(it)
                true
            },
            mainExecutor = ImmediateMainExecutor(),
            delayScheduler = fakeScheduler,
            hostFinishedGraceMs = 500L,
        )

        var firstCallbacks = 0
        var firstResult: Result<CmpRouteResultDto>? = null
        adapter.openRoute(sampleRequest(requestId = 501L)) {
            firstCallbacks += 1
            firstResult = it
        }
        val payload1 = launches[0]
        val closer = object : CmpNavigationCoordinator.HostCloser {
            override fun closeAsCancelled() {}
        }
        assertTrue(coordinator.attachHost(payload1.sessionToken, closer))

        // While user is still reading (hostFinished == false), NO grace timer may be scheduled.
        assertTrue(scheduledTasks.isEmpty())

        // Host finishes without delivering a valid result (e.g. only foreign identity arrived).
        coordinator.detachHost(payload1.sessionToken, closer)
        coordinator.onHostActivityFinished(payload1.sessionToken)
        assertEquals(1, scheduledTasks.size)
        assertEquals(500L, scheduledTasks[0].first)
        assertNull(firstResult)

        // Advance past grace deadline -> fail-closed once, keep code reserved, allow next open.
        scheduledTasks[0].second.invoke()
        assertEquals(1, firstCallbacks)
        assertEquals(
            TypedBridgeContract.CODE_CMP_NAV_LAUNCH_FAILED,
            (firstResult?.exceptionOrNull() as? FlutterError)?.code,
        )
        assertEquals(0, adapter.pendingCount)
        assertEquals(0, replies.pendingCount)
        assertFalse(coordinator.hasActiveSession)
        assertEquals(1, coordinator.outstandingRequestCodeCount)

        // Second open succeeds on a different requestCode.
        var secondResult: Result<CmpRouteResultDto>? = null
        adapter.openRoute(sampleRequest(requestId = 502L)) { secondResult = it }
        assertEquals(2, launches.size)
        assertFalse(launches[1].activityRequestCode == payload1.activityRequestCode)

        // Ultra-late callback on payload1's requestCode releases reservation without hurting launch 2.
        adapter.onDecodedActivityResult(
            payload1.activityRequestCode,
            Activity.RESULT_OK,
            CmpHostLaunchContract.decodeResultFields(
                hasIdentityExtras = true,
                processInstanceId = "proc-1",
                sessionToken = payload1.sessionToken,
                requestId = 501L,
                outcomeRaw = CmpRouteOutcome.DISMISSED.raw,
                url = null,
            ),
        )
        assertEquals(1, coordinator.outstandingRequestCodeCount)
        assertNull(secondResult)

        // Normal settlement of launch 2 cancels any scheduled grace task cleanly.
        coordinator.onHostActivityFinished(launches[1].sessionToken)
        assertEquals(2, scheduledTasks.size)
        adapter.onDecodedActivityResult(
            launches[1].activityRequestCode,
            Activity.RESULT_OK,
            CmpHostLaunchContract.decodeResultFields(
                hasIdentityExtras = true,
                processInstanceId = "proc-1",
                sessionToken = launches[1].sessionToken,
                requestId = 502L,
                outcomeRaw = CmpRouteOutcome.DISMISSED.raw,
                url = null,
            ),
        )
        assertEquals(1, cancelledGraceCount)
        assertEquals(CmpRouteOutcome.DISMISSED, secondResult?.getOrNull()?.outcome)
    }

    @Test
    fun staleProcessIdAndMismatchedRequestIdNeverEvictActiveSession() {
        val lifecycle = HostEngineLifecycle()
        val coordinator = CmpNavigationCoordinator(processInstanceId = "proc-1")
        val replies = PendingReplyRegistry()
        val binding = lifecycle.attach {}
        val launches = mutableListOf<CmpHostLaunchContract.LaunchPayload>()
        var scheduledCount = 0
        var cancelledCount = 0
        val adapter = CmpNavigationTypedAdapter(
            coordinator = coordinator,
            hostEngineLifecycle = lifecycle,
            binding = binding,
            replies = replies,
            launchActivity = {
                launches.add(it)
                true
            },
            mainExecutor = ImmediateMainExecutor(),
            delayScheduler = object : CmpNavigationTypedAdapter.DelayScheduler {
                override fun schedule(delayMs: Long, action: () -> Unit): () -> Unit {
                    scheduledCount += 1
                    return { cancelledCount += 1 }
                }
            },
        )

        var activeResult: Result<CmpRouteResultDto>? = null
        adapter.openRoute(sampleRequest(requestId = 301L)) { activeResult = it }
        val payload = launches[0]

        // Wrong processInstanceId on current requestCode must NOT evict the active session.
        adapter.onDecodedActivityResult(
            payload.activityRequestCode,
            Activity.RESULT_OK,
            CmpHostLaunchContract.decodeResultFields(
                hasIdentityExtras = true,
                processInstanceId = "other-proc",
                sessionToken = payload.sessionToken,
                requestId = 301L,
                outcomeRaw = CmpRouteOutcome.DISMISSED.raw,
                url = null,
            ),
        )
        // Wrong requestId on current sessionToken & requestCode must NOT evict the active session.
        adapter.onDecodedActivityResult(
            payload.activityRequestCode,
            Activity.RESULT_OK,
            CmpHostLaunchContract.decodeResultFields(
                hasIdentityExtras = true,
                processInstanceId = "proc-1",
                sessionToken = payload.sessionToken,
                requestId = 999L,
                outcomeRaw = CmpRouteOutcome.DISMISSED.raw,
                url = null,
            ),
        )

        assertNull(activeResult)
        assertEquals(1, adapter.pendingCount)
        assertEquals(1, replies.pendingCount)
        assertTrue(coordinator.isActiveSession("proc-1", payload.sessionToken, 301L))

        // Valid matching result still succeeds cleanly.
        adapter.onDecodedActivityResult(
            payload.activityRequestCode,
            Activity.RESULT_OK,
            CmpHostLaunchContract.decodeResultFields(
                hasIdentityExtras = true,
                processInstanceId = "proc-1",
                sessionToken = payload.sessionToken,
                requestId = 301L,
                outcomeRaw = CmpRouteOutcome.OPEN_EXTERNAL_URL.raw,
                url = "https://github.com/RinnMoe/my_chu",
            ),
        )
        assertEquals(CmpRouteOutcome.OPEN_EXTERNAL_URL, activeResult?.getOrNull()?.outcome)
        assertEquals(0, replies.pendingCount)
    }

    @Test
    fun detachedEngineSettlesPendingAndMainActivityTeardownOrderPreventsDeadlock() {
        val lifecycle = HostEngineLifecycle()
        val coordinator = CmpNavigationCoordinator(processInstanceId = "proc-1")
        val replies1 = PendingReplyRegistry()
        val binding1 = lifecycle.attach {}
        val launches = mutableListOf<CmpHostLaunchContract.LaunchPayload>()
        val adapter1 = CmpNavigationTypedAdapter(
            coordinator = coordinator,
            hostEngineLifecycle = lifecycle,
            binding = binding1,
            replies = replies1,
            launchActivity = {
                launches.add(it)
                true
            },
            mainExecutor = ImmediateMainExecutor(),
        )

        // Sub-case A: adapter.dispose() before replies.clear() settles pending with TYPED_ENGINE_DETACHED.
        var oldResultA: Result<CmpRouteResultDto>? = null
        adapter1.openRoute(sampleRequest(requestId = 1L)) { oldResultA = it }
        adapter1.dispose()
        lifecycle.detach(binding1)
        assertEquals(0, adapter1.pendingCount)
        assertEquals(0, replies1.pendingCount)
        assertEquals(
            TypedBridgeContract.CODE_ENGINE_DETACHED,
            (oldResultA?.exceptionOrNull() as? FlutterError)?.code,
        )

        // New binding supersedes orphaned active session and requests closing any attached old host.
        val replies2 = PendingReplyRegistry()
        val binding2 = lifecycle.attach {}
        val adapter2 = CmpNavigationTypedAdapter(
            coordinator = coordinator,
            hostEngineLifecycle = lifecycle,
            binding = binding2,
            replies = replies2,
            launchActivity = {
                launches.add(it)
                true
            },
            mainExecutor = ImmediateMainExecutor(),
        )

        var oldHostClosed = false
        val orphanedCloser = object : CmpNavigationCoordinator.HostCloser {
            override fun closeAsCancelled() {
                oldHostClosed = true
            }
        }
        // Attach before detaching: prepare a second detached owner test.
        // Late result from binding1 must be discarded safely.
        adapter2.onDecodedActivityResult(
            launches[0].activityRequestCode,
            Activity.RESULT_OK,
            CmpHostLaunchContract.decodeResultFields(
                hasIdentityExtras = true,
                processInstanceId = "proc-1",
                sessionToken = launches[0].sessionToken,
                requestId = 1L,
                outcomeRaw = CmpRouteOutcome.DISMISSED.raw,
                url = null,
            ),
        )
        assertFalse(coordinator.hasActiveSession)

        // Sub-case B: MainActivity.releaseEngineBindings() real teardown order:
        // pendingReplies.clear() runs BEFORE adapter2.dispose().
        var resultB: Result<CmpRouteResultDto>? = null
        adapter2.openRoute(sampleRequest(requestId = 2L)) { resultB = it }
        assertTrue(coordinator.attachHost(launches[1].sessionToken, orphanedCloser))

        replies2.clear()
        adapter2.dispose()
        lifecycle.detach(binding2)

        assertNull(resultB)
        assertEquals(0, adapter2.pendingCount)
        assertEquals(0, replies2.pendingCount)

        // Binding3 takes over orphaned session and invokes closeAsCancelled on old attached host.
        val replies3 = PendingReplyRegistry()
        val binding3 = lifecycle.attach {}
        val adapter3 = CmpNavigationTypedAdapter(
            coordinator = coordinator,
            hostEngineLifecycle = lifecycle,
            binding = binding3,
            replies = replies3,
            launchActivity = {
                launches.add(it)
                true
            },
            mainExecutor = ImmediateMainExecutor(),
        )
        var resultC: Result<CmpRouteResultDto>? = null
        adapter3.openRoute(sampleRequest(requestId = 3L)) { resultC = it }
        assertTrue(oldHostClosed)

        adapter3.onDecodedActivityResult(
            launches[2].activityRequestCode,
            Activity.RESULT_OK,
            CmpHostLaunchContract.decodeResultFields(
                hasIdentityExtras = true,
                processInstanceId = "proc-1",
                sessionToken = launches[2].sessionToken,
                requestId = 3L,
                outcomeRaw = CmpRouteOutcome.OPEN_THIRD_PARTY_LICENSES.raw,
                url = null,
            ),
        )
        assertEquals(CmpRouteOutcome.OPEN_THIRD_PARTY_LICENSES, resultC?.getOrNull()?.outcome)
    }

    @Test
    fun explicitCancelClosesAttachedHostAndDropsLateResultEvenWhenRequestIdIsReused() {
        val lifecycle = HostEngineLifecycle()
        val coordinator = CmpNavigationCoordinator(processInstanceId = "proc-1")
        val replies = PendingReplyRegistry()
        val binding = lifecycle.attach {}
        val launches = mutableListOf<CmpHostLaunchContract.LaunchPayload>()
        var scheduledCount = 0
        var cancelledCount = 0
        val adapter = CmpNavigationTypedAdapter(
            coordinator = coordinator,
            hostEngineLifecycle = lifecycle,
            binding = binding,
            replies = replies,
            launchActivity = {
                launches.add(it)
                true
            },
            mainExecutor = ImmediateMainExecutor(),
            delayScheduler = object : CmpNavigationTypedAdapter.DelayScheduler {
                override fun schedule(delayMs: Long, action: () -> Unit): () -> Unit {
                    scheduledCount += 1
                    return { cancelledCount += 1 }
                }
            },
        )

        var firstResult: Result<CmpRouteResultDto>? = null
        adapter.openRoute(sampleRequest(requestId = 7L)) { firstResult = it }
        val firstPayload = launches[0]

        var closerCalled = 0
        val closer = object : CmpNavigationCoordinator.HostCloser {
            override fun closeAsCancelled() {
                closerCalled += 1
            }
        }
        assertTrue(coordinator.attachHost(firstPayload.sessionToken, closer))

        adapter.cancelRoute(7L)
        assertEquals(1, closerCalled)
        assertEquals(
            TypedBridgeContract.CODE_CMP_NAV_CANCELLED,
            (firstResult?.exceptionOrNull() as? FlutterError)?.code,
        )
        assertEquals(0, adapter.pendingCount)
        assertEquals(0, replies.pendingCount)

        // Reuse requestId = 7 for a fresh session.
        var secondResult: Result<CmpRouteResultDto>? = null
        adapter.openRoute(sampleRequest(requestId = 7L)) { secondResult = it }
        val secondPayload = launches[1]

        // Late result from the cancelled first session must not settle the second request.
        adapter.onDecodedActivityResult(
            firstPayload.activityRequestCode,
            Activity.RESULT_OK,
            CmpHostLaunchContract.decodeResultFields(
                hasIdentityExtras = true,
                processInstanceId = "proc-1",
                sessionToken = firstPayload.sessionToken,
                requestId = 7L,
                outcomeRaw = CmpRouteOutcome.DISMISSED.raw,
                url = null,
            ),
        )
        assertNull(secondResult)

        // Result from the second session succeeds normally.
        adapter.onDecodedActivityResult(
            secondPayload.activityRequestCode,
            Activity.RESULT_OK,
            CmpHostLaunchContract.decodeResultFields(
                hasIdentityExtras = true,
                processInstanceId = "proc-1",
                sessionToken = secondPayload.sessionToken,
                requestId = 7L,
                outcomeRaw = CmpRouteOutcome.OPEN_THIRD_PARTY_LICENSES.raw,
                url = null,
            ),
        )
        assertEquals(CmpRouteOutcome.OPEN_THIRD_PARTY_LICENSES, secondResult?.getOrNull()?.outcome)
    }

    @Test
    fun staleIntentAndProcessRestartPayloadsAreRejected() {
        val validColors = LongArray(EffectivePaletteSnapshot.COLOR_ROLE_COUNT) { 0xFF112233L }
        val staleProcess = CmpHostLaunchContract.decodeLaunchFields(
            processInstanceId = "old-proc",
            sessionToken = 1L,
            requestId = 1L,
            routeRaw = CmpRouteId.OPEN_SOURCE.raw,
            isDark = false,
            pureBlackDark = false,
            colors = validColors,
            expectedProcessInstanceId = "current-proc",
        )
        assertTrue(staleProcess is CmpHostLaunchContract.DecodeLaunchResult.Invalid)

        val unknownRoute = CmpHostLaunchContract.decodeLaunchFields(
            processInstanceId = "current-proc",
            sessionToken = 1L,
            requestId = 1L,
            routeRaw = 999,
            isDark = false,
            pureBlackDark = false,
            colors = validColors,
            expectedProcessInstanceId = "current-proc",
        )
        assertTrue(unknownRoute is CmpHostLaunchContract.DecodeLaunchResult.Invalid)

        val badPalette = CmpHostLaunchContract.decodeLaunchFields(
            processInstanceId = "current-proc",
            sessionToken = 1L,
            requestId = 1L,
            routeRaw = CmpRouteId.OPEN_SOURCE.raw,
            isDark = true,
            pureBlackDark = true,
            colors = LongArray(10),
            expectedProcessInstanceId = "current-proc",
        )
        assertTrue(badPalette is CmpHostLaunchContract.DecodeLaunchResult.Invalid)

        // Coordinator holds no Binding reference and respects processInstanceId + requestId + hostFinished.
        val hasBindingField = CmpNavigationCoordinator::class.java.declaredFields.any {
            HostEngineLifecycle.Binding::class.java.isAssignableFrom(it.type)
        }
        assertFalse(hasBindingField)

        val coordinator = CmpNavigationCoordinator(processInstanceId = "current-proc")
        val ownerToken = coordinator.allocateOwnerToken()
        val accepted = coordinator.tryBeginSession(ownerToken, 5L, CmpRouteId.OPEN_SOURCE)
            as CmpNavigationCoordinator.BeginResult.Accepted
        assertTrue(coordinator.isActiveSession("current-proc", accepted.sessionToken, 5L))
        assertFalse(coordinator.isActiveSession("current-proc", accepted.sessionToken, 99L))
        assertFalse(coordinator.isActiveSession("other-proc", accepted.sessionToken, 5L))

        val closer = object : CmpNavigationCoordinator.HostCloser {
            override fun closeAsCancelled() {}
        }
        val weakCloserRef = WeakReference(closer)
        assertTrue(coordinator.attachHost(accepted.sessionToken, closer))
        assertNotNull(weakCloserRef.get())
        coordinator.detachHost(accepted.sessionToken, closer)

        coordinator.onHostActivityFinished(accepted.sessionToken)
        assertFalse(coordinator.isActiveSession("current-proc", accepted.sessionToken, 5L))
    }

    @Test
    fun launchFailureReleasesCoordinatorSessionAndRedactsException() {
        val lifecycle = HostEngineLifecycle()
        val coordinator = CmpNavigationCoordinator(processInstanceId = "proc-1")
        val replies = PendingReplyRegistry()
        val binding = lifecycle.attach {}
        val recordedOps = mutableListOf<String>()
        val previousSink = TypedDiagnostics.sink
        TypedDiagnostics.sink = { _, op -> recordedOps.add(op) }
        try {
            val adapter = CmpNavigationTypedAdapter(
                coordinator = coordinator,
                hostEngineLifecycle = lifecycle,
                binding = binding,
                replies = replies,
                launchActivity = {
                    throw IllegalStateException("sensitive-internal-detail")
                },
                mainExecutor = ImmediateMainExecutor(),
            )

            var result: Result<CmpRouteResultDto>? = null
            adapter.openRoute(sampleRequest(requestId = 1L)) { result = it }

            val error = result?.exceptionOrNull() as? FlutterError
            assertNotNull(error)
            assertEquals(TypedBridgeContract.CODE_CMP_NAV_LAUNCH_FAILED, error?.code)
            assertFalse((error?.message ?: "").contains("sensitive-internal-detail"))
            assertNull(error?.details)
            assertFalse(coordinator.hasActiveSession)
            assertEquals(0, replies.pendingCount)
            assertEquals(0, adapter.pendingCount)
            assertEquals(listOf("cmpNav.launchActivity"), recordedOps)
        } finally {
            TypedDiagnostics.sink = previousSink
        }
    }

    @Test
    fun buildGateDisablesTypedRegistrationInProfileAndRelease() {
        assertTrue(isTypedBridgeEnabled("debug"))
        assertFalse(isTypedBridgeEnabled("profile"))
        assertFalse(isTypedBridgeEnabled("release"))
    }
}
