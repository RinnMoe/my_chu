import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../capabilities/academic_schedule/academic_schedule_appearance.dart';
import '../capabilities/academic_schedule/academic_schedule_cell_colors.dart';
import '../capabilities/academic_schedule/academic_schedule_store.dart';
import '../capabilities/desktop_widgets/desktop_widget_bridge.dart';
import '../capabilities/desktop_widgets/desktop_widget_models.dart';
import '../capabilities/desktop_widgets/desktop_widget_preferences.dart';
import '../services/logging/logger.dart';
import '../widgets/adaptive_feedback.dart';
import '../widgets/adaptive_settings.dart';

class DesktopWidgetSettingsPage extends StatefulWidget {
  const DesktopWidgetSettingsPage({
    super.key,
    this.transparentWallpaperBackdrop = false,
    this.initialKind = DesktopWidgetKind.today,
  });

  final bool transparentWallpaperBackdrop;
  final DesktopWidgetKind initialKind;

  @override
  State<DesktopWidgetSettingsPage> createState() =>
      _DesktopWidgetSettingsPageState();
}

class _DesktopWidgetSettingsPageState extends State<DesktopWidgetSettingsPage> {
  late final PageController _pageController;
  late int _pageIndex;
  bool _loading = true;
  bool _saving = false;
  double? _draggingOpacity;
  DesktopWidgetPreferences _prefs = const DesktopWidgetPreferences();
  AcademicSchedulePalette _schedulePalette = AcademicSchedulePalette.classic;

  @override
  void initState() {
    super.initState();
    _pageIndex = widget.initialKind.index;
    _pageController = PageController(initialPage: _pageIndex);
    AcademicScheduleDisplayPreferences.revision.addListener(
      _onScheduleAppearanceChanged,
    );
    unawaited(_load());
  }

  @override
  void dispose() {
    AcademicScheduleDisplayPreferences.revision.removeListener(
      _onScheduleAppearanceChanged,
    );
    _pageController.dispose();
    super.dispose();
  }

  void _onScheduleAppearanceChanged() {
    unawaited(_reloadScheduleAppearance());
  }

  Future<void> _reloadScheduleAppearance() async {
    try {
      final appearance = await AcademicScheduleAppearanceStore.read();
      if (!mounted) return;
      setState(() => _schedulePalette = appearance.palette);
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
    }
  }

  Future<void> _load() async {
    try {
      final results = await Future.wait([
        DesktopWidgetPreferencesStore.read(),
        AcademicScheduleAppearanceStore.read(),
      ]);
      if (!mounted) return;
      setState(() {
        _prefs = results[0] as DesktopWidgetPreferences;
        _schedulePalette = (results[1] as AcademicScheduleAppearance).palette;
        _loading = false;
      });
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  Future<void> _save(DesktopWidgetPreferences next) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await DesktopWidgetPreferencesStore.save(next);
      if (widget.transparentWallpaperBackdrop) {
        unawaited(DesktopWidgetBridge.notifyPreferencesChanged());
      }
      if (mounted) setState(() => _prefs = next);
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('保存失败，请重试')));
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    const kinds = [
      (kind: DesktopWidgetKind.today, label: '今日课表'),
      (kind: DesktopWidgetKind.upcoming, label: '近日课程'),
      (kind: DesktopWidgetKind.week, label: '周课表'),
    ];
    final selectedKind = kinds[_pageIndex].kind;
    final effectiveOpacity = _draggingOpacity ?? _prefs.backgroundOpacity;
    final surface = theme.colorScheme.surface;

    return Scaffold(
      backgroundColor:
          widget.transparentWallpaperBackdrop ? Colors.transparent : surface,
      appBar: AppBar(
        backgroundColor: surface,
        leading:
            widget.transparentWallpaperBackdrop
                ? IconButton(
                  icon: const BackButtonIcon(),
                  tooltip: MaterialLocalizations.of(context).backButtonTooltip,
                  onPressed: () => SystemNavigator.pop(),
                )
                : null,
        title: const Text('桌面小组件'),
      ),
      body:
          _loading
              ? ColoredBox(
                color: surface,
                child: const AdaptiveLoadingState(),
              )
              : Column(
                children: [
                  ColoredBox(
                    color: surface,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                      child: Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 728),
                          child: SizedBox(
                            width: double.infinity,
                            child: SegmentedButton<int>(
                              showSelectedIcon: false,
                              segments: [
                                for (var i = 0; i < kinds.length; i++)
                                  ButtonSegment(
                                    value: i,
                                    label: Text(kinds[i].label),
                                  ),
                              ],
                              selected: {_pageIndex},
                              onSelectionChanged: (selection) {
                                final idx = selection.single;
                                setState(() => _pageIndex = idx);
                                unawaited(
                                  _pageController.animateToPage(
                                    idx,
                                    duration: const Duration(milliseconds: 220),
                                    curve: Curves.easeOutCubic,
                                  ),
                                );
                              },
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  SizedBox(
                    height: 256,
                    child: PageView.builder(
                      controller: _pageController,
                      onPageChanged: (idx) {
                        if (mounted) setState(() => _pageIndex = idx);
                      },
                      itemCount: kinds.length,
                      itemBuilder: (context, index) {
                        final item = kinds[index];
                        return Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: Center(
                            child: _WidgetPreviewCard(
                              kind: item.kind,
                              paletteId: _schedulePalette.id,
                              showWeekend: _prefs.showWeekend,
                              backgroundOpacity: effectiveOpacity,
                              transparentWallpaperBackdrop:
                                  widget.transparentWallpaperBackdrop,
                              dark: dark,
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  Expanded(
                    child: Material(
                      color: surface,
                      borderRadius:
                          widget.transparentWallpaperBackdrop
                              ? const BorderRadius.vertical(
                                top: Radius.circular(24),
                              )
                              : BorderRadius.zero,
                      clipBehavior: Clip.antiAlias,
                      child: Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 760),
                          child: ListView(
                            padding: const EdgeInsets.fromLTRB(0, 16, 0, 32),
                            children: [
                              AdaptiveSettingsSection(
                                title: '外观',
                                margin: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                ),
                                children: [
                                  Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                      16,
                                      12,
                                      16,
                                      8,
                                    ),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            Text(
                                              '背景不透明度',
                                              style: theme.textTheme.bodyLarge,
                                            ),
                                            const Spacer(),
                                            Text(
                                              '${(effectiveOpacity * 100).round()}%',
                                              style: theme.textTheme.bodyMedium
                                                  ?.copyWith(
                                                    color:
                                                        theme
                                                            .colorScheme
                                                            .onSurfaceVariant,
                                                  ),
                                            ),
                                          ],
                                        ),
                                        Slider(
                                          value: effectiveOpacity,
                                          min: 0.0,
                                          max: 1.0,
                                          divisions: 20,
                                          onChanged:
                                              _saving
                                                  ? null
                                                  : (value) => setState(
                                                    () =>
                                                        _draggingOpacity =
                                                            value,
                                                  ),
                                          onChangeEnd: (value) {
                                            setState(
                                              () => _draggingOpacity = null,
                                            );
                                            unawaited(
                                              _save(
                                                _prefs.copyWith(
                                                  backgroundOpacity: value,
                                                ),
                                              ),
                                            );
                                          },
                                        ),
                                      ],
                                    ),
                                  ),
                                  SwitchListTile(
                                    title: const Text('兼容模式'),
                                    value: _prefs.compatibilityMode,
                                    onChanged:
                                        _saving
                                            ? null
                                            : (enabled) => unawaited(
                                              _save(
                                                _prefs.copyWith(
                                                  compatibilityMode: enabled,
                                                ),
                                              ),
                                            ),
                                  ),
                                ],
                              ),
                              if (selectedKind == DesktopWidgetKind.today ||
                                  selectedKind == DesktopWidgetKind.week) ...[
                                const SizedBox(height: 20),
                                AdaptiveSettingsSection(
                                  title:
                                      selectedKind == DesktopWidgetKind.today
                                          ? '今日课表'
                                          : '周课表',
                                  margin: const EdgeInsets.symmetric(
                                    horizontal: 16,
                                  ),
                                  children: [
                                    if (selectedKind == DesktopWidgetKind.today)
                                      SwitchListTile(
                                        title: const Text('预告明日课程'),
                                        value: _prefs.showTomorrowWhenDone,
                                        onChanged:
                                            (enabled) => unawaited(
                                              _save(
                                                _prefs.copyWith(
                                                  showTomorrowWhenDone: enabled,
                                                ),
                                              ),
                                            ),
                                      ),
                                    if (selectedKind == DesktopWidgetKind.week)
                                      SwitchListTile(
                                        title: const Text('显示周六日'),
                                        value: _prefs.showWeekend,
                                        onChanged:
                                            (enabled) => unawaited(
                                              _save(
                                                _prefs.copyWith(
                                                  showWeekend: enabled,
                                                ),
                                              ),
                                            ),
                                      ),
                                  ],
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
    );
  }
}

class _WidgetPreviewCard extends StatelessWidget {
  const _WidgetPreviewCard({
    required this.kind,
    required this.paletteId,
    required this.showWeekend,
    required this.backgroundOpacity,
    required this.transparentWallpaperBackdrop,
    required this.dark,
  });

  final DesktopWidgetKind kind;
  final String paletteId;
  final bool showWeekend;
  final double backgroundOpacity;
  final bool transparentWallpaperBackdrop;
  final bool dark;

  @override
  Widget build(BuildContext context) {
    final bg = dark ? const Color(0xFF181A1E) : const Color(0xFFF7F8FC);
    final rawCard = dark ? const Color(0xFF22252B) : const Color(0xFFFFFFFF);
    final div = dark ? const Color(0xFF353A44) : const Color(0xFFD3D8E4);
    final primary = dark ? const Color(0xFFA9C7F2) : const Color(0xFF0A5CAD);
    final rawPrimaryContainer =
        dark ? const Color(0xFF1E3A5F) : const Color(0xFFE5EEFF);
    final onPrimaryContainer =
        dark ? const Color(0xFFE5EEFF) : const Color(0xFF001E3B);
    final onSurface = dark ? const Color(0xFFE6E8EE) : const Color(0xFF1A1C1E);
    final muted = dark ? const Color(0xFFA2A7B2) : const Color(0xFF5B5E66);
    final softCards = backgroundOpacity < 0.99;
    final card =
        softCards
            ? rawCard.withValues(
              alpha: (0.45 + backgroundOpacity * 0.55).clamp(0.45, 1.0),
            )
            : rawCard;
    final primaryContainer =
        softCards
            ? rawPrimaryContainer.withValues(
              alpha: (0.55 + backgroundOpacity * 0.45).clamp(0.55, 1.0),
            )
            : rawPrimaryContainer;
    final surfaceTint = bg.withValues(alpha: backgroundOpacity);
    final palette = AcademicSchedulePalette.values.firstWhere(
      (item) => item.id == paletteId,
      orElse: () => AcademicSchedulePalette.classic,
    );
    final appearance = AcademicScheduleAppearance(palette: palette);
    final colors = [
      for (var slot = 0; slot < 5; slot++)
        academicScheduleCellColors(slot, dark: dark, appearance: appearance),
    ];

    final cardBody = switch (kind) {
      DesktopWidgetKind.today => _buildToday(
        card: card,
        primary: primary,
        primaryContainer: primaryContainer,
        onPrimaryContainer: onPrimaryContainer,
        onSurface: onSurface,
        muted: muted,
        colors: colors,
      ),
      DesktopWidgetKind.upcoming => _buildUpcoming(
        card: card,
        div: div,
        primary: primary,
        onSurface: onSurface,
        muted: muted,
        colors: colors,
      ),
      DesktopWidgetKind.week => FittedBox(
        fit: BoxFit.contain,
        child: SizedBox(
          width: 344,
          height: 322,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: _buildWeek(
              div: div,
              primary: primary,
              onSurface: onSurface,
              muted: muted,
              colors: colors,
            ),
          ),
        ),
      ),
    };

    return Container(
      width: double.infinity,
      height: kind == DesktopWidgetKind.upcoming ? 176 : 232,
      constraints: BoxConstraints(
        maxWidth: kind == DesktopWidgetKind.week ? 248 : 316,
      ),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(22),
        border: Border.all(
          color:
              transparentWallpaperBackdrop
                  ? Colors.white.withValues(alpha: dark ? 0.22 : 0.6)
                  : div,
        ),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(21),
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (!transparentWallpaperBackdrop)
              CustomPaint(painter: _CheckerboardPainter(dark: dark)),
            Container(
              padding:
                  kind == DesktopWidgetKind.week
                      ? EdgeInsets.zero
                      : const EdgeInsets.all(14),
              color: surfaceTint,
              child: cardBody,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildToday({
    required Color card,
    required Color primary,
    required Color primaryContainer,
    required Color onPrimaryContainer,
    required Color onSurface,
    required Color muted,
    required List<AcademicScheduleCellColors> colors,
  }) {
    Widget row({
      required String name,
      required String meta,
      required String start,
      required String end,
      required AcademicScheduleCellColors slot,
      bool ongoing = false,
    }) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: ongoing ? primaryContainer : card,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            Container(
              width: 3.5,
              height: 30,
              decoration: BoxDecoration(
                color: slot.foreground,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: ongoing ? onPrimaryContainer : onSurface,
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      if (ongoing) ...[
                        const SizedBox(width: 4),
                        Text(
                          '上课中',
                          style: TextStyle(
                            color: primary,
                            fontSize: 10,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    meta,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: ongoing ? primary : muted,
                      fontSize: 10.5,
                    ),
                  ),
                ],
              ),
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  start,
                  style: TextStyle(
                    color: ongoing ? onPrimaryContainer : onSurface,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                Text(
                  end,
                  style: TextStyle(
                    color: ongoing ? primary : muted,
                    fontSize: 10,
                  ),
                ),
              ],
            ),
          ],
        ),
      );
    }

    return Column(
      children: [
        Row(
          children: [
            Text(
              '9.28 周一',
              style: TextStyle(
                color: onSurface,
                fontSize: 13.5,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(width: 6),
            Text('第5周', style: TextStyle(color: muted, fontSize: 11)),
            const Spacer(),
            Text('剩3门', style: TextStyle(color: muted, fontSize: 11)),
            const SizedBox(width: 6),
            Icon(Icons.tune_rounded, size: 15, color: muted),
          ],
        ),
        const SizedBox(height: 10),
        row(
          name: '数据库原理',
          meta: '修远楼 3302 · 第1–2节',
          start: '08:30',
          end: '10:05',
          slot: colors[0],
          ongoing: true,
        ),
        const SizedBox(height: 7),
        row(
          name: '线性代数 II',
          meta: '鸿远楼 2201 · 第3–4节',
          start: '10:25',
          end: '12:00',
          slot: colors[1],
        ),
        const SizedBox(height: 7),
        row(
          name: '数据结构',
          meta: '明远楼 1302 · 第5–6节',
          start: '14:00',
          end: '15:35',
          slot: colors[2],
        ),
      ],
    );
  }

  Widget _buildUpcoming({
    required Color card,
    required Color div,
    required Color primary,
    required Color onSurface,
    required Color muted,
    required List<AcademicScheduleCellColors> colors,
  }) {
    Widget mini(String name, String sub, AcademicScheduleCellColors slot) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        decoration: BoxDecoration(
          color: card,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: [
            Container(
              width: 3,
              height: 22,
              decoration: BoxDecoration(
                color: slot.foreground,
                borderRadius: BorderRadius.circular(1.5),
              ),
            ),
            const SizedBox(width: 7),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: onSurface,
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    sub,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: muted, fontSize: 9.5),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    return Column(
      children: [
        Row(
          children: [
            Text(
              '第5周',
              style: TextStyle(
                color: onSurface,
                fontSize: 13.5,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '9.28–9.29',
                style: TextStyle(color: muted, fontSize: 11),
              ),
            ),
            Icon(Icons.tune_rounded, size: 15, color: muted),
          ],
        ),
        const SizedBox(height: 10),
        Expanded(
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          '今天',
                          style: TextStyle(
                            color: primary,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          '9.28',
                          style: TextStyle(color: muted, fontSize: 10),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    mini('数据库原理', '08:30 修远楼', colors[0]),
                    const SizedBox(height: 5),
                    mini('线性代数 II', '10:25 鸿远楼', colors[1]),
                  ],
                ),
              ),
              Container(
                width: 1,
                margin: const EdgeInsets.symmetric(horizontal: 8),
                color: div,
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          '明天',
                          style: TextStyle(
                            color: muted,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          '9.29',
                          style: TextStyle(color: muted, fontSize: 10),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    mini('大学物理', '10:25 明远楼', colors[2]),
                    const SizedBox(height: 5),
                    mini('专业英语', '14:00 鸿远楼', colors[3]),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildWeek({
    required Color div,
    required Color primary,
    required Color onSurface,
    required Color muted,
    required List<AcademicScheduleCellColors> colors,
  }) {
    final days =
        showWeekend
            ? const [
              ('一', '9/28'),
              ('二', '9/29'),
              ('三', '9/30'),
              ('四', '10/1'),
              ('五', '10/2'),
              ('六', '10/3'),
              ('日', '10/4'),
            ]
            : const [
              ('一', '9/28'),
              ('二', '9/29'),
              ('三', '9/30'),
              ('四', '10/1'),
              ('五', '10/2'),
            ];

    const periodHeight = 52.0;
    const sectionGap = 6.0;
    double periodTop(int period) {
      final gaps = period > 8 ? 2 : (period > 4 ? 1 : 0);
      return (period - 1) * periodHeight + gaps * sectionGap;
    }

    const periodTimes = [
      ('08:30', '09:15'),
      ('09:20', '10:05'),
      ('10:25', '11:10'),
      ('11:15', '12:00'),
      ('14:00', '14:45'),
      ('14:50', '15:35'),
      ('15:55', '16:40'),
      ('16:45', '17:30'),
      ('19:00', '19:45'),
      ('19:50', '20:35'),
      ('20:40', '21:25'),
    ];

    Widget block(
      int start,
      int end,
      String name,
      String loc,
      AcademicScheduleCellColors slot,
    ) {
      final top = periodTop(start) + 1.5;
      final height = periodTop(end) + periodHeight - 1.5 - top;
      return Positioned(
        left: 1.5,
        right: 1.5,
        top: top,
        height: height,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 3),
          decoration: BoxDecoration(
            color: slot.background.withValues(
              alpha: backgroundOpacity < 0.99 ? 0.88 : 1.0,
            ),
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: slot.border, width: 0.75),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: Center(
                  child: Text(
                    formatDesktopWidgetWeekCellText(name),
                    maxLines: 2,
                    textAlign: TextAlign.center,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: slot.foreground,
                      fontSize: showWeekend ? 9.5 : 10.5,
                      fontWeight: FontWeight.w600,
                      height: 1.15,
                    ),
                  ),
                ),
              ),
              if (loc.isNotEmpty)
                Text(
                  formatDesktopWidgetWeekCellText(loc),
                  maxLines: 2,
                  textAlign: TextAlign.center,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: slot.foreground,
                    fontSize: showWeekend ? 8.0 : 8.5,
                    height: 1.1,
                  ),
                ),
            ],
          ),
        ),
      );
    }

    return Column(
      children: [
        Row(
          children: [
            Text(
              '第5周',
              style: TextStyle(
                color: onSurface,
                fontSize: 14,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '9.28–10.4',
                style: TextStyle(color: muted, fontSize: 11),
              ),
            ),
            Icon(Icons.tune_rounded, size: 15, color: muted),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            SizedBox(
              width: 34,
              child: Text(
                '9月',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: muted,
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            for (var i = 0; i < days.length; i++)
              Expanded(
                child: Column(
                  children: [
                    Text(
                      days[i].$1,
                      style: TextStyle(
                        color: i == 0 ? primary : muted,
                        fontSize: 10,
                        fontWeight: i == 0 ? FontWeight.w700 : FontWeight.w400,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5,
                        vertical: 1.5,
                      ),
                      decoration: BoxDecoration(
                        color: i == 0 ? primary : Colors.transparent,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        days[i].$2,
                        style: TextStyle(
                          color: i == 0 ? Colors.white : muted,
                          fontSize: 9,
                          fontWeight:
                              i == 0 ? FontWeight.w700 : FontWeight.w400,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
        const SizedBox(height: 4),
        Expanded(
          child: SingleChildScrollView(
            child: SizedBox(
              height: periodHeight * 11 + sectionGap * 2,
              child: Stack(
                children: [
                  for (final p in const [4, 8])
                    Positioned(
                      left: 34,
                      right: 0,
                      top: periodTop(p) + periodHeight + sectionGap / 2,
                      height: 1,
                      child: ColoredBox(color: div),
                    ),
                  Row(
                    children: [
                      SizedBox(
                        width: 34,
                        child: Stack(
                          children: [
                            for (var p = 1; p <= 11; p++)
                              Positioned(
                                left: 0,
                                right: 0,
                                top: periodTop(p),
                                height: periodHeight,
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Text(
                                      '$p',
                                      style: TextStyle(
                                        color: onSurface,
                                        fontSize: 9.5,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    Text(
                                      periodTimes[p - 1].$1,
                                      style: TextStyle(
                                        color: muted,
                                        fontSize: 7.5,
                                        height: 1.05,
                                      ),
                                    ),
                                    Text(
                                      periodTimes[p - 1].$2,
                                      style: TextStyle(
                                        color: muted,
                                        fontSize: 7.5,
                                        height: 1.05,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                      ),
                      for (var i = 0; i < days.length; i++)
                        Expanded(
                          child: Stack(
                            children: [
                              if (i == 0) ...[
                                block(1, 2, '高等数学 II', 'WM1403', colors[0]),
                                block(5, 6, '大学英语', 'WM2201', colors[1]),
                              ] else if (i == 1) ...[
                                block(3, 4, '程序设计基础', 'WH1302', colors[3]),
                              ] else if (i == 2) ...[
                                block(1, 2, '大学物理 II', 'WM1205', colors[2]),
                                block(7, 8, '体育与健康', '田径场', colors[4]),
                              ] else if (i == 3) ...[
                                block(5, 6, '物理实验', '实验楼', colors[1]),
                              ] else if (i == 4) ...[
                                block(3, 4, '高等数学 II', 'WM1403', colors[0]),
                              ],
                            ],
                          ),
                        ),
                    ],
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

class _CheckerboardPainter extends CustomPainter {
  const _CheckerboardPainter({required this.dark});

  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    const cell = 10.0;
    final evenPaint =
        Paint()
          ..color = dark ? const Color(0xFF1F2229) : const Color(0xFFFFFFFF);
    final oddPaint =
        Paint()
          ..color = dark ? const Color(0xFF282C34) : const Color(0xFFEAECEF);
    canvas.drawRect(Offset.zero & size, evenPaint);
    for (var y = 0.0, row = 0; y < size.height; y += cell, row++) {
      for (var x = (row.isOdd ? cell : 0.0); x < size.width; x += cell * 2) {
        canvas.drawRect(Rect.fromLTWH(x, y, cell, cell), oddPaint);
      }
    }
  }

  @override
  bool shouldRepaint(_CheckerboardPainter oldDelegate) =>
      oldDelegate.dark != dark;
}
