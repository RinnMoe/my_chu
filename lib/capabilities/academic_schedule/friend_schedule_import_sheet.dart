import 'package:flutter/material.dart';

import '../../services/logging/logger.dart';
import '../../widgets/app_bottom_sheet.dart';
import 'friend_schedule_format.dart';
import 'friend_schedule_store.dart';
import 'friend_schedule_validator.dart';

class FriendScheduleImportOutcome {
  const FriendScheduleImportOutcome({
    required this.friendId,
    required this.semesterKey,
    required this.name,
    required this.kind,
  });

  final String friendId;
  final String semesterKey;
  final String name;
  final FriendScheduleImportPlanKind kind;
}

/// Validates, previews and commits the received snapshot to the local store.
Future<FriendScheduleImportOutcome?> importFriendScheduleBytes(
  BuildContext context, {
  required List<int> bytes,
  required FriendScheduleStore store,
  String? targetFriendId,
}) async {
  final validation = validateFriendScheduleBytes(bytes);
  final rejection = validation.rejection;
  if (rejection != null) {
    AppLogger.error(
      rejection,
      context: 'friend_schedule.import.rejected (${rejection.kind.name})',
    );
    await _showMessage(context, _rejectionMessage(rejection.kind));
    return null;
  }
  final document = validation.document!;

  late final FriendScheduleImportPlan plan;
  try {
    plan = await store.planImport(document, targetFriendId: targetFriendId);
  } on FriendScheduleIndexUnreadableException {
    if (!context.mounted) return null;
    await _showMessage(context, '暂时无法读取已保存的课表，请在“管理好友课表”中尝试恢复');
    return null;
  }
  if (!context.mounted) return null;

  final decision = await showAppBottomSheet<String>(
    context: context,
    scrollBody: true,
    builder: (_) => _ImportSheet(document: document, plan: plan),
  );
  if (decision == null || !context.mounted) return null;

  try {
    final result = await store.commitImport(
      document,
      plan: plan,
      name: decision,
    );
    if (!context.mounted) return null;
    return FriendScheduleImportOutcome(
      friendId: result.friendId,
      semesterKey: result.semesterKey,
      name: result.name,
      kind: result.kind,
    );
  } on FriendSchedulePlanStaleException {
    await _showMessage(context, '课表列表已更新，请重新打开这份课表');
  } on FriendScheduleQuotaExceededException {
    await _showMessage(context, '保存的课表已达上限，请先删除不需要的课表');
  } on FriendScheduleIndexUnreadableException {
    await _showMessage(context, '暂时无法读取已保存的课表，请在“管理好友课表”中尝试恢复');
  } on FriendScheduleStoreException catch (error, stackTrace) {
    AppLogger.error(
      error,
      stackTrace: stackTrace,
      context: 'friend_schedule.import.failed (${error.code})',
    );
    await _showMessage(context, '课表未能保存，请重试');
  }
  return null;
}

String _rejectionMessage(FriendScheduleRejectionKind kind) => switch (kind) {
  FriendScheduleRejectionKind.tooLarge => '这份课表内容过多，暂时无法保存',
  FriendScheduleRejectionKind.notUtf8 ||
  FriendScheduleRejectionKind.malformedJson => '这份课表无法打开，请让好友重新发送',
  FriendScheduleRejectionKind.unsupportedFormat => '这份课表无法打开，请让好友重新发送',
  FriendScheduleRejectionKind.unsupportedVersion => '请更新 MyCHU 后再接收这份课表',
  FriendScheduleRejectionKind.tooManyCourses => '这份课表内容过多，暂时无法保存',
  FriendScheduleRejectionKind.duplicateCourseId ||
  FriendScheduleRejectionKind.invalidCourse ||
  FriendScheduleRejectionKind.invalidCalendar ||
  FriendScheduleRejectionKind.invalidExportedAt ||
  FriendScheduleRejectionKind.invalidSemester ||
  FriendScheduleRejectionKind.invalidText ||
  FriendScheduleRejectionKind.invalidSourceId => '这份课表无法打开，请让好友重新发送',
};

Future<void> _showMessage(BuildContext context, String message) async {
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
}

class _ImportSheet extends StatefulWidget {
  const _ImportSheet({required this.document, required this.plan});

  final FriendScheduleDocument document;
  final FriendScheduleImportPlan plan;

  @override
  State<_ImportSheet> createState() => _ImportSheetState();
}

class _ImportSheetState extends State<_ImportSheet> {
  final _nameController = TextEditingController();
  bool _submitted = false;

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  void _confirm() {
    final name = _nameController.text.trim();
    if (widget.plan.kind == FriendScheduleImportPlanKind.newFriend &&
        name.isEmpty) {
      setState(() => _submitted = true);
      return;
    }
    Navigator.of(context).pop(name);
  }

  String _titleForPlan() {
    final friendName = widget.plan.existingFriendName;
    return switch (widget.plan.kind) {
      FriendScheduleImportPlanKind.newFriend => '保存好友课表',
      FriendScheduleImportPlanKind.duplicate =>
        friendName == null ? '这份课表已保存' : '「$friendName」已保存此课表',
      FriendScheduleImportPlanKind.replaceSemester =>
        friendName == null ? '更新好友课表' : '更新「$friendName」',
      FriendScheduleImportPlanKind.newSemester =>
        friendName == null ? '添加好友学期' : '为「$friendName」添加学期',
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final document = widget.document;
    final plan = widget.plan;
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AppSheetHeader(title: _titleForPlan()),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Card(
                    color: theme.colorScheme.surfaceContainerHigh,
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            document.semesterLabel,
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 10),
                          if (plan.kind ==
                              FriendScheduleImportPlanKind.replaceSemester) ...[
                            Text(
                              '本次收到',
                              style: theme.textTheme.labelMedium?.copyWith(
                                color: theme.colorScheme.primary,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 4),
                          ],
                          _InfoLine(
                            label: '课程',
                            value: '${document.courseCount} 项安排',
                          ),
                          _InfoLine(
                            label: '分享于',
                            value: formatFriendScheduleDisplayTime(
                              document.exportedAt,
                            ),
                          ),
                          if (plan.kind ==
                              FriendScheduleImportPlanKind.replaceSemester) ...[
                            const Divider(height: 20),
                            Text(
                              '当前已保存',
                              style: theme.textTheme.labelMedium?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 4),
                            _InfoLine(
                              label: '课程',
                              value: '${plan.oldCourseCount ?? 0} 项安排',
                            ),
                            _InfoLine(
                              label: '分享于',
                              value: formatFriendScheduleDisplayTime(
                                plan.oldExportedAt ?? document.exportedAt,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                  if (plan.kind ==
                      FriendScheduleImportPlanKind.replaceSemester) ...[
                    const SizedBox(height: 12),
                    const _NoticeBanner(
                      icon: Icons.info_outline,
                      text: '将替换此学期的已保存课表，其他学期保留。',
                    ),
                  ],
                  if (plan.kind ==
                      FriendScheduleImportPlanKind.newSemester) ...[
                    const SizedBox(height: 12),
                    _NoticeBanner(
                      icon: Icons.library_add_outlined,
                      text:
                          '将新增一个学期，保留已有 ${plan.existingSemesterCount} 个学期。',
                    ),
                  ],
                  if (plan.kind == FriendScheduleImportPlanKind.newFriend) ...[
                    const SizedBox(height: 12),
                    TextField(
                      key: const ValueKey('friend-schedule-name'),
                      controller: _nameController,
                      maxLength: FriendScheduleLimits.maxFriendNameLength,
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) => _confirm(),
                      decoration: InputDecoration(
                        labelText: '课表名称',
                        hintText: '例如：室友小李',
                        helperText: '名称只在这台设备上显示',
                        helperMaxLines: 2,
                        counterText: '',
                        errorText:
                            _submitted && _nameController.text.trim().isEmpty
                                ? '请填写课表名称'
                                : null,
                      ),
                      onChanged: (_) {
                        if (_submitted) setState(() {});
                      },
                    ),
                  ],
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size.fromHeight(44),
                          ),
                          onPressed: () => Navigator.of(context).pop(),
                          child: const Text('取消'),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: FilledButton(
                          style: FilledButton.styleFrom(
                            minimumSize: const Size.fromHeight(44),
                          ),
                          onPressed: _confirm,
                          child: Text(switch (plan.kind) {
                            FriendScheduleImportPlanKind.duplicate => '查看课表',
                            FriendScheduleImportPlanKind.replaceSemester =>
                              '更新课表',
                            FriendScheduleImportPlanKind.newSemester => '添加学期',
                            FriendScheduleImportPlanKind.newFriend => '保存课表',
                          }),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _NoticeBanner extends StatelessWidget {
  const _NoticeBanner({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: theme.colorScheme.onSurfaceVariant),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _InfoLine extends StatelessWidget {
  const _InfoLine({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 64,
            child: Text(
              label,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          Expanded(child: Text(value, style: theme.textTheme.bodyMedium)),
        ],
      ),
    );
  }
}
