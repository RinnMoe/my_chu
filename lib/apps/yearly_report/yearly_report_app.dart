import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:path_provider/path_provider.dart';

import '../../capabilities/bundled_web_app.dart';
import '../../capabilities/web_view_controller_identity.dart';
import '../../services/academic_affairs_backend.dart';
import '../../services/auth_service.dart';
import '../../services/file_save_service.dart';
import '../../services/host_auth_state.dart';
import '../../services/ip_status_service.dart';
import '../../services/logging/logger.dart';
import '../../services/privacy_agreement_service.dart';
import '../../theme/system_ui_style.dart';
import '../../widgets/adaptive_feedback.dart';
import '../app.dart';
import 'wrapped_stats_service.dart';
import 'yearly_bridge.dart';
import 'yearly_report_cache.dart';
import 'yearly_report_payload.dart';

const _app = BundledWebApp.wrapped;

typedef YearlyBridgeFactory =
    YearlyBridge Function(
      String owner,
      bool Function() active,
      void Function(YearlyCollectProgress) onProgress,
    );

typedef YearlyCardSaver =
    Future<String?> Function(String fileName, List<int> bytes);
typedef YearlyCardSharer =
    Future<bool> Function(String fileName, List<int> bytes);

final yearlyReportApp = AppDefinition(
  metadata: AppMetadata(
    id: _app.featureId,
    name: '2026长大年鉴',
    description: '回顾你的 2026 长大校园年度记录',
    iconCodePoint: Icons.auto_stories_outlined.codePoint,
    category: AppCategory.workshop,
    developmentFlag: DevelopmentFlag.none,
  ),
  builder: (_) => const YearlyReportPage(),
);

class YearlyReportPage extends StatefulWidget {
  const YearlyReportPage({
    super.key,
    this.bridgeFactory,
    this.cache,
    this.statsService,
    this.saveCard,
    this.shareCard,
    this.isWebMessageSupported,
    this.backendResolver,
    this.networkStatusFetcher,
    this.targetYearProvider,
    this.debugModeOverride,
  });

  final YearlyBridgeFactory? bridgeFactory;
  final YearlyReportCache? cache;
  final WrappedStatsService? statsService;
  final YearlyCardSaver? saveCard;
  final YearlyCardSharer? shareCard;
  final Future<bool> Function()? isWebMessageSupported;
  final Future<AcademicAffairsBackend?> Function()? backendResolver;
  final Future<CampusNetworkStatus?> Function()? networkStatusFetcher;
  final int Function()? targetYearProvider;
  final bool? debugModeOverride;

  @override
  State<YearlyReportPage> createState() => _YearlyReportPageState();
}

class _YearlyReportPageState extends State<YearlyReportPage> {
  InAppWebViewController? _controller;
  WebMessageListener? _listener;
  bool _checkingBridge = true;
  bool _bridgeSupported = false;
  String? _identityGateMessage;
  bool _pageLoading = true;
  bool _failed = false;
  bool _disposed = false;
  bool _collecting = false;
  bool _submittingPk = false;
  bool _campusNetworkPrompted = false;
  int _collectToken = 0;
  int _pkSubmitToken = 0;
  String? _loadError;
  int _webViewGeneration = 0;
  Map<String, Object?>? _lastSnapshot;

  late final YearlyReportCache _cache = widget.cache ?? YearlyReportCache();
  late final WrappedStatsService _statsService =
      widget.statsService ?? WrappedStatsService();
  late final HostAuthSnapshot _owner = HostAuthState.snapshot.value;
  late final int _identityRevision = AuthService.identityRevision;
  late final int _privacyRevision =
      PrivacyAgreementService.authorizationRevision.value;

  bool get _isDebug => widget.debugModeOverride ?? kDebugMode;
  int get _targetYear => (widget.targetYearProvider ?? () => 2026)();

  bool get _valid {
    final now = HostAuthState.snapshot.value;
    return mounted &&
        !_disposed &&
        !_failed &&
        _owner.accountKey != null &&
        !now.blocksRequests &&
        _owner.accountKey == now.accountKey &&
        _owner.contentRevision == now.contentRevision &&
        _identityRevision == AuthService.identityRevision &&
        _privacyRevision == PrivacyAgreementService.authorizationRevision.value;
  }

  bool _isCurrentController(InAppWebViewController web) =>
      isSameWebViewController(_controller, web);

  @override
  void initState() {
    super.initState();
    HostAuthState.snapshot.addListener(_checkAuth);
    AuthService.identityRevisionNotifier.addListener(_checkAuth);
    PrivacyAgreementService.authorizationRevision.addListener(_checkAuth);
    if (!_valid) {
      _failed = true;
      _checkingBridge = false;
    } else {
      unawaited(_checkBridgeSupport());
    }
  }

  Future<AcademicAffairsBackend?> _resolveStudentBackend() async {
    try {
      if (widget.backendResolver != null) {
        return await widget.backendResolver!();
      }
      return await AcademicAffairsBackendResolver.resolveCurrent();
    } on AcademicAffairsIdentityException {
      return null;
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      return null;
    }
  }

  Future<void> _checkBridgeSupport() async {
    Future<bool> checkWebMessage() async {
      if (widget.isWebMessageSupported != null) {
        return await widget.isWebMessageSupported!();
      }
      if (!Platform.isAndroid) return false;
      try {
        return await WebViewFeature.isFeatureSupported(
          WebViewFeature.WEB_MESSAGE_LISTENER,
        );
      } on Object catch (error, stackTrace) {
        AppLogger.error(error, stackTrace: stackTrace);
        return false;
      }
    }

    final checks = await Future.wait<Object?>([
      _resolveStudentBackend(),
      checkWebMessage(),
    ]);
    final backend = checks[0] as AcademicAffairsBackend?;
    final supported = checks[1] as bool;
    if (!mounted || _disposed) return;

    String? gateMessage;
    if (backend == AcademicAffairsBackend.graduate) {
      gateMessage = '本功能目前只对本科生开放，敬请期待';
    } else if (backend == null) {
      gateMessage = '暂时无法识别学生身份，请重新登录后重试。';
    }

    setState(() {
      _identityGateMessage = gateMessage;
      _bridgeSupported = supported;
      _checkingBridge = false;
    });
    if (gateMessage == null && supported) {
      unawaited(_checkCampusNetwork());
    }
  }

  Future<void> _checkCampusNetwork() async {
    if (_campusNetworkPrompted || !_valid) return;
    CampusNetworkStatus? status;
    try {
      final accepted = await PrivacyAgreementService.isAccepted();
      if (!accepted || !mounted || _disposed || !_valid) return;
      status =
          widget.networkStatusFetcher != null
              ? await widget.networkStatusFetcher!()
              : await IpStatusService().fetchStatus(force: true);
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      return;
    }
    if (!mounted || _disposed || !_valid || _campusNetworkPrompted) return;
    if (status != null && !status.inWhiteList) {
      _campusNetworkPrompted = true;
      await showAdaptiveMessageDialog(
        context,
        title: '提示',
        message: '当前未连接校园网，部分数据可能加载较慢或失败。建议连接校园网使用本功能。',
        confirmLabel: '知道了',
      );
    }
  }

  void _checkAuth() {
    if (!_valid && mounted && !_failed) {
      _invalidate();
    }
  }

  void _invalidate() {
    _listener?.dispose();
    _listener = null;
    _controller = null;
    _lastSnapshot = null;
    _collecting = false;
    _submittingPk = false;
    _collectToken++;
    _pkSubmitToken++;
    if (!mounted) return;
    setState(() {
      _failed = true;
      _pageLoading = false;
    });
  }

  void _resetAndReload() {
    _listener?.dispose();
    _listener = null;
    _controller = null;
    _collecting = false;
    _submittingPk = false;
    _collectToken++;
    _pkSubmitToken++;
    if (!mounted || !_valid) return;
    setState(() {
      _loadError = null;
      _pageLoading = true;
      _webViewGeneration++;
    });
  }

  @override
  void dispose() {
    _disposed = true;
    HostAuthState.snapshot.removeListener(_checkAuth);
    AuthService.identityRevisionNotifier.removeListener(_checkAuth);
    PrivacyAgreementService.authorizationRevision.removeListener(_checkAuth);
    _listener?.dispose();
    _listener = null;
    _controller = null;
    if (widget.statsService == null) {
      _statsService.close();
    }
    super.dispose();
  }

  Future<void> _attach(InAppWebViewController web) async {
    _controller = web;
    try {
      final binding = await _app.attach(web, (message, source, main, reply) {
        unawaited(_handleMessage(web, message, reply));
      });
      if (!_valid || !_isCurrentController(web)) {
        binding.dispose();
        return;
      }
      _listener?.dispose();
      _listener = binding;
      await web.loadUrl(urlRequest: URLRequest(url: WebUri(_app.url)));
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      if (mounted && _isCurrentController(web)) {
        setState(() {
          _pageLoading = false;
          _loadError = '页面加载失败，请重试';
        });
      }
    }
  }

  Future<void> _post(dynamic reply, Map<String, Object?> payload) async {
    try {
      await reply.postMessage(WebMessage(data: jsonEncode(payload)));
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
    }
  }

  Future<void> _handleMessage(
    InAppWebViewController web,
    WebMessage? message,
    dynamic reply,
  ) async {
    if (!_valid || !_isCurrentController(web)) return;
    final request = YearlyBridgeRequest.parse(message?.data);
    if (request == null) {
      await _post(reply, {'id': null, 'error': 'invalid_request'});
      return;
    }

    try {
      final accepted = await PrivacyAgreementService.isAccepted();
      if (!accepted || !_valid || !_isCurrentController(web)) {
        await _post(reply, {'id': request.id, 'error': 'unauthorized'});
        return;
      }
      final currentUrl = (await web.getUrl())?.toString() ?? '';
      if (!_app.allows(currentUrl) || !_valid || !_isCurrentController(web)) {
        await _post(reply, {'id': request.id, 'error': 'invalid_origin'});
        return;
      }
    } on Object {
      if (_valid && _isCurrentController(web)) {
        await _post(reply, {'id': request.id, 'error': 'unavailable'});
      }
      return;
    }

    switch (request.method) {
      case 'yearly.init':
        await _handleInit(web, request, reply);
      case 'yearly.collect':
        await _handleCollect(web, request, reply);
      case 'yearly.pk.submit':
        await _handlePkSubmit(web, request, reply);
      case 'yearly.card.save':
        await _handleCardSave(request, reply);
      case 'yearly.card.share':
        await _handleCardShare(request, reply);
      case 'yearly.close':
        await _handleClose(request, reply);
      case 'yearly.debug.export':
        await _handleDebugExport(request, reply);
    }
  }

  Future<void> _handleInit(
    InAppWebViewController web,
    YearlyBridgeRequest request,
    dynamic reply,
  ) async {
    if (mounted && _pageLoading) {
      setState(() => _pageLoading = false);
    }
    final year = _targetYear;
    final accountKey = _owner.accountKey!;
    final results = await Future.wait<Object?>([
      _cache.read(accountKey, year),
      _cache.readPkState(accountKey, year),
    ]);
    final cached = results[0] as YearlyCachedReport?;
    final pkState = results[1] as YearlyPkState?;
    if (!_valid || !_isCurrentController(web)) return;
    if (cached != null) {
      _lastSnapshot = cached.snapshot;
    }
    final joined = pkState?.joined == true;
    await _post(reply, {
      'id': request.id,
      'result': {
        'year': year,
        'debug': _isDebug,
        'cached': cached?.report,
        'cachedAt': cached?.generatedAt,
        'pk': {
          'status': 'not_started',
          'joined': joined,
        },
      },
    });
    unawaited(_pushCampaignStatus(web, year, reply, joined: joined));
  }

  Future<void> _pushCampaignStatus(
    InAppWebViewController web,
    int year,
    dynamic reply, {
    required bool joined,
  }) async {
    try {
      final campaign = await _statsService.fetchCampaignStatus(year);
      if (!_valid || !_isCurrentController(web)) return;
      await _post(reply, {
        'event': 'yearly.pk.status',
        ...campaign.toJson(),
        'joined': joined,
      });
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
    }
  }

  Future<void> _handlePkSubmit(
    InAppWebViewController web,
    YearlyBridgeRequest request,
    dynamic reply,
  ) async {
    if (_submittingPk) {
      await _post(reply, {'id': request.id, 'error': 'busy'});
      return;
    }
    final snapshot = _lastSnapshot;
    if (snapshot == null) {
      await _post(reply, {'id': request.id, 'error': 'no_snapshot'});
      return;
    }
    _submittingPk = true;
    final submitToken = ++_pkSubmitToken;
    final year = _targetYear;
    final accountKey = _owner.accountKey!;
    try {
      final pkState = await _cache.ensurePkActor(accountKey, year);
      if (!_valid || !_isCurrentController(web)) return;
      final result = await _statsService.submitSnapshot(
        year: year,
        actorId: pkState.actorId,
        snapshot: snapshot,
      );
      if (!_valid || !_isCurrentController(web)) return;
      if (result.ok) {
        try {
          await _cache.writePkState(
            accountKey,
            year,
            YearlyPkState(
              actorId: pkState.actorId,
              joined: true,
              submittedAt: DateTime.now().toUtc().toIso8601String(),
            ),
          );
        } on Object catch (error, stackTrace) {
          AppLogger.error(error, stackTrace: stackTrace);
        }
      }
      if (!_valid || !_isCurrentController(web)) return;
      await _post(reply, {
        'id': request.id,
        'result': {
          ...result.toJson(),
          'joined': result.ok || pkState.joined,
        },
      });
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      if (_valid && _isCurrentController(web)) {
        await _post(reply, {'id': request.id, 'error': 'submit_failed'});
      }
    } finally {
      if (_pkSubmitToken == submitToken) {
        _submittingPk = false;
      }
    }
  }

  Future<void> _handleCollect(
    InAppWebViewController web,
    YearlyBridgeRequest request,
    dynamic reply,
  ) async {
    if (_collecting) {
      await _post(reply, {'id': request.id, 'error': 'busy'});
      return;
    }
    _collecting = true;
    final collectToken = ++_collectToken;
    final year = _targetYear;
    final accountKey = _owner.accountKey!;
    bool active() => _valid && _isCurrentController(web);

    void onProgress(YearlyCollectProgress event) {
      if (!active()) return;
      unawaited(_post(reply, {'event': 'yearly.progress', ...event.toJson()}));
    }

    try {
      final bridge =
          widget.bridgeFactory != null
              ? widget.bridgeFactory!(accountKey, active, onProgress)
              : YearlyBridge(
                accountKey,
                active,
                onProgress: onProgress,
                cache: _cache,
              );
      final snapshot = await bridge.collect(year);
      if (!active()) return;
      final report = YearlyReportPayload.fromSnapshot(snapshot);
      final generatedAt =
          snapshot['generatedAt'] as String? ??
          DateTime.now().toUtc().toIso8601String();
      if (!active()) return;
      _lastSnapshot = snapshot;
      final rows = report['rows'];
      if (rows is List && rows.isNotEmpty) {
        try {
          await _cache.write(
            accountKey,
            year,
            snapshot: snapshot,
            report: report,
            generatedAt: generatedAt,
          );
        } on Object catch (error, stackTrace) {
          AppLogger.error(error, stackTrace: stackTrace);
        }
        unawaited(_resyncPkSubmissionIfJoined(accountKey, year, snapshot));
      }
      if (!active()) return;
      await _post(reply, {'id': request.id, 'result': report});
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      if (active()) {
        await _post(reply, {'id': request.id, 'error': 'collect_failed'});
      }
    } finally {
      if (_collectToken == collectToken) {
        _collecting = false;
      }
    }
  }

  Future<void> _resyncPkSubmissionIfJoined(
    String accountKey,
    int year,
    Map<String, Object?> snapshot,
  ) async {
    if (_submittingPk || !_valid) return;
    _submittingPk = true;
    final submitToken = ++_pkSubmitToken;
    try {
      final pkState = await _cache.readPkState(accountKey, year);
      if (pkState == null || !pkState.joined || !_valid) return;
      final result = await _statsService.submitSnapshot(
        year: year,
        actorId: pkState.actorId,
        snapshot: snapshot,
      );
      if (!result.ok || !_valid) return;
      await _cache.writePkState(
        accountKey,
        year,
        YearlyPkState(
          actorId: pkState.actorId,
          joined: true,
          submittedAt: DateTime.now().toUtc().toIso8601String(),
        ),
      );
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
    } finally {
      if (_pkSubmitToken == submitToken) {
        _submittingPk = false;
      }
    }
  }

  Future<void> _handleCardSave(
    YearlyBridgeRequest request,
    dynamic reply,
  ) async {
    final encoded = request.pngBase64;
    final bytes = encoded == null ? null : decodeWrappedPngBase64(encoded);
    if (bytes == null) {
      await _post(reply, {'id': request.id, 'error': 'invalid_image'});
      return;
    }
    final fileName = 'MyCHU-Wrapped-$_targetYear.png';
    final saver =
        widget.saveCard ??
        (name, data) =>
            FileSaveService.saveToDownloads(fileName: name, bytes: data);
    String? saved;
    try {
      saved = await saver(fileName, bytes);
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      saved = null;
    }
    if (!_valid) return;
    if (saved == null || saved.isEmpty) {
      await _post(reply, {'id': request.id, 'error': 'save_failed'});
    } else {
      await _post(reply, {
        'id': request.id,
        'result': {'saved': true},
      });
    }
  }

  Future<void> _handleCardShare(
    YearlyBridgeRequest request,
    dynamic reply,
  ) async {
    final encoded = request.pngBase64;
    final bytes = encoded == null ? null : decodeWrappedPngBase64(encoded);
    if (bytes == null) {
      await _post(reply, {'id': request.id, 'error': 'invalid_image'});
      return;
    }
    final fileName = 'MyCHU-Wrapped-$_targetYear.png';
    bool shared;
    if (widget.shareCard != null) {
      shared = await widget.shareCard!(fileName, bytes);
    } else {
      try {
        final supportDir = await getApplicationSupportDirectory();
        final dir = Directory(
          '${supportDir.path}${Platform.pathSeparator}yearly_report_share',
        );
        if (!await dir.exists()) await dir.create(recursive: true);
        final file = File('${dir.path}${Platform.pathSeparator}$fileName');
        await file.writeAsBytes(bytes, flush: true);
        if (!_valid) return;
        shared = await FileSaveService.shareFile(
          path: file.path,
          fileName: fileName,
        );
      } on Object catch (error, stackTrace) {
        AppLogger.error(error, stackTrace: stackTrace);
        shared = false;
      }
    }
    if (!_valid) return;
    if (!shared) {
      await _post(reply, {'id': request.id, 'error': 'share_failed'});
    } else {
      await _post(reply, {
        'id': request.id,
        'result': {'shared': true},
      });
    }
  }

  Future<void> _handleClose(YearlyBridgeRequest request, dynamic reply) async {
    await _post(reply, {'id': request.id, 'result': true});
    if (!mounted) return;
    final navigator = Navigator.of(context);
    if (navigator.canPop()) navigator.pop();
  }

  Future<void> _handleDebugExport(
    YearlyBridgeRequest request,
    dynamic reply,
  ) async {
    if (!_isDebug) {
      await _post(reply, {'id': request.id, 'error': 'unsupported'});
      return;
    }
    final snapshot = _lastSnapshot;
    if (snapshot == null) {
      await _post(reply, {'id': request.id, 'error': 'no_snapshot'});
      return;
    }
    try {
      final dir = await getTemporaryDirectory();
      if (!_valid) return;
      final file = File(
        '${dir.path}${Platform.pathSeparator}yearly-preview.json',
      );
      await file.writeAsString(jsonEncode(snapshot), flush: true);
      if (!_valid) return;
      await _post(reply, {
        'id': request.id,
        'result': {'exported': true, 'fileName': 'yearly-preview.json'},
      });
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      if (_valid) {
        await _post(reply, {'id': request.id, 'error': 'export_failed'});
      }
    }
  }

  Widget _systemUi(Widget child) => AnnotatedRegion<SystemUiOverlayStyle>(
    value: appSystemUiOverlayStyleForTheme(Theme.of(context)),
    child: child,
  );

  @override
  Widget build(BuildContext context) {
    if (_failed) {
      return _systemUi(
        Scaffold(
          appBar: AppBar(title: const Text('2026长大年鉴')),
          body: const AdaptiveStatusState(
            icon: Icons.lock_outline,
            message: '请确认登录和协议授权状态后重新打开。',
          ),
        ),
      );
    }

    if (_checkingBridge) {
      return _systemUi(
        Scaffold(
          backgroundColor: Theme.of(context).colorScheme.surface,
          body: const AdaptiveLoadingState(),
        ),
      );
    }

    if (_identityGateMessage != null) {
      return _systemUi(
        Scaffold(
          appBar: AppBar(title: const Text('2026长大年鉴')),
          body: AdaptiveStatusState(
            icon: Icons.school_outlined,
            message: _identityGateMessage!,
          ),
        ),
      );
    }

    if (!_bridgeSupported) {
      return _systemUi(
        Scaffold(
          appBar: AppBar(title: const Text('2026长大年鉴')),
          body: const AdaptiveStatusState(
            icon: Icons.system_update_outlined,
            message: '请更新 Android 系统 WebView 后重试。',
          ),
        ),
      );
    }

    return _systemUi(
      Scaffold(
        resizeToAvoidBottomInset: true,
        body: SafeArea(
          child: Stack(
            children: [
              InAppWebView(
                key: ValueKey(_webViewGeneration),
                initialSettings: _app.settings(),
                onWebViewCreated: (web) => unawaited(_attach(web)),
                shouldOverrideUrlLoading:
                    (web, action) async =>
                        _valid &&
                                _isCurrentController(web) &&
                                _app.allows(action.request.url.toString())
                            ? NavigationActionPolicy.ALLOW
                            : NavigationActionPolicy.CANCEL,
                onLoadStart: (web, url) {
                  if (_valid && _isCurrentController(web)) {
                    setState(() => _pageLoading = true);
                  }
                },
                onLoadStop: (web, url) {
                  if (_valid &&
                      _isCurrentController(web) &&
                      _app.allows(url.toString())) {
                    setState(() => _pageLoading = false);
                  }
                },
                onReceivedError: (web, request, error) {
                  if (request.isForMainFrame == true &&
                      _valid &&
                      _isCurrentController(web)) {
                    setState(() {
                      _pageLoading = false;
                      _loadError = '页面加载失败，请重试';
                    });
                  }
                },
                onReceivedHttpError: (web, request, response) {
                  if (request.isForMainFrame == true &&
                      _valid &&
                      _isCurrentController(web)) {
                    setState(() {
                      _pageLoading = false;
                      _loadError = '页面加载失败，请重试';
                    });
                  }
                },
                onRenderProcessGone: (web, detail) {
                  if (!_isCurrentController(web)) return;
                  _listener?.dispose();
                  _listener = null;
                  _controller = null;
                  _collecting = false;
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
                      title: '无法打开2026长大年鉴',
                      message: _loadError,
                      onRetry: _resetAndReload,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
