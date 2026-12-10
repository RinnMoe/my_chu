import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

int? _androidSdkInt;

/// 记录当前 Android 宿主的 `SDK_INT`，用于决定底部导航栏是否采用全透明沉浸。
///
/// 传 `null` 表示未知或非 Android 环境（恢复默认全透明行为）。
void configureSystemUiAndroidSdkInt(int? sdkInt) {
  _androidSdkInt = sdkInt;
}

/// 构造与应用当前主题明暗一致的系统栏（状态栏 / 导航栏）样式。
///
/// - 状态栏始终透明并关闭系统强加对比度遮罩，由 [statusBarIconBrightness]
///   （默认根据 [brightness] 取对比色）控制图标明暗；
/// - 导航栏在 Android 10 (API 29+) 及未知版本上保持透明；API 24–28 在已知
///   `SDK_INT` 且传入 [navigationBarFallbackColor] 时回退到页面背景色，避免
///   API 24–25 不支持深色导航栏图标时出现白底白键。
SystemUiOverlayStyle appSystemUiOverlayStyle({
  required Brightness brightness,
  Color? navigationBarFallbackColor,
  Brightness? statusBarIconBrightness,
  bool? transparentNavigationBarOverride,
}) {
  final isDark = brightness == Brightness.dark;
  final effectiveStatusIconBrightness =
      statusBarIconBrightness ?? (isDark ? Brightness.light : Brightness.dark);
  final navIconBrightness = isDark ? Brightness.light : Brightness.dark;
  final useTransparentNavBar =
      transparentNavigationBarOverride ??
      (_androidSdkInt == null || _androidSdkInt! >= 29);

  return SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    statusBarIconBrightness: effectiveStatusIconBrightness,
    statusBarBrightness:
        effectiveStatusIconBrightness == Brightness.light
            ? Brightness.dark
            : Brightness.light,
    systemStatusBarContrastEnforced: false,
    systemNavigationBarColor:
        useTransparentNavBar ? Colors.transparent : navigationBarFallbackColor,
    systemNavigationBarDividerColor:
        useTransparentNavBar ? Colors.transparent : null,
    systemNavigationBarIconBrightness: navIconBrightness,
    systemNavigationBarContrastEnforced: false,
  );
}

/// 基于 [ThemeData] 构造系统栏样式的便捷方法。
SystemUiOverlayStyle appSystemUiOverlayStyleForTheme(
  ThemeData theme, {
  Brightness? statusBarIconBrightness,
}) {
  return appSystemUiOverlayStyle(
    brightness: theme.brightness,
    navigationBarFallbackColor: theme.colorScheme.surface,
    statusBarIconBrightness: statusBarIconBrightness,
  );
}
