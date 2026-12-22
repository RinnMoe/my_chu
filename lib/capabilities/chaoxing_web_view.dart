import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/chaoxing/chaoxing_cookie_store.dart';
import '../services/chaoxing/chaoxing_endpoints.dart';
import '../services/chaoxing/chaoxing_models.dart';
import '../services/chaoxing/chaoxing_session.dart';
import '../services/logging/logger.dart';
import '../services/privacy_agreement_service.dart';
import '../services/reliability_event.dart';
import '../widgets/adaptive_confirmation_dialog.dart';
import '../widgets/adaptive_feedback.dart';
import 'web_view_browser_page.dart';
import 'web_view_console_privacy.dart';
import 'web_view_cookie_coordinator.dart';

/// Result of a host WebView opened against the current Chaoxing session.
///
/// [closed] means the page was shown and later closed by the user. The other
/// values are returned before or while opening when the shared host session
/// cannot authorize a WebView.
enum ChaoxingWebViewOpenResult { closed, notSignedIn, rejected }

InAppWebViewSettings _chaoxingWebViewSettings(bool useDesktopUA) {
  return InAppWebViewSettings(
    javaScriptEnabled: true,
    useShouldOverrideUrlLoading: true,
    domStorageEnabled: true,
    userAgent: useDesktopUA ? WebViewBrowserPage.desktopUserAgent : '',
  );
}

/// 宿主持有的学习通 WebView 能力：统一管理登录、会话复用与受限页面浏览。
///
/// 其他内置功能需要打开学习通页面时，只通过 [open] / [pageFor] 进入：
/// Cookie 始终由 [ChaoxingSession] 播种到宿主 WebView，功能页面不接触原始
/// Cookie，也不能自行清理或替换学习通登录态。页面在账号切换时会用新会话
/// 重新播种，在退出登录或协议撤回时关闭。
class ChaoxingWebViewCapability {
  const ChaoxingWebViewCapability._();

  /// Opens the official login flow, verifies harvested cookies and publishes a
  /// new host session. Callers are responsible for their own feature
  /// visibility policy; this capability owns account and privacy gating.
  static Future<bool> login(
    BuildContext context, {
    ChaoxingSession? session,
  }) async {
    if (!await PrivacyAgreementService.isAccepted()) return false;
    if (!context.mounted) return false;

    final confirmed = await showAdaptiveConfirmationDialog(
      context,
      title: '登录学习通',
      message:
          '将在超星官方网页完成登录。MyCHU 只在本机加密保存维持登录所需的会话，'
          '用于读取课程、作业、考试与通知，不保存账号密码，也不上传学业数据。',
      confirmLabel: '同意并继续',
      barrierDismissible: false,
    );
    if (confirmed != true || !context.mounted) return false;

    await clearBrowserCookies();
    if (!context.mounted) return false;

    final result = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder:
            (_) => _ChaoxingLoginWebViewPage(
              session: session ?? ChaoxingSession.instance,
            ),
      ),
    );
    return result == true;
  }

  /// Opens an arbitrary allowlisted `https://*.chaoxing.com` page using the
  /// current Chaoxing host session, like the CAS authenticated WebView path.
  ///
  /// The session is materialized from [ChaoxingSession] before the page is
  /// pushed; this method never accepts or returns cookie values. Callers gate
  /// privacy and their own feature visibility before invoking this API.
  static Future<ChaoxingWebViewOpenResult> open(
    BuildContext context, {
    required String title,
    required Uri url,
    bool showBottomBar = true,
    bool initialDesktopUA = false,
    bool? useHybridComposition,
    List<UserScript>? initialUserScripts,
    String? onLoadStopScript,
    ChaoxingSession? session,
  }) async {
    _validateWebViewUri(url);
    if (!await PrivacyAgreementService.isAccepted()) {
      return ChaoxingWebViewOpenResult.rejected;
    }
    final activeSession = session ?? ChaoxingSession.instance;
    await activeSession.initialize();
    if (!activeSession.state.value.hasIdentity) {
      return ChaoxingWebViewOpenResult.notSignedIn;
    }
    if (!context.mounted) return ChaoxingWebViewOpenResult.closed;
    final result = await Navigator.of(context).push<ChaoxingWebViewOpenResult>(
      MaterialPageRoute<ChaoxingWebViewOpenResult>(
        builder:
            (_) => ChaoxingWebViewPage(
              title: title,
              url: url,
              session: activeSession,
              showBottomBar: showBottomBar,
              initialDesktopUA: initialDesktopUA,
              useHybridComposition: useHybridComposition,
              initialUserScripts: initialUserScripts,
              onLoadStopScript: onLoadStopScript,
              popOnUnavailable: true,
            ),
      ),
    );
    return result ?? ChaoxingWebViewOpenResult.closed;
  }

  /// Returns an embeddable Chaoxing session WebView for custom hosts.
  ///
  /// The returned page performs the same session materialization and lifecycle
  /// handling as [open]. The URL must satisfy [ChaoxingEndpoints.allowsDetailUri].
  static Widget pageFor({
    Key? key,
    required String title,
    required Uri url,
    bool showBottomBar = true,
    bool initialDesktopUA = false,
    bool? useHybridComposition,
    List<UserScript>? initialUserScripts,
    String? onLoadStopScript,
    VoidCallback? onClosed,
    ChaoxingSession? session,
  }) {
    _validateWebViewUri(url);
    return ChaoxingWebViewPage(
      key: key,
      title: title,
      url: url,
      session: session,
      showBottomBar: showBottomBar,
      initialDesktopUA: initialDesktopUA,
      useHybridComposition: useHybridComposition,
      initialUserScripts: initialUserScripts,
      onLoadStopScript: onLoadStopScript,
      onClosed: onClosed,
    );
  }

  /// Backwards-compatible detail entry used by the built-in learning pages.
  ///
  /// Preserves the previous API contract by throwing a [ChaoxingException] when
  /// the session is unavailable instead of silently returning.
  static Future<void> openDetail(
    BuildContext context, {
    required String title,
    required Uri url,
    ChaoxingSession? session,
  }) async {
    final result = await open(
      context,
      title: title,
      url: url,
      session: session,
    );
    switch (result) {
      case ChaoxingWebViewOpenResult.closed:
        return;
      case ChaoxingWebViewOpenResult.notSignedIn:
        throw const ChaoxingException(ChaoxingFailure.notSignedIn);
      case ChaoxingWebViewOpenResult.rejected:
        throw const ChaoxingException(ChaoxingFailure.rejected);
    }
  }

  static void _validateWebViewUri(Uri url) {
    if (!ChaoxingEndpoints.allowsDetailUri(url)) {
      throw ArgumentError.value(url, 'url', 'Disallowed Chaoxing detail URI');
    }
  }

  @visibleForTesting
  static Future<List<ChaoxingCookie>> harvestCookies() async {
    final collected = <ChaoxingCookie>[];
    await WebViewCookieCoordinator.transaction((tx) async {
      for (final uri in ChaoxingEndpoints.cookieHarvestUris) {
        final cookies = await tx.readCookies(uri);
        for (final cookie in cookies) {
          collected.add(
            ChaoxingCookie(
              name: cookie.name,
              value: cookie.value,
              domain: cookie.domain,
              hostOnly: cookie.hostOnly,
              path: cookie.path,
              expires: cookie.expires,
              secure: cookie.secure,
              httpOnly: cookie.httpOnly,
            ),
          );
        }
      }
    });
    return ChaoxingCookieNormalizer.normalize(collected);
  }

  @visibleForTesting
  static Future<void> seedWebViewCookies(List<ChaoxingCookie> cookies) async {
    final now = DateTime.now().toUtc();
    await WebViewCookieCoordinator.transaction((tx) async {
      for (final cookie in cookies) {
        if (cookie.isExpired(now)) continue;
        final seedHost =
            cookie.domain == 'chaoxing.com'
                ? 'mooc1.chaoxing.com'
                : cookie.domain;
        final seedUri = Uri.https(seedHost, cookie.path);
        try {
          await tx.setCookie(
            seedUri,
            WebViewCookieValue(
              name: cookie.name,
              value: cookie.value,
              domain: cookie.domain,
              hostOnly: cookie.hostOnly,
              path: cookie.path,
              expires: cookie.expires,
              secure: cookie.secure,
              httpOnly: cookie.httpOnly,
              sameSite: null,
            ),
          );
        } catch (error, stackTrace) {
          AppLogger.error(error, stackTrace: stackTrace);
        }
      }
    });
  }

  static Future<void> clearBrowserCookies() async {
    await WebViewCookieCoordinator.transaction((tx) async {
      final deleted = <String>{};
      for (final uri in ChaoxingEndpoints.cookieClearUris) {
        List<WebViewCookieValue> cookies;
        try {
          cookies = await tx.readCookies(uri);
        } catch (error, stackTrace) {
          AppLogger.error(error, stackTrace: stackTrace);
          continue;
        }
        for (final cookie in cookies) {
          final key =
              '${cookie.domain.toLowerCase()}|${cookie.path}|${cookie.name}';
          if (!deleted.add(key)) continue;
          try {
            await tx.deleteCookie(uri, cookie);
          } catch (error, stackTrace) {
            AppLogger.error(error, stackTrace: stackTrace);
          }
        }
      }
    });
  }
}

/// Host WebView page that always projects the current Chaoxing session.
///
/// The page clears stale Chaoxing browser cookies, seeds the current session
/// cookies before creating the WebView, and listens for session changes. A
/// different UID re-seeds and recreates the page; signing out or withdrawing
/// privacy consent closes it (or shows a login prompt when embedded).
class ChaoxingWebViewPage extends StatefulWidget {
  const ChaoxingWebViewPage({
    super.key,
    required this.title,
    required this.url,
    this.session,
    this.showBottomBar = true,
    this.initialDesktopUA = false,
    this.useHybridComposition,
    this.initialUserScripts,
    this.onLoadStopScript,
    this.onClosed,
    this.popOnUnavailable = false,
  });

  final String title;
  final Uri url;
  final ChaoxingSession? session;
  final bool showBottomBar;
  final bool initialDesktopUA;
  final bool? useHybridComposition;
  final List<UserScript>? initialUserScripts;
  final String? onLoadStopScript;
  final VoidCallback? onClosed;
  final bool popOnUnavailable;

  @override
  State<ChaoxingWebViewPage> createState() => _ChaoxingWebViewPageState();
}

class _ChaoxingWebViewPageState extends State<ChaoxingWebViewPage> {
  late final ChaoxingSession _session =
      widget.session ?? ChaoxingSession.instance;
  var _prepareGeneration = 0;
  var _webViewEpoch = 0;
  var _preparing = true;
  var _ready = false;
  String? _seededUid;
  String? _errorMessage;
  ChaoxingWebViewOpenResult? _closedResult;
  ChaoxingWebViewOpenResult? _closingResult;

  @override
  void initState() {
    super.initState();
    _session.state.addListener(_onSessionStateChanged);
    if (!ChaoxingEndpoints.allowsDetailUri(widget.url)) {
      _preparing = false;
      _errorMessage = '不支持的学习通地址。';
      return;
    }
    unawaited(_prepareForSession());
  }

  @override
  void dispose() {
    final onClosed = widget.onClosed;
    if (onClosed != null) {
      scheduleMicrotask(onClosed);
    }
    _prepareGeneration++;
    _session.state.removeListener(_onSessionStateChanged);
    super.dispose();
  }

  void _onSessionStateChanged() {
    if (!mounted) return;
    final state = _session.state.value;
    if (!state.hasIdentity) {
      if (_ready || _closedResult != ChaoxingWebViewOpenResult.notSignedIn) {
        _finishUnavailable(ChaoxingWebViewOpenResult.notSignedIn);
      }
      return;
    }
    final uid = state.uid!;
    if (_ready && _seededUid == uid) return;
    if (_closingResult != null && _closedResult == null) return;
    unawaited(_prepareForSession());
  }

  Future<void> _prepareForSession() async {
    final generation = ++_prepareGeneration;
    _closingResult = null;
    if (mounted) {
      setState(() {
        _preparing = true;
        _ready = false;
        _closedResult = null;
        _errorMessage = null;
      });
    }
    try {
      await _session.initialize();
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      if (!mounted || generation != _prepareGeneration) return;
      setState(() {
        _preparing = false;
        _errorMessage = '学习通登录状态读取失败，请重试。';
      });
      return;
    }
    if (!mounted || generation != _prepareGeneration) return;

    final state = _session.state.value;
    if (!state.hasIdentity) {
      _finishUnavailable(ChaoxingWebViewOpenResult.notSignedIn);
      return;
    }

    final uid = state.uid!;
    try {
      final cookies = await _session.cookiesForWebView();
      if (!mounted || generation != _prepareGeneration) return;
      await ChaoxingWebViewCapability.clearBrowserCookies();
      if (!mounted || generation != _prepareGeneration) return;
      await ChaoxingWebViewCapability.seedWebViewCookies(cookies);
      if (!mounted || generation != _prepareGeneration) return;
      setState(() {
        _seededUid = uid;
        _preparing = false;
        _ready = true;
        _errorMessage = null;
        _closedResult = null;
        _webViewEpoch++;
      });
    } on ChaoxingException catch (error) {
      if (!mounted || generation != _prepareGeneration) return;
      if (error.kind == ChaoxingFailure.notSignedIn) {
        _finishUnavailable(ChaoxingWebViewOpenResult.notSignedIn);
      } else if (error.kind == ChaoxingFailure.rejected) {
        _finishUnavailable(ChaoxingWebViewOpenResult.rejected);
      } else {
        setState(() {
          _preparing = false;
          _seededUid = null;
          _errorMessage = error.message;
        });
      }
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      if (!mounted || generation != _prepareGeneration) return;
      setState(() {
        _preparing = false;
        _seededUid = null;
        _errorMessage = '页面准备失败，请稍后重试。';
      });
    }
  }

  void _finishUnavailable(ChaoxingWebViewOpenResult result) {
    if (_closingResult != null) return;
    _prepareGeneration++;
    _closingResult = result;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (widget.popOnUnavailable && Navigator.of(context).canPop()) {
        Navigator.of(context).pop(result);
        return;
      }
      setState(() {
        _preparing = false;
        _ready = false;
        _seededUid = null;
        _errorMessage = null;
        _closedResult = result;
      });
    });
  }

  Future<void> _retry() async {
    if (mounted) setState(() => _errorMessage = null);
    await _prepareForSession();
  }

  Future<void> _login() async {
    final ok = await ChaoxingWebViewCapability.login(
      context,
      session: _session,
    );
    if (!mounted) return;
    if (ok && !_ready && !_preparing) {
      await _prepareForSession();
    }
  }

  Future<NavigationActionPolicy> _resolveNavigation(
    InAppWebViewController controller,
    NavigationAction action,
  ) async {
    final raw = action.request.url;
    if (raw == null) return NavigationActionPolicy.CANCEL;
    final uri = Uri.tryParse(raw.toString());
    if (uri == null) return NavigationActionPolicy.CANCEL;
    if (ChaoxingEndpoints.allowsDetailUri(uri)) {
      return NavigationActionPolicy.ALLOW;
    }
    if (uri.scheme == 'https' || uri.scheme == 'http') {
      unawaited(_promptExternalLink(uri));
    }
    return NavigationActionPolicy.CANCEL;
  }

  Future<void> _promptExternalLink(Uri uri) async {
    if (!mounted) return;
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

  Widget _buildUnavailable(IconData icon, String message, {Widget? action}) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: AdaptiveStatusState(icon: icon, message: message, action: action),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_ready) {
      return WebViewBrowserPage(
        key: ValueKey<String>('chaoxing-webview-$_webViewEpoch'),
        title: widget.title,
        url: widget.url,
        showBottomBar: widget.showBottomBar,
        initialDesktopUA: widget.initialDesktopUA,
        useHybridComposition: widget.useHybridComposition,
        initialUserScripts: [
          WebViewConsolePrivacy.script,
          ...?widget.initialUserScripts,
        ],
        onLoadStopScript: widget.onLoadStopScript,
        resolveNavigation: _resolveNavigation,
        enableWeChatCapability: false,
        enablePermissions: false,
        errorOperationId: UserOperationId.chaoxingDetail,
        settingsBuilder: _chaoxingWebViewSettings,
      );
    }
    if (_closedResult == ChaoxingWebViewOpenResult.notSignedIn) {
      return _buildUnavailable(
        Icons.lock_outline,
        '请先登录学习通账号。',
        action: FilledButton.icon(
          onPressed: _login,
          icon: const Icon(Icons.login),
          label: const Text('登录学习通'),
        ),
      );
    }
    if (_closedResult == ChaoxingWebViewOpenResult.rejected) {
      return _buildUnavailable(
        Icons.privacy_tip_outlined,
        const ChaoxingException(ChaoxingFailure.rejected).message,
        action: OutlinedButton.icon(
          onPressed: _retry,
          icon: const Icon(Icons.refresh),
          label: const Text('重试'),
        ),
      );
    }
    if (_errorMessage case final message?) {
      return _buildUnavailable(
        Icons.cloud_off_outlined,
        message,
        action: FilledButton.icon(
          onPressed: _retry,
          icon: const Icon(Icons.refresh),
          label: const Text('重试'),
        ),
      );
    }
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: const AdaptiveLoadingState(label: '正在打开学习通…'),
    );
  }
}

class _ChaoxingLoginWebViewPage extends StatefulWidget {
  const _ChaoxingLoginWebViewPage({required this.session});

  final ChaoxingSession session;

  @override
  State<_ChaoxingLoginWebViewPage> createState() =>
      _ChaoxingLoginWebViewPageState();
}

class _ChaoxingLoginWebViewPageState extends State<_ChaoxingLoginWebViewPage> {
  bool _verifying = false;
  bool _autoAttemptedForLanding = false;

  Future<void> _verifyAndFinish({bool silentOnNotReady = false}) async {
    if (_verifying) return;
    setState(() => _verifying = true);
    try {
      final cookies = await ChaoxingWebViewCapability.harvestCookies();
      await widget.session.verifyAndSignIn(cookies);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } on ChaoxingException catch (error) {
      if (!mounted) return;
      if (!silentOnNotReady || error.kind != ChaoxingFailure.authentication) {
        ScaffoldMessenger.of(context)
          ..clearSnackBars()
          ..showSnackBar(SnackBar(content: Text(error.message)));
      }
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      if (!mounted) return;
      if (!silentOnNotReady) {
        ScaffoldMessenger.of(context)
          ..clearSnackBars()
          ..showSnackBar(const SnackBar(content: Text('验证登录失败，请稍后重试。')));
      }
    } finally {
      if (mounted) setState(() => _verifying = false);
    }
  }

  NavigationActionPolicy _resolveNavigation(
    InAppWebViewController controller,
    NavigationAction action,
  ) {
    final raw = action.request.url;
    if (raw == null) return NavigationActionPolicy.CANCEL;
    final uri = Uri.tryParse(raw.toString());
    if (uri == null || !ChaoxingEndpoints.allowsLoginUri(uri)) {
      return NavigationActionPolicy.CANCEL;
    }
    return NavigationActionPolicy.ALLOW;
  }

  void _onLoadStart(InAppWebViewController controller, Uri? url) {
    if (!mounted) return;
    final host = url?.host.toLowerCase();
    if (host != 'i.chaoxing.com') {
      _autoAttemptedForLanding = false;
    }
  }

  void _onLoadStop(InAppWebViewController controller, Uri? url) {
    if (!mounted) return;
    if (url?.host.toLowerCase() == 'i.chaoxing.com' &&
        !_autoAttemptedForLanding) {
      _autoAttemptedForLanding = true;
      unawaited(_verifyAndFinish(silentOnNotReady: true));
    }
  }

  @override
  Widget build(BuildContext context) {
    return WebViewBrowserPage(
      title: '登录学习通',
      url: ChaoxingEndpoints.login,
      showBottomBar: false,
      showRefreshAction: false,
      appBarActions: [
        TextButton(
          onPressed: _verifying ? null : () => _verifyAndFinish(),
          child: Text(_verifying ? '验证中…' : '完成'),
        ),
      ],
      initialUserScripts: WebViewConsolePrivacy.scripts,
      resolveNavigation: _resolveNavigation,
      onLoadStart: _onLoadStart,
      onLoadStop: _onLoadStop,
      enableWeChatCapability: false,
      enablePermissions: false,
      errorOperationId: UserOperationId.chaoxingSync,
      settingsBuilder: _chaoxingWebViewSettings,
    );
  }
}
