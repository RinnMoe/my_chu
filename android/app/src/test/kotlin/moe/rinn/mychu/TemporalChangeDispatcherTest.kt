package moe.rinn.mychu

import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicInteger
import moe.rinn.mychu.typed.TemporalBridgeHostApi
import moe.rinn.mychu.typed.TemporalChangeFlutterApi
import moe.rinn.mychu.typed.TemporalChangeKind
import moe.rinn.mychu.typed.TypedBridgeContract
import moe.rinn.mychu.typed.TypedDiagnostics
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Executable coverage for the real Pigeon routing of the temporal bridge.
 *
 * Every case goes through the **generated** handlers: the typed subscription is
 * driven by feeding a Pigeon-encoded request into the handler that
 * `TemporalBridgeHostApi.setUp` installed, and outbound notifications are observed
 * on a [FakeBinaryMessenger]. Nothing here calls a hand-written adapter directly,
 * so a broken generated channel or a missing registration fails the test.
 */
class TemporalChangeDispatcherTest {
    private val subscribeChannel = "dev.flutter.pigeon.mychu.TemporalBridgeHostApi.subscribe"
    private val typedEventChannel =
        "dev.flutter.pigeon.mychu.TemporalChangeFlutterApi.onTemporalChange"
    private val legacyChannel = "mychu/temporal_changes"

    private val messenger = FakeBinaryMessenger()
    private val recoveries = AtomicInteger()

    private fun newDispatcher(
        lifecycle: HostEngineLifecycle,
        binding: HostEngineLifecycle.Binding,
        typedHandlersEnabled: Boolean = true,
    ) = TemporalChangeDispatcher(
        messenger = messenger,
        hostEngineLifecycle = lifecycle,
        binding = binding,
        typedHandlersEnabled = typedHandlersEnabled,
        recover = { recoveries.incrementAndGet() },
    )

    /**
     * Sends one `subscribe` request through the installed generated handler and
     * returns the host's answer.
     */
    private fun handshake(
        dispatcher: TemporalChangeDispatcher,
        protocolVersion: Long = TypedBridgeContract.PROTOCOL_VERSION,
    ): Boolean {
        dispatcher.bindHostApi()
        val handler = messenger.handler(subscribeChannel)
        assertNotNull("the generated subscribe handler was never installed", handler)
        var encodedReply: ByteBuffer? = null
        handler!!.onMessage(
            FakeBinaryMessenger.asWire(
                TemporalBridgeHostApi.codec.encodeMessage(listOf(protocolVersion)),
            ),
        ) { reply -> encodedReply = reply }
        val decoded = TemporalBridgeHostApi.codec.decodeMessage(
            FakeBinaryMessenger.asWire(encodedReply),
        ) as? List<*>
        assertNotNull("the generated handler did not reply", decoded)
        return decoded!!.single() as Boolean
    }

    /** The single enum value carried by the last typed send. */
    private fun lastTypedKind(): TemporalChangeKind? =
        TemporalChangeFlutterApi.codec
            .decodeMessage(FakeBinaryMessenger.asWire(messenger.sentPayloads.last()))
            ?.let { payload -> (payload as List<*>).single() as TemporalChangeKind? }

    private fun successfulTypedReply(): ByteBuffer? =
        TemporalChangeFlutterApi.codec.encodeMessage(emptyList<Any?>())

    @Test
    fun `before the handshake a broadcast is delivered only over the legacy channel`() {
        val lifecycle = HostEngineLifecycle()
        val dispatcher = newDispatcher(lifecycle, lifecycle.attach {})

        dispatcher.onBroadcast(TemporalChangeKind.TIME_CHANGED)

        assertEquals(1, recoveries.get())
        assertEquals(1, messenger.sendCount(legacyChannel))
        assertEquals(0, messenger.sendCount(typedEventChannel))
    }

    @Test
    fun `a matching handshake routes the next broadcast over the typed channel only`() {
        val lifecycle = HostEngineLifecycle()
        val dispatcher = newDispatcher(lifecycle, lifecycle.attach {})
        assertTrue(handshake(dispatcher))
        messenger.sendReply = successfulTypedReply()

        dispatcher.onBroadcast(TemporalChangeKind.TIMEZONE_CHANGED)

        assertEquals(1, recoveries.get())
        assertEquals(0, messenger.sendCount(legacyChannel))
        assertEquals(1, messenger.sendCount(typedEventChannel))
        assertEquals(TemporalChangeKind.TIMEZONE_CHANGED, lastTypedKind())
    }

    @Test
    fun `a protocol rejection keeps the legacy transport`() {
        val lifecycle = HostEngineLifecycle()
        val dispatcher = newDispatcher(lifecycle, lifecycle.attach {})
        assertFalse(handshake(dispatcher, TypedBridgeContract.PROTOCOL_VERSION + 1))

        dispatcher.dispatch(TemporalChangeKind.DATE_CHANGED)

        assertEquals(1, messenger.sendCount(legacyChannel))
        assertEquals(0, messenger.sendCount(typedEventChannel))
    }

    @Test
    fun `a replaced engine sends over neither transport`() {
        val lifecycle = HostEngineLifecycle()
        val binding = lifecycle.attach {}
        val dispatcher = newDispatcher(lifecycle, binding)
        assertTrue(handshake(dispatcher))
        messenger.sendReply = successfulTypedReply()
        lifecycle.attach {} // newer engine takes over; this binding is released

        dispatcher.dispatch(TemporalChangeKind.TIME_CHANGED)

        assertEquals(0, messenger.sendCount(legacyChannel))
        assertEquals(0, messenger.sendCount(typedEventChannel))
    }

    @Test
    fun `a stale receiver callback performs neither recovery nor send`() {
        val lifecycle = HostEngineLifecycle()
        val binding = lifecycle.attach {}
        val dispatcher = newDispatcher(lifecycle, binding)
        assertTrue(handshake(dispatcher))
        lifecycle.attach {}

        dispatcher.onBroadcast(TemporalChangeKind.TIME_CHANGED)

        assertEquals("a replaced engine must not reschedule reminders", 0, recoveries.get())
        assertEquals(0, messenger.sentChannels.size)
    }

    @Test
    fun `a failed typed send is recorded locally and never re-sent over legacy`() {
        val lifecycle = HostEngineLifecycle()
        val dispatcher = newDispatcher(lifecycle, lifecycle.attach {})
        assertTrue(handshake(dispatcher))
        // A null reply is what Pigeon turns into a connection error.
        messenger.sendReply = null
        val seen = mutableListOf<Throwable>()
        val previousSink = TypedDiagnostics.sink
        TypedDiagnostics.sink = { error, _ -> seen.add(error) }
        try {
            dispatcher.dispatch(TemporalChangeKind.TIME_CHANGED)

            assertEquals(1, messenger.sendCount(typedEventChannel))
            assertEquals(
                "at-most-once: a failed typed send must not be re-dispatched",
                0,
                messenger.sendCount(legacyChannel),
            )
            assertEquals("the failure belongs in the local sink", 1, seen.size)
        } finally {
            TypedDiagnostics.sink = previousSink
        }
    }

    @Test
    fun `dispose clears both the generated typed handler and the legacy handler`() {
        val lifecycle = HostEngineLifecycle()
        val dispatcher = newDispatcher(lifecycle, lifecycle.attach {})
        assertTrue(handshake(dispatcher))
        assertTrue(messenger.isRegistered(subscribeChannel))

        dispatcher.dispose()

        assertFalse(messenger.isRegistered(subscribeChannel))
        assertFalse(messenger.isRegistered(legacyChannel))
        assertTrue(
            "de-registration must be recorded for the generated channel",
            messenger.registrations.contains(subscribeChannel to false),
        )

        dispatcher.onBroadcast(TemporalChangeKind.TIME_CHANGED)
        dispatcher.dispatch(TemporalChangeKind.TIME_CHANGED)
        assertEquals(0, recoveries.get())
        assertEquals(0, messenger.sentChannels.size)
    }

    @Test
    fun `a non-debug build type registers no typed handler and keeps legacy`() {
        val lifecycle = HostEngineLifecycle()
        val dispatcher = newDispatcher(lifecycle, lifecycle.attach {}, typedHandlersEnabled = false)
        dispatcher.bindHostApi()

        assertFalse(messenger.isRegistered(subscribeChannel))
        dispatcher.onBroadcast(TemporalChangeKind.DATE_CHANGED)
        assertEquals(1, recoveries.get())
        assertEquals(1, messenger.sendCount(legacyChannel))
        assertEquals(0, messenger.sendCount(typedEventChannel))
    }

    @Test
    fun `broadcast actions map to the closed enum and back unchanged`() {
        assertEquals(
            TemporalChangeKind.DATE_CHANGED,
            TemporalChangeDispatcher.kindFor(android.content.Intent.ACTION_DATE_CHANGED),
        )
        assertEquals(
            TemporalChangeKind.TIME_CHANGED,
            TemporalChangeDispatcher.kindFor(android.content.Intent.ACTION_TIME_CHANGED),
        )
        assertEquals(
            TemporalChangeKind.TIMEZONE_CHANGED,
            TemporalChangeDispatcher.kindFor(android.content.Intent.ACTION_TIMEZONE_CHANGED),
        )
        assertNull(TemporalChangeDispatcher.kindFor(null))
        assertNull(TemporalChangeDispatcher.kindFor("android.intent.action.SCREEN_ON"))
        assertNull(
            TemporalChangeDispatcher.kindFor(
                "android.app.action.SCHEDULE_EXACT_ALARM_PERMISSION_STATE_CHANGED",
            ),
        )
        // The pre-RIN-26 channel forwarded `intent.action` verbatim.
        assertEquals(
            android.content.Intent.ACTION_DATE_CHANGED,
            TemporalChangeDispatcher.legacyActionFor(TemporalChangeKind.DATE_CHANGED),
        )
        assertEquals(
            android.content.Intent.ACTION_TIME_CHANGED,
            TemporalChangeDispatcher.legacyActionFor(TemporalChangeKind.TIME_CHANGED),
        )
        assertEquals(
            android.content.Intent.ACTION_TIMEZONE_CHANGED,
            TemporalChangeDispatcher.legacyActionFor(TemporalChangeKind.TIMEZONE_CHANGED),
        )
    }

    @Test
    fun `a repeated handshake still delivers one event per broadcast`() {
        val lifecycle = HostEngineLifecycle()
        val dispatcher = newDispatcher(lifecycle, lifecycle.attach {})
        assertTrue(handshake(dispatcher))
        assertTrue(handshake(dispatcher))
        messenger.sendReply = successfulTypedReply()

        dispatcher.onBroadcast(TemporalChangeKind.TIME_CHANGED)

        assertEquals("one broadcast, one delivery", 1, messenger.sendCount(typedEventChannel))
        assertEquals(0, messenger.sendCount(legacyChannel))
    }
}
