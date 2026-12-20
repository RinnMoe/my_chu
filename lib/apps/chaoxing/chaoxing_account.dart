import 'package:flutter/material.dart';

import '../../capabilities/accounts/account_provider.dart';
import '../../capabilities/chaoxing_web_view.dart';
import '../../services/chaoxing/chaoxing_models.dart';
import '../../services/chaoxing/chaoxing_session.dart';
import '../../services/logging/logger.dart';
import 'chaoxing_settings_page.dart';

/// 学习通账号提供方，通过 `AppDefinition.account` 向宿主账号层注册。
class ChaoxingAccountProvider implements AccountProvider {
  ChaoxingAccountProvider({
    ChaoxingSession? session,
    Future<bool> Function(BuildContext context, ChaoxingSession session)?
    onLogin,
    Future<void> Function()? onClearBrowserCookies,
  }) : _sessionOverride = session,
       _onLogin = onLogin,
       _onClearBrowserCookies = onClearBrowserCookies;

  static const String providerId = 'account.chaoxing';
  static const String logoutConfirmationMessage =
      '退出后会清除本机保存的学习通会话与缓存，不影响校园账号。';

  final ChaoxingSession? _sessionOverride;
  final Future<bool> Function(BuildContext context, ChaoxingSession session)?
  _onLogin;
  final Future<void> Function()? _onClearBrowserCookies;

  ChaoxingSession get _session => _sessionOverride ?? ChaoxingSession.instance;

  late final Listenable _changes = Listenable.merge([
    _session.revision,
    _session.state,
  ]);

  @override
  String get id => providerId;

  @override
  String get name => '学习通';

  @override
  IconData get icon => Icons.auto_stories_outlined;

  @override
  bool get visible => true;

  @override
  String get logoutMessage => logoutConfirmationMessage;

  @override
  Listenable get changes => _changes;

  @override
  Future<AccountSummary> read() async {
    await _session.initialize();
    final state = _session.state.value;
    final displayName =
        state.displayName ?? (state.uid == null ? null : 'UID ${state.uid}');
    return AccountSummary(
      switch (state.status) {
        ChaoxingSessionStatus.signedOut => AccountStatus.signedOut,
        ChaoxingSessionStatus.available => AccountStatus.available,
        ChaoxingSessionStatus.unavailable => AccountStatus.unavailable,
      },
      displayName: displayName,
      hasIdentity: state.hasIdentity,
    );
  }

  @override
  Future<void> restore() => _session.initialize();

  @override
  Future<void> open(BuildContext context) async {
    await _session.initialize();
    if (!context.mounted) return;
    final state = _session.state.value;
    if (state.isAuthenticated) {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => ChaoxingSettingsPage(session: _session),
        ),
      );
      return;
    }
    final loginHandler =
        _onLogin ??
        (ctx, session) =>
            ChaoxingWebViewCapability.login(ctx, session: session);
    await loginHandler(context, _session);
  }

  @override
  Future<void> logout() async {
    await _session.signOut();
    try {
      await (_onClearBrowserCookies ??
          ChaoxingWebViewCapability.clearBrowserCookies)();
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
    }
  }
}
