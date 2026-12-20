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
import 'web_view_external_navigation.dart';
import 'web_view_permission_capability.dart';
import 'web_view_rendering_policy.dart';
import 'web_view_wechat_capability.dart';

typedef WebViewBrowserCreated =
    FutureOr<void> Function(
      BuildContext context,
      InAppWebViewController controller,
    );

typedef WebViewBrowserNavigationResolver =
    FutureOr<NavigationActionPolicy?> Function(
      InAppWebViewController controller,
      NavigationAction action,
    );

/// Shared browser shell for host-owned WebViews.
///
/// Handles page chrome, navigation history, loading/error surfaces, desktop
/// user-agent switching, controller identity and error reporting. Callers
/// provide feature-specific behavior through hooks and keep credential and
/// session ownership in their own capability layer.
class WebViewBrowserPage extends StatefulWidget {
  const WebViewBrowserPage({
    super.key,
    required this.title,
    required this.url,
    this.showBottomBar = true,
    this.showRefreshAction = true,
    this.appBarActions = const [],
    this.useHybridComposition,
    this.initialUserScripts,
    this.settingsBuilder,
    this.onWebViewCreated,
    this.onLoadStart,
    this.onLoadStop,
    this.onLoadStopScript,
    this.resolveNavigation,
    this.enableWeChatCapability = false,
    this.enablePermissions = false,
    this.feedbackOperationId,
    this.errorOperationId,
    this.initialDesktopUA = false,
  });

  static const String desktopUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
      'AppleWebKit/537.36 (KHTML, like Gecko) '
      'Chrome/150.0.0.0 Safari/537.36';

  final String title;
  final Uri url;
  final bool showBottomBar;
  final bool showRefreshAction;
  final List<Widget> appBarActions;
  final bool? useHybridComposition;
  final List<UserScript>? initialUserScripts;
  final InAppWebViewSettings Function(bool useDesktopUA)? settingsBuilder;
  final WebViewBrowserCreated? onWebViewCreated;
  final FutureOr<void> Function(InAppWebViewController controller, Uri? url)?
  onLoadStart;
  final FutureOr<void> Function(InAppWebViewController controller, Uri? url)?
  onLoadStop;
  final String? onLoadStopScript;
  final WebViewBrowserNavigationResolver? resolveNavigation;
  final bool enableWeChatCapability;
  final bool enablePermissions;
  final UserOperationId? feedbackOperationId;
  final UserOperationId? errorOperationId;
  final bool initialDesktopUA;

  @override
  State<WebViewBrowserPage> createState() => _WebViewBrowserPageState();
}

class _WebViewBrowserPageState extends State<WebViewBrowserPage> {
  final _webViewPermissions = WebViewPermissionCapability();
  late final WebViewWeChatCapability? _wechat =
      widget.enableWeChatCapability
          ? WebViewWeChatCapability.forEntryUrl(widget.url.toString())
          : null;
  InAppWebViewController? _controller;
  var _disposed = false;
  late bool _loading = true;
  var _canGoBack = false;
  var _canGoForward = false;
  late var _useDesktopUA = widget.initialDesktopUA;
  String? _error;
  AnalyticsOperation? _feedbackAttempt;

  @override
  void initState() {
    super.initState();
  }

  @override
  void dispose() {
    _feedbackAttempt?.cancel();
    _disposed = true;
    _controller = null;
    super.dispose();
  }

  bool _isActive(InAppWebViewController controller) =>
      mounted && !_disposed && isSameWebViewController(_controller, controller);

  void _startFeedbackAttempt() {
    final operation = widget.feedbackOperationId;
    if (operation == null) return;
    _feedbackAttempt?.cancel();
    _feedbackAttempt = UsageAnalyticsService.beginOperation(operation);
  }

  InAppWebViewSettings _settings() {
    final settings =
        widget.settingsBuilder?.call(_useDesktopUA) ??
        InAppWebViewSettings(
          javaScriptEnabled: true,
          useShouldOverrideUrlLoading: true,
          userAgent: _useDesktopUA ? WebViewBrowserPage.desktopUserAgent : '',
        );
    return WebViewRenderingPolicy.visible(
      settings,
      useHybridComposition: widget.useHybridComposition,
    );
  }

  Future<void> _onWebViewCreated(InAppWebViewController controller) async {
    WebViewErrorReporting.attach(controller);
    _controller = controller;
    final webViewContext = context;
    bool isActive() => _isActive(controller);
    await _wechat?.attach(webViewContext, controller, isActive: isActive);
    if (!isActive()) return;
    _startFeedbackAttempt();
    try {
      if (!webViewContext.mounted || !isActive()) return;
      await widget.onWebViewCreated?.call(webViewContext, controller);
      if (!isActive()) return;
      await controller.loadUrl(
        urlRequest: URLRequest(url: WebUri(widget.url.toString())),
      );
    } catch (error, diagnosticStack) {
      await _reportLoadFailure(error, diagnosticStack, refresh: false);
    }
  }

  Future<void> _reportLoadFailure(
    Object error,
    StackTrace diagnosticStack, {
    required bool refresh,
  }) async {
    AppLogger.error(error, stackTrace: diagnosticStack);
    if (!mounted) return;
    _logWebViewError(error, stackTrace: diagnosticStack);
    setState(() {
      _loading = false;
      _error =
          refresh
              ? '页面刷新失败，请重试。'
              : userFacingError(UserErrorContext.webView, error);
    });
  }

  void _logWebViewError(
    Object error, {
    StackTrace? stackTrace,
    int? statusCode,
    bool? renderProcessCrashed,
  }) {
    final operation = widget.errorOperationId ?? widget.feedbackOperationId;
    if (operation == null) return;
    logUserFacingError(
      UserErrorContext.webView,
      error,
      stackTrace: stackTrace,
      operationId: operation,
      statusCode: statusCode,
      feedbackAttempt: _feedbackAttempt,
      renderProcessCrashed: renderProcessCrashed,
    );
  }

  Future<void> _reload() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    _startFeedbackAttempt();
    try {
      await _controller?.reload();
    } catch (error, diagnosticStack) {
      await _reportLoadFailure(error, diagnosticStack, refresh: true);
    }
  }

  Future<void> _goBack() async {
    if (_disposed || !mounted) return;
    final controller = _controller;
    if (controller == null) return;
    try {
      if (await controller.canGoBack()) {
        await controller.goBack();
      }
    } on PlatformException catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      return;
    }
    await _updateNavigationState();
  }

  Future<void> _goForward() async {
    if (_disposed || !mounted) return;
    final controller = _controller;
    if (controller == null) return;
    try {
      if (await controller.canGoForward()) {
        await controller.goForward();
      }
    } on PlatformException catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      return;
    }
    await _updateNavigationState();
  }

  Future<void> _updateNavigationState() async {
    if (_disposed || !mounted) return;
    final controller = _controller;
    if (controller == null) return;
    try {
      final canGoBack = await controller.canGoBack();
      final canGoForward = await controller.canGoForward();
      if (!_isActive(controller)) return;
      setState(() {
        _canGoBack = canGoBack;
        _canGoForward = canGoForward;
      });
    } on PlatformException catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
    }
  }

  Future<void> _toggleUserAgent() async {
    setState(() => _useDesktopUA = !_useDesktopUA);
    try {
      await _controller?.setSettings(settings: _settings());
      await _controller?.reload();
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
    }
    if (!mounted) return;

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
      AppLogger.info(
        <Object?>[
          'webview.browser.tls.system_validation',
          'WebView 页面服务器证书使用系统校验',
        ].join(' | '),
      );
      return null;
    }
    AppLogger.warn(
      <Object?>[
        'webview.browser.tls.compatibility_validation',
        'WebView 页面服务器证书使用校园兼容校验',
      ].join(' | '),
    );
    return ServerTrustAuthResponse(
      action: ServerTrustAuthResponseAction.PROCEED,
    );
  }

  Future<NavigationActionPolicy?> _handleNavigation(
    InAppWebViewController controller,
    NavigationAction navigationAction,
  ) async {
    final navigationContext = context;
    final wechatPolicy = _wechat?.handleNavigation(
      navigationContext,
      controller,
      navigationAction,
      isActive: () => _isActive(controller),
    );
    if (wechatPolicy != null) return wechatPolicy;

    final custom = widget.resolveNavigation;
    if (custom != null) {
      final policy = await custom(controller, navigationAction);
      if (policy != null) return policy;
    }

    if (widget.enableWeChatCapability) {
      if (!navigationContext.mounted) {
        return NavigationActionPolicy.CANCEL;
      }
      return WebViewExternalNavigationCapability.handle(
        navigationContext,
        navigationAction,
      );
    }
    return NavigationActionPolicy.ALLOW;
  }

  @override
  Widget build(BuildContext context) {
    return WebViewBackHandler(
      canGoBack: _canGoBack,
      onBack: _goBack,
      child: Scaffold(
        appBar: AppBar(
          leading: const WebViewCloseButton(),
          title: Text(widget.title),
          actions: [
            ...widget.appBarActions,
            if (widget.showRefreshAction)
              IconButton(
                tooltip: '刷新',
                onPressed: _reload,
                icon: const Icon(Icons.refresh),
              ),
          ],
        ),
        body: _buildWebViewContent(context),
        bottomNavigationBar:
            widget.showBottomBar
                ? WebViewBottomBar(
                  canGoBack: _canGoBack,
                  canGoForward: _canGoForward,
                  useDesktopUA: _useDesktopUA,
                  onBack: _goBack,
                  onForward: _goForward,
                  onReload: _reload,
                  onToggleUA: _toggleUserAgent,
                )
                : null,
      ),
    );
  }

  Widget _buildWebViewContent(BuildContext context) {
    return SafeArea(
      top: false,
      bottom: !widget.showBottomBar,
      child: Stack(
        fit: StackFit.expand,
        children: [
          InAppWebView(
            initialSettings: _settings(),
            initialUserScripts: UnmodifiableListView([
              WebViewErrorReporting.script,
              if (_wechat?.script case final script?) script,
              ...?widget.initialUserScripts,
            ]),
            onWebViewCreated: _onWebViewCreated,
            shouldOverrideUrlLoading: _handleNavigation,
            onPermissionRequest:
                widget.enablePermissions
                    ? (controller, request) =>
                        _webViewPermissions.handlePermissionRequest(request)
                    : null,
            onGeolocationPermissionsShowPrompt:
                widget.enablePermissions
                    ? (controller, origin) => _webViewPermissions
                        .handleGeolocationPermissionsShowPrompt(origin)
                    : null,
            onLoadStart: (controller, url) {
              if (!_isActive(controller)) return;
              if (_feedbackAttempt?.isFinished != false) {
                _startFeedbackAttempt();
              }
              setState(() => _loading = true);
              widget.onLoadStart?.call(controller, url);
            },
            onLoadStop: (controller, url) async {
              if (!_isActive(controller)) return;
              _feedbackAttempt?.succeed();
              setState(() => _loading = false);
              await _updateNavigationState();
              if (_isActive(controller)) {
                await widget.onLoadStop?.call(controller, url);
              }
              final script = widget.onLoadStopScript;
              if (script != null && _isActive(controller)) {
                try {
                  await controller.evaluateJavascript(source: script);
                } catch (error, diagnosticStack) {
                  AppLogger.error(
                    error,
                    stackTrace: diagnosticStack,
                    context: 'WebView onLoadStop 脚本执行失败',
                  );
                }
              }
            },
            onReceivedError: (controller, request, error) {
              if (!_isActive(controller)) return;
              AppLogger.error(error, context: 'WebView 资源加载失败\n${request.url}');
              if (request.isForMainFrame != true) return;
              _logWebViewError(error);
              setState(() {
                _error = userFacingError(UserErrorContext.webView, error);
                _loading = false;
              });
            },
            onReceivedHttpError: (controller, request, errorResponse) {
              if (!_isActive(controller)) return;
              AppLogger.error(
                errorResponse,
                context: 'WebView HTTP 错误\n${request.url}',
              );
              if (request.isForMainFrame != true) return;
              final statusCode = errorResponse.statusCode;
              if (statusCode == 401 || statusCode == 403) return;
              _logWebViewError(errorResponse, statusCode: statusCode);
              setState(() {
                _error = userFacingError(
                  UserErrorContext.webView,
                  errorResponse,
                );
                _loading = false;
              });
            },
            onRenderProcessGone: (controller, detail) {
              if (!_isActive(controller)) {
                AppLogger.error(detail, context: 'WebView 渲染进程退出');
                return;
              }
              if (_feedbackAttempt?.isFinished != false) {
                _startFeedbackAttempt();
              }
              _logWebViewError(detail, renderProcessCrashed: detail.didCrash);
              setState(() {
                _error = '页面意外中断。';
                _loading = false;
              });
            },
            onReceivedServerTrustAuthRequest: _onServerTrustAuth,
          ),
          if (_error case final error?)
            WebViewErrorView(message: error, onRetry: _reload),
          if (_loading)
            const Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: LinearProgressIndicator(minHeight: 2),
            ),
        ],
      ),
    );
  }
}
