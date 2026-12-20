import 'dart:async';

import 'package:flutter/material.dart';

import '../../capabilities/file_size_format.dart';
import '../../services/logging/logger.dart';
import '../../services/mail/mail_cache.dart';
import '../../services/mail/mail_config.dart';
import '../../services/mail/mail_error.dart';
import '../../services/mail/mail_preferences.dart';
import '../../services/mail/mail_session.dart';
import '../../widgets/adaptive_confirmation_dialog.dart';
import '../../widgets/adaptive_settings.dart';
import 'mail_account.dart';
import 'mail_setup_page.dart';
import 'mail_widgets.dart';

class MailSettingsPage extends StatefulWidget {
  final MailSession? session;

  const MailSettingsPage({super.key, this.session});

  @override
  State<MailSettingsPage> createState() => _MailSettingsPageState();
}

class _MailSettingsPageState extends State<MailSettingsPage> {
  late final MailSession _session = widget.session ?? MailSession.instance;
  final MailPreferences _preferences = MailPreferences();

  late MailSessionState _state = _session.state.value;
  bool _showRemoteImages = false;
  MailCacheStats _stats = MailCacheStats.empty;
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
    final showRemoteImages = await _preferences.showRemoteImages();
    final stats = await _session.cacheStats();
    if (!mounted) return;
    setState(() {
      _showRemoteImages = showRemoteImages;
      _stats = stats;
    });
  }

  Future<void> _editAccount() async {
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder:
            (_) =>
                MailSetupPage(initialConfig: _state.config, session: _session),
      ),
    );
    if (changed == true) {
      await _load();
    }
  }

  Future<void> _editAlias(
    MailAccountConfig config, {
    String? currentAlias,
  }) async {
    final alias = await showDialog<String>(
      context: context,
      builder:
          (_) => _MailAliasDialog(config: config, initialAlias: currentAlias),
    );
    if (alias != null && mounted) {
      await _saveAlias(
        config,
        alias,
        preferAlias: currentAlias != null && config.preferAlias,
      );
    }
  }

  Future<void> _saveAlias(
    MailAccountConfig config,
    String? alias, {
    bool preferAlias = false,
  }) async {
    setState(() => _busy = true);
    try {
      await _session.updateAlias(
        accountEmail: config.email,
        alias: alias,
        preferAlias: preferAlias,
      );
    } on MailException catch (error) {
      if (mounted) showMailSnackBar(context, error.userMessage);
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '保存校园邮箱别名失败');
      if (mounted) showMailSnackBar(context, '保存失败，请稍后重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _removeAlias(MailAccountConfig config) async {
    final confirmed = await showAdaptiveConfirmationDialog(
      context,
      title: '移除别名？',
      message: '不会删除学校邮箱中的别名。',
      confirmLabel: '移除',
      destructive: true,
    );
    if (confirmed == true && mounted) await _saveAlias(config, null);
  }

  Future<void> _toggleRemoteImages(bool value) async {
    setState(() => _showRemoteImages = value);
    await _preferences.setShowRemoteImages(value);
  }

  Future<void> _clearCache() async {
    final confirmed = await showAdaptiveConfirmationDialog(
      context,
      title: '清理缓存',
      message: '将删除已缓存的邮件正文和附件，不会影响服务器上的邮件。',
      confirmLabel: '清理',
      destructive: true,
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    await _session.clearCache();
    final stats = await _session.cacheStats();
    if (!mounted) return;
    setState(() {
      _stats = stats;
      _busy = false;
    });
    showMailSnackBar(context, '缓存已清理');
  }

  Future<void> _signOut() async {
    final confirmed = await showAdaptiveConfirmationDialog(
      context,
      title: '退出邮箱',
      message: MailAccountProvider.logoutConfirmationMessage,
      confirmLabel: '退出',
      destructive: true,
      barrierDismissible: false,
    );
    if (confirmed != true) return;
    await _session.signOut();
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final config = _state.config;
    final configured = _state.isConfigured;
    final alias = _session.senderAlias;
    final cacheText = _stats.files == 0 ? '无缓存' : formatFileSize(_stats.bytes);

    return Scaffold(
      appBar: AppBar(title: const Text('邮箱设置')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: [
          AdaptiveSettingsSection(
            title: '账号',
            children: [
              AdaptiveSettingsRow(
                icon: Icons.alternate_email,
                title: '邮箱地址',
                trailingValue: config?.email ?? '未设置',
                showChevron: false,
              ),
              AdaptiveSettingsRow(
                icon: Icons.tune,
                title: configured ? '修改账号' : '登录邮箱',
                onTap: _busy ? null : _editAccount,
              ),
            ],
          ),
          if (configured && config != null && _session.canUseAlias) ...[
            const SizedBox(height: 24),
            AdaptiveSettingsSection(
              title: '邮箱别名',
              children: [
                if (alias == null)
                  AdaptiveSettingsRow(
                    icon: Icons.add,
                    title: '添加已有别名',
                    showChevron: false,
                    enabled: !_busy,
                    onTap: _busy ? null : () => _editAlias(config),
                  )
                else ...[
                  ListTile(
                    enabled: !_busy,
                    leading: const Icon(Icons.alternate_email),
                    title: const Text('当前别名'),
                    subtitle: Text(alias),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          tooltip: '修改别名',
                          onPressed:
                              _busy
                                  ? null
                                  : () =>
                                      _editAlias(config, currentAlias: alias),
                          icon: const Icon(Icons.edit_outlined),
                        ),
                        IconButton(
                          tooltip: '移除别名',
                          onPressed: _busy ? null : () => _removeAlias(config),
                          icon: Icon(
                            Icons.delete_outline,
                            color: _busy ? theme.disabledColor : colors.error,
                          ),
                        ),
                      ],
                    ),
                    onTap:
                        _busy
                            ? null
                            : () => _editAlias(config, currentAlias: alias),
                  ),
                  SwitchListTile(
                    secondary: const Icon(Icons.send_outlined),
                    title: const Text('新邮件默认使用别名'),
                    value: config.preferAlias,
                    onChanged:
                        _busy
                            ? null
                            : (value) => _saveAlias(
                              config,
                              MailAccountConfig.prefixOf(alias),
                              preferAlias: value,
                            ),
                  ),
                ],
              ],
            ),
          ],
          const SizedBox(height: 24),
          AdaptiveSettingsSection(
            title: '阅读',
            children: [
              SwitchListTile(
                secondary: const Icon(Icons.image_outlined),
                title: const Text('自动加载远程图片'),
                value: _showRemoteImages,
                onChanged: _toggleRemoteImages,
              ),
            ],
          ),
          const SizedBox(height: 24),
          AdaptiveSettingsSection(
            title: '存储',
            children: [
              AdaptiveSettingsRow(
                icon: Icons.storage_outlined,
                title: '本地缓存',
                trailingValue: cacheText,
                showChevron: false,
              ),
              AdaptiveSettingsRow(
                icon: Icons.cleaning_services_outlined,
                title: '清理缓存',
                showChevron: false,
                enabled: configured && !_busy && _stats.files > 0,
                onTap:
                    configured && !_busy && _stats.files > 0
                        ? _clearCache
                        : null,
              ),
            ],
          ),
          if (configured) ...[
            const SizedBox(height: 24),
            AdaptiveSettingsSection(
              children: [
                ListTile(
                  enabled: !_busy,
                  leading: Icon(
                    Icons.logout,
                    color: _busy ? theme.disabledColor : colors.error,
                  ),
                  title: Text(
                    '退出邮箱',
                    style: TextStyle(
                      color: _busy ? theme.disabledColor : colors.error,
                    ),
                  ),
                  onTap: _busy ? null : _signOut,
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _MailAliasDialog extends StatefulWidget {
  final MailAccountConfig config;
  final String? initialAlias;

  const _MailAliasDialog({required this.config, this.initialAlias});

  @override
  State<_MailAliasDialog> createState() => _MailAliasDialogState();
}

class _MailAliasDialogState extends State<_MailAliasDialog> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _controller = TextEditingController(
    text:
        widget.initialAlias == null
            ? ''
            : MailAccountConfig.prefixOf(widget.initialAlias),
  );

  bool get _isEditing => widget.initialAlias != null;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  String? _validateAlias(String? raw) {
    final input = raw ?? '';
    final trimmed = input.trim();
    if (trimmed.isEmpty) return '请输入邮箱别名';
    if (mailAddressKey('$trimmed@${MailAccountConfig.chdDomain}') ==
        mailAddressKey(widget.config.email)) {
      return '别名不能与当前邮箱相同';
    }
    return widget.config.aliasFromPrefix(input) == null ? '格式不正确' : null;
  }

  void _submit() {
    if (_formKey.currentState!.validate()) {
      Navigator.of(context).pop(_controller.text.trim());
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return AlertDialog(
      title: Text(_isEditing ? '修改邮箱别名' : '添加已有别名'),
      scrollable: true,
      content: Form(
        key: _formKey,
        child: TextFormField(
          controller: _controller,
          autofocus: true,
          autocorrect: false,
          keyboardType: TextInputType.text,
          textInputAction: TextInputAction.done,
          autovalidateMode: AutovalidateMode.onUserInteraction,
          decoration: InputDecoration(
            labelText: '邮箱别名',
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
          onFieldSubmitted: (_) => _submit(),
          validator: _validateAlias,
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: Text(_isEditing ? '保存' : '添加')),
      ],
    );
  }
}
