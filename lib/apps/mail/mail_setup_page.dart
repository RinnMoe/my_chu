import 'package:flutter/material.dart';

import '../../services/mail/mail_config.dart';
import '../../services/mail/mail_error.dart';
import '../../services/mail/mail_session.dart';
import '../../services/reliability_event.dart';
import '../../services/user_error_message.dart';
import 'mail_registration_guide_page.dart';
import 'mail_widgets.dart';

class MailSetupPage extends StatelessWidget {
  final MailAccountConfig? initialConfig;
  final MailSession? session;

  const MailSetupPage({super.key, this.initialConfig, this.session});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(initialConfig == null ? '登录校园邮箱' : '修改账号')),
      body: MailSetupView(
        initialConfig: initialConfig,
        session: session,
        onSaved: () => Navigator.of(context).pop(true),
      ),
    );
  }
}

class MailSetupView extends StatefulWidget {
  final MailAccountConfig? initialConfig;
  final VoidCallback? onSaved;
  final MailSession? session;

  const MailSetupView({
    super.key,
    this.initialConfig,
    this.onSaved,
    this.session,
  });

  @override
  State<MailSetupView> createState() => _MailSetupViewState();
}

class _MailSetupViewState extends State<MailSetupView> {
  late final MailSession _session = widget.session ?? MailSession.instance;
  late final TextEditingController _emailController;
  late final TextEditingController _secretController;

  bool _obscureSecret = true;
  bool _busy = false;
  bool _canKeepSecret = false;
  String? _error;

  bool get _isEditing => widget.initialConfig != null;

  @override
  void initState() {
    super.initState();
    final config = widget.initialConfig;
    _emailController = TextEditingController(
      text: MailAccountConfig.prefixOf(config?.email),
    );
    _secretController = TextEditingController();
    _canKeepSecret = _matchesInitialEmail;
    _emailController.addListener(_syncSecretHint);
    _emailController.addListener(_clearError);
    _secretController.addListener(_clearError);
  }

  @override
  void dispose() {
    _emailController.removeListener(_syncSecretHint);
    _emailController.removeListener(_clearError);
    _secretController.removeListener(_clearError);
    _emailController.dispose();
    _secretController.dispose();
    super.dispose();
  }

  void _clearError() {
    if (_error == null) return;
    setState(() => _error = null);
  }

  String get _prefix => MailAccountConfig.prefixOf(_emailController.text);

  String get _normalizedEmail =>
      MailAccountConfig.emailFromPrefix(_emailController.text);

  bool get _matchesInitialEmail =>
      widget.initialConfig?.email == _normalizedEmail;

  /// 只有邮箱未变时才允许留空密码，提示随输入即时出现或消失。
  void _syncSecretHint() {
    final canKeep = _matchesInitialEmail;
    if (canKeep == _canKeepSecret) return;
    setState(() => _canKeepSecret = canKeep);
  }

  MailAccountConfig get _config => MailAccountConfig.chd(_normalizedEmail);

  Future<void> _submit() async {
    if (_busy) return;
    if (_prefix.isEmpty) {
      setState(() => _error = '请输入学号');
      return;
    }
    final config = _config;
    final validation = config.validationError;
    if (validation != null) {
      setState(() => _error = validation);
      return;
    }

    final secret = _secretController.text.trim();
    final canKeepSecret = _canKeepSecret && secret.isEmpty;
    if (!canKeepSecret && secret.isEmpty) {
      setState(() => _error = '请输入密码或授权码');
      return;
    }

    setState(() {
      _busy = true;
      _error = null;
    });

    try {
      if (canKeepSecret) {
        await _session.updateConfig(config);
      } else {
        await _session.configure(config, secret);
      }
      if (!mounted) return;
      widget.onSaved?.call();
    } on MailException catch (error, stackTrace) {
      if (mounted) setState(() => _error = error.userMessage);
      logUserFacingError(
        UserErrorContext.network,
        error,
        stackTrace: stackTrace,
        operationId: UserOperationId.mailConnect,
        details: 'mail:${error.kind.name}',
      );
    } on Object catch (error, stackTrace) {
      if (mounted) {
        setState(() => _error = '保存失败，请稍后重试');
      }
      logUserFacingError(
        UserErrorContext.network,
        error,
        stackTrace: stackTrace,
        operationId: UserOperationId.mailConnect,
        details: 'mail:unclassified',
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openRegistrationGuide() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => const MailRegistrationGuidePage(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
      children: [
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: AutofillGroup(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    controller: _emailController,
                    enabled: !_busy,
                    autocorrect: false,
                    autofillHints: const [AutofillHints.username],
                    textInputAction: TextInputAction.next,
                    decoration: InputDecoration(
                      labelText: '学号',
                      prefixIcon: const Icon(Icons.alternate_email),
                      suffixIcon: Padding(
                        padding: const EdgeInsetsDirectional.only(end: 12),
                        child: Align(
                          widthFactor: 1,
                          child: Text(
                            '@${MailAccountConfig.chdDomain}',
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: _secretController,
                    enabled: !_busy,
                    obscureText: _obscureSecret,
                    autocorrect: false,
                    enableSuggestions: false,
                    autofillHints: const [AutofillHints.password],
                    decoration: InputDecoration(
                      labelText: '密码或授权码',
                      hintText: _canKeepSecret ? '留空则不修改' : null,
                      prefixIcon: const Icon(Icons.lock_outline),
                      suffixIcon: IconButton(
                        tooltip: _obscureSecret ? '显示密码' : '隐藏密码',
                        onPressed:
                            _busy
                                ? null
                                : () => setState(
                                  () => _obscureSecret = !_obscureSecret,
                                ),
                        icon: Icon(
                          _obscureSecret
                              ? Icons.visibility_outlined
                              : Icons.visibility_off_outlined,
                        ),
                      ),
                    ),
                    onSubmitted: (_) => _submit(),
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 16),
                    MailInlineErrorBanner(message: _error!),
                  ],
                  const SizedBox(height: 24),
                  FilledButton.icon(
                    onPressed: _busy ? null : _submit,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(48),
                    ),
                    icon:
                        _busy
                            ? const SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                            : const Icon(Icons.check),
                    label: Text(
                      _busy
                          ? (_isEditing ? '正在保存…' : '正在登录…')
                          : (_isEditing ? '保存' : '登录'),
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextButton(
                    onPressed: _busy ? null : _openRegistrationGuide,
                    child: const Text('邮箱使用指引'),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    '密码与邮件内容只保存在本机。',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}
