import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/friend_schedule_transfer_service.dart';
import '../../widgets/adaptive_confirmation_dialog.dart';
import '../../widgets/adaptive_feedback.dart';
import '../../widgets/app_bottom_sheet.dart';
import '../east8_time.dart';
import 'friend_schedule_format.dart';
import 'friend_schedule_import_sheet.dart';
import 'friend_schedule_store.dart';

typedef FriendScheduleDocumentBuilder = FriendScheduleDocument Function();

enum _ShareTab { send, records }

Future<FriendScheduleImportOutcome?> receiveFriendSchedule(
  BuildContext context, {
  required FriendScheduleStore store,
  String? targetFriendId,
  FriendScheduleTransferService? service,
}) async {
  final transfer = service ?? FriendScheduleTransferService();
  try {
    while (true) {
      if (!context.mounted) return null;
      final record = await showAppBottomSheet<FriendScheduleTransferRecord>(
        context: context,
        scrollBody: true,
        builder: (_) => _ReceiveSheet(service: transfer),
      );
      if (record == null || !context.mounted) return null;
      final result = await importFriendScheduleBytes(
        context,
        bytes: utf8.encode(encodeFriendSchedule(record.document)),
        store: store,
        targetFriendId: targetFriendId,
      );
      if (result != null) {
        await transfer.finishImport(record.id);
        return result;
      }
      // Re-open the inbox when the user cancels preview so the pending copy
      // stays immediately reachable without stacking two modal sheets.
    }
  } finally {
    if (service == null) transfer.close();
  }
}

class _ReceiveSheet extends StatefulWidget {
  const _ReceiveSheet({required this.service});

  final FriendScheduleTransferService service;

  @override
  State<_ReceiveSheet> createState() => _ReceiveSheetState();
}

class _ReceiveSheetState extends State<_ReceiveSheet> {
  final _input = TextEditingController();
  final _formKey = GlobalKey<FormState>();
  List<FriendScheduleTransferRecord> _pending = [];
  List<FriendScheduleInboxItem>? _remote;
  String _queriedSender = '';
  bool _busy = false;
  String? _error;
  bool _loading = true;
  bool _loadFailed = false;
  bool get _working => _busy || _loading;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadFailed = false;
    });
    try {
      final records = await widget.service.pending();
      if (mounted) {
        setState(() => _pending = records);
      }
    } on Object {
      if (mounted) setState(() => _loadFailed = true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_working) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } on FriendScheduleTransferException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } on Object {
      if (mounted) setState(() => _error = '暂时无法完成，请稍后重试。');
    } finally {
      if (mounted) {
        await _load();
        if (mounted) setState(() => _busy = false);
      }
    }
  }

  Future<void> _open(FriendScheduleTransferRecord record) async {
    try {
      await widget.service.confirm(record.id);
    } on FriendScheduleTransferException {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('课表可先保存到本机，联网后可再次确认清理云端记录。')),
        );
      }
    }
    if (mounted) Navigator.of(context).pop(record);
  }

  Future<void> _query() async {
    if (!_formKey.currentState!.validate()) return;
    FocusScope.of(context).unfocus();
    await _run(() async {
      final sender = _input.text.trim();
      final items = await widget.service.inbox(sender);
      if (mounted) {
        setState(() {
          _queriedSender = sender;
          _remote = items;
        });
      }
    });
  }

  Future<void> _receive(FriendScheduleInboxItem item) => _run(() async {
    final record = await widget.service.receive(
      item.shareId,
      senderStudentId: _queriedSender,
      expiresAt: item.expiresAt,
    );
    if (!mounted) return;
    setState(() => _remote = null);
    await _open(record);
  });

  Future<void> _discard(FriendScheduleTransferRecord record) => _run(() async {
    final yes = await showAdaptiveConfirmationDialog(
      context,
      title: '删除这份课表？',
      message: '删除后如需重新接收，请让好友再次发送。',
      confirmLabel: '删除',
      destructive: true,
    );
    if (yes != true) return;
    await widget.service.confirm(record.id);
    await widget.service.discardReceived(record.id);
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return _TransferSheet(
      title: '接收好友课表',
      busy: _working,
      children: [
        if (_pending.isNotEmpty) ...[
          for (final record in _pending)
            _TransferRecordCard(
              icon: Icons.menu_book_outlined,
              isWarning: !record.confirmed,
              title: record.document.semesterLabel,
              statusLabel: record.confirmed ? '未保存' : '待确认',
              details: '${record.document.courseCount} 项安排',
              actions: [
                TextButton(
                  onPressed: _working ? null : () => _discard(record),
                  style: TextButton.styleFrom(
                    foregroundColor: theme.colorScheme.error,
                  ),
                  child: const Text('删除'),
                ),
                FilledButton.tonalIcon(
                  key: ValueKey('friend-share-pending-${record.id}'),
                  onPressed: _working ? null : () => _run(() => _open(record)),
                  icon: const Icon(Icons.bookmark_add_outlined),
                  label: Text(record.confirmed ? '保存课表' : '继续接收'),
                ),
              ],
            ),
          const SizedBox(height: 12),
        ],
        Form(
          key: _formKey,
          child: _StudentIdField(
            fieldKey: const ValueKey('friend-share-sender'),
            controller: _input,
            enabled: !_working,
            helperText: '请好友先发送到你的学号',
            textInputAction: TextInputAction.search,
            onChanged: (_) => setState(() => _remote = null),
            onSubmitted: _query,
          ),
        ),
        const SizedBox(height: 16),
        FilledButton.icon(
          key: const ValueKey('friend-share-receive'),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
          onPressed: _working ? null : _query,
          icon: const Icon(Icons.search),
          label: const Text('查找课表'),
        ),
        if (_error != null) _TransferErrorBanner(message: _error!),
        if (_remote != null) ...[
          const SizedBox(height: 16),
          if (_remote!.isEmpty)
            Card(
              color: theme.colorScheme.surfaceContainerHigh,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Row(
                  children: [
                    Icon(
                      Icons.search_off_outlined,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        '未找到来自 $_queriedSender 的课表，请核对学号或让好友重发',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            )
          else
            for (final item in _remote!)
              _TransferRecordCard(
                icon: Icons.download_outlined,
                title: '来自 $_queriedSender',
                statusLabel: '可接收',
                details: _expiryLabel(item.expiresAt),
                actions: [
                  FilledButton.tonalIcon(
                    key: ValueKey('friend-share-remote-${item.shareId}'),
                    onPressed: _working ? null : () => _receive(item),
                    icon: const Icon(Icons.download_outlined),
                    label: const Text('接收课表'),
                  ),
                ],
              ),
        ],
        if (_loadFailed)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: _working ? null : _load,
                icon: const Icon(Icons.refresh),
                label: const Text('已接收的课表未能显示，点此重试'),
              ),
            ),
          ),
      ],
    );
  }
}

Future<void> shareFriendScheduleOnline(
  BuildContext context, {
  FriendScheduleDocument? document,
  FriendScheduleDocumentBuilder? buildDocument,
  String? sourceId,
  String? semesterLabel,
  int? courseCount,
  required bool Function() identityValid,
  FriendScheduleTransferService? service,
}) async {
  assert(
    document != null || buildDocument != null,
    'Provide either a fixed document or a document builder.',
  );
  final transfer = service ?? FriendScheduleTransferService();
  try {
    await showAppBottomSheet<void>(
      context: context,
      scrollBody: true,
      builder:
          (_) => _ShareOnlineSheet(
            service: transfer,
            document: document,
            buildDocument: buildDocument,
            sourceId: sourceId ?? document!.sourceId,
            semesterLabel: semesterLabel ?? document!.semesterLabel,
            courseCount: courseCount ?? document!.courseCount,
            identityValid: identityValid,
          ),
    );
  } finally {
    if (service == null) transfer.close();
  }
}

class _ShareOnlineSheet extends StatefulWidget {
  const _ShareOnlineSheet({
    required this.service,
    this.document,
    this.buildDocument,
    required this.sourceId,
    required this.semesterLabel,
    required this.courseCount,
    required this.identityValid,
  });

  final FriendScheduleTransferService service;
  final FriendScheduleDocument? document;
  final FriendScheduleDocumentBuilder? buildDocument;
  final String sourceId;
  final String semesterLabel;
  final int courseCount;
  final bool Function() identityValid;

  @override
  State<_ShareOnlineSheet> createState() => _ShareOnlineSheetState();
}

class _ShareOnlineSheetState extends State<_ShareOnlineSheet> {
  final _recipient = TextEditingController();
  final _formKey = GlobalKey<FormState>();
  List<FriendScheduleOutgoingShare> _saved = [];
  String? _ownStudentId;
  _ShareTab _tab = _ShareTab.send;
  bool _busy = false;
  bool _loading = true;
  bool _loadFailed = false;
  String? _error;
  bool get _working => _busy || _loading;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _recipient.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadFailed = false;
    });
    try {
      final results = await Future.wait<Object?>([
        widget.service.outgoing(sourceId: widget.sourceId),
        widget.service.currentStudentId(),
      ]);
      if (mounted) {
        setState(() {
          _saved = results[0]! as List<FriendScheduleOutgoingShare>;
          _ownStudentId = results[1] as String?;
        });
      }
    } on Object {
      if (mounted) setState(() => _loadFailed = true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_working) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (!widget.identityValid()) {
        throw const FriendScheduleTransferException('state_changed');
      }
      await action();
    } on FriendScheduleTransferException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } on Object {
      if (mounted) setState(() => _error = '操作未完成，请稍后重试。');
    } finally {
      if (mounted) {
        await _load();
        if (mounted) setState(() => _busy = false);
      }
    }
  }

  Future<void> _publish(String id) async {
    if (!widget.identityValid()) {
      throw const FriendScheduleTransferException('state_changed');
    }
    final created = await widget.service.publish(id);
    if (!widget.identityValid()) {
      await widget.service.revoke(created.id);
      throw const FriendScheduleTransferException('state_changed');
    }
    if (mounted) {
      setState(() {
        _saved = [created, ..._saved.where((record) => record.id != id)];
      });
    }
  }

  Future<void> _send() async {
    if (!_formKey.currentState!.validate()) return;
    FocusScope.of(context).unfocus();
    var published = false;
    await _run(() async {
      final document = widget.buildDocument?.call() ?? widget.document!;
      final prepared = await widget.service.prepare(
        document,
        recipientStudentId: _recipient.text.trim(),
      );
      if (!mounted) return;
      setState(() {
        _saved = [prepared, ..._saved];
        _recipient.clear();
        _tab = _ShareTab.records;
      });
      await _publish(prepared.id);
      published = true;
    });
    if (published && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已发送，提醒好友在 24 小时内接收')),
      );
    }
  }

  Future<void> _withdraw(FriendScheduleOutgoingShare record) => _run(() async {
    final yes = await showAdaptiveConfirmationDialog(
      context,
      title: '撤回这次分享？',
      message: '好友将无法再接收这次分享，已经保存的课表不受影响。',
      confirmLabel: '撤回',
      destructive: true,
    );
    if (yes != true) return;
    await widget.service.revoke(record.id);
    if (mounted) {
      setState(() => _saved.removeWhere((item) => item.id == record.id));
    }
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ownId = _ownStudentId;
    final helper =
        ownId == null
            ? '对方输入你的学号接收，24 小时内有效'
            : '对方输入你的学号（$ownId）接收，24 小时内有效';
    return _TransferSheet(
      title: '分享我的课表',
      busy: _working,
      children: [
        SizedBox(
          width: double.infinity,
          child: SegmentedButton<_ShareTab>(
            key: const ValueKey('friend-share-tabs'),
            showSelectedIcon: false,
            segments: [
              const ButtonSegment(
                value: _ShareTab.send,
                label: Text('发送课表', maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
              ButtonSegment(
                value: _ShareTab.records,
                label: Text(
                  _saved.isEmpty ? '分享记录' : '分享记录 (${_saved.length})',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
            selected: {_tab},
            onSelectionChanged:
                (selection) => setState(() {
                  _tab = selection.single;
                  _error = null;
                }),
          ),
        ),
        const SizedBox(height: 16),
        if (_tab == _ShareTab.send) ...[
          Card(
            color: theme.colorScheme.surfaceContainerHigh,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Row(
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: theme.colorScheme.primaryContainer,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(
                      Icons.calendar_month_outlined,
                      size: 20,
                      color: theme.colorScheme.onPrimaryContainer,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.semesterLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${widget.courseCount} 项安排',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          Form(
            key: _formKey,
            child: _StudentIdField(
              fieldKey: const ValueKey('friend-share-recipient'),
              controller: _recipient,
              enabled: !_working,
              helperText: helper,
              textInputAction: TextInputAction.send,
              onSubmitted: _send,
            ),
          ),
          if (_error != null) _TransferErrorBanner(message: _error!),
          const SizedBox(height: 16),
          FilledButton.icon(
            key: const ValueKey('friend-share-send'),
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
            onPressed: _working ? null : _send,
            icon: const Icon(Icons.send_outlined),
            label: const Text('发送课表'),
          ),
        ] else ...[
          if (_error != null) ...[
            _TransferErrorBanner(message: _error!),
            const SizedBox(height: 12),
          ],
          if (_loadFailed)
            Card(
              color: theme.colorScheme.surfaceContainerHigh,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Row(
                  children: [
                    Icon(
                      Icons.error_outline,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 12),
                    const Expanded(child: Text('分享记录加载失败')),
                    TextButton(
                      onPressed: _working ? null : _load,
                      child: const Text('重试'),
                    ),
                  ],
                ),
              ),
            )
          else if (_saved.isEmpty && !_loading)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: AdaptiveStatusState(
                icon: Icons.history_outlined,
                message: '暂无分享记录',
                action: FilledButton.tonalIcon(
                  onPressed:
                      () => setState(() {
                        _tab = _ShareTab.send;
                        _error = null;
                      }),
                  icon: const Icon(Icons.send_outlined),
                  label: const Text('去发送'),
                ),
              ),
            )
          else
            for (final record in _saved)
              _TransferRecordCard(
                icon:
                    record.expiresAt == null
                        ? Icons.schedule
                        : Icons.check_circle_outline,
                isWarning: record.expiresAt == null,
                title:
                    '${record.expiresAt == null ? '发给' : '已发给'} ${record.recipientStudentId}',
                statusLabel: record.expiresAt == null ? '未完成' : '待领取',
                details:
                    record.expiresAt == null
                        ? '上传未完成，可重试发送'
                        : _expiryLabel(record.expiresAt!),
                actions: [
                  TextButton(
                    key: ValueKey('friend-share-withdraw-${record.id}'),
                    onPressed: _working ? null : () => _withdraw(record),
                    style: TextButton.styleFrom(
                      foregroundColor: theme.colorScheme.error,
                    ),
                    child: const Text('撤回分享'),
                  ),
                  if (record.expiresAt == null)
                    FilledButton.tonalIcon(
                      key: ValueKey('friend-share-retry-${record.id}'),
                      onPressed:
                          _working
                              ? null
                              : () => _run(() => _publish(record.id)),
                      icon: const Icon(Icons.refresh),
                      label: const Text('重试发送'),
                    ),
                ],
              ),
        ],
      ],
    );
  }
}

class _StudentIdField extends StatelessWidget {
  const _StudentIdField({
    required this.fieldKey,
    required this.controller,
    required this.enabled,
    required this.helperText,
    required this.textInputAction,
    required this.onSubmitted,
    this.onChanged,
  });

  final Key fieldKey;
  final TextEditingController controller;
  final bool enabled;
  final String helperText;
  final TextInputAction textInputAction;
  final VoidCallback onSubmitted;
  final ValueChanged<String>? onChanged;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<TextEditingValue>(
    valueListenable: controller,
    builder:
        (_, value, _) => TextFormField(
          key: fieldKey,
          controller: controller,
          enabled: enabled,
          maxLength: 20,
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          onChanged: onChanged,
          autocorrect: false,
          enableSuggestions: false,
          textInputAction: textInputAction,
          onFieldSubmitted: (_) => onSubmitted(),
          validator: _studentIdError,
          decoration: InputDecoration(
            labelText: '好友学号',
            counterText: '',
            helperText: helperText,
            helperMaxLines: 3,
            suffixIcon:
                value.text.isEmpty
                    ? null
                    : IconButton(
                      tooltip: '清除',
                      onPressed:
                          enabled
                              ? () {
                                controller.clear();
                                onChanged?.call('');
                              }
                              : null,
                      icon: const Icon(Icons.clear),
                    ),
          ),
        ),
  );
}

class _TransferErrorBanner extends StatelessWidget {
  const _TransferErrorBanner({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Semantics(
        liveRegion: true,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: theme.colorScheme.errorContainer,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                Icons.error_outline,
                size: 18,
                color: theme.colorScheme.onErrorContainer,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  message,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onErrorContainer,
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

String? _studentIdError(String? value) {
  final id = value?.trim() ?? '';
  if (id.isEmpty) return '请输入好友学号';
  return FriendScheduleTransferService.isStudentId(id) ? null : '请检查学号是否填写完整';
}

String _expiryLabel(DateTime expires) {
  final time = expires.toUtc().add(east8Offset);
  final hour = time.hour.toString().padLeft(2, '0');
  final minute = time.minute.toString().padLeft(2, '0');
  return '${time.month}月${time.day}日 $hour:$minute 到期';
}

class _TransferSheet extends StatelessWidget {
  const _TransferSheet({
    required this.title,
    required this.busy,
    required this.children,
  });

  final String title;
  final bool busy;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => SafeArea(
    top: false,
    child: Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppSheetHeader(title: title),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  height: 3,
                  child: busy ? const LinearProgressIndicator() : null,
                ),
                const SizedBox(height: 8),
                ...children,
              ],
            ),
          ),
        ],
      ),
    ),
  );
}

class _TransferRecordCard extends StatelessWidget {
  const _TransferRecordCard({
    required this.icon,
    required this.title,
    required this.statusLabel,
    required this.details,
    required this.actions,
    this.isWarning = false,
  });

  final IconData icon;
  final String title;
  final String statusLabel;
  final String details;
  final List<Widget> actions;
  final bool isWarning;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final badgeBackground =
        isWarning ? scheme.errorContainer : scheme.primaryContainer;
    final badgeForeground =
        isWarning ? scheme.onErrorContainer : scheme.onPrimaryContainer;
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      color: scheme.surfaceContainerHigh,
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: badgeBackground,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(icon, size: 20, color: badgeForeground),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            title,
                            style: theme.textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          _StatusChip(
                            label: statusLabel,
                            background: badgeBackground,
                            foreground: badgeForeground,
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        details,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: 8,
              runSpacing: 8,
              children: actions,
            ),
          ],
        ),
      ),
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({
    required this.label,
    required this.background,
    required this.foreground,
  });

  final String label;
  final Color background;
  final Color foreground;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
    decoration: BoxDecoration(
      color: background,
      borderRadius: BorderRadius.circular(8),
    ),
    child: Text(
      label,
      style: Theme.of(context).textTheme.labelSmall?.copyWith(
        color: foreground,
        fontWeight: FontWeight.w600,
      ),
    ),
  );
}
