import 'dart:async';
import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../../capabilities/manual_login_web_view_page.dart';
import '../../capabilities/second_classroom_account_capability.dart';
import '../../services/logging/logger.dart';
import '../../services/privacy_agreement_service.dart';
import '../../services/service_endpoints.dart';
import '../../widgets/adaptive_feedback.dart';

/// 第二课堂官网 WebView 入口。
///
/// - 已登录原生第二课堂账号时，由宿主 [SecondClassroomAccountCapability]
///   生成仅限 `https://win.9xueqi.com` 主 frame 的 `AT_DOCUMENT_START`
///   `localStorage` 会话播种脚本（补齐 `Token`、`resv`、`userId`、`identity`
///   等官网守卫键），业务页面本身不接触 token、密码或原始响应体。
/// - 未登录、隐私协议未同意或脚本生成失败时，自动降级为纯手动官网登录
///   （仅预置学校信息，避免先停在选校页）。
class SecondClassroomWebPage extends StatefulWidget {
  const SecondClassroomWebPage({
    super.key,
    this.title = '第二课堂（官网）',
    this.url,
    this.accountCapability,
  });

  final String title;
  final String? url;
  final SecondClassroomAccountCapability? accountCapability;

  /// 未注入登录态时预置长安大学学校信息（键名 `schoologo` 与官网实测一致），
  /// 避免首次打开先渲染“请选择学校”页面。
  static final UserScript _presetSchoolScript = UserScript(
    source: r'''
(() => {
  if (location.origin !== 'https://win.9xueqi.com') return;
  try {
    localStorage.setItem('schoolId', '10710');
    localStorage.setItem('schoolName', '长安大学');
    localStorage.setItem('schoolShortName', '长安大学');
    localStorage.setItem(
      'schoologo',
      'https://gytx-2ketang.oss-cn-hangzhou.aliyuncs.com/logo/changandx_logo.jpg'
    );
    localStorage.setItem('fromSchool', '{}');
  } catch (_) {}
})();
''',
    injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
    forMainFrameOnly: true,
    allowedOriginRules: const {SecondClassroomAccountCapability.siteOrigin},
  );

  @override
  State<SecondClassroomWebPage> createState() => _SecondClassroomWebPageState();
}

class _SecondClassroomWebPageState extends State<SecondClassroomWebPage> {
  late final SecondClassroomAccountCapability _capability =
      widget.accountCapability ?? SecondClassroomAccountCapability.current;
  UserScript? _sessionSeedScript;
  bool _preparing = true;
  int _prepareGeneration = 0;
  int _webViewGeneration = 0;
  Future<void> _cleanupTail = Future<void>.value();

  @override
  void initState() {
    super.initState();
    _capability.changes.addListener(_onSessionChanged);
    PrivacyAgreementService.revision.addListener(_onPrivacyChanged);
    PrivacyAgreementService.authorizationRevision.addListener(
      _onPrivacyAuthorizationChanged,
    );
    _schedulePrepare();
  }

  @override
  void dispose() {
    _prepareGeneration++;
    _capability.changes.removeListener(_onSessionChanged);
    PrivacyAgreementService.revision.removeListener(_onPrivacyChanged);
    PrivacyAgreementService.authorizationRevision.removeListener(
      _onPrivacyAuthorizationChanged,
    );
    super.dispose();
  }

  void _onSessionChanged() {
    _handleInvalidationSignal();
  }

  void _onPrivacyChanged() {
    _handleInvalidationSignal();
  }

  void _onPrivacyAuthorizationChanged() {
    _handleInvalidationSignal();
  }

  void _handleInvalidationSignal() {
    if (!mounted) return;
    // 先同步卸载旧认证 WebView，再等待清理与新脚本生成。任何异步延迟都
    // 不能延长旧页面持有 token 或 JS 内存认证信息的时间。
    _invalidateMountedSeed();
    _schedulePrepare();
  }

  void _invalidateMountedSeed() {
    if (_sessionSeedScript == null) return;
    _prepareGeneration++;
    _sessionSeedScript = null;
    _preparing = true;
    _webViewGeneration++;
    _enqueueSiteCleanup();
    setState(() {});
  }

  void _enqueueSiteCleanup() {
    final previous = _cleanupTail;
    final next = previous.then((_) async {
      try {
        await _capability.clearSiteSession();
      } on Object catch (error) {
        AppLogger.warn('第二课堂网页会话清理失败 (${error.runtimeType})');
      }
    });
    _cleanupTail = next;
  }

  void _schedulePrepare() {
    final generation = ++_prepareGeneration;
    unawaited(_prepareSession(generation));
  }

  Future<void> _prepareSession(int generation) async {
    // 所有旧会话清理必须完成后才能开始构建/挂载新会话，防止迟到的清理
    // 任务擦除刚刚播种的新 token。
    await _cleanupTail;
    if (!mounted || generation != _prepareGeneration) return;
    final script = await _capability.buildWebSessionSeedScript();
    if (!mounted || generation != _prepareGeneration) return;
    if (script == null) {
      final seedChanged = _sessionSeedScript != null;
      setState(() {
        _sessionSeedScript = null;
        _preparing = false;
        if (seedChanged) _webViewGeneration++;
      });
      return;
    }
    final seedChanged = _sessionSeedScript?.source != script.source;
    setState(() {
      _sessionSeedScript = script;
      _preparing = false;
      if (seedChanged) _webViewGeneration++;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_preparing) {
      return Scaffold(
        appBar: AppBar(title: Text(widget.title)),
        body: const AdaptiveLoadingState(),
      );
    }
    final targetUrl =
        widget.url ??
        CampusServiceEndpoints.manualServiceDefinitions
            .firstWhere((service) => service.id == 'second.classroom')
            .entryUrl;
    final seed = _sessionSeedScript;
    return ManualLoginWebViewPage(
      key: ValueKey(_webViewGeneration),
      title: widget.title,
      url: targetUrl,
      showBottomBar: false,
      initialUserScripts: UnmodifiableListView([
        seed ?? SecondClassroomWebPage._presetSchoolScript,
      ]),
    );
  }
}
