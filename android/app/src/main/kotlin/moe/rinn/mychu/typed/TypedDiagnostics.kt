package moe.rinn.mychu.typed

/**
 * Local-only diagnostics sink for the typed bridge.
 *
 * The legacy [moe.rinn.mychu.NativeErrorLog] queue is drained by
 * `MainActivity.takeErrors` and forwarded to Dart's `AppLogger`, so recording
 * here instead of there is what keeps an original throwable and its stack trace
 * inside the Android process. Only the fixed code and redacted message travel
 * over the bridge; if a typed failure ever needs to appear in the diagnostics UI,
 * it must be added there as a redacted entry, never as a raw stack.
 *
 * The sink is replaceable so a JVM unit test can assert routing without an
 * Android `Log` stub, and every call is contained: a failing sink can never
 * disturb the bridge.
 */
internal object TypedDiagnostics {
    @Volatile
    var sink: (Throwable, String) -> Unit = ::logcatSink

    fun record(error: Throwable, operation: String) {
        runCatching { sink(error, operation) }
    }

    private fun logcatSink(error: Throwable, operation: String) {
        android.util.Log.w("MyCHU/TypedBridge", operation, error)
    }
}
