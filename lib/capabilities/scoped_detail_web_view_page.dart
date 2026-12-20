import 'dart:async';
import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/logging/logger.dart';
import '../services/reliability_event.dart';
import '../widgets/adaptive_confirmation_dialog.dart';
import 'scoped_web_view_page.dart';
import 'web_view_external_navigation.dart';

String _detailErrorMessage(
  Object error, {
  int? statusCode,
  bool renderProcessGone = false,
}) => renderProcessGone ? '页面意外中断。' : '页面暂时无法打开，请检查网络后重试。';

Future<void> _promptExternalLink(BuildContext context, Uri uri) async {
  if (!context.mounted) return;
  final confirmed = await showAdaptiveConfirmationDialog(
    context,
    title: '打开外部链接',
    message: '即将使用系统浏览器访问：${uri.host}',
    confirmLabel: '打开',
  );
  if (confirmed != true) return;
  try {
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  } catch (error, stackTrace) {
    AppLogger.error(error, stackTrace: stackTrace);
  }
}

/// 宿主持有的受限域详情 WebView 页面。
///
/// 页面骨架、历史导航、桌面端 UA、权限回调、TLS 校验与诊断埋点统一复用
/// [ScopedWebViewPage]；本类只保留“只允许白名单域、站外链接先确认”的详情
/// 导航策略，不参与登录态或凭证存储。
class ScopedDetailWebViewPage extends StatelessWidget {
  const ScopedDetailWebViewPage({
    super.key,
    required this.title,
    required this.url,
    required this.allowsUri,
    required this.operationId,
    this.initialUserScripts,
    this.showBottomBar = true,
  });

  final String title;
  final Uri url;
  final bool Function(Uri uri) allowsUri;
  final UserOperationId operationId;
  final UnmodifiableListView<UserScript>? initialUserScripts;
  final bool showBottomBar;

  @override
  Widget build(BuildContext context) {
    return ScopedWebViewPage(
      title: title,
      url: url,
      operationId: operationId,
      showBottomBar: showBottomBar,
      initialUserScripts: initialUserScripts,
      domStorageEnabled: true,
      errorMessageBuilder: _detailErrorMessage,
      onNavigationAction: (context, controller, action, isActive) async {
        final raw = action.request.url;
        if (raw == null) return NavigationActionPolicy.CANCEL;
        final uri = Uri.tryParse(raw.toString());
        if (uri == null) return NavigationActionPolicy.CANCEL;
        if (WebViewExternalNavigationCapability.isExternalPaymentUri(uri)) {
          return WebViewExternalNavigationCapability.handle(context, action);
        }
        if (allowsUri(uri)) {
          return NavigationActionPolicy.ALLOW;
        }
        if (uri.scheme == 'https' || uri.scheme == 'http') {
          unawaited(_promptExternalLink(context, uri));
        }
        return NavigationActionPolicy.CANCEL;
      },
    );
  }
}
