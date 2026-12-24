import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../services/reliability_event.dart';
import 'web_view_browser_page.dart';

/// 手动登录 WebView 页面（共享能力）。
///
/// 用于未接入统一身份认证的站点（如可信电子文档、第二课堂）：默认不注入
/// 统一身份 Cookie，由用户在站点内自行登录；登录后的 Cookie 由平台 WebView
/// 存储在本机（与浏览器一致），下次打开无需重复登录。账号重新登录时登录页
/// 会清空 WebView Cookie，保证账号间隔离。页面自身不解析凭证，仅透传宿主
/// 能力提供的脚本。
///
/// 具体浏览器外壳与导航/错误处理由 [WebViewBrowserPage] 提供；本类只声明
/// “手动登录站点”的页面语义与策略，供各自独立登录的功能页面复用。站点可通过
/// [initialUserScripts] 传入宿主生成的初始化或会话播种脚本。
class ManualLoginWebViewPage extends StatelessWidget {
  final String title;
  final String url;
  final bool showBottomBar;

  /// Optional Android composition override for pages that render poorly in
  /// Texture Layer Hybrid Composition. Other pages keep the shared policy.
  final bool? useHybridComposition;

  /// 页面级预置脚本，在 WebView 初始化时注入（AT_DOCUMENT_START）。
  /// 可由宿主能力用于站点初始化（如学校选择）、会话播种或移除站点冗余区块；
  /// 可能包含宿主封装的会话材料，调用方必须限制到目标站点与主 frame，且不得
  /// 将脚本内容写入日志、URL 或普通偏好。
  final UnmodifiableListView<UserScript>? initialUserScripts;

  const ManualLoginWebViewPage({
    super.key,
    required this.title,
    required this.url,
    this.showBottomBar = true,
    this.useHybridComposition,
    this.initialUserScripts,
  });

  @override
  Widget build(BuildContext context) {
    return WebViewBrowserPage(
      title: title,
      url: Uri.parse(url),
      showBottomBar: showBottomBar,
      useHybridComposition: useHybridComposition,
      initialUserScripts: initialUserScripts,
      enableWeChatCapability: true,
      enablePermissions: true,
      feedbackOperationId: UserOperationId.manualWebView,
      errorOperationId: UserOperationId.manualWebView,
      settingsBuilder:
          (useDesktopUA) => InAppWebViewSettings(
            javaScriptEnabled: true,
            geolocationEnabled: true,
            useShouldOverrideUrlLoading: true,
            userAgent: useDesktopUA ? WebViewBrowserPage.desktopUserAgent : '',
          ),
    );
  }
}
