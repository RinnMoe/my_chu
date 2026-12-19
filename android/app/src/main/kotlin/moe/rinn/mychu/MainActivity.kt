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
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import moe.rinn.mychu.cmp.CmpHostActivity
import moe.rinn.mychu.cmp.CmpHostLaunchContract
import moe.rinn.mychu.cmp.CmpNavigationCoordinator
import moe.rinn.mychu.typed.CmpNavigationHostApi
import moe.rinn.mychu.typed.CmpNavigationTypedAdapter
import moe.rinn.mychu.typed.CourseRecordPilotHostApi
import moe.rinn.mychu.typed.CourseRecordPilotTypedAdapter
import moe.rinn.mychu.typed.DeviceCompatibilityTypedAdapter
import moe.rinn.mychu.typed.PublicHolidayFlutterApi
import moe.rinn.mychu.typed.PublicHolidayHostApi
import moe.rinn.mychu.typed.PublicHolidayTypedAdapter
import moe.rinn.mychu.typed.TypedBridgeBuildGate
import moe.rinn.mychu.typed.WeatherHostApi
import moe.rinn.mychu.typed.WeatherTypedAdapter
import moe.rinn.mychu.storage.SecureScopeTokenSource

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
    private var cmpNavigationAdapter: CmpNavigationTypedAdapter? = null
    private var engineBinding: HostEngineLifecycle.Binding? = null
    private var pendingReplies: PendingReplyRegistry? = null
    private val engineChannelTeardowns = mutableListOf<() -> Unit>()

    /**
     * Process-scoped graph (RIN-25 / M1.1). The update engine, the desktop widget
     * publisher and the engine-binding lifecycle all outlive this Activity.
     */
    private val appContainer: AppContainer by lazy { (application as MyChuApplication).appContainer }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState != null) {
            appContainer.cmpNavigationCoordinator.restoreSavedInstanceState(
                savedProcessInstanceId = savedInstanceState.getString(KEY_CMP_PROCESS_INSTANCE_ID),
                savedRequestCodes = savedInstanceState.getIntArray(KEY_CMP_OUTSTANDING_REQUEST_CODES),
            )
        }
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
        // 新引擎绝不继承上一个引擎的通道：先按归属句柄释放本实例旧绑定，再注册新绑定。
        // 整个注册过程若抛异常，catch 会立即清理半注册状态，避免泄露旧绑定引用。
        detachEngineBindings()
        val replies = PendingReplyRegistry()
        pendingReplies = replies
        val activeBinding = appContainer.hostEngineLifecycle.attach { releaseEngineBindings() }
        engineBinding = activeBinding
        try {
        // 不能调用 super：它会注册 GeneratedPluginRegistrant 中的全部插件（含 Mapbox）。
        MyChuPluginRegistrant.registerWith(flutterEngine)
        flutterEngine.plugins.add(ClassicBluetoothPlugin())
        appUpdateChannel = AppUpdateChannel(
            flutterEngine,
            appContainer.appUpdateEngine,
            appContainer.applicationScope,
        )
        engineChannelTeardowns.add(PlatformCompatibilityChannel.register(this, flutterEngine))
        engineChannelTeardowns.add(AndroidDeviceCompatibilityChannel.register(this, flutterEngine))
        // RIN-26 / M1.2: the typed host adapter shares the six profile fields
        // with the legacy channel and is bound to this engine's handle. The read
        // gate and the waiter scope come from the process container, so a rebuilt
        // engine inherits the same admission instead of a fresh one.
        engineChannelTeardowns.add(
            DeviceCompatibilityTypedAdapter.register(
                context = this,
                flutterEngine = flutterEngine,
                hostEngineLifecycle = appContainer.hostEngineLifecycle,
                binding = activeBinding,
                replies = replies,
                profileReads = appContainer.profileReadWorker,
                waiterScope = appContainer.profileWaiterScope,
            ),
        )
        appContainer.publicHolidayIo?.let { io ->
            val service = checkNotNull(appContainer.sharedContainer.publicHolidays)
            val messenger = flutterEngine.dartExecutor.binaryMessenger
            val lifecycle = appContainer.hostEngineLifecycle
            val bindingIsCurrent = { lifecycle.isCurrent(activeBinding) }
            val adapter = PublicHolidayTypedAdapter(
                service, { io.setNetworkAllowed(it, bindingIsCurrent) }, PublicHolidayFlutterApi(messenger),
                lifecycle, activeBinding, replies, appContainer.profileWaiterScope,
            )
            engineChannelTeardowns.add {
                adapter.close()
                PublicHolidayHostApi.setUp(messenger, null)
            }
            PublicHolidayHostApi.setUp(messenger, adapter)
        }
        if (TypedBridgeBuildGate.isEnabled && BuildConfig.MYCHU_WEATHER_KMP_PILOT) {
            appContainer.sharedContainer.weather?.let { service ->
                val messenger = flutterEngine.dartExecutor.binaryMessenger
                val adapter = WeatherTypedAdapter(
                    service = service,
                    lifecycle = appContainer.hostEngineLifecycle,
                    binding = activeBinding,
                    replies = replies,
                    waiterScope = appContainer.profileWaiterScope,
                )
                engineChannelTeardowns.add {
                    adapter.close()
                    WeatherHostApi.setUp(messenger, null)
                }
                WeatherHostApi.setUp(messenger, adapter)
            }
        }
        if (TypedBridgeBuildGate.isEnabled && BuildConfig.MYCHU_COURSE_RECORD_PILOT) {
            appContainer.sharedContainer.courseRecordPilot?.let { service ->
                val messenger = flutterEngine.dartExecutor.binaryMessenger
                val adapter = CourseRecordPilotTypedAdapter(
                    service = service,
                    lifecycle = appContainer.hostEngineLifecycle,
                    binding = activeBinding,
                    replies = replies,
                    workerScope = appContainer.profileWaiterScope,
                    revocationScope = appContainer.applicationScope,
                    engineBindingNonce = SecureScopeTokenSource().nextHex(16),
                )
                engineChannelTeardowns.add {
                    adapter.close()
                    CourseRecordPilotHostApi.setUp(messenger, null)
                }
                CourseRecordPilotHostApi.setUp(messenger, adapter)
            }
        }
        if (TypedBridgeBuildGate.isEnabled && BuildConfig.MYCHU_CMP_HYBRID_NAV) {
            val messenger = flutterEngine.dartExecutor.binaryMessenger
            val adapter = CmpNavigationTypedAdapter(
                coordinator = appContainer.cmpNavigationCoordinator,
                hostEngineLifecycle = appContainer.hostEngineLifecycle,
                binding = activeBinding,
                replies = replies,
                launchActivity = { payload ->
                    val launchIntent = CmpHostLaunchContract.writeToIntent(
                        Intent(this, CmpHostActivity::class.java),
                        payload,
                    )
                    @Suppress("DEPRECATION")
                    startActivityForResult(launchIntent, payload.activityRequestCode)
                    true
                },
            )
            cmpNavigationAdapter = adapter
            engineChannelTeardowns.add {
                adapter.dispose()
                CmpNavigationHostApi.setUp(messenger, null)
            }
            CmpNavigationHostApi.setUp(messenger, adapter)
        }
        engineChannelTeardowns.add(TimeReminderEngine.register(this, flutterEngine))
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
        bindMethodChannel(diagnostics) { call, result ->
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
        bindMethodChannel(desktopWidgetChannel) { call, result ->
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
                        return@bindMethodChannel
                    }
                    // 在主线程接收入口同步校验 Binding 归属并按 FIFO 顺序入队，
                    // 防止旧 Engine 快照在较晚的退出清空或新 Engine 快照之后落盘。
                    val enqueued = appContainer.desktopWidgetPublisher.enqueue(activeBinding, snapshot)
                    if (enqueued !is DesktopWidgetPublishCoordinator.EnqueueResult.Accepted) {
                        result.error("ENGINE_UNAVAILABLE", "桌面课表更新通道已失效", null)
                        return@bindMethodChannel
                    }
                    // 每次请求仅注册唯一一个 one-shot 回调，成功或失败任一路径完成即原子释放槽位，
                    // Engine 解绑时 PendingReplyRegistry.clear() 也会立即释放未完成槽位。
                    val completeReply = replies.register { error ->
                        if (error == null) {
                            result.success(null)
                        } else {
                            result.error("WIDGET_UPDATE_FAILED", "桌面课表更新失败", null)
                        }
                    }
                    appContainer.applicationScope.launch {
                        try {
                            enqueued.completion.await()
                            withContext(Dispatchers.Main.immediate) {
                                completeReply(null)
                            }
                        } catch (ce: CancellationException) {
                            throw ce
                        } catch (diagnosticError: Throwable) {
                            NativeErrorLog.record(diagnosticError, "MainActivity")
                            withContext(Dispatchers.Main.immediate) {
                                completeReply(diagnosticError)
                            }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
        temporalChangeChannel = TemporalChangeChannel(
            context = this,
            flutterEngine = flutterEngine,
            hostEngineLifecycle = appContainer.hostEngineLifecycle,
            binding = activeBinding,
        )
        courseLiveChannel = CourseLiveActivityChannel(applicationContext, flutterEngine)
        keyboardInsetChannel = KeyboardInsetChannel(this, flutterEngine)
        appLaunchChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            APP_LAUNCH_CHANNEL,
        ).also { channel ->
            bindMethodChannel(channel) { call, result ->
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
        bindMethodChannel(
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, MAPBOX_LAZY_CHANNEL),
        ) { call, result ->
            if (call.method != "ensure") {
                result.notImplemented()
                return@bindMethodChannel
            }
            ensureMapboxPlugin(flutterEngine)
            result.success(true)
        }
        handleLaunchIntent(intent)
        bindMethodChannel(MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)) { call, result ->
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
        bindMethodChannel(MethodChannel(flutterEngine.dartExecutor.binaryMessenger, FILE_CHANNEL)) { call, result ->
            if (call.method == "saveToDownloads") {
                val fileName = call.argument<String>("fileName")
                val sourcePath = call.argument<String>("sourcePath")
                if (fileName.isNullOrBlank() || sourcePath.isNullOrBlank()) {
                    result.error("INVALID_ARG", "fileName and sourcePath are required", null)
                    return@bindMethodChannel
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
                    return@bindMethodChannel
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
                    return@bindMethodChannel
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
                    return@bindMethodChannel
                }
                result.success(openInWakeUp(path, fileName))
            } else {
                result.notImplemented()
            }
        }
        bindMethodChannel(MethodChannel(flutterEngine.dartExecutor.binaryMessenger, APP_INSTALLER_CHANNEL)) { call, result ->
            if (call.method != "installPackage") {
                result.notImplemented()
                return@bindMethodChannel
            }
            val path = call.argument<String>("path")
            val fileName = call.argument<String>("fileName")
            if (path.isNullOrBlank() || fileName.isNullOrBlank() || !fileName.endsWith(".apk", ignoreCase = true)) {
                result.error("INVALID_ARG", "A saved APK is required", null)
                return@bindMethodChannel
            }
            result.success(installPackage(path, fileName))
        }
        bindMethodChannel(
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, EXTERNAL_APP_LAUNCHER_CHANNEL),
        ) { call, result ->
            if (call.method == "launchPackage") {
                val androidPackage = call.argument<String>("androidPackage")
                if (androidPackage.isNullOrBlank()) {
                    result.error("INVALID_ARG", "androidPackage is required", null)
                    return@bindMethodChannel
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
                return@bindMethodChannel
            }
            if (call.method != "launch") {
                result.notImplemented()
                return@bindMethodChannel
            }
            val uri = call.argument<String>("uri")
            val androidPackage = call.argument<String>("androidPackage")
            if (uri.isNullOrBlank() || androidPackage.isNullOrBlank()) {
                result.error("INVALID_ARG", "uri and androidPackage are required", null)
                return@bindMethodChannel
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
        } catch (error: Throwable) {
            detachEngineBindings()
            throw error
        }
    }

    private fun bindMethodChannel(
        channel: MethodChannel,
        handler: MethodChannel.MethodCallHandler,
    ) {
        channel.setMethodCallHandler(handler)
        engineChannelTeardowns.add { channel.setMethodCallHandler(null) }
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
        val activeBinding = engineBinding
        if (activeBinding == null || !appContainer.hostEngineLifecycle.isCurrent(activeBinding)) return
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

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (CmpNavigationCoordinator.isCmpRouteRequestCode(requestCode)) {
            val adapter = cmpNavigationAdapter
            if (adapter != null) {
                adapter.onActivityResult(requestCode, resultCode, data)
            } else {
                val identity = CmpHostLaunchContract.extractResultIdentity(data)
                appContainer.cmpNavigationCoordinator.onOrphanedResult(
                    processInstanceId = identity.processInstanceId,
                    sessionToken = identity.sessionToken,
                    activityRequestCode = requestCode,
                )
            }
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleLaunchIntent(intent)
    }

    /**
     * FlutterActivity 在 onDestroy 内、引擎销毁前调用。
     * 先释放本引擎的绑定，再交给父类销毁引擎。
     */
    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        detachEngineBindings()
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        val coordinator = appContainer.cmpNavigationCoordinator
        val outstandingCodes = coordinator.snapshotOutstandingRequestCodes()
        if (outstandingCodes.isNotEmpty()) {
            outState.putString(KEY_CMP_PROCESS_INSTANCE_ID, coordinator.processInstanceId)
            outState.putIntArray(KEY_CMP_OUTSTANDING_REQUEST_CODES, outstandingCodes)
        }
    }

    override fun onDestroy() {
        detachEngineBindings()
        super.onDestroy()
    }

    /**
     * 释放当前引擎的全部通道与回调。
     *
     * 幂等：`configureFlutterEngine` 绑定前、[cleanUpFlutterEngine] 与 `onDestroy`
     * 都会调用它。只影响引擎级对象，绝不取消进程级 [AppContainer]。
     */
    private fun detachEngineBindings() {
        // 仅解绑本 Activity 持有的句柄：若新 Activity 已接管并替换了旧句柄，此处绝不误伤新绑定。
        val binding = engineBinding
        engineBinding = null
        if (binding != null && appContainer.hostEngineLifecycle.detach(binding)) return
        releaseEngineBindings()
    }

    /** 真正拆解引擎级引用；重复调用安全。 */
    private fun releaseEngineBindings() {
        pendingReplies?.clear()
        pendingReplies = null
        val teardowns = engineChannelTeardowns.toList()
        engineChannelTeardowns.clear()
        teardowns.forEach { teardown ->
            runCatching(teardown).onFailure { NativeErrorLog.record(it, "MainActivity") }
        }
        nativeErrorNotification?.let { if (NativeErrorLog.onChanged === it) NativeErrorLog.onChanged = null }
        nativeErrorNotification = null
        desktopWidgetPrefsNotification?.let {
            if (onDesktopWidgetPreferencesChanged === it) onDesktopWidgetPreferencesChanged = null
        }
        desktopWidgetPrefsNotification = null
        mapboxLogMessenger?.detach()
        mapboxLogMessenger = null
        mapboxPluginRegistered = false
        appUpdateChannel?.dispose()
        appUpdateChannel = null
        cmpNavigationAdapter = null
        temporalChangeChannel?.dispose()
        temporalChangeChannel = null
        courseLiveChannel?.dispose()
        courseLiveChannel = null
        keyboardInsetChannel?.dispose()
        keyboardInsetChannel = null
        appLaunchChannel = null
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
        private const val KEY_CMP_PROCESS_INSTANCE_ID = "mychu.cmp.saved_process_instance_id"
        private const val KEY_CMP_OUTSTANDING_REQUEST_CODES = "mychu.cmp.saved_outstanding_request_codes"
        private const val WAKE_UP_PACKAGE = "com.suda.yzune.wakeupschedule"

        @Volatile
        private var onDesktopWidgetPreferencesChanged: (() -> Unit)? = null

        fun notifyDesktopWidgetPreferencesChanged() {
            onDesktopWidgetPreferencesChanged?.invoke()
        }
    }
}
