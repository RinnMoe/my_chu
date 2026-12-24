import 'package:flutter/material.dart';

import '../../capabilities/second_classroom_account_capability.dart';
import '../../services/logging/logger.dart';
import '../../widgets/adaptive_confirmation_dialog.dart';
import '../../widgets/adaptive_feedback.dart';
import 'second_classroom_login_form.dart';
import 'second_classroom_models.dart';
import 'second_classroom_web_page.dart';

/// 已登录状态下的第二课堂个人资料与账号卡片（全局账号页与底栏「我的」共用）。
class SecondClassroomAccountCard extends StatelessWidget {
  const SecondClassroomAccountCard({
    super.key,
    required this.profile,
    required this.savedUsername,
    required this.onSignOut,
    this.onOpenOfficialWeb,
    this.busy = false,
  });

  final SecondClassroomUserProfile? profile;
  final String? savedUsername;
  final VoidCallback onSignOut;
  final VoidCallback? onOpenOfficialWeb;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final p = profile;
    final displayName =
        (p != null && p.name.isNotEmpty)
            ? p.name
            : (savedUsername != null
                ? SecondClassroomAccountCapability.maskUsername(savedUsername!)
                : '已登录');
    final metaParts = <String>[
      if (p != null && p.collegeName.isNotEmpty) p.collegeName,
      if (p != null && p.grade.isNotEmpty) '${p.grade}级',
      if (savedUsername != null)
        SecondClassroomAccountCapability.maskUsername(savedUsername!)
      else
        '未记住密码',
    ];

    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                CircleAvatar(
                  backgroundColor: colors.primaryContainer,
                  foregroundColor: colors.onPrimaryContainer,
                  child: const Icon(Icons.person_outline),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        metaParts.join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                if (p != null) ...[
                  const SizedBox(width: 12),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(
                        p.hoursText,
                        style: theme.textTheme.titleLarge?.copyWith(
                          color: colors.primary,
                        ),
                      ),
                      Text(
                        p.hourUnit,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
            const SizedBox(height: 10),
            const Divider(height: 1),
            const SizedBox(height: 4),
            Row(
              children: [
                if (onOpenOfficialWeb != null)
                  TextButton.icon(
                    onPressed: busy ? null : onOpenOfficialWeb,
                    icon: const Icon(Icons.open_in_browser_outlined, size: 18),
                    label: const Text('官网网页'),
                  ),
                const Spacer(),
                TextButton.icon(
                  onPressed: busy ? null : onSignOut,
                  style: TextButton.styleFrom(foregroundColor: colors.error),
                  icon: const Icon(Icons.logout, size: 18),
                  label: const Text('退出登录'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 账号管理中的第二课堂独立账号页。
///
/// 未登录时显示登录表单；已登录后仅展示账号资料与退出入口，不再堆叠登录表单。
class SecondClassroomAccountPage extends StatefulWidget {
  const SecondClassroomAccountPage({super.key, required this.capability});

  final SecondClassroomAccountCapability capability;

  @override
  State<SecondClassroomAccountPage> createState() =>
      _SecondClassroomAccountPageState();
}

class _SecondClassroomAccountPageState
    extends State<SecondClassroomAccountPage> {
  final _account = TextEditingController();
  final _password = TextEditingController();
  SecondClassroomAuthState _authState =
      const SecondClassroomAuthState.signedOut();
  SecondClassroomUserProfile? _profile;
  bool _rememberCredentials = true;
  bool _loading = true;
  bool _busy = false;
  String? _error;
  int _loadToken = 0;
  late int _sessionGeneration;

  @override
  void initState() {
    super.initState();
    _sessionGeneration = widget.capability.sessionGeneration;
    widget.capability.changes.addListener(_onSessionChanged);
    _loadSaved();
  }

  @override
  void dispose() {
    widget.capability.changes.removeListener(_onSessionChanged);
    _account.dispose();
    _password.dispose();
    super.dispose();
  }

  void _onSessionChanged() {
    final session = widget.capability.sessionGeneration;
    if (!mounted || session == _sessionGeneration) return;
    _sessionGeneration = session;
    _profile = null;
    _loadSaved();
  }

  Future<void> _loadSaved() async {
    final token = ++_loadToken;
    final session = _sessionGeneration;
    SecondClassroomAuthState state = const SecondClassroomAuthState.signedOut();
    SecondClassroomUserProfile? profile;
    try {
      state = await widget.capability.readStatus();
      if (!mounted ||
          token != _loadToken ||
          session != widget.capability.sessionGeneration) {
        return;
      }
      if (state.isAuthenticated) {
        try {
          final raw = await widget.capability.fetchMyInfo();
          profile = SecondClassroomUserProfile.fromJson(raw);
        } on Object catch (error) {
          AppLogger.warn('第二课堂账号资料读取失败 (${error.runtimeType})');
        }
      }
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
    }
    if (!mounted ||
        token != _loadToken ||
        session != widget.capability.sessionGeneration) {
      return;
    }
    setState(() {
      _authState = state;
      _profile = profile;
      if (!state.isAuthenticated &&
          state.savedUsername != null &&
          _account.text.isEmpty) {
        _account.text = state.savedUsername!;
      }
      _loading = false;
    });
  }

  Future<void> _signIn() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.capability.signIn(
        username: _account.text,
        password: _password.text,
        rememberCredentials: _rememberCredentials,
      );
      if (!mounted) return;
      _password.clear();
      await _loadSaved();
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已登录')));
    } on SecondClassroomException catch (error) {
      if (mounted) setState(() => _error = error.userMessage);
    } on Object catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      if (mounted) setState(() => _error = '登录失败，请稍后重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _clear() async {
    final confirmed = await showAdaptiveConfirmationDialog(
      context,
      title: '退出第二课堂？',
      message: '将清除本机保存的账号与登录状态，不影响校园账号。',
      confirmLabel: '退出',
      destructive: true,
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.capability.signOut();
      if (!mounted) return;
      _account.clear();
      _password.clear();
      _profile = null;
      await _loadSaved();
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已退出登录')));
    } on Object catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      if (mounted) setState(() => _error = '退出失败，请稍后重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _openOfficialWeb() {
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder:
            (_) => SecondClassroomWebPage(accountCapability: widget.capability),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('第二课堂账号')),
      body:
          _loading
              ? const AdaptiveLoadingState()
              : _authState.isAuthenticated
              ? Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 520),
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
                    children: [
                      SecondClassroomAccountCard(
                        profile: _profile,
                        savedUsername: _authState.savedUsername,
                        busy: _busy,
                        onOpenOfficialWeb: _openOfficialWeb,
                        onSignOut: _clear,
                      ),
                      const SizedBox(height: 12),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Text(
                          '独立于校园账号保存，退出校园账号不会清除。',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              )
              : Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: ListView(
                    shrinkWrap: true,
                    padding: const EdgeInsets.fromLTRB(24, 24, 24, 32),
                    children: [
                      const Icon(Icons.volunteer_activism_outlined, size: 48),
                      const SizedBox(height: 12),
                      Text(
                        '登录第二课堂',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.headlineSmall,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '独立于校园账号，密码可能不同。',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 24),
                      SecondClassroomLoginForm(
                        accountController: _account,
                        passwordController: _password,
                        rememberCredentials: _rememberCredentials,
                        onRememberChanged:
                            (value) =>
                                setState(() => _rememberCredentials = value),
                        busy: _busy,
                        errorText: _error,
                        onSubmit: _signIn,
                        footer: TextButton.icon(
                          onPressed: _openOfficialWeb,
                          icon: const Icon(Icons.open_in_browser_outlined),
                          label: const Text('官网网页'),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
    );
  }
}
