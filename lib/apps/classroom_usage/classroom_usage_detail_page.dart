import 'package:flutter/material.dart';

import '../../capabilities/east8_time.dart';
import '../../services/host_auth_state.dart';
import '../../services/logging/logger.dart';
import '../../services/reliability_event.dart';
import '../../services/user_error_message.dart';
import '../../theme/app_palette.dart';
import '../../widgets/adaptive_feedback.dart';
import '../../widgets/campus_auth_boundary.dart';
import '../../widgets/campus_auth_refresh.dart';
import 'classroom_usage_models.dart';
import 'classroom_usage_service.dart';

typedef ClassroomSpaceEventsLoader =
    Future<List<RoomOccupancyEvent>> Function({
      required String spaceId,
      required String startDate,
      String? endDate,
    });

/// 单教室占用时段详情页：按日展示课程、预约与考试占用时段。
class ClassroomOccupancyPage extends StatefulWidget {
  final RoomUsageItem room;
  final DateTime? initialDate;
  final ClassroomSpaceEventsLoader? eventsLoader;
  final DateTime Function()? nowProvider;

  const ClassroomOccupancyPage({
    super.key,
    required this.room,
    this.initialDate,
    this.eventsLoader,
    this.nowProvider,
  });

  @override
  State<ClassroomOccupancyPage> createState() => _ClassroomOccupancyPageState();
}

class _ClassroomOccupancyPageState extends State<ClassroomOccupancyPage>
    with CampusAuthRefresh<ClassroomOccupancyPage> {
  late DateTime _today;
  late DateTime _selectedDate;
  List<RoomOccupancyEvent> _events = const [];
  Object? _error;
  bool _loading = true;
  int _generation = 0;
  String? _accountKey;

  @override
  void initState() {
    super.initState();
    final now = (widget.nowProvider ?? east8Now)();
    _today = DateTime(now.year, now.month, now.day);
    final init = widget.initialDate ?? _today;
    _selectedDate = DateTime(init.year, init.month, init.day);
    _accountKey = HostAuthState.snapshot.value.accountKey;
    HostAuthState.snapshot.addListener(_handleAccountChange);
    _loadEvents(clearExisting: true);
  }

  @override
  void dispose() {
    HostAuthState.snapshot.removeListener(_handleAccountChange);
    super.dispose();
  }

  void _handleAccountChange() {
    final accountKey = HostAuthState.snapshot.value.accountKey;
    if (_accountKey == accountKey) return;
    _accountKey = accountKey;
    ++_generation;
    setState(() {
      _events = const [];
      _error = null;
      _loading = accountKey != null;
    });
  }

  @override
  Future<void> onCampusAuthChanged() => _loadEvents(clearExisting: false);

  Future<void> _loadEvents({required bool clearExisting}) async {
    if (campusAuthGuest) {
      setState(() => _loading = false);
      return;
    }
    if (!mounted) return;
    final generation = ++_generation;
    final dateText = _formatIsoDate(_selectedDate);
    setState(() {
      if (clearExisting) _events = const [];
      _loading = true;
      _error = null;
    });
    try {
      final loader = widget.eventsLoader ?? ClassroomUsageService.fetchSpaceEvents;
      final events = await loader(
        spaceId: widget.room.id,
        startDate: dateText,
        endDate: dateText,
      );
      if (!mounted || generation != _generation) return;
      setState(() {
        _events = events;
        _loading = false;
      });
    } catch (error, diagnosticStack) {
      if (!mounted || generation != _generation) {
        AppLogger.error(
          error,
          stackTrace: diagnosticStack,
          context: UserOperationId.classroomUsage.key,
        );
        return;
      }
      logUserFacingError(
        UserErrorContext.network,
        error,
        stackTrace: diagnosticStack,
        operationId: UserOperationId.classroomUsage,
      );
      if (_events.isNotEmpty) {
        setState(() => _loading = false);
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(_detailErrorMessage(error))));
        return;
      }
      setState(() {
        _error = error;
        _loading = false;
      });
    }
  }

  void _selectDate(DateTime date) {
    final normalized = DateTime(date.year, date.month, date.day);
    if (_isSameDay(normalized, _selectedDate)) return;
    setState(() => _selectedDate = normalized);
    _loadEvents(clearExisting: true);
  }

  Future<void> _pickOtherDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _selectedDate,
      firstDate: _today.subtract(const Duration(days: 30)),
      lastDate: _today.add(const Duration(days: 180)),
    );
    if (picked != null && mounted) {
      _selectDate(picked);
    }
  }

  @override
  Widget build(BuildContext context) {
    final room = widget.room;
    final summary = _roomSummary(room);

    return Scaffold(
      appBar: AppBar(title: Text(room.name)),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (summary != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: Text(
                summary,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          _buildDateStrip(context),
          const Divider(height: 1),
          Expanded(
            child: CampusProtectedContent(
              title: room.name,
              icon: Icons.meeting_room_outlined,
              builder: (_) => _buildBody(context),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDateStrip(BuildContext context) {
    final quickDates = [
      for (var i = 0; i < 7; i++) _today.add(Duration(days: i)),
    ];
    final includesSelected = quickDates.any(
      (date) => _isSameDay(date, _selectedDate),
    );
    final displayDates = [if (!includesSelected) _selectedDate, ...quickDates];

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 8, 8),
      child: Row(
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final date in displayDates)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        label: Text(_chipDateLabel(date)),
                        selected: _isSameDay(date, _selectedDate),
                        onSelected: (_) => _selectDate(date),
                      ),
                    ),
                ],
              ),
            ),
          ),
          IconButton(
            tooltip: '选择其他日期',
            onPressed: _pickOtherDate,
            icon: const Icon(Icons.calendar_month_outlined),
          ),
        ],
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final theme = Theme.of(context);
    if (_loading && _events.isEmpty) {
      final skeletonColor = theme.colorScheme.surfaceContainerHigh;
      return ListView.builder(
        padding: const EdgeInsets.all(16),
        itemCount: 4,
        itemBuilder:
            (_, _) => Container(
              height: 88,
              margin: const EdgeInsets.only(bottom: 10),
              decoration: BoxDecoration(
                color: skeletonColor,
                borderRadius: BorderRadius.circular(16),
              ),
            ),
      );
    }
    if (_error != null && _events.isEmpty) {
      return AdaptiveErrorState(
        title: _detailErrorMessage(_error!),
        onRetry: () => _loadEvents(clearExisting: false),
      );
    }
    if (_events.isEmpty) {
      return const AdaptiveStatusState(
        icon: Icons.event_available_outlined,
        message: '当日全天无占用',
      );
    }

    final list = ListView.separated(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      itemCount: _events.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (context, index) => _OccupancyEventCard(event: _events[index]),
    );

    final refreshable = RefreshIndicator(
      onRefresh: () => _loadEvents(clearExisting: false),
      child: list,
    );
    if (!_loading) return refreshable;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const LinearProgressIndicator(minHeight: 2),
        Expanded(child: refreshable),
      ],
    );
  }

  String? _roomSummary(RoomUsageItem room) {
    final location = [
      if (room.campusName != null && room.campusName!.isNotEmpty)
        room.campusName!,
      if (room.buildingName != null && room.buildingName!.isNotEmpty)
        room.buildingName!,
    ].join(' ');
    final parts = [
      if (location.isNotEmpty) location,
      if (room.capacity != null &&
          room.capacity!.isNotEmpty &&
          room.capacity != '0')
        '可容纳 ${room.capacity} 人',
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }

  String _chipDateLabel(DateTime date) {
    final diff = date.difference(_today).inDays;
    final prefix = switch (diff) {
      0 => '今天',
      1 => '明天',
      _ => _weekdayLabel(date.weekday),
    };
    return '$prefix ${date.month}/${date.day}';
  }

  String _weekdayLabel(int weekday) => switch (weekday) {
    DateTime.monday => '周一',
    DateTime.tuesday => '周二',
    DateTime.wednesday => '周三',
    DateTime.thursday => '周四',
    DateTime.friday => '周五',
    DateTime.saturday => '周六',
    DateTime.sunday => '周日',
    _ => '',
  };

  bool _isSameDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;

  String _formatIsoDate(DateTime date) {
    final m = date.month.toString().padLeft(2, '0');
    final d = date.day.toString().padLeft(2, '0');
    return '${date.year}-$m-$d';
  }
}

class _OccupancyEventCard extends StatelessWidget {
  final RoomOccupancyEvent event;

  const _OccupancyEventCard({required this.event});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final semantic = AppSemanticColors.of(context);

    final (typeLabel, badgeBg, badgeFg) = switch (event.type) {
      RoomOccupancyEventType.timetable => (
        '课程',
        colors.primaryContainer,
        colors.onPrimaryContainer,
      ),
      RoomOccupancyEventType.booking => (
        '预约',
        semantic.warningContainer,
        semantic.warning,
      ),
      RoomOccupancyEventType.exam => (
        '考试',
        colors.errorContainer,
        colors.onErrorContainer,
      ),
      RoomOccupancyEventType.other => (
        '占用',
        colors.surfaceContainerHighest,
        colors.onSurfaceVariant,
      ),
    };

    final who =
        event.teachers.isNotEmpty
            ? event.teachers.join('、')
            : (event.organizerName ?? '');
    final meta = [
      if (who.isNotEmpty) who,
      if (event.departmentName != null && event.departmentName!.isNotEmpty)
        event.departmentName!,
    ];

    return Card(
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 2,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        event.timeRangeLabel,
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: colors.primary,
                        ),
                      ),
                      if (event.slotLabel != null)
                        Text(
                          event.slotLabel!,
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: badgeBg,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    typeLabel,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: badgeFg,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              event.title,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            if (meta.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                meta.join(' · '),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

String _detailErrorMessage(Object error) {
  if (error is RoomUsageAuthenticationException) {
    return error.message;
  }
  return '教室占用时段暂时无法加载，请稍后重试。';
}
