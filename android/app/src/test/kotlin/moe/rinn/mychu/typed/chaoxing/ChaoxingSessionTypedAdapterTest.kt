package moe.rinn.mychu.typed.chaoxing

import io.flutter.plugin.common.BinaryMessenger
import java.io.File
import java.nio.ByteBuffer
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import moe.rinn.mychu.HostEngineLifecycle
import moe.rinn.mychu.PendingReplyRegistry
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingBridgeReadKind
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingBridgeReadSummary
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingBridgeStatus
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingBridgeStatusSummary
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingBridgeWebViewLeaseSummary
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingBridgeWebViewPage
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingIsolatedPlatformPort
import moe.rinn.mychu.shared.chaoxing.host.ChaoxingSessionHostGate
import moe.rinn.mychu.shared.chaoxing.host.DisabledChaoxingIsolatedPlatformPort
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

private class NoOpBinaryMessenger : BinaryMessenger {
    val handlers = mutableMapOf<String, BinaryMessenger.BinaryMessageHandler?>()
    override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {
        handlers[channel] = handler
    }
    override fun send(channel: String, message: ByteBuffer?) = Unit
    override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) = Unit
}

private class FakeChaoxingPlatformPort(
    override val isEnabled: Boolean = true,
) : ChaoxingIsolatedPlatformPort {
    var readCalls = 0
    var acquireCalls = 0
    var revokeCalls = 0
    var detachedEngines = mutableListOf<String>()
    var throwOnRead: Throwable? = null
    var throwOnStatus: Throwable? = null
    private var seq = 0

    override fun statusSummary(): ChaoxingBridgeStatusSummary {
        throwOnStatus?.let { throw it }
        return ChaoxingBridgeStatusSummary(enabled = isEnabled, privacyBlocked = false)
    }

    override suspend fun executeTypedRead(
        engineBindingId: String,
        kind: ChaoxingBridgeReadKind,
        argument: String?,
    ): ChaoxingBridgeReadSummary {
        readCalls += 1
        throwOnRead?.let { throw it }
        return ChaoxingBridgeReadSummary(
            status = ChaoxingBridgeStatus.OK,
            readKind = kind,
            itemCount = 3,
        )
    }

    override suspend fun acquireWebViewLease(
        engineBindingId: String,
        page: ChaoxingBridgeWebViewPage,
        noticeId: String?,
    ): ChaoxingBridgeWebViewLeaseSummary {
        acquireCalls += 1
        seq += 1
        return ChaoxingBridgeWebViewLeaseSummary(
            status = ChaoxingBridgeStatus.OK,
            leaseHandle = "cx-wv-lease-$seq",
            page = page,
        )
    }

    override suspend fun revokeWebViewLease(
        engineBindingId: String,
        leaseHandle: String,
        page: ChaoxingBridgeWebViewPage,
    ): ChaoxingBridgeWebViewLeaseSummary {
        revokeCalls += 1
        return ChaoxingBridgeWebViewLeaseSummary(
            status = ChaoxingBridgeStatus.OK,
            code = "REVOKED",
            page = page,
        )
    }

    override suspend fun detachEngine(engineBindingId: String): Boolean {
        detachedEngines += engineBindingId
        return true
    }

    override suspend fun close(): Boolean = true
}

class ChaoxingSessionTypedAdapterTest {
    @Test
    fun defaultOffGateRejectsReleaseProfileAndDisabledDebug() {
        assertFalse(ChaoxingSessionHostGate.DEFAULT_ENABLED)
        assertFalse(ChaoxingSessionHostGate.isRegistrationAllowed(enabled = false, buildType = "debug"))
        assertFalse(ChaoxingSessionHostGate.isRegistrationAllowed(enabled = true, buildType = "release"))
        assertFalse(ChaoxingSessionHostGate.isRegistrationAllowed(enabled = true, buildType = "profile"))
        assertTrue(ChaoxingSessionHostGate.isRegistrationAllowed(enabled = true, buildType = "debug"))

        val messenger = NoOpBinaryMessenger()
        val lifecycle = HostEngineLifecycle()
        val binding = lifecycle.attach {}
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        try {
            ChaoxingSessionTypedRegistration.registerForDebugOrTestOnly(
                messenger = messenger,
                port = FakeChaoxingPlatformPort(isEnabled = true),
                lifecycle = lifecycle,
                binding = binding,
                replies = PendingReplyRegistry(),
                workerScope = scope,
                revocationScope = scope,
                engineBindingId = "cx-eng-1",
                enabled = false,
                buildType = "debug",
            )()
            assertTrue(messenger.handlers.isEmpty())

            ChaoxingSessionTypedRegistration.registerForDebugOrTestOnly(
                messenger = messenger,
                port = FakeChaoxingPlatformPort(isEnabled = true),
                lifecycle = lifecycle,
                binding = binding,
                replies = PendingReplyRegistry(),
                workerScope = scope,
                revocationScope = scope,
                engineBindingId = "cx-eng-1",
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
    fun productionAppSourcesDoNotRegisterChaoxingSessionBridge() {
        val candidates = listOf(
            "src/main/kotlin/moe/rinn/mychu/MainActivity.kt",
            "src/main/kotlin/moe/rinn/mychu/AppContainer.kt",
            "../shared/src/commonMain/kotlin/moe/rinn/mychu/shared/SharedAppContainer.kt",
        )
        for (relative in candidates) {
            val file = File(relative)
            assertTrue("expected $relative to exist", file.isFile)
            val text = file.readText()
            assertFalse("unexpected Chaoxing registration in $relative", text.contains("ChaoxingSessionHostApi"))
            assertFalse("unexpected Chaoxing registration in $relative", text.contains("ChaoxingSessionTypedAdapter"))
            assertFalse("unexpected Chaoxing registration in $relative", text.contains("ChaoxingSessionTypedRegistration"))
        }
        val dartMain = File("../../lib/main.dart")
        assertTrue("expected ../../lib/main.dart to exist", dartMain.isFile)
        val dartMainText = dartMain.readText()
        assertFalse(dartMainText.contains("chaoxing_session_kmp_client.dart"))
        assertFalse(dartMainText.contains("chaoxing_session.g.dart"))
    }

    @Test
    fun disabledPortAndInvalidEnvelopeFailClosedWithZeroDispatch(): Unit = runBlocking {
        val lifecycle = HostEngineLifecycle()
        val binding = lifecycle.attach {}
        val disabledAdapter = ChaoxingSessionTypedAdapter(
            port = DisabledChaoxingIsolatedPlatformPort,
            lifecycle = lifecycle,
            binding = binding,
            replies = PendingReplyRegistry(),
            workerScope = this,
            revocationScope = this,
            engineBindingId = "cx-eng-1",
            ioDispatcher = Dispatchers.Unconfined,
        )
        assertFalse(disabledAdapter.getGateStatus().enabled)
        assertEquals(
            ChaoxingSessionStatusDto.DISABLED,
            callRead(disabledAdapter, 1, 1, ChaoxingReadKindDto.COURSES).status,
        )

        val port = FakeChaoxingPlatformPort()
        val adapter = ChaoxingSessionTypedAdapter(
            port = port,
            lifecycle = lifecycle,
            binding = binding,
            replies = PendingReplyRegistry(),
            workerScope = this,
            revocationScope = this,
            engineBindingId = "cx-eng-1",
            ioDispatcher = Dispatchers.Unconfined,
        )
        assertEquals(
            ChaoxingSessionStatusDto.PROTOCOL_MISMATCH,
            callRead(adapter, 1, 99, ChaoxingReadKindDto.COURSES).status,
        )
        assertEquals(
            ChaoxingSessionStatusDto.INVALID_REQUEST,
            callRead(adapter, 0, 1, ChaoxingReadKindDto.COURSES).status,
        )
        assertEquals(0, port.readCalls)
        adapter.close()
        lifecycle.detach()
    }

    @Test
    fun sanitizedReadOpaqueWebViewAndExceptionsDoNotFabricateSuccess(): Unit = runBlocking {
        val lifecycle = HostEngineLifecycle()
        val binding = lifecycle.attach {}
        val port = FakeChaoxingPlatformPort()
        val adapter = ChaoxingSessionTypedAdapter(
            port = port,
            lifecycle = lifecycle,
            binding = binding,
            replies = PendingReplyRegistry(),
            workerScope = this,
            revocationScope = this,
            engineBindingId = "cx-eng-2",
            ioDispatcher = Dispatchers.Unconfined,
        )

        val ok = callRead(adapter, 1, 1, ChaoxingReadKindDto.COURSES)
        assertEquals(ChaoxingSessionStatusDto.OK, ok.status)
        assertEquals(3L, ok.itemCount)

        // Write is forbidden with zero dispatch
        val writeDeferred = CompletableDeferred<ChaoxingTypedReadSummaryDto>()
        adapter.executeTypedWrite(2, 1, ChaoxingReadKindDto.COURSES) {
            writeDeferred.complete(it.getOrThrow())
        }
        assertEquals(ChaoxingSessionStatusDto.WRITE_FORBIDDEN, writeDeferred.await().status)
        assertEquals(1, port.readCalls)

        // Opaque WebView lease handle
        val leaseDeferred = CompletableDeferred<ChaoxingWebViewLeaseDto>()
        adapter.acquireWebViewLease(3, 1, ChaoxingWebViewPageDto.COURSE_DETAIL, null) {
            leaseDeferred.complete(it.getOrThrow())
        }
        val lease = leaseDeferred.await()
        assertEquals(ChaoxingSessionStatusDto.OK, lease.status)
        assertNotNull(lease.leaseHandle)
        assertTrue(lease.leaseHandle!!.startsWith("cx-wv-lease-"))
        assertFalse(lease.leaseHandle!!.contains("http"))

        val revokeDeferred = CompletableDeferred<ChaoxingWebViewLeaseDto>()
        adapter.revokeWebViewLease(4, 1, lease.leaseHandle, ChaoxingWebViewPageDto.COURSE_DETAIL) {
            revokeDeferred.complete(it.getOrThrow())
        }
        assertEquals(ChaoxingSessionStatusDto.OK, revokeDeferred.await().status)

        // Read exception is redacted and never fabricates empty success DTO
        port.throwOnRead = IllegalStateException("SECRET_COOKIE=_uid=12345")
        val failed = callRead(adapter, 5, 1, ChaoxingReadKindDto.COURSES)
        assertEquals(ChaoxingSessionStatusDto.FAILED, failed.status)
        assertEquals("HOST_ERROR", failed.code)
        assertNull(failed.itemCount)
        assertFalse(failed.toString().contains("SECRET_COOKIE"))

        // Status exception throws FlutterError rather than fabricating zero summary DTO
        port.throwOnStatus = IllegalStateException("boom")
        try {
            adapter.getGateStatus()
            fail("expected FlutterError")
        } catch (e: FlutterError) {
            assertEquals("HOST_ERROR", e.code)
        }

        adapter.close()
        lifecycle.detach()
    }

    private suspend fun callRead(
        adapter: ChaoxingSessionTypedAdapter,
        requestId: Long,
        protocolVersion: Long,
        kind: ChaoxingReadKindDto,
    ): ChaoxingTypedReadSummaryDto {
        val deferred = CompletableDeferred<ChaoxingTypedReadSummaryDto>()
        adapter.executeTypedRead(requestId, protocolVersion, kind, null) {
            deferred.complete(it.getOrThrow())
        }
        return deferred.await()
    }
}
