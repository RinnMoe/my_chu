package moe.rinn.mychu.typed.campus

import io.flutter.plugin.common.BinaryMessenger
import java.io.File
import java.nio.ByteBuffer
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import moe.rinn.mychu.HostEngineLifecycle
import moe.rinn.mychu.PendingReplyRegistry
import moe.rinn.mychu.shared.campus.s3.CampusHostAvailabilitySummary
import moe.rinn.mychu.shared.campus.s3.CampusHostReadPayloadKind
import moe.rinn.mychu.shared.campus.s3.CampusHostStatusCode
import moe.rinn.mychu.shared.campus.s3.CampusHostTypedReadOutcome
import moe.rinn.mychu.shared.campus.s3.CampusHostWebViewLeaseOutcome
import moe.rinn.mychu.shared.campus.s3.CampusHostWebViewService
import moe.rinn.mychu.shared.campus.s3.CampusSessionHostGate
import moe.rinn.mychu.shared.campus.s3.CampusSessionTypedHostPort
import moe.rinn.mychu.shared.campus.s3.DisabledCampusSessionTypedHostPort
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

private class NoOpBinaryMessenger : BinaryMessenger {
    val handlers = mutableMapOf<String, BinaryMessenger.BinaryMessageHandler?>()
    override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {
        handlers[channel] = handler
    }
    override fun send(channel: String, message: ByteBuffer?) = Unit
    override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) = Unit
}

private class FakeCampusHostPort(
    override val isEnabled: Boolean = true,
) : CampusSessionTypedHostPort {
    var readCalls = 0
    var acquireCalls = 0
    var revokeCalls = 0
    var detachedEngines = mutableListOf<String>()
    var throwOnSummary: Throwable? = null
    var throwOnRead: Throwable? = null
    var readGate: CompletableDeferred<Unit>? = null
    var onReadEntered: CompletableDeferred<Unit>? = null
    var detachResult: Boolean = true
    var throwOnDetach: Throwable? = null
    var detachEntered: CompletableDeferred<Unit>? = null
    var detachGate: CompletableDeferred<Unit>? = null
    var revokeStatus: CampusHostStatusCode = CampusHostStatusCode.OK
    var throwOnRevoke: Throwable? = null
    private val handleLock = Any()
    private var handleSeq = 0
    val activeHandles = mutableSetOf<String>()
    val revokedHandles = mutableListOf<String>()

    override fun availabilitySummary(): CampusHostAvailabilitySummary {
        throwOnSummary?.let { throw it }
        return CampusHostAvailabilitySummary(
            enabled = isEnabled,
            totalServices = 18,
            typedServiceCount = 4,
            webViewServiceCount = 3,
            rootOnlyServiceCount = 1,
            unavailableServiceCount = 10,
        )
    }

    override suspend fun executeTypedRead(
        engineBindingId: String,
        bindingLeaseId: String,
        operationId: String,
    ): CampusHostTypedReadOutcome {
        readCalls += 1
        onReadEntered?.complete(Unit)
        readGate?.await()
        throwOnRead?.let { throw it }
        return CampusHostTypedReadOutcome(
            status = CampusHostStatusCode.OK,
            operationId = operationId,
            payloadKind = CampusHostReadPayloadKind.PORTAL_USER,
            displayName = "Synthetic Student",
        )
    }

    override suspend fun acquireWebViewLease(
        engineBindingId: String,
        bindingLeaseId: String,
        service: CampusHostWebViewService,
    ): CampusHostWebViewLeaseOutcome {
        acquireCalls += 1
        val handle = synchronized(handleLock) {
            handleSeq += 1
            val h = "wv-opaque-$handleSeq"
            activeHandles += h
            h
        }
        return CampusHostWebViewLeaseOutcome(
            status = CampusHostStatusCode.OK,
            leaseHandle = handle,
            service = service,
        )
    }

    override suspend fun revokeWebViewLease(
        engineBindingId: String,
        leaseHandle: String,
        service: CampusHostWebViewService,
    ): CampusHostWebViewLeaseOutcome {
        revokeCalls += 1
        throwOnRevoke?.let { throw it }
        if (revokeStatus == CampusHostStatusCode.OK) {
            synchronized(handleLock) {
                activeHandles.remove(leaseHandle)
                revokedHandles += leaseHandle
            }
        }
        return CampusHostWebViewLeaseOutcome(
            status = revokeStatus,
            code = if (revokeStatus == CampusHostStatusCode.OK) "REVOKED" else "WEBVIEW_CLEANUP_UNVERIFIED",
            service = service,
        )
    }

    override suspend fun detachEngine(engineBindingId: String): Boolean {
        detachEntered?.complete(Unit)
        detachGate?.await()
        throwOnDetach?.let { throw it }
        synchronized(handleLock) {
            detachedEngines += engineBindingId
            if (detachResult) {
                activeHandles.clear()
            }
        }
        return detachResult
    }

    fun activeHandleCount(): Int = synchronized(handleLock) { activeHandles.size }
    fun activeHandlesSnapshot(): Set<String> = synchronized(handleLock) { activeHandles.toSet() }
}

class CampusSessionTypedAdapterTest {
    @Test
    fun defaultOffGateRejectsReleaseProfileAndDisabledDebug() {
        assertFalse(CampusSessionHostGate.DEFAULT_ENABLED)
        assertFalse(CampusSessionHostGate.isRegistrationAllowed(enabled = false, buildType = "debug"))
        assertFalse(CampusSessionHostGate.isRegistrationAllowed(enabled = true, buildType = "release"))
        assertFalse(CampusSessionHostGate.isRegistrationAllowed(enabled = true, buildType = "profile"))
        assertTrue(CampusSessionHostGate.isRegistrationAllowed(enabled = true, buildType = "debug"))

        val messenger = NoOpBinaryMessenger()
        val lifecycle = HostEngineLifecycle()
        val binding = lifecycle.attach {}
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        try {
            CampusSessionTypedRegistration.registerForDebugOrTestOnly(
                messenger = messenger,
                port = FakeCampusHostPort(isEnabled = true),
                lifecycle = lifecycle,
                binding = binding,
                replies = PendingReplyRegistry(),
                workerScope = scope,
                revocationScope = scope,
                engineBindingId = "eng-1",
                enabled = false,
                buildType = "debug",
            )()
            assertTrue(messenger.handlers.isEmpty())

            CampusSessionTypedRegistration.registerForDebugOrTestOnly(
                messenger = messenger,
                port = FakeCampusHostPort(isEnabled = true),
                lifecycle = lifecycle,
                binding = binding,
                replies = PendingReplyRegistry(),
                workerScope = scope,
                revocationScope = scope,
                engineBindingId = "eng-1",
                enabled = true,
                buildType = "release",
            )()
            assertTrue(messenger.handlers.isEmpty())
        } finally {
            scope.cancel()
            lifecycle.detach()
        }
    }

    @Test
    fun disabledPortAndInvalidEnvelopesFailClosedWithNoDispatch(): Unit = runBlocking {
        val lifecycle = HostEngineLifecycle()
        val binding = lifecycle.attach {}
        val disabledAdapter = CampusSessionTypedAdapter(
            port = DisabledCampusSessionTypedHostPort,
            lifecycle = lifecycle,
            binding = binding,
            replies = PendingReplyRegistry(),
            workerScope = this,
            revocationScope = this,
            engineBindingId = "eng-1",
            ioDispatcher = Dispatchers.Unconfined,
        )
        val disabledSummary = disabledAdapter.getGateStatus()
        assertFalse(disabledSummary.enabled)
        assertEquals(18L, disabledSummary.totalServices)
        assertEquals(4L, disabledSummary.typedServiceCount)
        assertEquals(3L, disabledSummary.webViewServiceCount)
        assertEquals(1L, disabledSummary.rootOnlyServiceCount)
        assertEquals(10L, disabledSummary.unavailableServiceCount)

        assertEquals(
            CampusSessionStatusDto.DISABLED,
            callRead(disabledAdapter, 1, 1, "lease-1", "information-portal.current-user").status,
        )

        val port = FakeCampusHostPort()
        val adapter = CampusSessionTypedAdapter(
            port = port,
            lifecycle = lifecycle,
            binding = binding,
            replies = PendingReplyRegistry(),
            workerScope = this,
            revocationScope = this,
            engineBindingId = "eng-1",
            ioDispatcher = Dispatchers.Unconfined,
        )
        assertEquals(
            CampusSessionStatusDto.PROTOCOL_MISMATCH,
            callRead(adapter, 1, 99, "lease-1", "information-portal.current-user").status,
        )
        assertEquals(
            CampusSessionStatusDto.INVALID_REQUEST,
            callRead(adapter, 0, 1, "lease-1", "information-portal.current-user").status,
        )
        assertEquals(
            CampusSessionStatusDto.INVALID_REQUEST,
            callRead(adapter, 1, 1, " ", "information-portal.current-user").status,
        )
        assertEquals(0, port.readCalls)
        adapter.close()
        lifecycle.detach()
    }

    @Test
    fun getGateStatusThrowsHostErrorInsteadOfFakeZeroDto(): Unit = runBlocking {
        val lifecycle = HostEngineLifecycle()
        val binding = lifecycle.attach {}
        val port = FakeCampusHostPort().apply {
            throwOnSummary = IllegalStateException("summary unavailable")
        }
        val adapter = CampusSessionTypedAdapter(
            port = port,
            lifecycle = lifecycle,
            binding = binding,
            replies = PendingReplyRegistry(),
            workerScope = this,
            revocationScope = this,
            engineBindingId = "eng-summary-err",
            ioDispatcher = Dispatchers.Unconfined,
        )
        try {
            var caught: FlutterError? = null
            try {
                adapter.getGateStatus()
            } catch (error: FlutterError) {
                caught = error
            }
            assertNotNull(caught)
            assertEquals("HOST_ERROR", caught?.code)
        } finally {
            adapter.close()
            lifecycle.detach()
        }
    }

    @Test
    fun readCancellationPropagatesAndDoesNotEmitHostError(): Unit = runBlocking {
        val lifecycle = HostEngineLifecycle()
        val binding = lifecycle.attach {}
        val port = FakeCampusHostPort().apply {
            throwOnRead = CancellationException("upstream cancelled")
        }
        val workerScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val revocationScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val adapter = CampusSessionTypedAdapter(
            port = port,
            lifecycle = lifecycle,
            binding = binding,
            replies = PendingReplyRegistry(),
            workerScope = workerScope,
            revocationScope = revocationScope,
            engineBindingId = "eng-cancel-prop",
            ioDispatcher = Dispatchers.Default,
        )
        try {
            val callbackCalled = CompletableDeferred<CampusTypedReadResultDto>()
            adapter.executeTypedRead(50, 1, "lease-1", "information-portal.current-user") {
                callbackCalled.complete(it.getOrThrow())
            }
            // Wait briefly for the coroutine to finish; CancellationException must not be converted to HOST_ERROR.
            val gotCallback = kotlinx.coroutines.withTimeoutOrNull(150L) { callbackCalled.await() }
            assertNull(gotCallback)
        } finally {
            adapter.close()
            workerScope.cancel()
            revocationScope.cancel()
            lifecycle.detach()
        }
    }

    @Test
    fun sanitizedReadUnapprovedWriteAndOpaqueWebViewHandle(): Unit = runBlocking {
        val lifecycle = HostEngineLifecycle()
        val binding = lifecycle.attach {}
        val port = FakeCampusHostPort()
        val adapter = CampusSessionTypedAdapter(
            port = port,
            lifecycle = lifecycle,
            binding = binding,
            replies = PendingReplyRegistry(),
            workerScope = this,
            revocationScope = this,
            engineBindingId = "eng-1",
            ioDispatcher = Dispatchers.Unconfined,
        )
        val ok = callRead(adapter, 1, 1, "lease-1", "information-portal.current-user")
        assertEquals(CampusSessionStatusDto.OK, ok.status)
        assertEquals(CampusReadPayloadKindDto.PORTAL_USER, ok.payloadKind)
        assertEquals("Synthetic Student", ok.displayName)

        // Write is rejected with zero dispatch
        val writeDeferred = CompletableDeferred<CampusTypedReadResultDto>()
        adapter.executeTypedWrite(2, 1, "lease-1", "course-online.my-courses") {
            writeDeferred.complete(it.getOrThrow())
        }
        val writeRes = writeDeferred.await()
        assertEquals(CampusSessionStatusDto.INVALID_OPERATION, writeRes.status)
        assertEquals("UNREGISTERED_WRITE", writeRes.code)
        assertEquals(1, port.readCalls)

        // WebView handle is opaque and revocable
        val leaseDeferred = CompletableDeferred<CampusWebViewLeaseDto>()
        adapter.acquireWebViewLease(3, 1, "lease-1", CampusWebViewServiceDto.SERVICE_HALL) {
            leaseDeferred.complete(it.getOrThrow())
        }
        val lease = leaseDeferred.await()
        assertEquals(CampusSessionStatusDto.OK, lease.status)
        assertNotNull(lease.leaseHandle)
        assertFalse(lease.leaseHandle!!.contains("http"))

        val revokeDeferred = CompletableDeferred<CampusWebViewLeaseDto>()
        adapter.revokeWebViewLease(4, 1, lease.leaseHandle, CampusWebViewServiceDto.SERVICE_HALL) {
            revokeDeferred.complete(it.getOrThrow())
        }
        assertEquals(CampusSessionStatusDto.OK, revokeDeferred.await().status)
        assertEquals(1, port.acquireCalls)
        assertEquals(1, port.revokeCalls)
        adapter.close()
        lifecycle.detach()
    }

    @Test
    fun cancelCloseLateCallbackAndExceptionRedaction(): Unit = runBlocking {
        val lifecycle = HostEngineLifecycle()
        val binding = lifecycle.attach {}
        val port = FakeCampusHostPort()
        val workerScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val revocationScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val adapter = CampusSessionTypedAdapter(
            port = port,
            lifecycle = lifecycle,
            binding = binding,
            replies = PendingReplyRegistry(),
            workerScope = workerScope,
            revocationScope = revocationScope,
            engineBindingId = "eng-cancel",
            ioDispatcher = Dispatchers.Default,
        )
        try {
            // Cancel single request & reuse requestId safely
            val entered = CompletableDeferred<Unit>()
            val gate = CompletableDeferred<Unit>()
            port.onReadEntered = entered
            port.readGate = gate
            val firstReply = CompletableDeferred<CampusTypedReadResultDto>()
            adapter.executeTypedRead(10, 1, "lease-1", "information-portal.current-user") {
                firstReply.complete(it.getOrThrow())
            }
            entered.await()
            adapter.cancelRequest(10)
            assertEquals(CampusSessionStatusDto.CANCELLED, firstReply.await().status)

            // Exception redaction
            port.onReadEntered = null
            port.readGate = null
            port.throwOnRead = IllegalStateException("SECRET_TOKEN=leaked-12345")
            val failed = callRead(adapter, 10, 1, "lease-1", "information-portal.current-user")
            assertEquals(CampusSessionStatusDto.FAILED, failed.status)
            assertEquals("HOST_ERROR", failed.code)
            assertFalse(failed.toString().contains("SECRET_TOKEN"))
            assertNull(failed.displayName)

            // Close fences and detaches engine
            port.throwOnRead = null
            val closeGate = CompletableDeferred<Unit>()
            val closeEntered = CompletableDeferred<Unit>()
            port.onReadEntered = closeEntered
            port.readGate = closeGate
            val detachedReply = CompletableDeferred<CampusTypedReadResultDto>()
            adapter.executeTypedRead(11, 1, "lease-1", "information-portal.current-user") {
                detachedReply.complete(it.getOrThrow())
            }
            closeEntered.await()
            adapter.close()
            assertEquals(CampusSessionStatusDto.ENGINE_DETACHED, detachedReply.await().status)
            closeGate.complete(Unit)

            // Late call after close is immediately ENGINE_DETACHED
            assertEquals(
                CampusSessionStatusDto.ENGINE_DETACHED,
                callRead(adapter, 12, 1, "lease-1", "information-portal.current-user").status,
            )
        } finally {
            workerScope.cancel()
            revocationScope.cancel()
            lifecycle.detach()
        }
    }

    @Test
    fun p1_04_acquireOwnershipTransferCancelReuseAndCloseDrain(): Unit = runBlocking {
        val lifecycle = HostEngineLifecycle()
        val binding = lifecycle.attach {}
        val port = FakeCampusHostPort()
        val workerScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val revocationScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val adapter = CampusSessionTypedAdapter(
            port = port,
            lifecycle = lifecycle,
            binding = binding,
            replies = PendingReplyRegistry(),
            workerScope = workerScope,
            revocationScope = revocationScope,
            engineBindingId = "eng-acquire",
            ioDispatcher = Dispatchers.Default,
        )
        try {
            // (a) Cancel after acquire returned live handle, before reply delivery -> auto-rollback exact handle
            val entered = CompletableDeferred<Unit>()
            val gate = CompletableDeferred<Unit>()
            adapter.onAfterAcquireBeforeReplyForTest = { reqId ->
                if (reqId == 20L && !entered.isCompleted) {
                    entered.complete(Unit)
                    gate.await()
                }
            }
            val firstReply = CompletableDeferred<CampusWebViewLeaseDto>()
            adapter.acquireWebViewLease(20, 1, "lease-1", CampusWebViewServiceDto.SERVICE_HALL) {
                firstReply.complete(it.getOrThrow())
            }
            entered.await()
            assertEquals(1, port.activeHandleCount())
            adapter.cancelRequest(20)
            assertEquals(CampusSessionStatusDto.CANCELLED, firstReply.await().status)

            // (b) Reuse requestId 20 immediately -> new handle wv-opaque-2 survives rollback of wv-opaque-1
            adapter.onAfterAcquireBeforeReplyForTest = null
            val secondReply = CompletableDeferred<CampusWebViewLeaseDto>()
            adapter.acquireWebViewLease(20, 1, "lease-1", CampusWebViewServiceDto.SERVICE_HALL) {
                secondReply.complete(it.getOrThrow())
            }
            val second = secondReply.await()
            assertEquals(CampusSessionStatusDto.OK, second.status)
            assertEquals("wv-opaque-2", second.leaseHandle)
            gate.complete(Unit)
            // Wait until first rollback drains
            val deadline = System.currentTimeMillis() + 2_000L
            while (port.revokedHandles.isEmpty() && System.currentTimeMillis() < deadline) {
                Thread.sleep(10)
            }
            assertEquals(listOf("wv-opaque-1"), port.revokedHandles)
            assertEquals(setOf("wv-opaque-2"), port.activeHandlesSnapshot())

            // (c) Explicit revoke releases wv-opaque-2
            val revokeReply = CompletableDeferred<CampusWebViewLeaseDto>()
            adapter.revokeWebViewLease(21, 1, "wv-opaque-2", CampusWebViewServiceDto.SERVICE_HALL) {
                revokeReply.complete(it.getOrThrow())
            }
            assertEquals(CampusSessionStatusDto.OK, revokeReply.await().status)
            assertEquals(0, port.activeHandleCount())

            // (d) Close after acquire returned live handle, before reply delivery -> rollback & detach drained
            val closeEntered = CompletableDeferred<Unit>()
            val closeGate = CompletableDeferred<Unit>()
            adapter.onAfterAcquireBeforeReplyForTest = { reqId ->
                if (reqId == 22L) {
                    closeEntered.complete(Unit)
                    closeGate.await()
                }
            }
            val closeReply = CompletableDeferred<CampusWebViewLeaseDto>()
            adapter.acquireWebViewLease(22, 1, "lease-1", CampusWebViewServiceDto.SERVICE_HALL) {
                closeReply.complete(it.getOrThrow())
            }
            closeEntered.await()
            assertEquals(1, port.activeHandleCount())
            adapter.close()
            assertEquals(CampusSessionStatusDto.ENGINE_DETACHED, closeReply.await().status)
            closeGate.complete(Unit)
            assertTrue(adapter.awaitCloseDrained(2_000L))
            assertEquals(0, port.activeHandleCount())
            assertTrue("wv-opaque-3" in port.revokedHandles)
            assertTrue("eng-acquire" in port.detachedEngines)
        } finally {
            workerScope.cancel()
            revocationScope.cancel()
            lifecycle.detach()
        }
    }

    @Test
    fun p1_04_r2_closeDrainPropagatesDelayedAndFailedHostCleanupWithoutLosingHandles(): Unit = runBlocking {
        // Case A: delayed host detach -> awaitCloseDrained returns false while paused, true once released
        val lifecycle1 = HostEngineLifecycle()
        val binding1 = lifecycle1.attach {}
        val port1 = FakeCampusHostPort()
        val worker1 = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val rev1 = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val adapter1 = CampusSessionTypedAdapter(
            port = port1,
            lifecycle = lifecycle1,
            binding = binding1,
            replies = PendingReplyRegistry(),
            workerScope = worker1,
            revocationScope = rev1,
            engineBindingId = "eng-r2-delay",
            ioDispatcher = Dispatchers.Default,
        )
        try {
            val entered = CompletableDeferred<Unit>()
            val gate = CompletableDeferred<Unit>()
            port1.detachEntered = entered
            port1.detachGate = gate
            adapter1.close()
            entered.await()
            assertFalse(adapter1.awaitCloseDrained(80L))
            gate.complete(Unit)
            assertTrue(adapter1.awaitCloseDrained(2_000L))
            assertTrue("eng-r2-delay" in port1.detachedEngines)
        } finally {
            worker1.cancel()
            rev1.cancel()
            lifecycle1.detach()
        }

        // Case B: failed rollback + failed host detach -> permanently false and handle retained
        val lifecycle2 = HostEngineLifecycle()
        val binding2 = lifecycle2.attach {}
        val port2 = FakeCampusHostPort().apply {
            revokeStatus = CampusHostStatusCode.CLEANUP_UNVERIFIED
            detachResult = false
        }
        val worker2 = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val rev2 = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val adapter2 = CampusSessionTypedAdapter(
            port = port2,
            lifecycle = lifecycle2,
            binding = binding2,
            replies = PendingReplyRegistry(),
            workerScope = worker2,
            revocationScope = rev2,
            engineBindingId = "eng-r2-fail",
            ioDispatcher = Dispatchers.Default,
        )
        try {
            val acqEntered = CompletableDeferred<Unit>()
            val acqGate = CompletableDeferred<Unit>()
            adapter2.onAfterAcquireBeforeReplyForTest = { reqId ->
                if (reqId == 30L) {
                    acqEntered.complete(Unit)
                    acqGate.await()
                }
            }
            val reply = CompletableDeferred<CampusWebViewLeaseDto>()
            adapter2.acquireWebViewLease(30, 1, "lease-1", CampusWebViewServiceDto.SERVICE_HALL) {
                reply.complete(it.getOrThrow())
            }
            acqEntered.await()
            adapter2.close()
            assertEquals(CampusSessionStatusDto.ENGINE_DETACHED, reply.await().status)
            acqGate.complete(Unit)

            assertFalse(adapter2.awaitCloseDrained(500L))
            assertEquals(1, adapter2.unverifiedRollbackCountForTest())
            // Second check still false (never reports drained on unverified cleanup)
            assertFalse(adapter2.awaitCloseDrained(500L))
            assertEquals(1, adapter2.unverifiedRollbackCountForTest())
        } finally {
            worker2.cancel()
            rev2.cancel()
            lifecycle2.detach()
        }
    }

    @Test
    fun productionAppSourcesDoNotRegisterCampusSessionBridge() {
        val androidCandidates = listOf(
            "src/main/kotlin/moe/rinn/mychu/MainActivity.kt",
            "src/main/kotlin/moe/rinn/mychu/AppContainer.kt",
            "../shared/src/commonMain/kotlin/moe/rinn/mychu/shared/SharedAppContainer.kt",
        )
        for (relative in androidCandidates) {
            val file = File(relative)
            assertTrue("expected source file $relative to exist", file.isFile)
            val text = file.readText()
            assertFalse("unexpected registration in $relative", text.contains("CampusSessionHostApi"))
            assertFalse("unexpected registration in $relative", text.contains("CampusSessionTypedAdapter"))
            assertFalse("unexpected registration in $relative", text.contains("CampusSessionTypedRegistration"))
        }
        val dartMain = File("../../lib/main.dart")
        assertTrue("expected source file ../../lib/main.dart to exist", dartMain.isFile)
        val dartMainText = dartMain.readText()
        assertFalse("unexpected import in lib/main.dart", dartMainText.contains("campus_session_kmp_client.dart"))
        assertFalse("unexpected import in lib/main.dart", dartMainText.contains("campus_session.g.dart"))
    }

    private suspend fun callRead(
        adapter: CampusSessionTypedAdapter,
        requestId: Long,
        protocolVersion: Long,
        bindingLeaseId: String,
        operationId: String,
    ): CampusTypedReadResultDto {
        val deferred = CompletableDeferred<CampusTypedReadResultDto>()
        adapter.executeTypedRead(requestId, protocolVersion, bindingLeaseId, operationId) {
            deferred.complete(it.getOrThrow())
        }
        return deferred.await()
    }
}
