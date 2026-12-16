import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// 判断两个 [InAppWebViewController] 包装对象是否指向同一个底层平台 WebView 实例。
///
/// `flutter_inappwebview_android` 1.1.3 在 `onWebViewCreated` 与后续页面回调
/// （如 `onLoadStart`、`onLoadStop`、`shouldOverrideUrlLoading`、`onRenderProcessGone`）
/// 之间会分别通过 `controllerFromPlatform` 创建不同的 Dart 包装实例，
/// 直接使用 `identical(a, b)` 会恒为 `false`，但二者的 `.platform` 相同。
bool isSameWebViewController(
  InAppWebViewController? a,
  InAppWebViewController? b,
) {
  if (a == null || b == null) return false;
  return identical(a, b) || identical(a.platform, b.platform);
}
