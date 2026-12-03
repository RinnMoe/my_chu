package moe.rinn.mychu.desktopwidgets

import android.content.Context
import android.content.res.Configuration
import android.graphics.Color
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import androidx.core.view.WindowCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.android.FlutterActivityLaunchConfigs
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugins.sharedpreferences.SharedPreferencesPlugin
import io.material.plugins.dynamic_color.DynamicColorPlugin
import moe.rinn.mychu.MainActivity
import moe.rinn.mychu.NativeErrorLog
import moe.rinn.mychu.PlatformCompatibilityChannel

/**
 * 桌面小组件样式设置页宿主。
 *
 * 采用独立透明主题 Activity 搭配 `FLAG_SHOW_WALLPAPER`，让系统桌面壁纸直接在预览区背后合成，
 * 无需申请壁纸或存储读取权限，也不改变主 [MainActivity] 的不透明窗口模式。
 */
class DesktopWidgetSettingsActivity : FlutterActivity() {
    override fun getBackgroundMode(): FlutterActivityLaunchConfigs.BackgroundMode =
        FlutterActivityLaunchConfigs.BackgroundMode.transparent

    override fun getDartEntrypointFunctionName(): String = "desktopWidgetSettingsMain"

    override fun getDartEntrypointArgs(): List<String> =
        intent
            ?.getStringExtra(EXTRA_INITIAL_KIND)
            ?.trim()
            ?.takeIf { it.isNotEmpty() }
            ?.let(::listOf)
            ?: emptyList()

    override fun provideFlutterEngine(context: Context): FlutterEngine =
        FlutterEngine(context, null, false)

    override fun shouldDestroyEngineWithHost(): Boolean = true

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_SHOW_WALLPAPER)
        window.clearFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND)
        window.decorView.setBackgroundColor(Color.TRANSPARENT)
        WindowCompat.setDecorFitsSystemWindows(window, false)
        val isNightMode =
            (resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) ==
                Configuration.UI_MODE_NIGHT_YES
        val controller = WindowCompat.getInsetsController(window, window.decorView)
        controller.isAppearanceLightStatusBars = !isNightMode
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            controller.isAppearanceLightNavigationBars = !isNightMode
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        registerPlugin(flutterEngine) { SharedPreferencesPlugin() }
        registerPlugin(flutterEngine) { DynamicColorPlugin() }
        PlatformCompatibilityChannel.register(this, flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            DESKTOP_WIDGET_CHANNEL,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "notifyPreferencesChanged" -> {
                    MainActivity.notifyDesktopWidgetPreferencesChanged()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private inline fun registerPlugin(
        flutterEngine: FlutterEngine,
        factory: () -> io.flutter.embedding.engine.plugins.FlutterPlugin,
    ) {
        try {
            flutterEngine.plugins.add(factory())
        } catch (diagnosticError: Exception) {
            NativeErrorLog.record(diagnosticError, "DesktopWidgetSettingsActivity")
        }
    }

    companion object {
        private const val DESKTOP_WIDGET_CHANNEL = "mychu/desktop_widgets"
        const val EXTRA_INITIAL_KIND = "initial_kind"
    }
}
