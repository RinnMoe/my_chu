import 'package:flutter/material.dart';

import '../../services/mail/mail_models.dart';
import '../../widgets/adaptive_confirmation_dialog.dart';

String formatMailDate(DateTime? date, {DateTime? now}) {
  if (date == null) return '';
  final local = date.toLocal();
  final current = now ?? DateTime.now();
  final today = DateTime(current.year, current.month, current.day);
  final yesterday = today.subtract(const Duration(days: 1));
  final target = DateTime(local.year, local.month, local.day);
  String two(int value) => value.toString().padLeft(2, '0');
  if (target == today) return '${two(local.hour)}:${two(local.minute)}';
  if (target == yesterday) return '昨天';
  if (local.year == current.year) return '${local.month}月${local.day}日';
  return '${local.year}/${local.month}/${local.day}';
}

String formatMailFullDate(DateTime? date, {DateTime? now}) {
  if (date == null) return '';
  final local = date.toLocal();
  final current = now ?? DateTime.now();
  final today = DateTime(current.year, current.month, current.day);
  final yesterday = today.subtract(const Duration(days: 1));
  final target = DateTime(local.year, local.month, local.day);
  String two(int value) => value.toString().padLeft(2, '0');
  final time = '${two(local.hour)}:${two(local.minute)}';
  if (target == today) return '今天 $time';
  if (target == yesterday) return '昨天 $time';
  if (local.year == current.year) {
    return '${local.month}月${local.day}日 $time';
  }
  return '${local.year}年${local.month}月${local.day}日 $time';
}

String formatFileSize(int bytes) {
  if (bytes <= 0) return '';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

IconData mailFolderIcon(MailFolderRole role) => switch (role) {
  MailFolderRole.inbox => Icons.inbox_outlined,
  MailFolderRole.sent => Icons.send_outlined,
  MailFolderRole.drafts => Icons.drafts_outlined,
  MailFolderRole.trash => Icons.delete_outline,
  MailFolderRole.junk => Icons.report_gmailerrorred_outlined,
  MailFolderRole.archive => Icons.archive_outlined,
  MailFolderRole.other => Icons.folder_outlined,
};

class MailListTile extends StatelessWidget {
  final MailHeader header;
  final bool selected;
  final bool isOutgoingFolder;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  const MailListTile({
    super.key,
    required this.header,
    required this.onTap,
    this.onLongPress,
    this.selected = false,
    this.isOutgoingFolder = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final unread = !header.isRead;
    final peer =
        isOutgoingFolder
            ? (header.to.isEmpty
                ? '无收件人'
                : '收件人：${header.to.map((address) => address.displayName).join('、')}')
            : (header.from?.displayName ?? '未知发件人');
    final initial =
        isOutgoingFolder
            ? (header.to.isEmpty ? '?' : header.to.first.initial)
            : (header.from?.initial ?? '?');

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: Material(
        color: selected ? colors.secondaryContainer : Colors.transparent,
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          onLongPress: onLongPress,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _Avatar(
                  label: initial,
                  highlighted: unread,
                  selected: selected,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              peer,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                color:
                                    selected
                                        ? colors.onSecondaryContainer
                                        : colors.onSurface,
                                fontWeight:
                                    unread ? FontWeight.w700 : FontWeight.w500,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            formatMailDate(header.date),
                            style: theme.textTheme.labelSmall?.copyWith(
                              color:
                                  selected
                                      ? colors.onSecondaryContainer
                                      : unread
                                      ? colors.primary
                                      : colors.onSurfaceVariant,
                              fontWeight:
                                  unread ? FontWeight.w700 : FontWeight.w400,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              header.displaySubject,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodyLarge?.copyWith(
                                color:
                                    selected
                                        ? colors.onSecondaryContainer
                                        : unread
                                        ? colors.onSurface
                                        : colors.onSurfaceVariant,
                                fontWeight:
                                    unread ? FontWeight.w600 : FontWeight.w400,
                              ),
                            ),
                          ),
                          if (header.hasAttachments) ...[
                            const SizedBox(width: 6),
                            Semantics(
                              label: '含附件',
                              child: Icon(
                                Icons.attach_file,
                                size: 16,
                                color:
                                    selected
                                        ? colors.onSecondaryContainer
                                        : colors.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Avatar extends StatelessWidget {
  final String label;
  final bool highlighted;
  final bool selected;

  const _Avatar({
    required this.label,
    required this.highlighted,
    required this.selected,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Container(
          width: 40,
          height: 40,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color:
                highlighted
                    ? colors.primaryContainer
                    : colors.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text(
            label,
            style: theme.textTheme.titleMedium?.copyWith(
              color:
                  highlighted
                      ? colors.onPrimaryContainer
                      : colors.onSurfaceVariant,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        if (highlighted)
          Positioned(
            top: -2,
            right: -2,
            child: Semantics(
              label: '未读',
              child: Container(
                width: 10,
                height: 10,
                decoration: BoxDecoration(
                  color: colors.primary,
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: selected ? colors.secondaryContainer : colors.surface,
                    width: 1.5,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

void showMailSnackBar(
  BuildContext context,
  String message, {
  SnackBarAction? action,
}) {
  if (!context.mounted) return;
  ScaffoldMessenger.of(context)
    ..clearSnackBars()
    ..showSnackBar(SnackBar(content: Text(message), action: action));
}

String mailSentFeedbackMessage(MailSendResult result) =>
    result.sentCopyStored ? '已发送' : '已发送，未保存到已发送文件夹';

Future<bool> confirmPermanentMailDelete(BuildContext context) async =>
    await showAdaptiveConfirmationDialog(
      context,
      title: '永久删除邮件？',
      message: '删除后将无法恢复。',
      confirmLabel: '永久删除',
      destructive: true,
    ) ==
    true;

class MailInlineErrorBanner extends StatelessWidget {
  final String message;

  const MailInlineErrorBanner({super.key, required this.message});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Semantics(
      liveRegion: true,
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: colors.errorContainer,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.error_outline, size: 20, color: colors.onErrorContainer),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                message,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onErrorContainer,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class MailUnreadBadge extends StatelessWidget {
  final int count;
  final bool selected;

  const MailUnreadBadge({
    super.key,
    required this.count,
    this.selected = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: selected ? colors.surface : colors.primaryContainer,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        '$count',
        style: theme.textTheme.labelSmall?.copyWith(
          color: selected ? colors.primary : colors.onPrimaryContainer,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}
