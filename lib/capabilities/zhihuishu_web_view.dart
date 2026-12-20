import 'dart:async';
import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../services/auth_service.dart';
import '../services/logging/logger.dart';
import '../services/privacy_agreement_service.dart';
import '../services/reliability_event.dart';
import '../services/remote_feature_policy/feature_access_guard.dart';
import '../services/zhihuishu/zhihuishu_endpoints.dart';
import '../services/zhihuishu/zhihuishu_models.dart';
import '../services/zhihuishu/zhihuishu_session.dart';
import 'scoped_detail_web_view_page.dart';
import 'web_view_cookie_coordinator.dart';

/// 宿主持有的智慧树 WebView 能力：负责受限详情浏览与浏览器 Cookie 清理。
///
/// 会话 Cookie 播种限制在本层与 `ZhihuishuSession` 内，功能页面不接触原始凭证。
class ZhihuishuWebViewCapability {
  const ZhihuishuWebViewCapability._();

  static final UnmodifiableListView<UserScript> _privacyScripts =
      UnmodifiableListView<UserScript>([
        UserScript(
          source: r'''
(() => { for (const name of ['log','info','debug','warn','error']) {
  try { Object.defineProperty(console, name, {configurable:false,
    writable:false,value:()=>undefined}); } catch (_) {}
} })();
''',
          injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
          forMainFrameOnly: false,
        ),
      ]);

  static Future<void> openDetail(
    BuildContext context, {
    required String title,
    required Uri url,
    ZhihuishuSession? session,
  }) async {
    final revision = AuthService.identityRevision;
    bool isCurrent() => revision == AuthService.identityRevision;
    if (!await PrivacyAgreementService.isAccepted() ||
        !FeatureEntryVisibility.isVisibleById(ZhihuishuEndpoints.featureId)) {
      return;
    }
    if (!ZhihuishuEndpoints.allowsDetailUri(url)) {
      throw ArgumentError.value(url, 'url', 'Disallowed Zhihuishu detail URI');
    }
    final activeSession = session ?? ZhihuishuSession.instance;
    final cookies = await activeSession.cookiesForWebView();
    if (!context.mounted || !isCurrent()) return;
    final seeded = await seedDetailCookies(cookies, isCurrent: isCurrent);
    if (!context.mounted || !isCurrent()) return;
    if (!seeded) throw const ZhihuishuException(ZhihuishuFailure.unavailable);
    final navigator = Navigator.of(context);
    final route = MaterialPageRoute<void>(
      builder:
          (_) => ScopedDetailWebViewPage(
            title: title,
            url: url,
            allowsUri: ZhihuishuEndpoints.allowsDetailUri,
            operationId: UserOperationId.zhihuishuDetail,
            initialUserScripts: _privacyScripts,
          ),
    );
    void closeOnIdentityChange() {
      if (route.isActive) navigator.removeRoute(route);
    }

    AuthService.identityRevisionNotifier.addListener(closeOnIdentityChange);
    try {
      await navigator.push<void>(route);
    } finally {
      AuthService.identityRevisionNotifier.removeListener(
        closeOnIdentityChange,
      );
    }
  }

  @visibleForTesting
  static Future<bool> seedDetailCookies(
    List<ZhihuishuCookie> cookies, {
    required bool Function() isCurrent,
  }) {
    return WebViewCookieCoordinator.transaction((tx) async {
      final now = DateTime.now().toUtc();
      var failed = false;
      final written = <(Uri, WebViewCookieValue)>[];
      for (final cookie in cookies) {
        if (!isCurrent()) break;
        if (cookie.isExpired(now)) continue;
        final seedHost =
            cookie.domain == 'zhihuishu.com'
                ? 'onlineweb.zhihuishu.com'
                : cookie.domain;
        final seedUri = Uri.https(seedHost, cookie.path);
        final value = WebViewCookieValue(
          name: cookie.name,
          value: cookie.value,
          domain: cookie.domain,
          hostOnly: cookie.hostOnly,
          path: cookie.path,
          expires: cookie.expires,
          secure: cookie.secure,
          httpOnly: cookie.httpOnly,
          sameSite: null,
        );
        try {
          if (!await tx.setCookie(seedUri, value)) {
            failed = true;
            break;
          }
          written.add((seedUri, value));
        } catch (error, stackTrace) {
          AppLogger.error(error, stackTrace: stackTrace);
          failed = true;
          break;
        }
      }
      if (!failed && isCurrent()) return written.isNotEmpty;
      // 在同一个事务内撤销旧身份的写入，避免误删后续账号的新 Cookie。
      for (final (uri, value) in written) {
        try {
          await tx.deleteCookie(uri, value);
        } catch (error, stackTrace) {
          AppLogger.error(error, stackTrace: stackTrace);
        }
      }
      return false;
    });
  }
}
