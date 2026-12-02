import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/mail/mail_config.dart';
import '../../services/mail/mail_error.dart';
import '../../services/mail/mail_session.dart';
import '../../services/reliability_event.dart';
import '../../services/user_error_message.dart';
import '../../widgets/adaptive_settings.dart';
import 'mail_widgets.dart';

class MailSetupPage extends StatelessWidget {
  final MailAccountConfig? initialConfig;
  final MailSession? session;

  const MailSetupPage({super.key, this.initialConfig, this.session});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(initialConfig == null ? '连接校园邮箱' : '修改账号')),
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
  late final TextEditingController _hostController;
  late final TextEditingController _portController;
  late final TextEditingController _smtpHostController;
  late final TextEditingController _smtpPortController;

  late MailSecurity _security;
  late MailSecurity _smtpSecurity;
  late bool _smtpHostAuto;
  bool _syncingSmtpHost = false;
  bool _advanced = false;
  bool _obscureSecret = true;
  bool _busy = false;
  bool _canKeepSecret = false;
  String? _error;

  bool get _isEditing => widget.initialConfig != null;

  @override
  void initState() {
    super.initState();
    final config = widget.initialConfig;
    final imapHost = config?.imapHost ?? MailAccountConfig.defaultImapHost;
    _emailController = TextEditingController(
      text: MailAccountConfig.prefixOf(config?.email),
    );
    _secretController = TextEditingController();
    _hostController = TextEditingController(text: imapHost);
    _portController = TextEditingController(
      text: (config?.imapPort ?? MailAccountConfig.defaultImapPort).toString(),
    );
    _smtpHostController = TextEditingController(
      text: config?.smtpHost ?? MailAccountConfig.deriveSmtpHost(imapHost),
    );
    _smtpPortController = TextEditingController(
      text: (config?.smtpPort ?? MailAccountConfig.defaultSmtpPort).toString(),
    );
    _security = config?.imapSecurity ?? MailSecurity.ssl;
    _smtpSecurity = config?.smtpSecurity ?? MailSecurity.ssl;
    _smtpHostAuto =
        config == null ||
        config.smtpHost == MailAccountConfig.deriveSmtpHost(config.imapHost);
    _canKeepSecret = _matchesInitialEmail;
    _emailController.addListener(_syncSecretHint);
    _hostController.addListener(_syncSmtpHostFromImap);
    _smtpHostController.addListener(_markSmtpHostManual);
    for (final controller in [
      _emailController,
      _secretController,
      _hostController,
      _portController,
      _smtpHostController,
      _smtpPortController,
    ]) {
      controller.addListener(_clearError);
    }
  }

  @override
  void dispose() {
    _emailController.removeListener(_syncSecretHint);
    _hostController.removeListener(_syncSmtpHostFromImap);
    _smtpHostController.removeListener(_markSmtpHostManual);
    for (final controller in [
      _emailController,
      _secretController,
      _hostController,
      _portController,
      _smtpHostController,
      _smtpPortController,
    ]) {
      controller.removeListener(_clearError);
      controller.dispose();
    }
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

  /// 未手动改过发件主机时，跟随收件主机按命名规则推导。
  void _syncSmtpHostFromImap() {
    if (!_smtpHostAuto || _syncingSmtpHost) return;
    final derived = MailAccountConfig.deriveSmtpHost(_hostController.text);
    if (_smtpHostController.text == derived) return;
    _syncingSmtpHost = true;
    _smtpHostController.text = derived;
    _syncingSmtpHost = false;
  }

  void _markSmtpHostManual() {
    if (_syncingSmtpHost) return;
    _smtpHostAuto = false;
  }

  MailAccountConfig get _config => MailAccountConfig(
    email: _normalizedEmail,
    imapHost: _hostController.text.trim(),
    imapPort: int.tryParse(_portController.text.trim()) ?? 0,
    imapSecurity: _security,
    smtpHost: _smtpHostController.text.trim(),
    smtpPort: int.tryParse(_smtpPortController.text.trim()) ?? 0,
    smtpSecurity: _smtpSecurity,
  );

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
      setState(() => _error = '请输入密码');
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
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _updatePortForSecurity({
    required MailSecurity previous,
    required MailSecurity next,
    required TextEditingController portController,
    required int Function(MailSecurity) defaultPortFor,
  }) {
    final currentPort = int.tryParse(portController.text.trim());
    final previousDefault = defaultPortFor(previous);
    if (currentPort == null || currentPort == previousDefault) {
      portController.text = defaultPortFor(next).toString();
    }
  }

  void _changeSecurity(MailSecurity security) {
    final previous = _security;
    setState(() {
      _security = security;
      _error = null;
      _updatePortForSecurity(
        previous: previous,
        next: security,
        portController: _portController,
        defaultPortFor: MailAccountConfig.defaultPortFor,
      );
    });
  }

  void _changeSmtpSecurity(MailSecurity security) {
    final previous = _smtpSecurity;
    setState(() {
      _smtpSecurity = security;
      _error = null;
      _updatePortForSecurity(
        previous: previous,
        next: security,
        portController: _smtpPortController,
        defaultPortFor: MailAccountConfig.defaultSmtpPortFor,
      );
    });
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
                      labelText: '密码',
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
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed:
                          _busy
                              ? null
                              : () => setState(() => _advanced = !_advanced),
                      icon: Icon(
                        _advanced ? Icons.expand_less : Icons.expand_more,
                      ),
                      label: const Text('高级设置'),
                    ),
                  ),
                  if (_advanced) ...[
                    const SizedBox(height: 8),
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            _MailServerFields(
                              title: '收件服务器 (IMAP)',
                              hostLabel: '收件服务器',
                              portLabel: '收件端口',
                              hostIcon: Icons.download_outlined,
                              hostController: _hostController,
                              portController: _portController,
                              security: _security,
                              enabled: !_busy,
                              onSecurityChanged: _changeSecurity,
                            ),
                            const SizedBox(height: 24),
                            _MailServerFields(
                              title: '发件服务器 (SMTP)',
                              hostLabel: '发件服务器',
                              portLabel: '发件端口',
                              hostIcon: Icons.upload_outlined,
                              hostController: _smtpHostController,
                              portController: _smtpPortController,
                              security: _smtpSecurity,
                              enabled: !_busy,
                              onSecurityChanged: _changeSmtpSecurity,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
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
                          ? (_isEditing ? '正在保存…' : '正在连接…')
                          : (_isEditing ? '保存' : '连接'),
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextButton(
                    onPressed:
                        _busy
                            ? null
                            : () => showMailSnackBar(context, '开发中'),
                    child: const Text('注册指引'),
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

class _MailServerFields extends StatelessWidget {
  final String title;
  final String hostLabel;
  final String portLabel;
  final IconData hostIcon;
  final TextEditingController hostController;
  final TextEditingController portController;
  final MailSecurity security;
  final bool enabled;
  final ValueChanged<MailSecurity> onSecurityChanged;

  const _MailServerFields({
    required this.title,
    required this.hostLabel,
    required this.portLabel,
    required this.hostIcon,
    required this.hostController,
    required this.portController,
    required this.security,
    required this.enabled,
    required this.onSecurityChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppSectionHeading(title),
        const SizedBox(height: 4),
        TextField(
          controller: hostController,
          enabled: enabled,
          autocorrect: false,
          decoration: InputDecoration(
            labelText: hostLabel,
            prefixIcon: Icon(hostIcon),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: portController,
          enabled: enabled,
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          decoration: InputDecoration(
            labelText: portLabel,
            prefixIcon: const Icon(Icons.numbers),
          ),
        ),
        const SizedBox(height: 12),
        SegmentedButton<MailSecurity>(
          segments: const [
            ButtonSegment(value: MailSecurity.ssl, label: Text('SSL')),
            ButtonSegment(
              value: MailSecurity.starttls,
              label: Text('STARTTLS'),
            ),
          ],
          selected: {security},
          onSelectionChanged:
              enabled ? (selection) => onSecurityChanged(selection.first) : null,
        ),
      ],
    );
  }
}
