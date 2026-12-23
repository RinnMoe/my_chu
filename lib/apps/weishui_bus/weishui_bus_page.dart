import 'dart:async';

import 'package:flutter/material.dart';

import '../../capabilities/east8_time.dart';
import '../../widgets/adaptive_feedback.dart';
import 'weishui_bus_schedule.dart';

const _pageTitle = '渭水专线巴士';
const _scheduleNotice = '具体时间以实际为准。';
const _emptyLabel = '暂无数据';
const _weekdayNames = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];

typedef WeishuiBusTimetableLoader = Future<WeishuiBusTimetable> Function();

class WeishuiBusPage extends StatefulWidget {
  const WeishuiBusPage({super.key, this.loader, this.clock});

  final WeishuiBusTimetableLoader? loader;
  final DateTime Function()? clock;

  @override
  State<WeishuiBusPage> createState() => _WeishuiBusPageState();
}

class _WeishuiBusPageState extends State<WeishuiBusPage> {
  late Future<WeishuiBusTimetable> _timetable;
  late DateTime _now;
  String? _selectedRouteId;
  final Map<String, bool> _expandedOverrides = {};
  Timer? _refreshTimer;

  DateTime _currentTime() => (widget.clock ?? east8Now)();

  @override
  void initState() {
    super.initState();
    _now = _currentTime();
    _timetable = _loadTimetable();
    _scheduleNextRefresh();
  }

  @override
  void didUpdateWidget(covariant WeishuiBusPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.loader != widget.loader) {
      _timetable = _loadTimetable();
    }
    if (oldWidget.clock != widget.clock) {
      _now = _currentTime();
      _scheduleNextRefresh();
    }
  }

  void _scheduleNextRefresh() {
    _refreshTimer?.cancel();
    final instantNow = east8WallClockToUtcInstant(_now);
    final nextMinute = DateTime.utc(
      _now.year,
      _now.month,
      _now.day,
      _now.hour,
      _now.minute + 1,
    );
    final delay = east8WallClockToUtcInstant(nextMinute).difference(instantNow);
    _refreshTimer = Timer(
      (delay.isNegative ? Duration.zero : delay) +
          const Duration(milliseconds: 20),
      () {
        if (!mounted) return;
        setState(() => _now = _currentTime());
        _scheduleNextRefresh();
      },
    );
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    super.dispose();
  }

  Future<WeishuiBusTimetable> _loadTimetable() {
    final loader = widget.loader;
    return loader == null ? WeishuiBusTimetable.load() : loader();
  }

  void _retry() {
    setState(() {
      _timetable = _loadTimetable();
    });
  }

  List<_DisplayPanel> _buildPanels(WeishuiBusRoute route) {
    final panels = <_DisplayPanel>[
      for (final group in route.serviceDays)
        _DisplayPanel(
          keyId: '${route.id}:${group.label}',
          label: group.label,
          firstWeekday: group.weekdays.reduce((a, b) => a < b ? a : b),
          weekdays: group.weekdays,
          departures: group.departures,
        ),
    ];

    final covered = <int>{for (final p in panels) ...p.weekdays};
    final missing = <int>[
      for (var day = DateTime.monday; day <= DateTime.sunday; day++)
        if (!covered.contains(day)) day,
    ];
    for (var i = 0; i < missing.length;) {
      final start = i;
      while (i + 1 < missing.length && missing[i + 1] == missing[i] + 1) {
        i++;
      }
      final run = missing.sublist(start, i + 1);
      final label =
          run.length == 1
              ? _weekdayNames[run.first - 1]
              : '${_weekdayNames[run.first - 1]}至${_weekdayNames[run.last - 1]}';
      panels.add(
        _DisplayPanel(
          keyId: '${route.id}:$label',
          label: label,
          firstWeekday: run.first,
          weekdays: run,
          departures: const [],
        ),
      );
      i++;
    }

    panels.sort((a, b) => a.firstWeekday.compareTo(b.firstWeekday));
    return panels;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text(_pageTitle)),
      body: SafeArea(
        top: false,
        child: FutureBuilder<WeishuiBusTimetable>(
          future: _timetable,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const AdaptiveLoadingState(label: '正在加载时刻表');
            }
            if (snapshot.hasError || !snapshot.hasData) {
              return AdaptiveErrorState(title: '无法读取时刻表', onRetry: _retry);
            }
            return _buildContent(context, snapshot.requireData);
          },
        ),
      ),
    );
  }

  Widget _buildContent(BuildContext context, WeishuiBusTimetable timetable) {
    final route = timetable.routes.firstWhere(
      (candidate) => candidate.id == _selectedRouteId,
      orElse: () => timetable.routes.first,
    );
    final colors = Theme.of(context).colorScheme;
    final nowMinutes = _now.hour * 60 + _now.minute;
    final panels = _buildPanels(route);

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SegmentedButton<String>(
                showSelectedIcon: false,
                style: SegmentedButton.styleFrom(
                  minimumSize: const Size(0, 44),
                ),
                segments: [
                  for (final item in timetable.routes)
                    ButtonSegment(value: item.id, label: Text(item.origin)),
                ],
                selected: {route.id},
                onSelectionChanged: (selection) {
                  if (selection.isEmpty) return;
                  setState(() => _selectedRouteId = selection.first);
                },
              ),
              const SizedBox(height: 12),
              Text(
                '${route.displayName} · $_scheduleNotice',
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
              ),
              const SizedBox(height: 12),
              for (var i = 0; i < panels.length; i++) ...[
                _ServiceDayCard(
                  panel: panels[i],
                  expanded:
                      _expandedOverrides[panels[i].keyId] ??
                      panels[i].weekdays.contains(_now.weekday),
                  nextDeparture: _nextDepartureFor(
                    panels[i],
                    _now.weekday,
                    nowMinutes,
                  ),
                  onToggle: () {
                    final current =
                        _expandedOverrides[panels[i].keyId] ??
                        panels[i].weekdays.contains(_now.weekday);
                    setState(() {
                      _expandedOverrides[panels[i].keyId] = !current;
                    });
                  },
                ),
                if (i < panels.length - 1) const SizedBox(height: 12),
              ],
            ],
          ),
        ),
      ),
    );
  }

  int? _nextDepartureFor(_DisplayPanel panel, int weekday, int nowMinutes) {
    if (!panel.weekdays.contains(weekday)) return null;
    for (final minutes in panel.departures) {
      if (minutes >= nowMinutes) return minutes;
    }
    return null;
  }
}

class _DisplayPanel {
  const _DisplayPanel({
    required this.keyId,
    required this.label,
    required this.firstWeekday,
    required this.weekdays,
    required this.departures,
  });

  final String keyId;
  final String label;
  final int firstWeekday;
  final List<int> weekdays;
  final List<int> departures;
}

class _ServiceDayCard extends StatelessWidget {
  const _ServiceDayCard({
    required this.panel,
    required this.expanded,
    required this.nextDeparture,
    required this.onToggle,
  });

  final _DisplayPanel panel;
  final bool expanded;
  final int? nextDeparture;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final departures = panel.departures;
    final summary =
        departures.isEmpty
            ? _emptyLabel
            : '${formatWeishuiBusTime(departures.first)}–'
                '${formatWeishuiBusTime(departures.last)} · ${departures.length} 班';

    return Card(
      semanticContainer: false,
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: onToggle,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              child: Row(
                children: [
                  Expanded(
                    child: Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 12,
                      runSpacing: 4,
                      children: [
                        Text(panel.label, style: theme.textTheme.titleMedium),
                        Text(
                          summary,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colors.onSurfaceVariant,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Icon(
                    expanded ? Icons.expand_less : Icons.expand_more,
                    color: colors.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
          if (expanded) ...[
            Divider(height: 1, color: colors.outlineVariant),
            Padding(
              padding: const EdgeInsets.all(16),
              child:
                  departures.isEmpty
                      ? Text(
                        _emptyLabel,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      )
                      : Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          for (final minutes in departures)
                            _TimeChip(
                              minutes: minutes,
                              isNext: minutes == nextDeparture,
                            ),
                        ],
                      ),
            ),
          ],
        ],
      ),
    );
  }
}

class _TimeChip extends StatelessWidget {
  const _TimeChip({required this.minutes, required this.isNext});

  final int minutes;
  final bool isNext;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final text = formatWeishuiBusTime(minutes);

    if (!isNext) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
        child: Text(
          text,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: colors.onSurface,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      );
    }

    return Semantics(
      label: '$text，下一班',
      child: ExcludeSemantics(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: colors.primaryContainer,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            text,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: colors.onPrimaryContainer,
              fontWeight: FontWeight.w700,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ),
    );
  }
}
