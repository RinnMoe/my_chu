package moe.rinn.mychu

import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * Host channel for the APK update pipeline.
 *
 * [engine] and [cleanupScope] are process-scoped (RIN-25 / M1.1): the native
 * patch engine is no longer rebuilt on every `configureFlutterEngine`, and a
 * destroyed host still releases its workspace on the process scope instead of
 * leaking an orphan scope. The per-channel [scope] below stays engine-scoped so
 * in-flight replies die with the engine, exactly as before.
 */
class AppUpdateChannel(
    flutterEngine: FlutterEngine,
    private val engine: AppUpdateEngine,
    private val cleanupScope: CoroutineScope,
) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "mychu/app_update")
    @Volatile private var disposed = false
    @Volatile private var taskId: String? = null

    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method !in setOf("capabilities", "inspect", "merge", "verifyFull", "finish")) {
                result.notImplemented()
                return@setMethodCallHandler
            }
            scope.launch {
                try {
                    val args = call.arguments as? Map<*, *> ?: emptyMap<Any, Any>()
                    val value = when (call.method) {
                        // Side-effect-free probe; must not register a task for dispose().
                        "capabilities" -> engine.capabilities()
                        "inspect" -> engine.inspect().also { taskId = it["taskId"] as String }
                        "merge" -> engine.merge(args)
                        "verifyFull" -> engine.verifyFull(args)
                        else -> { engine.finish(args); taskId = null; null }
                    }
                    withContext(Dispatchers.Main.immediate) {
                        if (!disposed) result.success(value)
                    }
                } catch (error: CancellationException) {
                    NativeErrorLog.record(error, "AppUpdateChannel")
                    throw error
                } catch (error: Throwable) {
                    NativeErrorLog.record(error, "AppUpdateChannel")
                    withContext(Dispatchers.Main.immediate) {
                        if (!disposed) result.error(
                            (error as? AppUpdateEngine.Failure)?.code ?: "UPDATE_FAILED",
                            "安装包处理失败", null,
                        )
                    }
                } finally {
                    // JNI may finish after Activity destruction. Clean only after it returns.
                    if (disposed) taskId?.let {
                        engine.finish(mapOf("taskId" to it, "retainApk" to false))
                        taskId = null
                    }
                }
            }
        }
    }

    fun dispose() {
        disposed = true
        channel.setMethodCallHandler(null)
        scope.cancel()
        // A queued operation that never started still has a workspace to release.
        // The engine outlives this host, so the cleanup runs on the process scope.
        val id = taskId
        if (id != null) {
            cleanupScope.launch {
                engine.finish(mapOf("taskId" to id, "retainApk" to false))
            }
        }
    }
}
