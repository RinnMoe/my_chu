import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../services/campus_settings_service.dart';
import '../../services/deepseek_api_settings_service.dart';
import '../../services/logging/logger.dart';
import '../../widgets/adaptive_feedback.dart';
import '../../pages/deepseek_api_settings_page.dart';
import '../../services/host_permission_service.dart';
import '../../theme/system_ui_style.dart';
import '../academic_schedule/academic_schedule_navigation.dart';
import '../yui_query/registry.dart';
import '../yui_query/permission_widgets.dart';
import '../yui_query/runner.dart';
import '../web_view_controller_identity.dart';
import 'chat_demo_brand.dart';
import 'chat_demo_bridge.dart';
import 'chat_demo_feedback_tool.dart';
import 'chat_demo_host_identity.dart';
import 'chat_demo_onboarding.dart';
import 'chat_demo_protocol.dart';
import 'chat_demo_storage.dart';
import 'chat_demo_theme.dart';

const String aiAssistantFeatureId = 'feature.ai.assistant';
const EventChannel _keyboardInsetsChannel = EventChannel(
  'mychu/keyboard_insets',
);

/// 仅承载 chat-demo 静态 Web 应用；Key、校园工具和文件桥由宿主提供。
class ChatDemoPage extends StatefulWidget {
  const ChatDemoPage({required this.queries, super.key});

  final YuiQueryRegistry queries;

  @override
  State<ChatDemoPage> createState() => _ChatDemoPageState();
}

class _ChatDemoPageState extends State<ChatDemoPage> {
  final _settingsService = DeepSeekApiSettingsService.instance;
  String? _apiKey;
  bool _conversationTitles = true;
  String? _loadError;
  String _bridgeMode = 'degraded';
  ChatDemoBridge? _bridge;
  InAppWebViewController? _controller;
  bool _showOnboarding = true;
  bool _loadingKey = true;
  bool _pageLoading = true;
  bool _disposed = false;
  int _webViewGeneration = 0;
  Brightness? _lastBrightness;
  ColorScheme? _lastColorScheme;
  StreamSubscription<dynamic>? _keyboardInsetSubscription;
  bool _hostKeyboardSupported = false;
  double _keyboardInset = 0;
  bool _keyboardAnimating = false;
  double? _lastPushedKeyboardInset;
  bool? _lastPushedKeyboardAnimating;
  ChatDemoHostIdentity _hostIdentity = const ChatDemoHostIdentity();

  @override
  void initState() {
    super.initState();
    _settingsService.revision.addListener(_onKeyRevision);
    _settingsService.conversationTitles.addListener(_onConversationTitlesChanged);
    CampusSettingsService.revision.addListener(_onHostIdentityRevision);
    if (Platform.isAndroid) {
      _keyboardInsetSubscription = _keyboardInsetsChannel
          .receiveBroadcastStream()
          .listen(
            _onKeyboardInsetEvent,
            onError: (Object error, StackTrace stackTrace) {
              AppLogger.error(error, stackTrace: stackTrace);
            },
          );
    }
    unawaited(_enter());
  }

  void _onKeyboardInsetEvent(dynamic event) {
    if (_disposed || event is! Map) return;
    final supported = event['supported'] == true;
    final insetValue = event['inset'];
    final inset =
        insetValue is num
            ? insetValue.toDouble().clamp(0.0, double.infinity)
            : 0.0;
    final animating = event['animating'] == true;
    _hostKeyboardSupported = supported;
    _keyboardInset = inset;
    _keyboardAnimating = animating;
    _pushKeyboardInset();
  }

  void _pushKeyboardInset({bool force = false}) {
    if (_disposed || !_hostKeyboardSupported) return;
    final controller = _controller;
    if (controller == null || _pageLoading) return;
    final isCurrent = mounted && (ModalRoute.of(context)?.isCurrent ?? true);
    final targetInset = isCurrent ? _keyboardInset : 0.0;
    final targetAnimating = isCurrent && _keyboardAnimating;
    if (!force &&
        _lastPushedKeyboardInset == targetInset &&
        _lastPushedKeyboardAnimating == targetAnimating) {
      return;
    }
    _lastPushedKeyboardInset = targetInset;
    _lastPushedKeyboardAnimating = targetAnimating;
    unawaited(
      controller
          .evaluateJavascript(
            source:
                'window.__MYCHU_KEYBOARD__?.setInset(${targetInset.toStringAsFixed(1)},${targetAnimating ? 'true' : 'false'});',
          )
          .catchError((Object _) => null),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final colorScheme = Theme.of(context).colorScheme;
    final brightness = colorScheme.brightness;
    final previousBrightness = _lastBrightness;
    final previousScheme = _lastColorScheme;
    _lastBrightness = brightness;
    _lastColorScheme = colorScheme;
    if ((previousBrightness != null && previousBrightness != brightness) ||
        (previousScheme != null && previousScheme != colorScheme)) {
      if (_apiKey != null || (_showOnboarding && !_loadingKey)) {
        unawaited(_syncThemeToWebView(colorScheme));
      }
    }
    if (_apiKey != null) {
      _pushKeyboardInset();
    }
  }

  Future<void> _syncThemeToWebView(ColorScheme colorScheme) async {
    final controller = _controller;
    if (controller == null || _pageLoading) {
      _rebuildWebView();
      return;
    }
    final mode = colorScheme.brightness == Brightness.dark ? 'dark' : 'light';
    final css = buildChatDemoThemeCss(colorScheme);
    try {
      final result = await controller.callAsyncJavaScript(
        functionBody: '''
if (typeof window.__MYCHU_THEME__?.apply !== 'function') return false;
window.__MYCHU_THEME__.apply(mode, css);
return true;
''',
        arguments: {'mode': mode, 'css': css},
      );
      if (result?.value == true) {
        return;
      }
    } on Object catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
    }
    if (mounted) {
      _rebuildWebView();
    }
  }

  void _rebuildWebView() {
    _bridge?.dispose();
    _bridge = null;
    _controller = null;
    _lastPushedKeyboardInset = null;
    _lastPushedKeyboardAnimating = null;
    setState(() {
      _pageLoading = true;
      _loadError = null;
      _webViewGeneration++;
    });
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_keyboardInsetSubscription?.cancel());
    _keyboardInsetSubscription = null;
    _bridge?.dispose();
    CampusSettingsService.revision.removeListener(_onHostIdentityRevision);
    _settingsService.revision.removeListener(_onKeyRevision);
    _settingsService.conversationTitles.removeListener(_onConversationTitlesChanged);
    super.dispose();
  }

  void _onHostIdentityRevision() {
    if (_disposed || _showOnboarding) return;
    unawaited(_syncHostIdentityToWebView());
  }

  Future<void> _syncHostIdentityToWebView() async {
    final nextIdentity = await ChatDemoHostIdentity.read();
    if (_disposed || !mounted || nextIdentity == _hostIdentity) {
      return;
    }
    _hostIdentity = nextIdentity;
    _pushHostIdentity();
  }

  void _pushHostIdentity() {
    final controller = _controller;
    if (_disposed || controller == null || _pageLoading) {
      return;
    }
    final payload = jsonEncode(_hostIdentity.toJson());
    unawaited(
      controller
          .evaluateJavascript(
            source:
                'if (window.__MYCHU__ && typeof window.__MYCHU__ === "object") { window.__MYCHU__.userIdentity = $payload; }',
          )
          .catchError((Object _) => null),
    );
  }

  Future<void> _enter() async {
    final show = await ChatDemoOnboarding.shouldShow();
    if (!mounted) return;
    if (show) {
      setState(() => _loadingKey = false);
      return;
    }
    await _initialize();
  }

  Future<void> _finishOnboarding() async {
    _controller = null;
    setState(() => _loadingKey = true);
    await ChatDemoOnboarding.complete();
    if (mounted) await _initialize();
  }

  Future<void> _initialize() async {
    final mode = await _detectBridgeMode();
    String? key;
    try {
      key = await _settingsService.read();
    } on Object catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
    }
    final hostIdentity = await ChatDemoHostIdentity.read();
    final conversationTitles = await _settingsService.readConversationTitles();
    if (!mounted) return;
    setState(() {
      _showOnboarding = false;
      _conversationTitles = conversationTitles;
      _bridgeMode = mode;
      _apiKey = key;
      _hostIdentity = hostIdentity;
      _loadingKey = false;
      _pageLoading = true;
      _loadError = null;
      _webViewGeneration++;
    });
  }

  Future<String> _detectBridgeMode() async {
    if (!Platform.isAndroid) return 'degraded';
    try {
      final supported = await WebViewFeature.isFeatureSupported(
        WebViewFeature.WEB_MESSAGE_LISTENER,
      );
      return supported ? 'full' : 'degraded';
    } on Object catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      return 'degraded';
    }
  }

  Future<void> _loadKey() async {
    String? key;
    try {
      key = await _settingsService.read();
    } on Object catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
    }
    final hostIdentity = await ChatDemoHostIdentity.read();
    await _settingsService.readConversationTitles();
    if (!mounted) return;
    _bridge?.dispose();
    _bridge = null;
    _controller = null;
    _lastPushedKeyboardInset = null;
    _lastPushedKeyboardAnimating = null;
    setState(() {
      _apiKey = key;
      _hostIdentity = hostIdentity;
      _pageLoading = true;
      _loadError = null;
      _webViewGeneration++;
    });
  }

  void _onKeyRevision() {
    if (_disposed || _showOnboarding) return;
    unawaited(_loadKey());
  }

  void _onConversationTitlesChanged() {
    if (_disposed || _showOnboarding) return;
    _conversationTitles = _settingsService.conversationTitles.value ?? true;
    _pushConversationTitles();
  }

  bool _isCurrentController(InAppWebViewController controller) =>
      isSameWebViewController(_controller, controller);

  void _pushConversationTitles() {
    final controller = _controller;
    if (_disposed || controller == null || _pageLoading) {
      return;
    }
    unawaited(
      controller
          .evaluateJavascript(
            source:
                'window.__MYCHU_SETTINGS__?.setConversationTitles?.($_conversationTitles);',
          )
          .then<void>((_) {})
          .catchError((Object error, StackTrace stackTrace) {
            if (!_disposed &&
                _isCurrentController(controller) &&
                !_pageLoading) {
              AppLogger.error(error, stackTrace: stackTrace);
            }
          }),
    );
  }

  Future<void> _openSettings() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder:
            (_) => DeepSeekApiSettingsPage(
              queries: widget.queries,
              onReadUserIdentity: _readLoadedUserIdentity,
            ),
      ),
    );
    if (!mounted) return;
    await _loadKey();
  }

  String _hostConfigScript({required bool showBack}) {
    final theme = Theme.of(context);
    final toolsEnabled = !_showOnboarding && _bridgeMode == 'full';
    final config = <String, Object?>{
      'embedded': true,
      'bridgeMode': _showOnboarding ? 'none' : _bridgeMode,
      'bridgeProtocol': chatDemoBridgeProtocol,
      if (!_showOnboarding) 'apiKey': _apiKey,
      'conversationTitles': _conversationTitles,
      'showBack': showBack,
      'platform': Platform.isAndroid ? 'android' : 'other',
      'theme': theme.brightness == Brightness.dark ? 'dark' : 'light',
      'themeCss': buildChatDemoThemeCss(theme.colorScheme),
      if (!_showOnboarding) 'userIdentity': _hostIdentity.toJson(),
      'hostTools':
          toolsEnabled
              ? const ['feedback.list', 'feedback.submit']
              : const <String>[],
      if (toolsEnabled) 'queries': widget.queries.descriptors,
    };
    return 'window.__MYCHU__ = ${jsonEncode(config)};';
  }

  InAppWebViewSettings _webViewSettings() {
    return InAppWebViewSettings(
      javaScriptEnabled: true,
      domStorageEnabled: true,
      databaseEnabled: true,
      allowFileAccess: false,
      allowContentAccess: false,
      allowFileAccessFromFileURLs: false,
      allowUniversalAccessFromFileURLs: false,
      mixedContentMode: MixedContentMode.MIXED_CONTENT_NEVER_ALLOW,
      // 页面加载前的 WebView 默认白底会在深色主题下闪现；透明后露出 Scaffold 主题底色。
      transparentBackground: true,
      supportMultipleWindows: false,
      javaScriptCanOpenWindowsAutomatically: false,
      thirdPartyCookiesEnabled: false,
      mediaPlaybackRequiresUserGesture: true,
      useOnDownloadStart: true,
      useOnRenderProcessGone: true,
      useShouldOverrideUrlLoading: true,
      webViewAssetLoader: WebViewAssetLoader(
        domain: 'appassets.androidplatform.net',
        pathHandlers: [AssetsPathHandler(path: '/assets/')],
      ),
    );
  }

  Future<void> _bootstrap(InAppWebViewController controller) async {
    if (!_showOnboarding && _bridgeMode == 'full') {
      await _attachBridge(controller);
    }
    if (!mounted || _disposed || !_isCurrentController(controller)) return;
    final url =
        _showOnboarding
            ? '$chatDemoAssetUrl${ChatDemoOnboarding.view}'
            : chatDemoAssetUrl;
    await controller.loadUrl(urlRequest: URLRequest(url: WebUri(url)));
  }

  Future<void> _attachBridge(InAppWebViewController controller) async {
    if (_bridgeMode != 'full' || _disposed) return;
    final feedbackHandler = ChatDemoFeedbackToolHandler(
      confirmSubmission: (draft) async {
        if (_disposed || !mounted) return null;
        return showAgentFeedbackConfirmSheet(context, draft);
      },
    );
    bool active() =>
        mounted &&
        !_disposed &&
        _isCurrentController(controller) &&
        ModalRoute.of(context)?.isCurrent == true;
    final bridge = ChatDemoBridge(
      controller: controller,
      origin: chatDemoAssetOrigin,
      onClose: _closePage,
      onOpenSettings: _openSettingsFromBridge,
      feedbackToolHandler: feedbackHandler,
      queries: YuiQueryRunner(
        registry: widget.queries,
        identityRevision: ChatDemoHostIdentity.readIdentityRevision,
        identityChanges: ChatDemoHostIdentity.identityChanges,
        isActive: active,
        confirm: (query, detail, token) => confirmYuiQuery(context, query, detail, cancellation: token),
      ),
      onOpenSchedule: () {
        if (!active()) return false;
        _bridge?.queries?.cancelCurrent();
        unawaited(openAcademicSchedule(context));
        return true;
      },
    );
    final attached = await bridge.attach();
    if (!mounted || _disposed) {
      bridge.dispose();
      return;
    }
    if (!attached) {
      bridge.dispose();
      setState(() => _bridgeMode = 'degraded');
      return;
    }
    _bridge?.dispose();
    _bridge = bridge;
  }

  Future<bool> _closePage() async {
    final navigator = Navigator.of(context);
    if (!navigator.canPop() || ModalRoute.of(context)?.isCurrent != true) return false;
    _bridge?.queries?.cancelCurrent();
    navigator.pop();
    return true;
  }

  bool _openSettingsFromBridge() {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) return false;
    _bridge?.queries?.cancelCurrent();
    unawaited(
      Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder:
              (_) => DeepSeekApiSettingsPage(
                queries: widget.queries,
                onClearHistory: _clearLoadedHistory,
                onExportHistory: _exportLoadedHistory,
                onReadUserIdentity: _readLoadedUserIdentity,
              ),
        ),
      ),
    );
    return true;
  }

  Future<ChatDemoUserIdentityProfile> _readLoadedUserIdentity() async {
    final controller = _controller;
    if (controller != null && !_pageLoading) {
      try {
        final result = await controller.callAsyncJavaScript(
          functionBody: '''
if (location.origin !== '$chatDemoAssetOrigin' ||
    location.pathname !== '$chatDemoAssetPath') {
  return null;
}
return window.__MYCHU_SETTINGS__?.getUserIdentity() ?? null;
''',
        );
        final value = result?.value;
        if (value is Map<Object?, Object?>) {
          return ChatDemoUserIdentityProfile.fromJson(value);
        }
      } on Object catch (diagnosticError, diagnosticStack) {
        AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      }
    }
    return ChatDemoUserIdentityProfile.fromHost(
      await ChatDemoHostIdentity.read(),
    );
  }

  Future<ChatDemoExportResult?> _exportLoadedHistory() async {
    if (_apiKey == null) {
      return ChatDemoStorageService.exportHistory();
    }
    final controller = _controller;
    if (controller == null || _pageLoading) {
      throw StateError('Chat page is not ready');
    }
    final result = await controller.callAsyncJavaScript(
      functionBody: '''
if (location.origin !== '$chatDemoAssetOrigin' ||
    location.pathname !== '$chatDemoAssetPath') {
  return { error: 'untrusted_origin' };
}
try {
  return await window.__MYCHU_SETTINGS__?.exportHistory();
} catch (error) {
  return { error: error instanceof Error ? error.message : String(error) };
}
''',
    );
    if (result?.error != null) {
      throw StateError('Could not export chat history: ${result?.error}');
    }
    return ChatDemoStorageService.parseExportPayload(result?.value);
  }

  Future<void> _clearLoadedHistory() async {
    if (_apiKey == null) {
      await ChatDemoStorageService.clearHistory();
      return;
    }
    final controller = _controller;
    if (controller == null || _pageLoading) {
      throw StateError('Chat page is not ready');
    }
    final result = await controller.callAsyncJavaScript(
      functionBody: '''
if (location.origin !== '$chatDemoAssetOrigin' ||
    location.pathname !== '$chatDemoAssetPath') return false;
return await window.__MYCHU_SETTINGS__?.clearHistory();
''',
    );
    if (result?.value != true) {
      throw StateError('Could not clear the active chat history');
    }
  }

  Future<NavigationActionPolicy> _handleNavigation(
    InAppWebViewController controller,
    NavigationAction action,
  ) async {
    final url = action.request.url;
    if (url == null) return NavigationActionPolicy.CANCEL;
    final value = url.toString();
    if (!mounted || _disposed || !_isCurrentController(controller)) {
      return NavigationActionPolicy.CANCEL;
    }
    if (_showOnboarding) {
      if (ChatDemoOnboarding.isCompletion(
        entry: chatDemoAssetUrl,
        target: value,
        isMainFrame: action.isForMainFrame,
      )) {
        unawaited(_finishOnboarding());
      }
      return value == '$chatDemoAssetUrl${ChatDemoOnboarding.view}'
          ? NavigationActionPolicy.ALLOW
          : NavigationActionPolicy.CANCEL;
    }
    if (value.startsWith('$chatDemoAssetOrigin$chatDemoAssetPath')) {
      return NavigationActionPolicy.ALLOW;
    }
    if (value.startsWith('http://') || value.startsWith('https://')) {
      await launchUrl(url, mode: LaunchMode.externalApplication);
    }
    return NavigationActionPolicy.CANCEL;
  }

  Widget _systemUi(Widget child) {
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: appSystemUiOverlayStyleForTheme(Theme.of(context)),
      child: child,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_loadingKey) {
      return _systemUi(
        Scaffold(
          backgroundColor: Theme.of(context).colorScheme.surface,
          body: const AdaptiveLoadingState(),
        ),
      );
    }
    if (!_showOnboarding && _apiKey == null) {
      return _systemUi(_MissingKeyView(onOpenSettings: _openSettings));
    }

    final showBack = ModalRoute.of(context)?.isFirst != true;
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    return _systemUi(
      Scaffold(
        resizeToAvoidBottomInset: false,
        body: SafeArea(
          top: true,
          bottom: false,
          child: Padding(
            padding: EdgeInsets.only(bottom: bottomInset),
            child: Stack(
              children: [
                InAppWebView(
                  key: ValueKey(_webViewGeneration),
                  initialSettings: _webViewSettings(),
                  initialUserScripts: UnmodifiableListView<UserScript>([
                    UserScript(
                      source: _hostConfigScript(showBack: showBack),
                      injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
                      forMainFrameOnly: true,
                      allowedOriginRules: {chatDemoAssetOrigin},
                    ),
                  ]),
                  shouldOverrideUrlLoading: _handleNavigation,
                  onPermissionRequest: (controller, request) async {
                    final source = request.origin.toString().replaceFirst(
                      RegExp(r'/$'),
                      '',
                    );
                    if (_showOnboarding ||
                        source != chatDemoAssetOrigin ||
                        !request.resources.contains(
                          PermissionResourceType.MICROPHONE,
                        )) {
                      return PermissionResponse(
                        action: PermissionResponseAction.DENY,
                      );
                    }
                    final result =
                        await hostPermissionService
                            .requestMicrophonePermission();
                    return PermissionResponse(
                      resources: [PermissionResourceType.MICROPHONE],
                      action:
                          result.granted
                              ? PermissionResponseAction.GRANT
                              : PermissionResponseAction.DENY,
                    );
                  },
                  onWebViewCreated: (controller) {
                    _controller = controller;
                    unawaited(_bootstrap(controller));
                  },
                  onLoadStart: (controller, url) {
                    if (mounted &&
                        !_disposed &&
                        _isCurrentController(controller)) {
                      _bridge?.queries?.cancelCurrent();
                      setState(() => _pageLoading = true);
                    }
                  },
                  onLoadStop: (controller, url) {
                    if (mounted &&
                        !_disposed &&
                        _isCurrentController(controller)) {
                      setState(() => _pageLoading = false);
                      if (_showOnboarding) return;
                      _pushKeyboardInset(force: true);
                      _pushHostIdentity();
                      _pushConversationTitles();
                    }
                  },
                  onReceivedError: (controller, request, error) {
                    if (request.isForMainFrame == true &&
                        mounted &&
                        !_disposed &&
                        _isCurrentController(controller)) {
                      _bridge?.queries?.cancelCurrent();
                      setState(() {
                        _pageLoading = false;
                        _loadError = '页面加载失败，请重试';
                      });
                    }
                  },
                  onReceivedHttpError: (controller, request, response) {
                    if (request.isForMainFrame == true &&
                        mounted &&
                        !_disposed &&
                        _isCurrentController(controller)) {
                      _bridge?.queries?.cancelCurrent();
                      setState(() {
                        _pageLoading = false;
                        _loadError = '页面加载失败，请重试';
                      });
                    }
                  },
                  onRenderProcessGone: (controller, detail) {
                    if (!_isCurrentController(controller)) return;
                    _bridge?.dispose();
                    _bridge = null;
                    _controller = null;
                    _lastPushedKeyboardInset = null;
                    _lastPushedKeyboardAnimating = null;
                    if (mounted) {
                      setState(() {
                        _pageLoading = false;
                        _loadError = '页面意外中断，请重新加载';
                      });
                    }
                  },
                ),
                if (_pageLoading)
                  const Positioned.fill(
                    child: ColoredBox(
                      color: Colors.transparent,
                      child: AdaptiveLoadingState(),
                    ),
                  ),
                if (_loadError != null)
                  Positioned.fill(
                    child: ColoredBox(
                      color: Theme.of(context).colorScheme.surface,
                      child: AdaptiveErrorState(
                        title: '无法打开 $askYuiName',
                        message: _loadError,
                        onRetry: () {
                          _bridge?.dispose();
                          _bridge = null;
                          _controller = null;
                          _lastPushedKeyboardInset = null;
                          _lastPushedKeyboardAnimating = null;
                          setState(() {
                            _loadError = null;
                            _pageLoading = true;
                            _webViewGeneration++;
                          });
                        },
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _MissingKeyView extends StatelessWidget {
  const _MissingKeyView({required this.onOpenSettings});

  final Future<void> Function() onOpenSettings;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text(askYuiName)),
      body: AdaptiveStatusState(
        icon: Icons.auto_awesome_outlined,
        message: '填写 DeepSeek API Key 后即可开始对话',
        action: FilledButton(
          onPressed: onOpenSettings,
          child: const Text('去设置'),
        ),
      ),
    );
  }
}
