package moe.rinn.mychu.typed

import moe.rinn.mychu.BuildConfig

/**
 * Shared wire contract for the typed Flutter <-> Kotlin bridge.
 *
 * Both sides agree on [PROTOCOL_VERSION] and on the closed set of error codes
 * below. Error codes are fixed strings, messages are redacted, and `details` is
 * always empty, so a failure can never carry a device value, exception text or
 * stack trace across the bridge. The originating exception stays in the local
 * native diagnostics log.
 *
 * Pigeon's generated `wrapError` would leak `Throwable.toString()` plus a full
 * stack trace for any non-[FlutterError] failure, so no adapter in this package
 * may pass a raw throwable to `Result.failure`; every failure is constructed as
 * `FlutterError(code, message, null)`.
 */
object TypedBridgeContract {
    /** Bumped only when the schema's semantics change incompatibly. */
    const val PROTOCOL_VERSION: Long = 1L

    /** The engine that issued the request is no longer the active binding. */
    const val CODE_ENGINE_DETACHED = "TYPED_ENGINE_DETACHED"

    /** The caller speaks a different wire contract than this build. */
    const val CODE_PROTOCOL_MISMATCH = "TYPED_PROTOCOL_MISMATCH"

    /** The host exceeded its processing budget for one profile read. */
    const val CODE_PROFILE_TIMEOUT = "TYPED_PROFILE_TIMEOUT"

    /** Dart abandoned one profile read before the host produced a result. */
    const val CODE_PROFILE_CANCELLED = "TYPED_PROFILE_CANCELLED"

    /** The host could not read a profile and redacted the cause. */
    const val CODE_PROFILE_UNAVAILABLE = "TYPED_PROFILE_UNAVAILABLE"

    /**
     * Every process-wide profile read slot was occupied when the request arrived.
     *
     * A business outcome, not a transport failure: the typed channel answered, so
     * the caller must not fall back to the legacy channel for this code.
     */
    const val CODE_PROFILE_BUSY = "TYPED_PROFILE_BUSY"

    /** A second read reused a request id that is still in flight. */
    const val CODE_PROFILE_DUPLICATE = "TYPED_PROFILE_DUPLICATE_REQUEST"

    /** A CMP hybrid navigation route is already active in this process. */
    const val CODE_CMP_NAV_BUSY = "CMP_NAV_BUSY"

    /** A second CMP navigation call reused an active request id. */
    const val CODE_CMP_NAV_DUPLICATE = "CMP_NAV_DUPLICATE_REQUEST"

    /** Dart cancelled an in-flight CMP route wait. */
    const val CODE_CMP_NAV_CANCELLED = "CMP_NAV_CANCELLED"

    /** Host failed to launch the CMP Activity. */
    const val CODE_CMP_NAV_LAUNCH_FAILED = "CMP_NAV_LAUNCH_FAILED"

    /** Caller passed malformed navigation parameters. */
    const val CODE_CMP_NAV_INVALID_REQUEST = "CMP_NAV_INVALID_REQUEST"

    /** Pigeon's own code for "no handler registered on this channel". */
    const val CODE_CHANNEL_ERROR = "channel-error"

    const val MESSAGE_ENGINE_DETACHED = "桥接引擎已失效"
    const val MESSAGE_PROTOCOL_MISMATCH = "桥接协议版本不匹配"
    const val MESSAGE_PROFILE_TIMEOUT = "设备兼容性读取超时"
    const val MESSAGE_PROFILE_CANCELLED = "设备兼容性读取已取消"
    const val MESSAGE_PROFILE_UNAVAILABLE = "设备兼容性读取失败"
    const val MESSAGE_PROFILE_BUSY = "设备兼容性读取通道繁忙"
    const val MESSAGE_PROFILE_DUPLICATE = "重复的设备兼容性请求"
    const val MESSAGE_CMP_NAV_BUSY = "已有原生页面正在展示"
    const val MESSAGE_CMP_NAV_DUPLICATE = "重复的页面导航请求"
    const val MESSAGE_CMP_NAV_CANCELLED = "页面导航已取消"
    const val MESSAGE_CMP_NAV_LAUNCH_FAILED = "无法打开页面"
    const val MESSAGE_CMP_NAV_INVALID_REQUEST = "页面导航参数无效"

    /**
     * Upper bound on one profile read, measured from the moment the request was
     * received — not from the moment the waiter first runs.
     *
     * The blocking read itself is not interruptible, so this bounds the caller's
     * wait and the work admitted for it, never the native call.
     */
    const val PROFILE_PROCESSING_BUDGET_MS = 5_000L
}

/**
 * Build-type gate for the typed bridge handlers.
 *
 * Flutter's Gradle plugin initialises the `profile` build type from the `debug`
 * build type (`FlutterPlugin.kt`, `initWith(debugBuildType)`), so `BuildConfig.DEBUG`
 * is also true for Profile. Gating on the explicit build type keeps Profile and
 * Release on the legacy adapters even if a caller tried to reach the typed
 * handlers directly.
 */
internal object TypedBridgeBuildGate {
    /** True only for the `debug` build type. */
    val isEnabled: Boolean = isTypedBridgeEnabled(BuildConfig.BUILD_TYPE)
}

/** Pure predicate so the gate is testable on the JVM. */
internal fun isTypedBridgeEnabled(buildType: String): Boolean = buildType == "debug"
