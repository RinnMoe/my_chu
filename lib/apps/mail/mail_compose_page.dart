import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../services/logging/logger.dart';
import '../../services/mail/mail_compose.dart';
import '../../services/mail/mail_config.dart';
import '../../services/mail/mail_error.dart';
import '../../services/mail/mail_models.dart';
import '../../services/mail/mail_session.dart';
import '../../services/reliability_event.dart';
import '../../services/user_error_message.dart';
import '../../widgets/adaptive_action_sheet.dart';
import '../../widgets/adaptive_confirmation_dialog.dart';
import 'mail_widgets.dart';

/// 写信页：纯文本正文 + 内存附件。
///
/// 附件只保留在选择结果里，不落盘、不写缓存；发送成功后把
/// `true` 回传给调用方。
class MailComposePage extends StatefulWidget {
  final MailSession? session;
  final MailDraft? initialDraft;
  final String title;

  const MailComposePage({
    super.key,
    this.session,
    this.initialDraft,
    this.title = '写信',
  });

  @override
  State<MailComposePage> createState() => _MailComposePageState();
}

class _MailComposePageState extends State<MailComposePage> {
  static const _maxContentWidth = 720.0;

  late final MailSession _session = widget.session ?? MailSession.instance;
  late final TextEditingController _toController;
  late final TextEditingController _ccController;
  late final TextEditingController _bccController;
  late final TextEditingController _subjectController;
  late final TextEditingController _bodyController;

  late final String _initialTo;
  late final String _initialCc;
  late final String _initialBcc;
  late final String _initialSubject;
  late final String _initialBody;
  late final List<OutgoingAttachment> _initialAttachments;

  final List<OutgoingAttachment> _attachments = [];
  String? _senderAddress;
  bool _showCcBcc = false;
  bool _sending = false;
  bool _picking = false;
  bool _confirmingDiscard = false;
  bool _dirty = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final draft = widget.initialDraft;
    _senderAddress = draft?.senderAddress ?? _session.defaultSenderAddress;
    _session.state.addListener(_onAccountChanged);
    _initialTo = _formatAddresses(draft?.to ?? const []);
    _initialCc = _formatAddresses(draft?.cc ?? const []);
    _initialBcc = _formatAddresses(draft?.bcc ?? const []);
    _initialSubject = draft?.subject ?? '';
    _initialBody = draft?.text ?? '';
    _initialAttachments = List<OutgoingAttachment>.unmodifiable(
      draft?.attachments ?? const [],
    );
    if (_initialAttachments.isNotEmpty) {
      _attachments.addAll(_initialAttachments);
    }
    _showCcBcc = _initialCc.isNotEmpty || _initialBcc.isNotEmpty;
    _toController = TextEditingController(text: _initialTo);
    _ccController = TextEditingController(text: _initialCc);
    _bccController = TextEditingController(text: _initialBcc);
    _subjectController = TextEditingController(text: _initialSubject);
    _bodyController = TextEditingController(text: _initialBody);
    if (_initialBody.startsWith('\n\n')) {
      _bodyController.selection = const TextSelection.collapsed(offset: 0);
    }
    _dirty = _computeDirty();
    for (final controller in _controllers) {
      controller.addListener(_onFieldChanged);
    }
  }

  void _onAccountChanged() {
    if (!mounted) return;
    setState(() => _senderAddress ??= _session.defaultSenderAddress);
  }

  List<TextEditingController> get _controllers => [
    _toController,
    _ccController,
    _bccController,
    _subjectController,
    _bodyController,
  ];

  @override
  void dispose() {
    _session.state.removeListener(_onAccountChanged);
    for (final controller in _controllers) {
      controller.removeListener(_onFieldChanged);
      controller.dispose();
    }
    super.dispose();
  }

  void _onFieldChanged() {
    final dirty = _computeDirty();
    if (dirty == _dirty && _error == null) return;
    setState(() {
      _dirty = dirty;
      _error = null;
    });
  }

  /// 输入变化只在实际变脏/复原时重建，`canPop` 才能跟随未保存状态。
  void _syncDirty() {
    final dirty = _computeDirty();
    if (dirty == _dirty) return;
    setState(() => _dirty = dirty);
  }

  bool _computeDirty() =>
      _toController.text != _initialTo ||
      _ccController.text != _initialCc ||
      _bccController.text != _initialBcc ||
      _subjectController.text != _initialSubject ||
      _bodyController.text != _initialBody ||
      !listEquals(_attachments, _initialAttachments);

  List<MailAddress>? _parseRecipients(String raw, String fieldName) {
    try {
      return parseMailRecipientList(raw);
    } on FormatException {
      setState(() => _error = '$fieldName格式不正确');
      return null;
    }
  }

  Future<void> _send() async {
    if (_sending) return;

    final to = _parseRecipients(_toController.text, '收件人');
    if (to == null) return;
    final cc = _parseRecipients(_ccController.text, '抄送');
    if (cc == null) return;
    final bcc = _parseRecipients(_bccController.text, '密送');
    if (bcc == null) return;

    final draft = MailDraft(
      senderAddress: _senderAddress,
      to: to,
      cc: cc,
      bcc: bcc,
      subject: _subjectController.text,
      text: _bodyController.text,
      attachments: [..._attachments],
      inReplyTo: widget.initialDraft?.inReplyTo,
    );
    final validation = draft.validationError;
    if (validation != null) {
      setState(() => _error = validation);
      return;
    }

    setState(() {
      _sending = true;
      _error = null;
    });

    try {
      await _session.send(draft);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } on MailException catch (error, stackTrace) {
      if (!mounted) return;
      setState(() {
        _error = error.userMessage;
        _sending = false;
      });
      logUserFacingError(
        UserErrorContext.network,
        error,
        stackTrace: stackTrace,
        operationId: UserOperationId.mailSend,
      );
    } on Object catch (error, stackTrace) {
      if (!mounted) return;
      setState(() {
        _error = '发送失败，请稍后重试';
        _sending = false;
      });
      logUserFacingError(
        UserErrorContext.network,
        error,
        stackTrace: stackTrace,
        operationId: UserOperationId.mailSend,
      );
    }
  }

  Future<void> _pickAttachments() async {
    if (_picking || _sending) return;
    setState(() {
      _picking = true;
      _error = null;
    });
    try {
      final files = await openFiles();
      for (final file in files) {
        if (!mounted) return;
        await _addAttachment(file);
      }
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '打开文件选择器失败');
      if (mounted) setState(() => _error = '无法打开文件选择器');
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  Future<void> _addAttachment(XFile file) async {
    if (_attachments.length >= MailComposeLimits.maxAttachments) {
      setState(
        () => _error = '最多添加 ${MailComposeLimits.maxAttachments} 个附件',
      );
      return;
    }
    Uint8List bytes;
    try {
      final size = await file.length();
      if (!mounted) return;
      if (size > MailComposeLimits.maxAttachmentBytes) {
        setState(() => _error = '单个附件不能超过 10 MB');
        return;
      }
      final total = _totalAttachmentBytes + size;
      if (total > MailComposeLimits.maxTotalAttachmentBytes) {
        setState(() => _error = '附件总大小不能超过 15 MB');
        return;
      }
      bytes = await file.readAsBytes();
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '读取邮件附件失败');
      if (mounted) setState(() => _error = '无法读取「${file.name}」');
      return;
    }
    if (!mounted) return;
    setState(() {
      _attachments.add(
        OutgoingAttachment(
          name: file.name,
          mimeType: file.mimeType ?? 'application/octet-stream',
          bytes: bytes,
        ),
      );
      _error = null;
    });
    _syncDirty();
  }

  int get _totalAttachmentBytes {
    var total = 0;
    for (final attachment in _attachments) {
      total += attachment.size;
    }
    return total;
  }

  void _removeAttachment(int index) {
    if (_sending || index < 0 || index >= _attachments.length) return;
    setState(() {
      _attachments.removeAt(index);
      _error = null;
    });
    _syncDirty();
  }

  /// 有未发送改动时，返回前弹出放弃确认。
  Future<void> _handleBack() async {
    if (_sending || _confirmingDiscard) return;
    _confirmingDiscard = true;
    final confirmed = await showAdaptiveConfirmationDialog(
      context,
      title: '放弃这封邮件？',
      message: '已填写的内容不会保留。',
      confirmLabel: '放弃',
      destructive: true,
    );
    _confirmingDiscard = false;
    if (confirmed != true || !mounted) return;
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return PopScope<Object?>(
      canPop: !_dirty && !_sending,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        unawaited(_handleBack());
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(widget.title),
          actions: [
            IconButton(
              tooltip: '添加附件',
              onPressed: (_sending || _picking) ? null : _pickAttachments,
              icon: const Icon(Icons.attach_file),
            ),
            Padding(
              padding: const EdgeInsetsDirectional.only(end: 12),
              child: Center(
                child: FilledButton(
                  onPressed: _sending ? null : _send,
                  child:
                      _sending
                          ? const SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                          : const Text('发送'),
                ),
              ),
            ),
          ],
        ),
        // 窗口够高时正文吃掉剩余高度；空间不足（小窗、键盘弹出）时整页滚动，
        // 正文仍保留最小高度，不依赖无界约束下的 Expanded。
        body: SafeArea(
          child: CustomScrollView(
            slivers: [
              SliverToBoxAdapter(child: _buildFields(theme, colors)),
              SliverFillRemaining(
                hasScrollBody: false,
                child: _buildBodyField(),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _pickSender(String currentSender, List<String> addresses) async {
    final selected = await showAdaptiveActionSheet<String>(
      context,
      title: '选择发件人',
      options: [
        for (final address in addresses)
          AdaptiveActionSheetOption(
            label: address,
            value: address,
            selected: mailAddressKey(address) == mailAddressKey(currentSender),
          ),
      ],
    );
    if (!mounted || selected == null) return;
    setState(() {
      _senderAddress = selected;
      _error = null;
    });
  }

  Widget _buildSenderRow(BuildContext context, String sender) {
    final addresses = _session.senderAddresses;
    final senderAvailable = addresses.any(
      (address) => mailAddressKey(address) == mailAddressKey(sender),
    );
    final canChoose =
        addresses.length > 1 || (addresses.isNotEmpty && !senderAvailable);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final disabled = _sending && canChoose;
    final labelColor = disabled ? theme.disabledColor : colors.onSurfaceVariant;
    final valueColor =
        !senderAvailable
            ? colors.error
            : canChoose
            ? (disabled ? theme.disabledColor : colors.onSurface)
            : colors.onSurfaceVariant;

    if (!canChoose) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Row(
          children: [
            Text(
              '发件人',
              style: theme.textTheme.bodyMedium?.copyWith(color: labelColor),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                sender,
                style: theme.textTheme.bodyMedium?.copyWith(color: valueColor),
              ),
            ),
          ],
        ),
      );
    }

    return Semantics(
      button: true,
      enabled: !_sending,
      label: '选择发件人，$sender',
      child: InkWell(
        onTap: _sending ? null : () => unawaited(_pickSender(sender, addresses)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: Row(
              children: [
                Text(
                  '发件人',
                  style: theme.textTheme.bodyMedium?.copyWith(color: labelColor),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    sender,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: valueColor,
                    ),
                  ),
                ),
                SizedBox(
                  width: 48,
                  height: 48,
                  child: Icon(
                    Icons.arrow_drop_down,
                    color:
                        disabled
                            ? theme.disabledColor
                            : colors.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFields(ThemeData theme, ColorScheme colors) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: _maxContentWidth),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_senderAddress case final sender?) ...[
              _buildSenderRow(context, sender),
              const Divider(height: 1, indent: 16, endIndent: 16),
            ],
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                controller: _toController,
                enabled: !_sending,
                autocorrect: false,
                keyboardType: TextInputType.emailAddress,
                textInputAction: TextInputAction.next,
                decoration: _flatDecoration(
                  labelText: '收件人',
                  hintText: '多个地址用逗号分隔',
                  suffixIcon: IconButton(
                    tooltip: _showCcBcc ? '收起抄送和密送' : '展开抄送和密送',
                    onPressed:
                        _sending
                            ? null
                            : () => setState(() => _showCcBcc = !_showCcBcc),
                    icon: Icon(
                      _showCcBcc ? Icons.expand_less : Icons.expand_more,
                    ),
                  ),
                ),
              ),
            ),
            const Divider(height: 1, indent: 16, endIndent: 16),
            if (_showCcBcc) ...[
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: TextField(
                  controller: _ccController,
                  enabled: !_sending,
                  autocorrect: false,
                  keyboardType: TextInputType.emailAddress,
                  textInputAction: TextInputAction.next,
                  decoration: _flatDecoration(labelText: '抄送'),
                ),
              ),
              const Divider(height: 1, indent: 16, endIndent: 16),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: TextField(
                  controller: _bccController,
                  enabled: !_sending,
                  autocorrect: false,
                  keyboardType: TextInputType.emailAddress,
                  textInputAction: TextInputAction.next,
                  decoration: _flatDecoration(labelText: '密送'),
                ),
              ),
              const Divider(height: 1, indent: 16, endIndent: 16),
            ],
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                controller: _subjectController,
                enabled: !_sending,
                textInputAction: TextInputAction.next,
                decoration: _flatDecoration(labelText: '主题'),
              ),
            ),
            const Divider(height: 1, indent: 16, endIndent: 16),
            if (_attachments.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${_attachments.length} 个附件 · ${formatFileSize(_totalAttachmentBytes).isEmpty ? '0 B' : formatFileSize(_totalAttachmentBytes)} / 15 MB',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (
                          var index = 0;
                          index < _attachments.length;
                          index++
                        )
                          InputChip(
                            label: Text(_attachmentLabel(_attachments[index])),
                            deleteButtonTooltipMessage: '移除附件',
                            onDeleted:
                                _sending
                                    ? null
                                    : () => _removeAttachment(index),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              const Divider(height: 1, indent: 16, endIndent: 16),
            ],
            if (_error != null) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                child: MailInlineErrorBanner(message: _error!),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildBodyField() {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: _maxContentWidth),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 240),
            child: TextField(
              controller: _bodyController,
              enabled: !_sending,
              expands: true,
              minLines: null,
              maxLines: null,
              keyboardType: TextInputType.multiline,
              textAlignVertical: TextAlignVertical.top,
              decoration: _flatDecoration(
                hintText: '撰写邮件正文…',
                contentPadding: const EdgeInsets.symmetric(vertical: 8),
              ),
            ),
          ),
        ),
      ),
    );
  }

  static InputDecoration _flatDecoration({
    String? labelText,
    String? hintText,
    Widget? suffixIcon,
    EdgeInsetsGeometry contentPadding = const EdgeInsets.symmetric(
      vertical: 14,
    ),
  }) {
    return InputDecoration(
      labelText: labelText,
      hintText: hintText,
      suffixIcon: suffixIcon,
      filled: false,
      contentPadding: contentPadding,
      border: InputBorder.none,
      enabledBorder: InputBorder.none,
      focusedBorder: InputBorder.none,
      disabledBorder: InputBorder.none,
      errorBorder: InputBorder.none,
      focusedErrorBorder: InputBorder.none,
    );
  }

  static String _attachmentLabel(OutgoingAttachment attachment) {
    final size = formatFileSize(attachment.size);
    return size.isEmpty ? attachment.name : '${attachment.name}  $size';
  }

  static String _formatAddresses(List<MailAddress> addresses) {
    return addresses.map(_formatAddress).join(', ');
  }

  static String _formatAddress(MailAddress address) {
    final name = address.name?.trim() ?? '';
    return name.isEmpty ? address.address : '$name <${address.address}>';
  }
}
