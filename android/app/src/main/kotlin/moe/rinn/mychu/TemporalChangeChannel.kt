package moe.rinn.mychu

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import moe.rinn.mychu.typed.TemporalBridgeHostApi
import moe.rinn.mychu.typed.TemporalChangeFlutterApi
import moe.rinn.mychu.typed.TemporalChangeKind
import moe.rinn.mychu.typed.TypedBridgeBuildGate
import moe.rinn.mychu.typed.TypedBridgeContract
import moe.rinn.mychu.typed.TypedDiagnostics

/**
 * Transport routing for one engine's temporal-change contract.
 *
 * Deliberately free of `Context`: which of the two transports carries an event,
 * and when nothing may be sent at all, are the rules worth testing, so they are
 * exercised on the JVM against the real generated Pigeon handlers and a fake
 * [BinaryMessenger]. Receiver registration stays in [TemporalChangeChannel].
 *
 * One event is delivered over exactly one transport:
 * - the typed Pigeon callback while [TemporalBridgeHostApi.subscribe] has been
 *   acknowledged for **this** engine binding, or
 * - the legacy `mychu/temporal_changes` method channel otherwise.
 *
 * The transport is chosen and the notification is sent in one step, on the Android
 * main thread in production. Binding currency is verified synchronously
 * immediately before the send, so a replaced engine sends nothing. A failed typed
 * send is recorded locally and the same event is not re-sent over the legacy
 * channel: at-most-once beats a duplicate revision.
 */
internal class TemporalChangeDispatcher(
    private val messenger: BinaryMessenger,
    private val hostEngineLifecycle: HostEngineLifecycle,
    private val binding: HostEngineLifecycle.Binding,
    private val typedHandlersEnabled: Boolean,
    private val recover: () -> Unit,
) {
    private val legacyChannel = MethodChannel(messenger, LEGACY_CHANNEL)
    private val typedApi = TemporalChangeFlutterApi(messenger)

    /**
     * True only after a successful [TemporalBridgeHostApi.subscribe] for the
     * active binding.
     *
     * Written and read on the Android main thread: Pigeon dispatches the host API
     * there and a dynamically registered receiver delivers there.
     */
    @Volatile
    private var typedSubscribed = false

    private var hostApiBound = false
    private var disposed = false

    private val hostApi = object : TemporalBridgeHostApi {
        override fun subscribe(protocolVersion: Long): Boolean {
            if (disposed) return false
            if (!hostEngineLifecycle.isCurrent(binding)) {
                // A replaced engine must never re-arm the typed transport.
                typedSubscribed = false
                return false
            }
            if (protocolVersion != TypedBridgeContract.PROTOCOL_VERSION) {
                typedSubscribed = false
                return false
            }
            typedSubscribed = true
            return true
        }
    }

    /**
     * Registers the typed host API when the build type allows it.
     *
     * A registration failure clears any partly installed handler before
     * propagating, so the caller can finish tearing the engine down.
     */
    fun bindHostApi() {
        if (!typedHandlersEnabled) return
        try {
            TemporalBridgeHostApi.setUp(messenger, hostApi)
            hostApiBound = true
        } catch (registrationError: Throwable) {
            clearHostApi()
            throw registrationError
        }
    }

    /**
     * One observed native broadcast: one native recovery, then one notification.
     *
     * Binding currency is checked before the recovery as well as before the send,
     * so a callback that arrives after this engine was replaced or torn down does
     * nothing at all. The recovery is scoped to this receiver, not to the whole
     * process — the manifest-declared `TemporalRecoveryReceiver` also receives
     * TIME_SET and TIMEZONE_CHANGED, so system-wide recovery is not guaranteed
     * exactly-once.
     */
    fun onBroadcast(kind: TemporalChangeKind) {
        if (disposed) return
        if (!hostEngineLifecycle.isCurrent(binding)) return
        recover()
        dispatch(kind)
    }

    /** Sends [kind] over exactly one transport, or over none. */
    fun dispatch(kind: TemporalChangeKind) {
        if (disposed) return
        if (!hostEngineLifecycle.isCurrent(binding)) return
        if (!typedSubscribed) {
            legacyChannel.invokeMethod("changed", legacyActionFor(kind))
            return
        }
        // At-most-once: a failed typed send is recorded and never re-dispatched.
        typedApi.onTemporalChange(kind, ::recordTypedSendResult)
    }

    /** Idempotent teardown; settles on the Android main thread. */
    fun dispose() {
        if (disposed) return
        disposed = true
        typedSubscribed = false
        clearHostApi()
        legacyChannel.setMethodCallHandler(null)
    }

    private fun clearHostApi() {
        if (!hostApiBound) {
            // Even when binding never completed, clear any partially installed
            // handler so a failed registration leaves nothing behind.
            if (typedHandlersEnabled) {
                runCatching { TemporalBridgeHostApi.setUp(messenger, null) }
                    .onFailure { TypedDiagnostics.record(it, TAG) }
            }
            return
        }
        hostApiBound = false
        runCatching { TemporalBridgeHostApi.setUp(messenger, null) }
            .onFailure { TypedDiagnostics.record(it, TAG) }
    }

    companion object {
        private const val TAG = "TemporalChangeDispatcher"
        private const val LEGACY_CHANNEL = "mychu/temporal_changes"

        /** Maps a filtered broadcast action to its closed typed enum value. */
        internal fun kindFor(action: String?): TemporalChangeKind? = when (action) {
            Intent.ACTION_DATE_CHANGED -> TemporalChangeKind.DATE_CHANGED
            Intent.ACTION_TIME_CHANGED -> TemporalChangeKind.TIME_CHANGED
            Intent.ACTION_TIMEZONE_CHANGED -> TemporalChangeKind.TIMEZONE_CHANGED
            else -> null
        }

        /** Legacy payload: the intent action string, unchanged from before RIN-26. */
        internal fun legacyActionFor(kind: TemporalChangeKind): String = when (kind) {
            TemporalChangeKind.DATE_CHANGED -> Intent.ACTION_DATE_CHANGED
            TemporalChangeKind.TIME_CHANGED -> Intent.ACTION_TIME_CHANGED
            TemporalChangeKind.TIMEZONE_CHANGED -> Intent.ACTION_TIMEZONE_CHANGED
        }
    }
}

/**
 * Host-side temporal change bridge (RIN-26 / M1.2).
 *
 * Registers this engine's dynamic receiver for date, time and timezone broadcasts
 * and delegates transport routing to [TemporalChangeDispatcher]. The typed host
 * API is only registered for the `debug` build type ([TypedBridgeBuildGate]);
 * Profile and Release keep the legacy channel only. The receiver itself is always
 * registered, because the legacy transport is unaffected by that gate.
 *
 * The typed send uses Pigeon's callback form (`@asyncCallback` in the schema), so
 * no coroutine or continuation is created and the completion handler is a
 * stateless top-level function reference: an in-flight send cannot retain this
 * channel, its binding or the engine's messenger.
 */
class TemporalChangeChannel(
    context: Context,
    flutterEngine: FlutterEngine,
    hostEngineLifecycle: HostEngineLifecycle,
    binding: HostEngineLifecycle.Binding,
    typedHandlersEnabled: Boolean = TypedBridgeBuildGate.isEnabled,
) {
    private val appContext: Context = context.applicationContext

    private val dispatcher = TemporalChangeDispatcher(
        messenger = flutterEngine.dartExecutor.binaryMessenger,
        hostEngineLifecycle = hostEngineLifecycle,
        binding = binding,
        typedHandlersEnabled = typedHandlersEnabled,
        recover = { TemporalRecoveryReceiver.recover(appContext) },
    )

    private var receiverRegistered = false
    private var disposed = false

    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            val kind = TemporalChangeDispatcher.kindFor(intent.action) ?: return
            dispatcher.onBroadcast(kind)
        }
    }

    init {
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_DATE_CHANGED)
            addAction(Intent.ACTION_TIME_CHANGED)
            addAction(Intent.ACTION_TIMEZONE_CHANGED)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            appContext.registerReceiver(receiver, filter, Context.RECEIVER_EXPORTED)
        } else {
            @Suppress("DEPRECATION") appContext.registerReceiver(receiver, filter)
        }
        receiverRegistered = true
        try {
            // No-op unless the build type gate is open, so Profile and Release
            // register nothing on the Pigeon channel.
            dispatcher.bindHostApi()
        } catch (registrationError: Throwable) {
            // A message handler may be partly installed before the failure; the
            // dispatcher already cleared it, so the receiver is all that is left
            // to remove before the engine is left unregistered.
            unregisterReceiver()
            throw registrationError
        }
    }

    /** Idempotent teardown; settles on the Android main thread. */
    fun dispose() {
        if (disposed) return
        disposed = true
        try {
            dispatcher.dispose()
        } finally {
            // Never skipped by a failing channel cleanup: the receiver is the one
            // thing that would keep firing on a dead engine.
            unregisterReceiver()
        }
    }

    private fun unregisterReceiver() {
        if (!receiverRegistered) return
        receiverRegistered = false
        try {
            appContext.unregisterReceiver(receiver)
        } catch (diagnosticError: Throwable) {
            NativeErrorLog.record(diagnosticError, TAG)
        }
    }

    private companion object {
        const val TAG = "TemporalChangeChannel"
    }
}

/**
 * Completion handler for one typed notification.
 *
 * Top-level on purpose: the function reference captures nothing, so a send that
 * completes after the engine is gone retains no channel, binding or messenger
 * reference. Failures stay in the local diagnostics log and are never
 * re-dispatched over the legacy channel.
 */
private fun recordTypedSendResult(result: Result<Unit>) {
    val failure = result.exceptionOrNull() ?: return
    TypedDiagnostics.record(failure, "TemporalChangeDispatcher")
}
