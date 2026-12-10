import 'package:flutter/material.dart';

import '../../widgets/app_bottom_sheet.dart';
import '../../widgets/app_selection.dart';
import 'classroom_player_shared.dart';

/// Fullscreen keeps the video visible beside a compact settings dialog.
Future<T?> showClassroomPlayerViewSettings<T>({
  required BuildContext context,
  required bool fullscreen,
  required WidgetBuilder builder,
}) => showClassroomPlayerSheet<T>(
  context: context,
  fullscreen: fullscreen,
  title: '画面与布局',
  icon: Icons.view_quilt_outlined,
  key: const ValueKey('classroom-view-settings'),
  builder: builder,
);

/// Body shell shared by the player pop-ups: a bottom sheet on the page and a
/// dark anchored dialog in fullscreen so the video stays visible.
Future<T?> showClassroomPlayerSheet<T>({
  required BuildContext context,
  required bool fullscreen,
  required String title,
  required IconData icon,
  required WidgetBuilder builder,
  Key? key,
}) {
  if (!fullscreen) {
    return showAppBottomSheet<T>(
      context: context,
      builder:
          (context) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AppSheetHeader(title: title),
              Flexible(child: builder(context)),
            ],
          ),
    );
  }
  final fullscreenTheme = buildClassroomFullscreenTheme(context);
  return showDialog<T>(
    context: context,
    barrierColor: Colors.black26,
    builder:
        (context) => Theme(
          data: fullscreenTheme,
          child: Builder(
            builder:
                (context) => Dialog(
                  alignment: Alignment.bottomLeft,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                  ),
                  backgroundColor: fullscreenTheme.colorScheme.surfaceContainer
                      .withValues(alpha: .96),
                  insetPadding: const EdgeInsets.all(12),
                  constraints: const BoxConstraints(maxWidth: 280),
                  child: SizedBox(
                    key: key,
                    width: 280,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: (MediaQuery.sizeOf(context).height - 24)
                            .clamp(0, 380),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(left: 16, right: 4),
                            child: Row(
                              children: [
                                Icon(icon, size: 16),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    title,
                                    style:
                                        Theme.of(context).textTheme.titleSmall,
                                  ),
                                ),
                                IconButton(
                                  tooltip: '关闭',
                                  onPressed: () => Navigator.pop(context),
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(Icons.close, size: 20),
                                ),
                              ],
                            ),
                          ),
                          Flexible(fit: FlexFit.loose, child: builder(context)),
                        ],
                      ),
                    ),
                  ),
                ),
          ),
        ),
  );
}

typedef ClassroomViewChoice = ({String id, String label});

enum _ViewSelection { main, secondary, audio, link }

/// Shared live/replay settings: summarize first, select a picture on demand.
class ClassroomPlayerViewSettings extends StatefulWidget {
  const ClassroomPlayerViewSettings({
    super.key,
    required this.fullscreen,
    required this.dual,
    required this.split,
    required this.mainChoices,
    required this.secondaryChoices,
    required this.mainId,
    required this.secondaryId,
    required this.onDual,
    required this.onSplit,
    required this.onMain,
    required this.onSecondary,
    required this.onSwap,
    required this.secondaryAudio,
    required this.onAudio,
    this.busy = false,
    this.error,
    this.linkChoices = const [],
    this.linkId,
    this.onLink,
  });

  final bool fullscreen, dual, split, busy, secondaryAudio;
  final List<ClassroomViewChoice> mainChoices, secondaryChoices, linkChoices;
  final String? mainId, secondaryId, linkId, error;
  final Future<void> Function(bool) onDual;
  final ValueChanged<bool> onSplit;
  final Future<bool> Function(String) onMain, onSecondary;
  final Future<void> Function() onSwap;
  final Future<void> Function(bool) onAudio;
  final Future<bool> Function(String)? onLink;

  @override
  State<ClassroomPlayerViewSettings> createState() =>
      _ClassroomPlayerViewSettingsState();
}

class _ClassroomPlayerViewSettingsState
    extends State<ClassroomPlayerViewSettings> {
  _ViewSelection? _selection;
  bool _working = false;
  String? _failure;
  bool get _busy => _working || widget.busy;

  String _label(List<ClassroomViewChoice> choices, String? id) =>
      choices.where((choice) => choice.id == id).firstOrNull?.label ?? '未选择';

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _working = true;
      _failure = null;
    });
    try {
      await action();
    } catch (_) {
      if (mounted) setState(() => _failure = '操作失败，请重试');
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Widget _row(
    String title,
    String value,
    _ViewSelection selection,
    String key,
  ) => ListTile(
    key: ValueKey(key),
    contentPadding: EdgeInsets.zero,
    minTileHeight: 48,
    dense: true,
    title: Text(title),
    trailing: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 112),
          child: Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        const Icon(Icons.chevron_right, size: 20),
      ],
    ),
    onTap: _busy ? null : () => setState(() => _selection = selection),
  );

  Widget _controlRow(String title, Widget control) {
    if (MediaQuery.textScalerOf(context).scale(14) > 18) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [Text(title), const SizedBox(height: 8), control],
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(children: [Expanded(child: Text(title)), control]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final main = _label(widget.mainChoices, widget.mainId);
    final secondary = _label(widget.secondaryChoices, widget.secondaryId);
    final selection = _selection;
    final error = _failure ?? widget.error;
    final children = <Widget>[];
    if (selection != null) {
      final (title, choices, selected, action) = switch (selection) {
        _ViewSelection.main => (
          '主画面',
          widget.mainChoices,
          widget.mainId,
          widget.onMain,
        ),
        _ViewSelection.secondary => (
          '副画面',
          widget.secondaryChoices,
          widget.secondaryId,
          widget.onSecondary,
        ),
        _ViewSelection.link => (
          '播放线路',
          widget.linkChoices,
          widget.linkId,
          widget.onLink!,
        ),
        _ViewSelection.audio => (
          '声音来源',
          <ClassroomViewChoice>[
            (id: 'main', label: '主画面 · $main'),
            (id: 'secondary', label: '副画面 · $secondary'),
          ],
          widget.secondaryAudio ? 'secondary' : 'main',
          (String id) async {
            await widget.onAudio(id == 'secondary');
            return true;
          },
        ),
      };
      children.add(
        ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 16),
          leading: const Icon(Icons.arrow_back, size: 20),
          title: Text(title),
          onTap: _busy ? null : () => setState(() => _selection = null),
          key: const ValueKey('view-settings-back'),
        ),
      );
      for (final choice in choices) {
        children.add(
          AppSelectionTile(
            key: ValueKey('view-choice-${selection.name}-${choice.id}'),
            title: Text(choice.label),
            selected: selected == choice.id,
            enabled: !_busy,
            onTap: () => _run(() async {
              final ok = await action(choice.id);
              if (mounted && ok) {
                setState(() => _selection = null);
              }
            }),
          ),
        );
      }
    } else {
      if (widget.fullscreen && widget.mainChoices.length > 1) {
        children.add(
          _controlRow(
            '屏幕数量',
            SegmentedButton<bool>(
              key: const ValueKey('view-screen-count'),
              style: ButtonStyle(
                shape: WidgetStatePropertyAll(
                  RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
              ),
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: false, label: Text('单屏')),
                ButtonSegment(value: true, label: Text('双屏')),
              ],
              selected: {widget.dual},
              onSelectionChanged:
                  _busy
                      ? null
                      : (value) => _run(() => widget.onDual(value.single)),
            ),
          ),
        );
      }
      if (widget.fullscreen && widget.dual) {
        children.add(
          _controlRow(
            '布局模式',
            SegmentedButton<bool>(
              key: const ValueKey('view-layout'),
              style: ButtonStyle(
                shape: WidgetStatePropertyAll(
                  RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
              ),
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(
                  value: false,
                  icon: Icon(Icons.picture_in_picture_alt, size: 20),
                  tooltip: '大小屏',
                ),
                ButtonSegment(
                  value: true,
                  icon: RotatedBox(
                    quarterTurns: 1,
                    child: Icon(Icons.splitscreen_outlined, size: 20),
                  ),
                  tooltip: '左右屏',
                ),
              ],
              selected: {widget.split},
              onSelectionChanged:
                  _busy ? null : (value) => widget.onSplit(value.single),
            ),
          ),
        );
      }
      if (children.isNotEmpty) children.add(const Divider(height: 12));
      children.add(_row('主画面', main, _ViewSelection.main, 'view-main'));
      if (widget.fullscreen && widget.dual) {
        children.add(
          _row('副画面', secondary, _ViewSelection.secondary, 'view-secondary'),
        );
        children.add(const SizedBox(height: 8));
        children.add(
          FilledButton.tonalIcon(
            key: const ValueKey('view-swap'),
            style: FilledButton.styleFrom(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
              ),
            ),
            onPressed: _busy ? null : () => _run(widget.onSwap),
            icon: const Icon(Icons.swap_horiz, size: 20),
            label: const Text('交换主副画面'),
          ),
        );
      }
      if (widget.dual || widget.linkChoices.isNotEmpty) {
        children.add(const Divider(height: 12));
        children.add(
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              if (widget.dual)
                TextButton.icon(
                  key: const ValueKey('view-audio'),
                  icon: const Icon(Icons.volume_up_outlined, size: 18),
                  label: Text('声音 · ${widget.secondaryAudio ? secondary : main}'),
                  onPressed:
                      _busy
                          ? null
                          : () =>
                              setState(() => _selection = _ViewSelection.audio),
                ),
              if (widget.linkChoices.isNotEmpty)
                TextButton.icon(
                  key: const ValueKey('view-link'),
                  icon: const Icon(Icons.route_outlined, size: 18),
                  label: Text(_label(widget.linkChoices, widget.linkId)),
                  onPressed:
                      _busy
                          ? null
                          : () =>
                              setState(() => _selection = _ViewSelection.link),
                ),
            ],
          ),
        );
      }
    }
    if (_busy) {
      children.add(
        selection == null
            ? const LinearProgressIndicator()
            : const Padding(
              padding: EdgeInsets.symmetric(horizontal: 16),
              child: LinearProgressIndicator(),
            ),
      );
    }
    if (error != null) {
      children.add(
        Padding(
          padding: EdgeInsets.fromLTRB(
            selection == null ? 0 : 16,
            8,
            selection == null ? 0 : 16,
            0,
          ),
          child: Text(
            error,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ),
      );
    }
    return SafeArea(
      top: false,
      bottom: !widget.fullscreen,
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          selection == null ? 16 : 0,
          0,
          selection == null ? 16 : 0,
          12,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      ),
    );
  }
}
