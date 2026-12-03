package moe.rinn.mychu

import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.Context
import android.content.res.Configuration
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.webkit.CookieManager
import androidx.core.content.FileProvider
import androidx.core.view.WindowCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import android.content.Intent
import java.io.File
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import moe.rinn.mychu.desktopwidgets.DesktopWidgetRefresher
import moe.rinn.mychu.desktopwidgets.WidgetSnapshotStore

class MainActivity : FlutterActivity() {
    private var nativeErrorNotification: (() -> Unit)? = null
    private var desktopWidgetPrefsNotification: (() -> Unit)? = null
    private val CHANNEL = "mychu/cookie"
    private val FILE_CHANNEL = "mychu/file_save"
    private val APP_INSTALLER_CHANNEL = "mychu/app_installer"
    private val EXTERNAL_APP_LAUNCHER_CHANNEL = "mychu/external_app_launcher"
    private val APP_LAUNCH_CHANNEL = "mychu/app_launch"
    private val DESKTOP_WIDGET_CHANNEL = "mychu/desktop_widgets"
    private val MAPBOX_LAZY_CHANNEL = "mychu/mapbox_lazy"
    private var appLaunchChannel: MethodChannel? = null
    private var pendingTargetAppId: Any? = null
    private var pendingWidgetLaunchRequest: String? = null
    private var temporalChangeChannel: TemporalChangeChannel? = null
    private var courseLiveChannel: CourseLiveActivityChannel? = null
    private var keyboardInsetChannel: KeyboardInsetChannel? = null
    private var mapboxLogMessenger: MapboxLogMessenger? = null
    private var mapboxPluginRegistered = false
    private var appUpdateChannel: AppUpdateChannel? = null
    private val desktopWidgetScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val desktopWidgetUpdateMutex = Mutex()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // FlutterActivity.onCreate 会重置 SYSTEM_UI_FLAG_LIGHT_STATUS_BAR，
        // 在首帧 Flutter AnnotatedRegion 生效前按系统明暗恢复状态栏/导航栏图标外观。
        val isNightMode =
            (resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) ==
                Configuration.UI_MODE_NIGHT_YES
        val controller = WindowCompat.getInsetsController(window, window.decorView)
        controller.isAppearanceLightStatusBars = !isNightMode
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            controller.isAppearanceLightNavigationBars = !isNightMode
        }
    }

    /**
     * 关闭 Flutter 的自动插件注册，改由 [MyChuPluginRegistrant] 注册除 Mapbox
     * 之外的插件。Mapbox 原生 SDK 初始化约 300 ms，改为首次打开地图时再注册。
     */
    override fun provideFlutterEngine(context: Context): FlutterEngine? {
        return FlutterEngine(context, null, false)
    }

    // provideFlutterEngine 的引擎默认由外部管理；这里每次自建，必须随 Activity 销毁。
    override fun shouldDestroyEngineWithHost(): Boolean = true

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        // 不能调用 super：它会注册 GeneratedPluginRegistrant 中的全部插件（含 Mapbox）。
        MyChuPluginRegistrant.registerWith(flutterEngine)
        flutterEngine.plugins.add(ClassicBluetoothPlugin())
        appUpdateChannel?.dispose()
        appUpdateChannel = AppUpdateChannel(applicationContext, flutterEngine)
        PlatformCompatibilityChannel.register(this, flutterEngine)
        AndroidDeviceCompatibilityChannel.register(this, flutterEngine)
        TimeReminderEngine.register(this, flutterEngine)
        val diagnostics = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "mychu/diagnostics")
        val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())
        nativeErrorNotification?.let { if (NativeErrorLog.onChanged === it) NativeErrorLog.onChanged = null }
        lateinit var notifyErrors: () -> Unit
        notifyErrors = {
            mainHandler.post {
                if (NativeErrorLog.onChanged === notifyErrors) {
                    diagnostics.invokeMethod("errorsAvailable", null)
                }
            }
        }
        nativeErrorNotification = notifyErrors
        NativeErrorLog.onChanged = nativeErrorNotification
        diagnostics.setMethodCallHandler { call, result ->
            when (call.method) {
                "takeErrors" -> result.success(NativeErrorLog.takeErrors())
                "clearErrors" -> { NativeErrorLog.clear(); result.success(null) }
                "requiresStoragePermission" -> result.success(requiresCrashStoragePermission())
                "setCrashRecording" -> {
                    val enabled = call.argument<Boolean>("enabled") == true
                    if (enabled && requiresCrashStoragePermission()) {
                        result.error("STORAGE_PERMISSION_DENIED", "需要下载目录写入权限", null)
                    } else {
                        NativeCrashRecorder.setCrashRecording(enabled)
                        result.success(null)
                    }
                }
                "isCrashRecording" -> result.success(NativeCrashRecorder.isCrashRecording())
                "saveCrashReport" -> {
                    val content = call.argument<String>("content")
                    if (content == null) result.error("INVALID_ARG", "content is required", null)
                    else try {
                        NativeCrashRecorder.saveDartCrash(content)
                        result.success(null)
                    } catch (error: Exception) {
                        NativeErrorLog.record(error, "MainActivity")
                        result.error("CRASH_SAVE_FAILED", error.toString(), error.stackTraceToString())
                    }
                }
                else -> result.notImplemented()
            }
        }

        desktopWidgetPrefsNotification?.let {
            if (onDesktopWidgetPreferencesChanged === it) {
                onDesktopWidgetPreferencesChanged = null
            }
        }
        val desktopWidgetChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            DESKTOP_WIDGET_CHANNEL,
        )
        lateinit var notifyDesktopWidgetPrefs: () -> Unit
        notifyDesktopWidgetPrefs = {
            mainHandler.post {
                if (onDesktopWidgetPreferencesChanged === notifyDesktopWidgetPrefs) {
                    desktopWidgetChannel.invokeMethod("preferencesChanged", null)
                }
            }
        }
        desktopWidgetPrefsNotification = notifyDesktopWidgetPrefs
        onDesktopWidgetPreferencesChanged = notifyDesktopWidgetPrefs
        desktopWidgetChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "openWallpaperSettings" -> {
                    val initialKind = call.argument<String>("initialKind")
                    startActivity(
                        Intent(
                            this,
                            moe.rinn.mychu.desktopwidgets.DesktopWidgetSettingsActivity::class.java,
                        ).apply {
                            if (!initialKind.isNullOrBlank()) {
                                putExtra(
                                    moe.rinn.mychu.desktopwidgets.DesktopWidgetSettingsActivity.EXTRA_INITIAL_KIND,
                                    initialKind,
                                )
                            }
                        },
                    )
                    result.success(true)
                }
                "publishSnapshot" -> {
                    val snapshot = call.argument<String>("snapshot")
                    if (snapshot.isNullOrBlank()) {
                        result.error("INVALID_SNAPSHOT", "桌面课表快照无效", null)
                        return@setMethodCallHandler
                    }
                    desktopWidgetScope.launch {
                        try {
                            desktopWidgetUpdateMutex.withLock {
                                WidgetSnapshotStore(applicationContext).writeSnapshot(snapshot)
                                DesktopWidgetRefresher.refreshAll(applicationContext)
                            }
                            withContext(Dispatchers.Main.immediate) {
                                result.success(null)
                            }
                        } catch (diagnosticError: Exception) {
                            NativeErrorLog.record(diagnosticError, "MainActivity")
                            withContext(Dispatchers.Main.immediate) {
                                result.error("WIDGET_UPDATE_FAILED", "桌面课表更新失败", null)
                            }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
        temporalChangeChannel?.dispose()
        temporalChangeChannel = TemporalChangeChannel(this, flutterEngine)
        courseLiveChannel?.dispose()
        courseLiveChannel = CourseLiveActivityChannel(applicationContext, flutterEngine)
        keyboardInsetChannel?.dispose()
        keyboardInsetChannel = KeyboardInsetChannel(this, flutterEngine)
        appLaunchChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            APP_LAUNCH_CHANNEL,
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                if (call.method == "consume") {
                    val widgetRequest = pendingWidgetLaunchRequest
                    pendingWidgetLaunchRequest = null
                    if (widgetRequest != null) {
                        result.success(
                            mapOf("source" to "desktopWidget", "request" to widgetRequest),
                        )
                    } else {
                        val pending = pendingTargetAppId
                        pendingTargetAppId = null
                        result.success(pending)
                    }
                } else {
                    result.notImplemented()
                }
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            MAPBOX_LAZY_CHANNEL,
        ).setMethodCallHandler { call, result ->
            if (call.method != "ensure") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            ensureMapboxPlugin(flutterEngine)
            result.success(true)
        }
        handleLaunchIntent(intent)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
            if (call.method == "getCookies") {
                val url = call.argument<String>("url")
                if (url != null) {
                    val cookies = CookieManager.getInstance().getCookie(url)
                    result.success(cookies)
                } else {
                    result.error("INVALID_ARG", "url is required", null)
                }
            } else {
                result.notImplemented()
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, FILE_CHANNEL).setMethodCallHandler { call, result ->
            if (call.method == "saveToDownloads") {
                val fileName = call.argument<String>("fileName")
                val sourcePath = call.argument<String>("sourcePath")
                if (fileName.isNullOrBlank() || sourcePath.isNullOrBlank()) {
                    result.error("INVALID_ARG", "fileName and sourcePath are required", null)
                    return@setMethodCallHandler
                }
                try {
                    result.success(saveToDownloads(fileName, File(sourcePath)))
                } catch (error: Exception) {
                    NativeErrorLog.record(error, "保存下载文件 $fileName")
                    result.error("SAVE_FAILED", error.toString(), error.stackTraceToString())
                }
            } else if (call.method == "openFile") {
                val path = call.argument<String>("path")
                val fileName = call.argument<String>("fileName")
                if (path.isNullOrBlank() || fileName.isNullOrBlank()) {
                    result.error("INVALID_ARG", "path and fileName are required", null)
                    return@setMethodCallHandler
                }
                result.success(openFileExternally(path, fileName))
            } else if (call.method == "shareText") {
                val text = call.argument<String>("text")
                result.success(!text.isNullOrBlank() && shareTextExternally(text))
            } else if (call.method == "shareFile") {
                val path = call.argument<String>("path")
                val fileName = call.argument<String>("fileName")
                if (path.isNullOrBlank() || fileName.isNullOrBlank()) {
                    result.error("INVALID_ARG", "path and fileName are required", null)
                    return@setMethodCallHandler
                }
                result.success(shareFileExternally(path, fileName))
            } else if (call.method == "openInWakeUp") {
                val path = call.argument<String>("path")
                val fileName = call.argument<String>("fileName")
                if (path.isNullOrBlank() ||
                    fileName.isNullOrBlank() ||
                    !fileName.endsWith(".wakeup_schedule", ignoreCase = true)
                ) {
                    result.error("INVALID_ARG", "A saved WakeUp schedule is required", null)
                    return@setMethodCallHandler
                }
                result.success(openInWakeUp(path, fileName))
            } else {
                result.notImplemented()
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, APP_INSTALLER_CHANNEL).setMethodCallHandler { call, result ->
            if (call.method != "installPackage") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val path = call.argument<String>("path")
            val fileName = call.argument<String>("fileName")
            if (path.isNullOrBlank() || fileName.isNullOrBlank() || !fileName.endsWith(".apk", ignoreCase = true)) {
                result.error("INVALID_ARG", "A saved APK is required", null)
                return@setMethodCallHandler
            }
            result.success(installPackage(path, fileName))
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            EXTERNAL_APP_LAUNCHER_CHANNEL,
        ).setMethodCallHandler { call, result ->
            if (call.method == "launchPackage") {
                val androidPackage = call.argument<String>("androidPackage")
                if (androidPackage.isNullOrBlank()) {
                    result.error("INVALID_ARG", "androidPackage is required", null)
                    return@setMethodCallHandler
                }
                try {
                    val intent = packageManager.getLaunchIntentForPackage(androidPackage)
                    if (intent == null) {
                        result.success(false)
                    } else {
                        startActivity(intent)
                        result.success(true)
                    }
                } catch (diagnosticError: ActivityNotFoundException) {
                    NativeErrorLog.record(diagnosticError, "MainActivity")
                    result.success(false)
                } catch (diagnosticError: SecurityException) {
                    NativeErrorLog.record(diagnosticError, "MainActivity")
                    result.success(false)
                }
                return@setMethodCallHandler
            }
            if (call.method != "launch") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val uri = call.argument<String>("uri")
            val androidPackage = call.argument<String>("androidPackage")
            if (uri.isNullOrBlank() || androidPackage.isNullOrBlank()) {
                result.error("INVALID_ARG", "uri and androidPackage are required", null)
                return@setMethodCallHandler
            }
            try {
                startActivity(
                    Intent(Intent.ACTION_VIEW, Uri.parse(uri)).apply {
                        setPackage(androidPackage)
                    },
                )
                result.success(true)
            } catch (diagnosticError: ActivityNotFoundException) {
                NativeErrorLog.record(diagnosticError, "MainActivity")
                result.success(false)
            } catch (diagnosticError: SecurityException) {
                NativeErrorLog.record(diagnosticError, "MainActivity")
                result.success(false)
            }
        }
    }

    @Suppress("UNCHECKED_CAST")
    private fun runMapboxStartupInitializer(name: String) {
        try {
            val component = Class.forName(name) as Class<androidx.startup.Initializer<Any>>
            androidx.startup.AppInitializer.getInstance(applicationContext)
                .initializeComponent(component)
        } catch (error: Throwable) {
            NativeErrorLog.record(error, "MainActivity")
            android.util.Log.w("MyCHU", "Mapbox initializer $name failed", error)
        }
    }

    /**
     * 首次打开地图时注册 Mapbox 插件并接管其日志后端。
     * 必须运行在主线程；重复调用只注册一次。
     */
    private fun ensureMapboxPlugin(flutterEngine: FlutterEngine) {
        if (mapboxPluginRegistered) return
        mapboxPluginRegistered = true
        // Manifest 移除了 androidx.startup 的 Mapbox initializer，这里在首次
        // 打开地图时补做同样的初始化（依赖顺序：Common 先于 Maps）。
        // 用反射是为了不把 Mapbox 的 initializer 变成 App 的编译期依赖。
        runMapboxStartupInitializer("com.mapbox.common.MapboxSDKCommonInitializer")
        runMapboxStartupInitializer("com.mapbox.maps.loader.MapboxMapsInitializer")
        flutterEngine.plugins.add(com.mapbox.maps.mapbox_maps.MapboxMapsPlugin())
        mapboxLogMessenger =
            MapboxLogMessenger(flutterEngine.dartExecutor.binaryMessenger).also {
                com.mapbox.maps.mapbox_maps.LoggingController.setup(it)
            }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleLaunchIntent(intent)
    }

    override fun onDestroy() {
        nativeErrorNotification?.let { if (NativeErrorLog.onChanged === it) NativeErrorLog.onChanged = null }
        nativeErrorNotification = null
        desktopWidgetPrefsNotification?.let {
            if (onDesktopWidgetPreferencesChanged === it) onDesktopWidgetPreferencesChanged = null
        }
        desktopWidgetPrefsNotification = null
        mapboxLogMessenger?.detach()
        mapboxLogMessenger = null
        appUpdateChannel?.dispose()
        appUpdateChannel = null
        desktopWidgetScope.cancel()
        temporalChangeChannel?.dispose()
        temporalChangeChannel = null
        courseLiveChannel?.dispose()
        courseLiveChannel = null
        keyboardInsetChannel?.dispose()
        keyboardInsetChannel = null
        super.onDestroy()
    }

    private fun handleLaunchIntent(intent: Intent?) {
        when (intent?.action) {
            ACTION_OPEN_APP -> {
                val target = intent.getStringExtra(EXTRA_TARGET_APP_ID)?.trim()
                if (!target.isNullOrEmpty()) {
                    pendingWidgetLaunchRequest = null
                    val payload: Any = when {
                        intent.hasExtra("reminderOwner") -> mapOf(
                            "source" to "timeReminder", "targetAppId" to target,
                            "owner" to intent.getStringExtra("reminderOwner"),
                            "category" to intent.getStringExtra("reminderCategory"),
                            "eventId" to intent.getStringExtra("reminderEvent"),
                            "validUntil" to intent.getLongExtra("reminderUntil", 0),
                        )
                        intent.hasExtra(EXTRA_COURSE_LIVE_OWNER) -> mapOf(
                            "source" to "courseLiveActivity", "targetAppId" to target,
                            "owner" to intent.getStringExtra(EXTRA_COURSE_LIVE_OWNER),
                            "generation" to intent.getLongExtra(EXTRA_COURSE_LIVE_GENERATION, -1L),
                            "eventId" to intent.getStringExtra(EXTRA_COURSE_LIVE_EVENT),
                            "startAt" to intent.getLongExtra(EXTRA_COURSE_LIVE_START, 0L),
                        )
                        else -> target
                    }
                    pendingTargetAppId = payload
                    appLaunchChannel?.invokeMethod("openTarget", payload)
                }
            }
            ACTION_OPEN_WIDGET_TARGET -> {
                val request = intent.getStringExtra(EXTRA_WIDGET_LAUNCH_REQUEST)?.trim()
                if (!request.isNullOrEmpty()) {
                    pendingTargetAppId = null
                    pendingWidgetLaunchRequest = request
                    appLaunchChannel?.invokeMethod("openWidgetTarget", request)
                }
            }
        }
    }

    private fun requiresCrashStoragePermission(): Boolean =
        Build.VERSION.SDK_INT <= Build.VERSION_CODES.P &&
            androidx.core.content.ContextCompat.checkSelfPermission(this,
                android.Manifest.permission.WRITE_EXTERNAL_STORAGE) != android.content.pm.PackageManager.PERMISSION_GRANTED

    /** 保存到公共下载目录 Download/MyCHU，返回可授予外部应用的 URI。 */
    private fun saveToDownloads(fileName: String, source: File): String {
        val saved = PublicDownloads(applicationContext).write(fileName, mimeType(fileName)) { out ->
            source.inputStream().use { it.copyTo(out) }
        }
        check(saved.isNotEmpty()) { "无法保存下载文件 $fileName" }
        return saved
    }

    /** Shows the system chooser for a saved courseware file. */
    private fun openFileExternally(filePath: String, fileName: String): Boolean {
        val uri = resolveFileUri(filePath) ?: return false
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, mimeType(fileName))
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        return try {
            startActivity(Intent.createChooser(intent, "选择打开方式"))
            true
        } catch (diagnosticError: ActivityNotFoundException) {
            NativeErrorLog.record(diagnosticError, "MainActivity")
            false
        } catch (diagnosticError: SecurityException) {
            NativeErrorLog.record(diagnosticError, "MainActivity")
            false
        }
    }

    /** Opens Android's system share sheet without retaining the Activity. */
    private fun shareTextExternally(text: String): Boolean {
        val intent = Intent(Intent.ACTION_SEND).apply {
            type = "text/plain"
            putExtra(Intent.EXTRA_TEXT, text)
        }
        return try {
            startActivity(Intent.createChooser(intent, null))
            true
        } catch (diagnosticError: ActivityNotFoundException) {
            NativeErrorLog.record(diagnosticError, "MainActivity")
            false
        } catch (diagnosticError: SecurityException) {
            NativeErrorLog.record(diagnosticError, "MainActivity")
            false
        }
    }

    /** Shares a saved course schedule through Android's system chooser. */
    private fun shareFileExternally(filePath: String, fileName: String): Boolean {
        val uri = resolveFileUri(filePath) ?: return false
        val intent = Intent(Intent.ACTION_SEND).apply {
            type = mimeType(fileName)
            putExtra(Intent.EXTRA_STREAM, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        return try {
            startActivity(Intent.createChooser(intent, "分享文件"))
            true
        } catch (diagnosticError: ActivityNotFoundException) {
            NativeErrorLog.record(diagnosticError, "MainActivity")
            false
        } catch (diagnosticError: SecurityException) {
            NativeErrorLog.record(diagnosticError, "MainActivity")
            false
        }
    }

    /** Opens a saved WakeUp schedule directly in the installed WakeUp app. */
    private fun openInWakeUp(filePath: String, fileName: String): Boolean {
        return try {
            // WakeUp validates Uri.getPath() before opening the stream. A
            // MediaStore Downloads URI is exposed as /downloads/<id>, so it
            // loses the .wakeup_schedule suffix even though the display name
            // is correct. Copy the already-saved content into our
            // FileProvider area to preserve the extension in the grantable
            // URI path.
            val uri = prepareWakeUpUri(filePath, fileName) ?: return false
            val intent = Intent(Intent.ACTION_VIEW).apply {
                // WakeUp's exported backup handler is registered for the
                // generic binary MIME used by its legacy file importer.
                setDataAndType(uri, "application/octet-stream")
                setPackage(WAKE_UP_PACKAGE)
                clipData = ClipData.newRawUri(fileName, uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
            true
        } catch (diagnosticError: ActivityNotFoundException) {
            NativeErrorLog.record(diagnosticError, "MainActivity")
            false
        }
    }

    private fun prepareWakeUpUri(filePath: String, fileName: String): Uri? {
        val sourceUri = resolveFileUri(filePath) ?: return null
        val safeName = File(fileName).name
        if (!safeName.endsWith(".wakeup_schedule", ignoreCase = true)) return null
        val exportDir = File(filesDir, "wakeup_exports")
        if (!exportDir.exists() && !exportDir.mkdirs()) return null
        val target = File(exportDir, safeName)
        contentResolver.openInputStream(sourceUri)?.use { input ->
            target.outputStream().use { output ->
                input.copyTo(output)
            }
        } ?: return null
        return FileProvider.getUriForFile(
            this,
            "$packageName.fileprovider",
            target,
        )
    }

    /** Hands a saved APK to Android's package installer. */
    private fun installPackage(filePath: String, fileName: String): Boolean {
        val uri = resolveFileUri(filePath) ?: return false
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        return try {
            startActivity(intent)
            true
        } catch (diagnosticError: ActivityNotFoundException) {
            NativeErrorLog.record(diagnosticError, "MainActivity")
            false
        } catch (diagnosticError: SecurityException) {
            NativeErrorLog.record(diagnosticError, "MainActivity")
            false
        }
    }

    private fun resolveFileUri(filePath: String): Uri? {
        if (filePath.startsWith("content://")) return Uri.parse(filePath)

        val file = File(filePath)
        if (!file.isFile) return null
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            FileProvider.getUriForFile(
                this,
                "$packageName.fileprovider",
                file,
            )
        } else {
            Uri.fromFile(file)
        }
    }

    private fun mimeType(fileName: String): String {
        val ext = fileName.substringAfterLast('.', "").lowercase()
        return when (ext) {
            "pdf" -> "application/pdf"
            "apk" -> "application/vnd.android.package-archive"
            "ppt", "pptx" -> "application/vnd.ms-powerpoint"
            "doc", "docx" -> "application/msword"
            "xls", "xlsx" -> "application/vnd.ms-excel"
            "zip" -> "application/zip"
            "rar" -> "application/x-rar-compressed"
            "7z" -> "application/x-7z-compressed"
            "mp4" -> "video/mp4"
            "mp3" -> "audio/mpeg"
            "png" -> "image/png"
            "jpg", "jpeg" -> "image/jpeg"
            "ics" -> "text/calendar"
            "txt", "log" -> "text/plain"
            else -> "application/octet-stream"
        }
    }

    companion object {
        const val ACTION_OPEN_APP = "moe.rinn.mychu.action.OPEN_APP"
        const val EXTRA_TARGET_APP_ID = "mychu_target_app_id"
        const val ACTION_OPEN_WIDGET_TARGET = "moe.rinn.mychu.action.OPEN_WIDGET_TARGET"
        const val EXTRA_WIDGET_LAUNCH_REQUEST = "mychu_widget_launch_request"
        const val EXTRA_COURSE_LIVE_OWNER = "courseLiveOwner"
        const val EXTRA_COURSE_LIVE_EVENT = "courseLiveEvent"
        const val EXTRA_COURSE_LIVE_START = "courseLiveStart"
        const val EXTRA_COURSE_LIVE_GENERATION = "courseLiveGeneration"
        private const val WAKE_UP_PACKAGE = "com.suda.yzune.wakeupschedule"

        @Volatile
        private var onDesktopWidgetPreferencesChanged: (() -> Unit)? = null

        fun notifyDesktopWidgetPreferencesChanged() {
            onDesktopWidgetPreferencesChanged?.invoke()
        }
    }
}
