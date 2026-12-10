import 'package:flutter/material.dart';

import '../../widgets/adaptive_settings.dart';
import '../../widgets/app_bottom_sheet.dart';

enum AcademicSchedulePanelAction {
  showNonCurrent,
  hideWeekend,
  export,
  shareFriend,
  importFriend,
  manageFriend,
  addCourse,
  restoreOriginal,
  refresh,
  friendSemester,
  renameCurrentFriend,
  updateCurrentFriend,
  deleteCurrentFriend,
}

enum AcademicScheduleSourceVisualKind { personal, administrativeClass, friend }

class AcademicSchedulePanelSource {
  const AcademicSchedulePanelSource({
    required this.id,
    required this.title,
    this.subtitle,
    this.kind = AcademicScheduleSourceVisualKind.personal,
    this.enabled = true,
    this.onSelect,
  });

  final String id;
  final String title;
  final String? subtitle;
  final AcademicScheduleSourceVisualKind kind;
  final bool enabled;
  final Future<bool> Function()? onSelect;
}

class AcademicSchedulePanelItem {
  const AcademicSchedulePanelItem({
    required this.action,
    required this.icon,
    required this.title,
    this.subtitle,
    this.enabled = true,
    this.destructive = false,
    this.value,
    this.trailing,
  });

  final AcademicSchedulePanelAction action;
  final IconData icon;
  final String title;
  final String? subtitle;
  final bool enabled;
  final bool destructive;
  final bool? value;
  final Widget? trailing;
}

/// Unified timetable switcher, per-schedule settings, and friend exchange hub.
class AcademicScheduleSourceSheet extends StatefulWidget {
  const AcademicScheduleSourceSheet({
    super.key,
    required this.sources,
    required this.selectedId,
    required this.itemsFor,
    required this.friendActions,
    required this.onToggle,
  });

  final List<AcademicSchedulePanelSource> sources;
  final String selectedId;
  final List<AcademicSchedulePanelItem> Function(String sourceId) itemsFor;
  final List<AcademicSchedulePanelItem> friendActions;
  final Future<void> Function(AcademicSchedulePanelAction action) onToggle;

  @override
  State<AcademicScheduleSourceSheet> createState() =>
      _AcademicScheduleSourceSheetState();
}

class _AcademicScheduleSourceSheetState
    extends State<AcademicScheduleSourceSheet> {
  late String _selectedId = widget.selectedId;
  final _selectedCardKey = GlobalKey();
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = _selectedCardKey.currentContext;
      if (mounted && target != null) {
        Scrollable.ensureVisible(target, alignment: .5);
      }
    });
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final items = widget.itemsFor(_selectedId);
    final scale = MediaQuery.textScalerOf(context).scale(1).clamp(1.0, 1.5);
    final cardWidth = 136.0 * scale;
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.only(bottom: 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const AppSheetHeader(title: '课表'),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: SizedBox(
                  height: 3,
                  child: _busy ? const LinearProgressIndicator() : null,
                ),
              ),
              const SizedBox(height: 8),
              SingleChildScrollView(
                key: const ValueKey('academic-schedule-source-cards'),
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final source in widget.sources)
                        _SourceCard(
                          key:
                              source.id == widget.selectedId
                                  ? _selectedCardKey
                                  : null,
                          source: source,
                          width: cardWidth,
                          selected: source.id == _selectedId,
                          busy: _busy,
                          onTap: () => _run(() async {
                            final switched =
                                await source.onSelect?.call() ?? true;
                            if (mounted && switched) {
                              setState(() => _selectedId = source.id);
                            }
                          }),
                        ),
                    ],
                  ),
                ),
              ),
              if (items.isNotEmpty) ...[
                const SizedBox(height: 20),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const AppSectionHeading('当前课表'),
                      _ActionGroupCard(
                        items: items,
                        busy: _busy,
                        color: theme.colorScheme.surfaceContainerHigh,
                        onToggle:
                            (action) => _run(() => widget.onToggle(action)),
                        onSelectAction:
                            (action) => Navigator.of(context).pop(action),
                      ),
                    ],
                  ),
                ),
              ],
              if (widget.friendActions.isNotEmpty) ...[
                const SizedBox(height: 20),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const AppSectionHeading('好友课表'),
                      _ActionGroupCard(
                        items: widget.friendActions,
                        busy: _busy,
                        color: theme.colorScheme.surfaceContainerHigh,
                        onToggle:
                            (action) => _run(() => widget.onToggle(action)),
                        onSelectAction:
                            (action) => Navigator.of(context).pop(action),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _SourceCard extends StatelessWidget {
  const _SourceCard({
    super.key,
    required this.source,
    required this.width,
    required this.selected,
    required this.busy,
    required this.onTap,
  });

  final AcademicSchedulePanelSource source;
  final double width;
  final bool selected;
  final bool busy;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final foreground =
        !source.enabled
            ? theme.disabledColor
            : selected
            ? scheme.onPrimaryContainer
            : scheme.onSurface;
    final secondaryForeground =
        !source.enabled
            ? theme.disabledColor
            : selected
            ? scheme.onPrimaryContainer.withValues(alpha: 0.85)
            : scheme.onSurfaceVariant;
    final background =
        selected ? scheme.primaryContainer : scheme.surfaceContainerHigh;

    return SizedBox(
      width: width,
      child: Semantics(
        selected: selected,
        child: Card(
          margin: const EdgeInsets.only(right: 8),
          color: background,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: ValueKey('schedule-source-${source.id}'),
            onTap: !source.enabled || busy ? null : onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(child: _buildBadge(theme, selected, foreground)),
                  const SizedBox(height: 8),
                  Text(
                    source.title,
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: foreground,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    ),
                  ),
                  if (source.subtitle != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      source.subtitle!,
                      textAlign: TextAlign.center,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: secondaryForeground,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBadge(ThemeData theme, bool selected, Color foreground) {
    final scheme = theme.colorScheme;
    switch (source.kind) {
      case AcademicScheduleSourceVisualKind.personal:
        return Icon(Icons.person_outline, size: 22, color: foreground);
      case AcademicScheduleSourceVisualKind.administrativeClass:
        return Icon(Icons.groups_outlined, size: 22, color: foreground);
      case AcademicScheduleSourceVisualKind.friend:
        final trimmed = source.title.trim();
        final initial =
            trimmed.isEmpty ? '?' : String.fromCharCode(trimmed.runes.first);
        return CircleAvatar(
          radius: 13,
          backgroundColor:
              selected
                  ? scheme.onPrimaryContainer.withValues(alpha: 0.14)
                  : scheme.secondaryContainer,
          foregroundColor:
              selected ? scheme.onPrimaryContainer : scheme.onSecondaryContainer,
          child: Text(
            initial,
            style: theme.textTheme.labelMedium?.copyWith(
              fontWeight: FontWeight.w600,
              color:
                  selected
                      ? scheme.onPrimaryContainer
                      : scheme.onSecondaryContainer,
            ),
          ),
        );
    }
  }
}

class _ActionGroupCard extends StatelessWidget {
  const _ActionGroupCard({
    required this.items,
    required this.busy,
    required this.color,
    required this.onToggle,
    required this.onSelectAction,
  });

  final List<AcademicSchedulePanelItem> items;
  final bool busy;
  final Color color;
  final void Function(AcademicSchedulePanelAction action) onToggle;
  final void Function(AcademicSchedulePanelAction action) onSelectAction;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      color: color,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (index, item) in items.indexed) ...[
            if (index > 0)
              const Divider(height: 1, indent: 16, endIndent: 16),
            if (item.value != null)
              SwitchListTile.adaptive(
                key: ValueKey('schedule-action-${item.action.name}'),
                secondary: Icon(item.icon),
                title: Text(item.title),
                value: item.value!,
                onChanged:
                    busy || !item.enabled ? null : (_) => onToggle(item.action),
              )
            else
              ListTile(
                key: ValueKey('schedule-action-${item.action.name}'),
                leading: Icon(
                  item.icon,
                  color: item.destructive ? theme.colorScheme.error : null,
                ),
                title: Text(
                  item.title,
                  style:
                      item.destructive
                          ? TextStyle(color: theme.colorScheme.error)
                          : null,
                ),
                subtitle: item.subtitle == null ? null : Text(item.subtitle!),
                trailing: item.trailing,
                enabled: !busy && item.enabled,
                onTap: () => onSelectAction(item.action),
              ),
          ],
        ],
      ),
    );
  }
}
