import 'package:flutter/material.dart';

import '../../widgets/adaptive_confirmation_dialog.dart';
import '../../widgets/adaptive_feedback.dart';
import '../../widgets/app_bottom_sheet.dart';
import 'friend_schedule_format.dart';
import 'friend_schedule_store.dart';

/// Shared rename dialog used by both the friend manager and the timetable panel.
Future<String?> showRenameFriendScheduleDialog(
  BuildContext context, {
  required String currentName,
}) => showDialog<String>(
  context: context,
  builder: (_) => _RenameFriendDialog(name: currentName),
);

/// Friend list and per-friend management.
///
/// This is the only place that mutates local friend records besides import and
/// direct quick actions, so it owns rename, delete and the recovery entry point
/// for an unreadable index.
Future<void> showFriendScheduleManager(
  BuildContext context, {
  required FriendScheduleStore store,
  required Future<void> Function(String friendId, String semesterKey) onOpen,
  required Future<void> Function(String? targetFriendId) onImport,
}) => showAppBottomSheet<void>(
  context: context,
  builder:
      (_) => _ManagerSheet(store: store, onOpen: onOpen, onImport: onImport),
);

class _ManagerSheet extends StatefulWidget {
  const _ManagerSheet({
    required this.store,
    required this.onOpen,
    required this.onImport,
  });

  final FriendScheduleStore store;
  final Future<void> Function(String friendId, String semesterKey) onOpen;
  final Future<void> Function(String? targetFriendId) onImport;

  @override
  State<_ManagerSheet> createState() => _ManagerSheetState();
}

class _ManagerSheetState extends State<_ManagerSheet> {
  List<FriendScheduleFriend>? _friends;
  bool _unreadable = false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final friends = await widget.store.listFriends();
      if (!mounted) return;
      setState(() {
        _friends = friends;
        _unreadable = false;
      });
    } on FriendScheduleIndexUnreadableException {
      if (!mounted) return;
      setState(() {
        _friends = const [];
        _unreadable = true;
      });
    }
  }

  Future<void> _recover() async {
    setState(() => _busy = true);
    try {
      await widget.store.recoverFromBackup();
      await _load();
    } on FriendScheduleStoreException {
      if (mounted) {
        _showMessage('暂时无法恢复课表，请稍后重试');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _rename(FriendScheduleFriend friend) async {
    final value = await showRenameFriendScheduleDialog(
      context,
      currentName: friend.name,
    );
    if (value == null || !mounted) return;
    setState(() => _busy = true);
    try {
      await widget.store.renameFriend(friend.friendId, value);
      await _load();
    } on FriendScheduleStoreException {
      if (mounted) _showMessage('课表名称保存失败，请重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete(FriendScheduleFriend friend) async {
    final confirmed = await showAdaptiveConfirmationDialog(
      context,
      title: '删除好友课表？',
      message: '「${friend.name}」的课表及其所有学期都会从这台设备删除。如需找回，请让好友重新发送。',
      confirmLabel: '删除',
      destructive: true,
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await widget.store.deleteFriend(friend.friendId);
      await _load();
    } on FriendScheduleStoreException {
      if (mounted) _showMessage('删除失败，请重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final friends = _friends;
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AppSheetHeader(
              title: '好友课表',
              actions: [
                if (_busy)
                  const SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
              ],
            ),
            if (_unreadable)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                child: Card(
                  color: theme.colorScheme.errorContainer,
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              Icons.error_outline,
                              color: theme.colorScheme.onErrorContainer,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                '好友课表暂时无法读取',
                                style: theme.textTheme.titleSmall?.copyWith(
                                  color: theme.colorScheme.onErrorContainer,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          '可以尝试从本地备份恢复已保存的课表记录。',
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: theme.colorScheme.onErrorContainer,
                          ),
                        ),
                        const SizedBox(height: 12),
                        FilledButton(
                          onPressed: _busy ? null : _recover,
                          child: const Text('尝试恢复'),
                        ),
                      ],
                    ),
                  ),
                ),
              )
            else if (friends == null)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 32),
                child: AdaptiveLoadingState(),
              )
            else if (friends.isEmpty)
              const AdaptiveStatusState(
                icon: Icons.people_outline,
                message: '还没有保存的好友课表',
              )
            else
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  children: [
                    for (final friend in friends)
                      _FriendCard(
                        friend: friend,
                        enabled: !_busy,
                        onOpen: (semesterKey) async {
                          Navigator.of(context).pop();
                          await widget.onOpen(friend.friendId, semesterKey);
                        },
                        onRename: () => _rename(friend),
                        onDelete: () => _delete(friend),
                        onImportUpdate: () async {
                          Navigator.of(context).pop();
                          await widget.onImport(friend.friendId);
                        },
                      ),
                  ],
                ),
              ),
            const SizedBox(height: 16),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: FilledButton.icon(
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(48),
                ),
                onPressed:
                    _unreadable || _busy
                        ? null
                        : () async {
                          Navigator.of(context).pop();
                          await widget.onImport(null);
                        },
                icon: const Icon(Icons.person_add_alt_outlined),
                label: const Text('接收好友课表'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FriendCard extends StatelessWidget {
  const _FriendCard({
    required this.friend,
    required this.enabled,
    required this.onOpen,
    required this.onRename,
    required this.onDelete,
    required this.onImportUpdate,
  });

  final FriendScheduleFriend friend;
  final bool enabled;
  final Future<void> Function(String semesterKey) onOpen;
  final VoidCallback onRename;
  final VoidCallback onDelete;
  final VoidCallback onImportUpdate;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final semesters = [...friend.semesters]
      ..sort((left, right) => right.importedAt.compareTo(left.importedAt));
    if (semesters.isEmpty) return const SizedBox.shrink();
    final latest = semesters.first;
    final name = friend.name.trim();
    final initial = name.isEmpty ? '?' : String.fromCharCode(name.runes.first);
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      color: theme.colorScheme.surfaceContainerHigh,
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            enabled: enabled,
            leading: CircleAvatar(
              backgroundColor: theme.colorScheme.secondaryContainer,
              foregroundColor: theme.colorScheme.onSecondaryContainer,
              child: Text(
                initial,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: theme.colorScheme.onSecondaryContainer,
                ),
              ),
            ),
            title: Text(
              friend.name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(
              '${latest.semesterLabel} · ${latest.courseCount} 项安排',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            onTap: enabled ? () => onOpen(latest.semesterKey) : null,
            trailing: PopupMenuButton<String>(
              enabled: enabled,
              tooltip: '${friend.name}的课表选项',
              onSelected: (action) {
                switch (action) {
                  case 'rename':
                    onRename();
                  case 'update':
                    onImportUpdate();
                  case 'delete':
                    onDelete();
                }
              },
              itemBuilder:
                  (_) => [
                    const PopupMenuItem(value: 'rename', child: Text('重命名课表')),
                    const PopupMenuItem(value: 'update', child: Text('更新课表')),
                    const PopupMenuDivider(),
                    PopupMenuItem(
                      value: 'delete',
                      child: Text(
                        '删除好友课表',
                        style: TextStyle(color: theme.colorScheme.error),
                      ),
                    ),
                  ],
            ),
          ),
          if (semesters.length > 1)
            ExpansionTile(
              enabled: enabled,
              shape: const Border(),
              collapsedShape: const Border(),
              title: Text(
                '其他学期（${semesters.length - 1}）',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              children: [
                for (final semester in semesters.skip(1)) ...[
                  const Divider(height: 1, indent: 16, endIndent: 16),
                  ListTile(
                    enabled: enabled,
                    contentPadding: const EdgeInsetsDirectional.only(
                      start: 72,
                      end: 16,
                    ),
                    title: Text(semester.semesterLabel),
                    subtitle: Text('${semester.courseCount} 项安排'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: enabled ? () => onOpen(semester.semesterKey) : null,
                  ),
                ],
              ],
            ),
        ],
      ),
    );
  }
}

class _RenameFriendDialog extends StatefulWidget {
  const _RenameFriendDialog({required this.name});
  final String name;

  @override
  State<_RenameFriendDialog> createState() => _RenameFriendDialogState();
}

class _RenameFriendDialogState extends State<_RenameFriendDialog> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.name);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    if (_formKey.currentState!.validate()) {
      Navigator.of(context).pop(_controller.text.trim());
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('重命名课表'),
    content: Form(
      key: _formKey,
      child: TextFormField(
        key: const ValueKey('friend-schedule-rename'),
        controller: _controller,
        autofocus: true,
        textInputAction: TextInputAction.done,
        onFieldSubmitted: (_) => _submit(),
        maxLength: FriendScheduleLimits.maxFriendNameLength,
        decoration: const InputDecoration(labelText: '课表名称', counterText: ''),
        autovalidateMode: AutovalidateMode.onUserInteraction,
        validator:
            (value) => value == null || value.trim().isEmpty ? '请填写课表名称' : null,
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: _submit,
        child: const Text('保存'),
      ),
    ],
  );
}
