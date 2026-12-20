import 'dart:async';
import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../services/logging/logger.dart';
import '../services/reliability_event.dart';
import '../services/usage_analytics_service.dart';
import '../services/user_error_message.dart';
import 'campus_web_view_security.dart';
import 'web_view_back_handler.dart';
import 'web_view_bottom_bar.dart';
import 'web_view_controller_identity.dart';
import 'web_view_error_reporting.dart';
import 'web_view_error_view.dart';
import 'web_view_permission_capability.dart';
import 'web_view_rendering_policy.dart';

typedef ScopedWebViewAttachCallback =
    Future<void> Function(
      BuildContext context,
      InAppWebViewController controller,
      bool Function() isActive,
    );

typedef ScopedWebViewNavigationCallback =
    Future<NavigationActionPolicy> Function(
      BuildContext context,
      InAppWebViewController controller,
      NavigationAction navigationAction,
      bool Function() isActive,
    );

typedef ScopedWebViewErrorMessageBuilder =
    String Function(Object error, {int? statusCode, bool renderProcessGone});

String _defaultErrorMessage(
  Object error, {
  int? statusCode,
  bool renderProcessGone = false,
}) =>
    renderProcessGone
        ? '页面意外中断。'
        : userFacingError(UserErrorContext.webView, error);

/// 宿主持有的共享 WebView 页面壳。
///
/// 只负责页面骨架、导航历史、桌面端 UA、权限回调、TLS 校验、错误态与
/// 诊断埋点；认证、Cookie 播种和业务导航策略由外层 capability 决定：
/// - 手动登录站点使用 `ManualLoginWebViewPage` 的 WeChat/外链策略；
/// - 受限业务详情使用 `ScopedDetailWebViewPage` 的域名白名单策略。
class ScopedWebViewPage extends StatefulWidget {
  const ScopedWebViewPage({
    super.key,
    required this.title,
    required this.url,
    required this.operationId,
    required this.onNavigationAction,
    this.onAttach,
    this.initialUserScripts,
    this.showBottomBar = true,
    this.showUserAgentChangeNotice = false,
    this.useHybridComposition,
    this.domStorageEnabled = true,
    this.geolocationEnabled = false,
    this.refreshIcon = Icons.refresh_outlined,
    this.errorMessageBuilder = _defaultErrorMessage,
  });

  final String title;
  final Uri url;
  final UserOperationId operationId;
  final ScopedWebViewNavigationCallback onNavigationAction;

  /// 首次加载前的宿主挂载钩子（例如 WeChat 能力注入）；抛错会进入统一错误态。
  final ScopedWebViewAttachCallback? onAttach;
  final UnmodifiableListView<UserScript>? initialUserScripts;
  final bool showBottomBar;
  final bool showUserAgentChangeNotice;
  final bool? useHybridComposition;
  final bool domStorageEnabled;
  final bool geolocationEnabled;
  final IconData refreshIcon;
  final ScopedWebViewErrorMessageBuilder errorMessageBuilder;

  @override
  State<ScopedWebViewPage> createState() => _ScopedWebViewPageState();
}

class _ScopedWebViewPageState extends State<ScopedWebViewPage> {
  static const _desktopUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
      'AppleWebKit/537.36 (KHTML, like Gecko) '
      'Chrome/150.0.0.0 Safari/537.36';

  final _webViewPermissions = WebViewPermissionCapability();
  InAppWebViewController? _controller;
  bool _disposed = false;
  bool _loading = true;
  bool _canGoBack = false;
  bool _canGoForward = false;
  bool _useDesktopUA = false;
  String? _error;
  AnalyticsOperation? _feedbackAttempt;

  bool _isActiveController(InAppWebViewController controller) =>
      mounted && !_disposed && isSameWebViewController(_controller, controller);

  void _startFeedbackAttempt() {
    _feedbackAttempt?.cancel();
    _feedbackAttempt = UsageAnalyticsService.beginOperation(widget.operationId);
  }

  @override
  void dispose() {
    _feedbackAttempt?.cancel();
    _disposed = true;
    _controller = null;
    super.dispose();
  }

  InAppWebViewSettings _settings() => WebViewRenderingPolicy.visible(
    InAppWebViewSettings(
      javaScriptEnabled: true,
      geolocationEnabled: widget.geolocationEnabled,
      useShouldOverrideUrlLoading: true,
      domStorageEnabled: widget.domStorageEnabled,
      userAgent: _useDesktopUA ? _desktopUserAgent : '',
    ),
    useHybridComposition: widget.useHybridComposition,
  );

  void _onWebViewCreated(InAppWebViewController controller) {
    WebViewErrorReporting.attach(controller);
    _controller = controller;
    unawaited(_initializeWebView(controller));
  }

  Future<void> _initializeWebView(InAppWebViewController controller) async {
    bool isActive() => _isActiveController(controller);
    try {
      final attach = widget.onAttach;
      if (attach != null) {
        await attach(context, controller, isActive);
        if (!isActive()) return;
      }
      _startFeedbackAttempt();
      await controller.loadUrl(
        urlRequest: URLRequest(url: WebUri(widget.url.toString())),
      );
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      if (!isActive()) return;
      logUserFacingError(
        UserErrorContext.webView,
        error,
        stackTrace: stackTrace,
        operationId: widget.operationId,
        feedbackAttempt: _feedbackAttempt,
      );
      setState(() {
        _loading = false;
        _error = widget.errorMessageBuilder(error);
      });
    }
  }

  Future<void> _syncNavigationState() async {
    if (_disposed || !mounted) return;
    final controller = _controller;
    if (controller == null) return;
    try {
      final canGoBack = await controller.canGoBack();
      final canGoForward = await controller.canGoForward();
      if (_disposed || !mounted) return;
      if (canGoBack != _canGoBack || canGoForward != _canGoForward) {
        setState(() {
          _canGoBack = canGoBack;
          _canGoForward = canGoForward;
        });
      }
    } on PlatformException catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
    }
  }

  Future<void> _handleBack() async {
    if (_disposed || !mounted) return;
    final controller = _controller;
    if (controller != null) {
      try {
        if (await controller.canGoBack()) {
          await controller.goBack();
          await _syncNavigationState();
          return;
        }
      } on PlatformException catch (error, stackTrace) {
        AppLogger.error(error, stackTrace: stackTrace);
      }
    }
    if (mounted) Navigator.of(context).maybePop();
  }

  Future<void> _goForward() async {
    if (_disposed || !mounted) return;
    final controller = _controller;
    if (controller == null) return;
    try {
      if (await controller.canGoForward()) {
        await controller.goForward();
      }
    } on PlatformException catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      return;
    }
    await _syncNavigationState();
  }

  Future<void> _reload() async {
    if (_disposed || !mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    _startFeedbackAttempt();
    try {
      await _controller?.reload();
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      if (!mounted || _disposed) return;
      logUserFacingError(
        UserErrorContext.webView,
        error,
        stackTrace: stackTrace,
        operationId: widget.operationId,
        feedbackAttempt: _feedbackAttempt,
      );
      setState(() {
        _loading = false;
        _error = '页面刷新失败，请重试。';
      });
    }
  }

  Future<void> _toggleUserAgent() async {
    if (_disposed || !mounted) return;
    setState(() => _useDesktopUA = !_useDesktopUA);
    try {
      await _controller?.setSettings(settings: _settings());
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      return;
    }
    await _reload();
    if (!widget.showUserAgentChangeNotice || !mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(_useDesktopUA ? '已修改为桌面端视图' : '已修改为移动端视图'),
          duration: const Duration(milliseconds: 1200),
        ),
      );
  }

  Future<ServerTrustAuthResponse?> _onServerTrustAuth(
    InAppWebViewController controller,
    URLAuthenticationChallenge challenge,
  ) async {
    final host = challenge.protectionSpace.host;
    if (shouldUseSystemCertificateValidation(host)) {
      return null;
    }
    return ServerTrustAuthResponse(
      action: ServerTrustAuthResponseAction.PROCEED,
    );
  }

  @override
  Widget build(BuildContext context) {
    return WebViewBackHandler(
      canGoBack: _canGoBack,
      onBack: _handleBack,
      child: Scaffold(
        appBar: AppBar(
          leading: const WebViewCloseButton(),
          title: Text(widget.title),
          actions: [
            IconButton(
              tooltip: '刷新',
              onPressed: _reload,
              icon: Icon(widget.refreshIcon),
            ),
          ],
        ),
        body: SafeArea(
          top: false,
          bottom: !widget.showBottomBar,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (_error case final error?)
                WebViewErrorView(message: error, onRetry: _reload)
              else
                InAppWebView(
                  initialSettings: _settings(),
                  initialUserScripts: UnmodifiableListView<UserScript>([
                    WebViewErrorReporting.script,
                    ...?widget.initialUserScripts,
                  ]),
                  onWebViewCreated: _onWebViewCreated,
                  shouldOverrideUrlLoading:
                      (controller, action) => widget.onNavigationAction(
                        context,
                        controller,
                        action,
                        () => _isActiveController(controller),
                      ),
                  onPermissionRequest:
                      (_, request) =>
                          _webViewPermissions.handlePermissionRequest(request),
                  onGeolocationPermissionsShowPrompt:
                      (_, origin) => _webViewPermissions
                          .handleGeolocationPermissionsShowPrompt(origin),
                  onLoadStart: (controller, _) {
                    if (!_isActiveController(controller)) return;
                    if (_feedbackAttempt?.isFinished != false) {
                      _startFeedbackAttempt();
                    }
                    setState(() {
                      _loading = true;
                      _error = null;
                    });
                    unawaited(_syncNavigationState());
                  },
                  onLoadStop: (controller, _) {
                    if (!_isActiveController(controller)) return;
                    _feedbackAttempt?.succeed();
                    setState(() => _loading = false);
                    unawaited(_syncNavigationState());
                  },
                  onReceivedError: (controller, request, error) {
                    AppLogger.error(
                      error,
                      context: 'WebView 资源加载失败\n${request.url}',
                    );
                    if (!_isActiveController(controller) ||
                        request.isForMainFrame != true) {
                      return;
                    }
                    logUserFacingError(
                      UserErrorContext.webView,
                      error,
                      operationId: widget.operationId,
                      feedbackAttempt: _feedbackAttempt,
                    );
                    setState(() {
                      _loading = false;
                      _error = widget.errorMessageBuilder(error);
                    });
                  },
                  onReceivedHttpError: (controller, request, errorResponse) {
                    AppLogger.error(
                      errorResponse,
                      context: 'WebView HTTP 错误\n${request.url}',
                    );
                    if (!_isActiveController(controller) ||
                        request.isForMainFrame != true) {
                      return;
                    }
                    final statusCode = errorResponse.statusCode;
                    if (statusCode == 401 || statusCode == 403) return;
                    logUserFacingError(
                      UserErrorContext.webView,
                      errorResponse,
                      operationId: widget.operationId,
                      statusCode: statusCode,
                      feedbackAttempt: _feedbackAttempt,
                    );
                    setState(() {
                      _loading = false;
                      _error = widget.errorMessageBuilder(
                        errorResponse,
                        statusCode: statusCode,
                      );
                    });
                  },
                  onRenderProcessGone: (controller, detail) {
                    if (!_isActiveController(controller)) {
                      AppLogger.error(detail, context: 'WebView 渲染进程退出');
                      return;
                    }
                    if (_feedbackAttempt?.isFinished != false) {
                      _startFeedbackAttempt();
                    }
                    logUserFacingError(
                      UserErrorContext.webView,
                      detail,
                      operationId: widget.operationId,
                      renderProcessCrashed: detail.didCrash,
                      feedbackAttempt: _feedbackAttempt,
                    );
                    setState(() {
                      _loading = false;
                      _error = widget.errorMessageBuilder(
                        detail,
                        renderProcessGone: true,
                      );
                    });
                  },
                  onReceivedServerTrustAuthRequest: _onServerTrustAuth,
                ),
              if (_loading)
                const Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: LinearProgressIndicator(minHeight: 2),
                ),
            ],
          ),
        ),
        bottomNavigationBar:
            widget.showBottomBar
                ? WebViewBottomBar(
                  canGoBack: _canGoBack,
                  canGoForward: _canGoForward,
                  useDesktopUA: _useDesktopUA,
                  onBack: _handleBack,
                  onForward: _goForward,
                  onReload: _reload,
                  onToggleUA: _toggleUserAgent,
                )
                : null,
      ),
    );
  }
}
