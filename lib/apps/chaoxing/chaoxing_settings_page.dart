import 'dart:async';

import 'package:flutter/material.dart';

import '../../capabilities/chaoxing_web_view.dart';
import '../../capabilities/file_size_format.dart';
import '../../services/chaoxing/chaoxing_cache.dart';
import '../../services/chaoxing/chaoxing_models.dart';
import '../../services/chaoxing/chaoxing_session.dart';
import '../../services/logging/logger.dart';
import '../../widgets/adaptive_confirmation_dialog.dart';
import '../../widgets/adaptive_settings.dart';
import 'chaoxing_account.dart';

class ChaoxingSettingsPage extends StatefulWidget {
  const ChaoxingSettingsPage({super.key, this.session, this.account});

  final ChaoxingSession? session;
  final ChaoxingAccountProvider? account;

  @override
  State<ChaoxingSettingsPage> createState() => _ChaoxingSettingsPageState();
}

class _ChaoxingSettingsPageState extends State<ChaoxingSettingsPage> {
  late final ChaoxingSession _session =
      widget.session ?? ChaoxingSession.instance;
  late final ChaoxingAccountProvider _account =
      widget.account ?? ChaoxingAccountProvider(session: _session);
  late ChaoxingSessionState _state = _session.state.value;
  ChaoxingCacheStats _stats = ChaoxingCacheStats.empty;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _session.state.addListener(_onStateChanged);
    unawaited(_load());
  }

  @override
  void dispose() {
    _session.state.removeListener(_onStateChanged);
    super.dispose();
  }

  void _onStateChanged() {
    if (mounted) setState(() => _state = _session.state.value);
  }

  Future<void> _load() async {
    await _session.initialize();
    final stats = await _session.cacheStats();
    if (!mounted) return;
    setState(() {
      _state = _session.state.value;
      _stats = stats;
    });
  }

  Future<void> _relogin() async {
    if (_busy) return;
    final loggedIn = await ChaoxingWebViewCapability.login(
      context,
      session: _session,
    );
    if (loggedIn && mounted) {
      await _load();
    }
  }

  Future<void> _clearCache() async {
    if (_busy) return;
    setState(() => _busy = true);
    var cleared = false;
    var stats = _stats;
    try {
      try {
        await _session.clearCache();
        cleared = true;
      } on Object {
        // 缓存层已记录具体异常，设置页仍需恢复操作并反馈失败。
      }
      stats = await _session.cacheStats();
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '学习通缓存状态刷新失败');
    }
    if (!mounted) return;
    setState(() {
      _stats = stats;
      _busy = false;
    });
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(content: Text(cleared ? '缓存已清理' : '缓存清理失败，请稍后重试。')),
      );
  }

  Future<void> _signOut() async {
    if (_busy) return;
    final confirmed = await showAdaptiveConfirmationDialog(
      context,
      title: '退出学习通',
      message: ChaoxingAccountProvider.logoutConfirmationMessage,
      confirmLabel: '退出登录',
      destructive: true,
      barrierDismissible: false,
    );
    if (confirmed != true) return;
    await _account.logout();
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final accountLabel =
        _state.displayName ??
        (_state.uid == null ? '未登录' : 'UID ${_state.uid}');
    return Scaffold(
      appBar: AppBar(title: const Text('学习通设置')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: [
          AdaptiveSettingsSection(
            title: '账号',
            children: [
              AdaptiveSettingsRow(
                icon: Icons.person_outline,
                title: '当前账号',
                trailingValue: accountLabel,
                showChevron: false,
              ),
              AdaptiveSettingsRow(
                icon: Icons.refresh_outlined,
                title: '重新登录',
                onTap: _busy ? null : _relogin,
              ),
            ],
          ),
          const SizedBox(height: 18),
          AdaptiveSettingsSection(
            title: '存储',
            children: [
              AdaptiveSettingsRow(
                icon: Icons.storage_outlined,
                title: '本地缓存',
                trailingValue: formatFileSize(_stats.bytes),
                showChevron: false,
              ),
              AdaptiveSettingsRow(
                icon: Icons.cleaning_services_outlined,
                title: '清理缓存',
                onTap: _busy ? null : _clearCache,
              ),
            ],
          ),
          const SizedBox(height: 18),
          AdaptiveSettingsSection(
            children: [
              AdaptiveSettingsRow(
                icon: Icons.logout,
                title: '退出登录',
                onTap: _busy ? null : _signOut,
                showChevron: false,
              ),
            ],
          ),
        ],
      ),
    );
  }
}
