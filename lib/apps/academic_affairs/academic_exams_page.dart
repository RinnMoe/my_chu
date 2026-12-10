import 'dart:async';

import 'package:flutter/material.dart';
import 'package:mychu/widgets/campus_auth_boundary.dart';
import 'package:mychu/widgets/campus_auth_refresh.dart';

import '../../capabilities/academic_schedule/academic_schedule_utils.dart';
import '../../capabilities/campus_map/campus_map_capability.dart';
import '../../capabilities/east8_time.dart';
import '../../capabilities/text_utils.dart';
import '../../services/host_auth_state.dart';
import '../../services/logging/logger.dart';
import '../../services/reliability_event.dart';
import '../../services/user_error_message.dart';
import '../../widgets/app_bottom_sheet.dart';
import '../../widgets/app_search_field.dart';
import '../../widgets/app_selection.dart';
import 'academic_affairs_models.dart';
import 'academic_affairs_service.dart';
import 'academic_affairs_utils.dart';
import 'academic_affairs_widgets.dart';

/// 考试安排：切换学期、按类别/批次/状态筛选与关键词搜索。
class AcademicExamsPage extends StatefulWidget {
  final AcademicExamLoader? examLoader;
  final AcademicExamSemesterLoader? examSemesterLoader;
  final AcademicExamBatchLoader? examBatchLoader;
  final DateTime Function() now;

  const AcademicExamsPage({
    super.key,
    this.examLoader,
    this.examSemesterLoader,
    this.examBatchLoader,
    this.now = east8Now,
  });

  @override
  State<AcademicExamsPage> createState() => _AcademicExamsPageState();
}

class _AcademicExamsPageState extends State<AcademicExamsPage>
    with CampusAuthRefresh<AcademicExamsPage> {
  @override
  Future<void> onCampusAuthChanged() {
    final currentAccountKey = HostAuthState.snapshot.value.accountKey;
    if (currentAccountKey != _loadedAccountKey) {
      _loadedAccountKey = currentAccountKey;
      setState(() {
        _exams = null;
        _semesters = const [];
        _batches = const [];
        _defaultSemester = null;
        _selectedSemester = null;
        _selectedBatch = null;
        _examType = _ExamType.all;
        _arrangedFilter = null;
        _searchOpen = false;
        _queryController.clear();
        _query = '';
      });
      return _load();
    }
    return _needsFilterOptions ? _load() : _reloadExams();
  }

  final TextEditingController _queryController = TextEditingController();
  List<AcademicExam>? _exams;
  List<AcademicSemesterOption> _semesters = const [];
  List<AcademicExamBatchOption> _batches = const [];
  String? _loadedAccountKey;
  String? _selectedSemester;
  String? _defaultSemester;
  String? _selectedBatch;
  _ExamType _examType = _ExamType.all;
  String _query = '';
  bool _searchOpen = false;
  bool? _arrangedFilter;
  Object? _error;
  bool _loading = true;
  bool _examLoading = false;
  bool _semesterOptionsFailed = false;
  int _requestGeneration = 0;

  bool get _needsFilterOptions => _semesters.isEmpty && _selectedBatch == null;

  @override
  void initState() {
    super.initState();
    _loadedAccountKey = HostAuthState.snapshot.value.accountKey;
    _load();
  }

  @override
  void dispose() {
    _queryController.dispose();
    super.dispose();
  }

  Future<void> _load({bool force = false}) async {
    if (campusAuthGuest) return;
    _loadedAccountKey = HostAuthState.snapshot.value.accountKey;
    final generation = ++_requestGeneration;
    setState(() {
      _loading = true;
      _examLoading = false;
      _error = null;
    });
    final service = AcademicAffairsService();
    var semesterOptionsFailed = false;
    String? defaultSemester;
    List<AcademicSemesterOption> options = const [];
    List<AcademicExamBatchOption> batches = const [];
    final result = await captureAcademicSection(() async {
      if (widget.examSemesterLoader == null && widget.examBatchLoader == null) {
        try {
          final filterOptions = await service.fetchExamFilterOptions();
          options = filterOptions.semesters;
          batches = filterOptions.batches;
          semesterOptionsFailed = filterOptions.semesterOptionsFailed;
        } catch (diagnosticError, diagnosticStack) {
          AppLogger.error(
            diagnosticError,
            stackTrace: diagnosticStack,
            context: 'academic.exams.filters',
          );
          semesterOptionsFailed = true;
        }
      } else {
        try {
          options =
              await (widget.examSemesterLoader ?? service.fetchExamSemesters)();
        } catch (diagnosticError, diagnosticStack) {
          AppLogger.error(
            diagnosticError,
            stackTrace: diagnosticStack,
            context: 'academic.exams.semesters',
          );
          semesterOptionsFailed = true;
          // 学期选项为可选增强，失败时仍按服务端默认学期加载考试安排。
        }
        try {
          batches =
              await (widget.examBatchLoader ?? service.fetchExamBatches)();
        } catch (diagnosticError, diagnosticStack) {
          AppLogger.error(
            diagnosticError,
            stackTrace: diagnosticStack,
            context: 'academic.exams.batches',
          );
          // 批次选项为可选增强，失败时按全部批次加载。
        }
      }
      if (!mounted || generation != _requestGeneration) {
        return const <AcademicExam>[];
      }
      final semesterId = defaultSemesterId(options);
      defaultSemester = semesterId;
      final injected = widget.examLoader;
      return injected != null
          ? injected(semesterId)
          : service.fetchAllExams(semesterId, true, force);
    });
    if (!mounted || generation != _requestGeneration) return;
    setState(() {
      if (options.isNotEmpty || _semesters.isEmpty) {
        _defaultSemester = defaultSemester;
        _semesters = academicSemestersNewestFirst(options);
      }
      if (batches.isNotEmpty || _batches.isEmpty) {
        _batches = batches;
      }
      if (result.value != null) {
        _exams = result.value;
      }
      if (_selectedSemester == null ||
          !_semesters.any((option) => option.id == _selectedSemester)) {
        _selectedSemester = _defaultSemester;
      }
      if (_selectedBatch != null &&
          !_batches.any((batch) => batch.id == _selectedBatch)) {
        _selectedBatch = null;
      }
      _error = result.error;
      _semesterOptionsFailed = semesterOptionsFailed;
      _loading = false;
    });
    if (result.error case final error?) {
      logUserFacingError(
        UserErrorContext.academic,
        error,
        operationId: UserOperationId.academicExams,
      );
    }
  }

  Future<void> _reloadExams({bool force = false, bool clear = false}) async {
    if (campusAuthGuest) return;
    final generation = ++_requestGeneration;
    setState(() {
      _loading = false;
      _examLoading = true;
      _error = null;
      if (clear) _exams = null;
    });
    final service = AcademicAffairsService();
    final semesterId = _selectedSemester;
    final batchId = _selectedBatch;
    final result = await captureAcademicSection(() {
      final injected = widget.examLoader;
      if (injected != null) return injected(semesterId);
      return service.fetchExamsByBatch(
        semesterId,
        batchId,
        semesterId == _defaultSemester && batchId == null,
        force,
      );
    });
    if (!mounted || generation != _requestGeneration) return;
    setState(() {
      if (result.value != null) _exams = result.value;
      _error = result.error;
      _examLoading = false;
    });
    if (result.error case final error?) {
      logUserFacingError(
        UserErrorContext.academic,
        error,
        operationId: UserOperationId.academicExams,
      );
    }
  }

  void _openMap(AcademicExam exam) {
    if (exam.location.trim().isEmpty) return;
    campusMapCapability.openRequest(
      context,
      UnifiedPlaceRequest(rawText: exam.location.trim()),
    );
  }

  void _toggleSearch() {
    setState(() {
      _searchOpen = !_searchOpen;
      if (!_searchOpen) {
        _queryController.clear();
        _query = '';
      }
    });
  }

  Future<void> _openFilterSheet() async {
    final activeBatches =
        _selectedSemester == _defaultSemester
            ? _batches
            : const <AcademicExamBatchOption>[];
    final result =
        await showAppBottomSheet<({String? batchId, bool? arrangedFilter})>(
          context: context,
          builder:
              (_) => _ExamFilterSheet(
                batches: activeBatches,
                initialBatch: _selectedBatch,
                initialArrangedFilter: _arrangedFilter,
              ),
        );
    if (!mounted || result == null) return;
    final batchChanged = result.batchId != _selectedBatch;
    setState(() {
      _arrangedFilter = result.arrangedFilter;
      if (batchChanged) {
        _selectedBatch = result.batchId;
        if (result.batchId != null) _examType = _ExamType.all;
      }
    });
    if (batchChanged) unawaited(_reloadExams(clear: true));
  }

  void _resetFilters() {
    final batchChanged = _selectedBatch != null;
    setState(() {
      _searchOpen = false;
      _queryController.clear();
      _query = '';
      _examType = _ExamType.all;
      _arrangedFilter = null;
      _selectedBatch = null;
    });
    if (batchChanged) unawaited(_reloadExams(clear: true));
  }

  @override
  Widget build(BuildContext context) {
    final activeSheetFilterCount =
        (_selectedBatch != null ? 1 : 0) + (_arrangedFilter != null ? 1 : 0);
    final view = _ExamsView(
      exams: _exams,
      error: _error,
      loading: _loading || _examLoading,
      semesters: _semesters,
      batches: _selectedSemester == _defaultSemester ? _batches : const [],
      semesterOptionsFailed: _semesterOptionsFailed,
      selectedSemester: _selectedSemester,
      defaultSemester: _defaultSemester,
      selectedBatch: _selectedBatch,
      now: widget.now(),

      onSemesterChanged: (value) {
        if (value == _selectedSemester) return;
        setState(() {
          _selectedSemester = value;
          _selectedBatch = null;
        });
        unawaited(_reloadExams(clear: true));
      },
      onBatchChanged: (value) {
        if (value == _selectedBatch) return;
        setState(() {
          _selectedBatch = value;
          if (value != null) _examType = _ExamType.all;
        });
        unawaited(_reloadExams(clear: true));
      },
      query: _query,
      searchOpen: _searchOpen,
      examType: _examType,
      arrangedFilter: _arrangedFilter,
      queryController: _queryController,
      onQueryChanged: (value) => setState(() => _query = value),
      onExamTypeChanged: (value) => setState(() => _examType = value),
      onArrangedFilterChanged:
          (value) => setState(() => _arrangedFilter = value),
      onResetFilters: _resetFilters,
      onMap: _openMap,
      onRefresh:
          () =>
              _needsFilterOptions
                  ? _load(force: true)
                  : _reloadExams(force: true),
    );

    return Scaffold(
      appBar: AppBar(
        title: const Text('考试安排'),
        actions: [
          IconButton(
            key: const ValueKey('exam-search-button'),
            tooltip: _searchOpen ? '收起搜索' : '搜索课程',
            onPressed: _toggleSearch,
            icon: Icon(_searchOpen ? Icons.search_off : Icons.search),
          ),
          IconButton(
            key: const ValueKey('exam-filter-button'),
            tooltip: '筛选',
            onPressed: _openFilterSheet,
            icon: Badge(
              isLabelVisible: activeSheetFilterCount > 0,
              label: Text('$activeSheetFilterCount'),
              child: const Icon(Icons.tune),
            ),
          ),
        ],
      ),
      body: CampusProtectedContent(
        title: '考试安排',
        icon: Icons.event_note_outlined,
        builder: (_) => view,
      ),
    );
  }
}

class _ExamsView extends StatelessWidget {
  final List<AcademicExam>? exams;
  final Object? error;
  final bool loading;
  final List<AcademicSemesterOption> semesters;
  final List<AcademicExamBatchOption> batches;
  final bool semesterOptionsFailed;
  final String? selectedSemester;
  final String? defaultSemester;
  final String? selectedBatch;
  final DateTime now;

  final ValueChanged<String?> onSemesterChanged;
  final ValueChanged<String?> onBatchChanged;
  final String query;
  final bool searchOpen;
  final _ExamType examType;
  final bool? arrangedFilter;
  final TextEditingController queryController;
  final ValueChanged<String> onQueryChanged;
  final ValueChanged<_ExamType> onExamTypeChanged;
  final ValueChanged<bool?> onArrangedFilterChanged;
  final VoidCallback onResetFilters;
  final ValueChanged<AcademicExam> onMap;
  final Future<void> Function() onRefresh;

  const _ExamsView({
    required this.exams,
    required this.error,
    required this.loading,
    required this.semesters,
    required this.batches,
    required this.semesterOptionsFailed,
    required this.selectedSemester,
    required this.defaultSemester,
    required this.selectedBatch,
    required this.now,

    required this.onSemesterChanged,
    required this.onBatchChanged,
    required this.query,
    required this.searchOpen,
    required this.examType,
    required this.arrangedFilter,
    required this.queryController,
    required this.onQueryChanged,
    required this.onExamTypeChanged,
    required this.onArrangedFilterChanged,
    required this.onResetFilters,
    required this.onMap,
    required this.onRefresh,
  });

  ({
    List<({AcademicExam exam, _ExamUrgency urgency, String? badgeLabel})>
    active,
    List<AcademicExam> completed,
  })
  _visibleExams(List<AcademicExam> source) {
    final keyword = query.trim().toLowerCase();
    final instant = east8WallClockToUtcInstant(now);
    final cutoff = instant.add(const Duration(days: 7));
    final today = DateTime(now.year, now.month, now.day);
    final scheduled =
        <
          ({
            AcademicExam exam,
            DateTime startInstant,
            DateTime startWall,
            bool ongoing,
            int index,
          })
        >[];
    final undated =
        <({AcademicExam exam, _ExamUrgency urgency, String? badgeLabel})>[];
    final completed = <AcademicExam>[];
    for (final (index, exam) in source.indexed) {
      if (!examType.matches(exam) ||
          (arrangedFilter != null && exam.isScheduled != arrangedFilter) ||
          (keyword.isNotEmpty &&
              !exam.courseName.toLowerCase().contains(keyword) &&
              !exam.courseSequence.toLowerCase().contains(keyword))) {
        continue;
      }
      final explicitStart = academicExamStart(exam, requireExplicitTime: true);
      final start = explicitStart ?? academicExamStart(exam);
      if (start == null) {
        undated.add((
          exam: exam,
          urgency: _ExamUrgency.upcoming,
          badgeLabel: null,
        ));
        continue;
      }
      final endInstant = east8WallClockToUtcInstant(
        academicExamEnd(exam, start),
      );
      if (!endInstant.isAfter(instant)) {
        completed.add(exam);
        continue;
      }
      final startInstant = east8WallClockToUtcInstant(start);
      scheduled.add((
        exam: exam,
        startInstant: startInstant,
        startWall: start,
        ongoing: explicitStart != null && !startInstant.isAfter(instant),
        index: index,
      ));
    }
    scheduled.sort((left, right) {
      final byStart = left.startInstant.compareTo(right.startInstant);
      return byStart == 0 ? left.index.compareTo(right.index) : byStart;
    });

    String relativeDaysBadge(DateTime start) {
      final startDate = DateTime(start.year, start.month, start.day);
      final days = startDate.difference(today).inDays;
      if (days <= 0) return '今天';
      if (days == 1) return '明天';
      return '$days天后';
    }

    final active = [
      for (final item in scheduled)
        if (item.ongoing)
          (exam: item.exam, urgency: _ExamUrgency.ongoing, badgeLabel: '进行中')
        else if (!item.startInstant.isAfter(cutoff))
          (
            exam: item.exam,
            urgency: _ExamUrgency.withinWeek,
            badgeLabel: relativeDaysBadge(item.startWall),
          )
        else
          (exam: item.exam, urgency: _ExamUrgency.upcoming, badgeLabel: null),
      ...undated,
    ];
    return (active: active, completed: completed);
  }

  @override
  Widget build(BuildContext context) {
    final source = exams;
    final visible = source == null ? null : _visibleExams(source);
    final totalVisible =
        visible == null
            ? 0
            : visible.active.length + visible.completed.length;
    final showExamTypeFilter =
        source != null &&
        (source.any((exam) => exam.examType.trim().isNotEmpty) ||
            examType != _ExamType.all);
    final showOtherExamType =
        source != null &&
        (source.any((exam) => _ExamType.other.matches(exam)) ||
            examType == _ExamType.other);
    final selectedBatchLabel =
        selectedBatch == null
            ? null
            : batches
                .where((batch) => batch.id == selectedBatch)
                .firstOrNull
                ?.label;
    final showFilterStrip =
        showExamTypeFilter ||
        selectedBatchLabel != null ||
        arrangedFilter != null;
    final hasSearchBar = searchOpen || query.isNotEmpty;
    final hasHeaderContent =
        semesters.isNotEmpty ||
        semesterOptionsFailed ||
        hasSearchBar ||
        showFilterStrip;
    final isDefaultSemester =
        selectedSemester == null || selectedSemester == defaultSemester;

    return Column(
      children: [
        SizedBox(
          height: 2,
          child: loading ? const LinearProgressIndicator(minHeight: 2) : null,
        ),
        Expanded(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (hasHeaderContent)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _SemesterSelector(
                            semesters: semesters,
                            selectedSemester: selectedSemester,
                            optionsFailed: semesterOptionsFailed,
                            onChanged: onSemesterChanged,
                            addBottomSpacing: hasSearchBar || showFilterStrip,
                          ),
                          if (hasSearchBar) ...[
                            AppSearchField(
                              controller: queryController,
                              hintText: '搜索课程',
                              autofocus: searchOpen,
                              onChanged: onQueryChanged,
                            ),
                            if (showFilterStrip) const SizedBox(height: 8),
                          ],
                          if (showFilterStrip)
                            _ExamFilterStrip(
                              examType: examType,
                              showExamTypeFilter: showExamTypeFilter,
                              showOtherExamType: showOtherExamType,
                              selectedBatchLabel: selectedBatchLabel,
                              arrangedFilter: arrangedFilter,
                              onExamTypeChanged: onExamTypeChanged,
                              onBatchCleared: () => onBatchChanged(null),
                              onArrangedFilterCleared:
                                  () => onArrangedFilterChanged(null),
                            ),
                        ],
                      ),
                    ),
                  Expanded(
                    child:
                        source == null
                            ? AcademicSectionFallback(
                              loading: loading,
                              error: error,
                              emptyMessage: '暂无考试安排',
                              onRefresh: onRefresh,
                            )
                            : RefreshIndicator.adaptive(
                              onRefresh: onRefresh,
                              child: ListView(
                                physics: const AlwaysScrollableScrollPhysics(),
                                padding: const EdgeInsets.fromLTRB(
                                  16,
                                  4,
                                  16,
                                  32,
                                ),
                                children: [
                                  if (error != null)
                                    AcademicInlineError(
                                      error: error!,
                                      onRetry: onRefresh,
                                    ),
                                  if (source.isEmpty)
                                    AcademicEmptyCard(
                                      icon: Icons.event_busy_outlined,
                                      text:
                                          isDefaultSemester
                                              ? '本学期暂无考试安排'
                                              : '该学期暂无考试安排',
                                    )
                                  else if (totalVisible == 0)
                                    AcademicEmptyCard(
                                      icon: Icons.search_off_outlined,
                                      text: '没有符合筛选条件的考试',
                                      action: TextButton(
                                        onPressed: onResetFilters,
                                        child: const Text('重置筛选'),
                                      ),
                                    )
                                  else ...[
                                    Text(
                                      '$totalVisible 场考试',
                                      style: Theme.of(
                                        context,
                                      ).textTheme.labelMedium?.copyWith(
                                        color:
                                            Theme.of(
                                              context,
                                            ).colorScheme.onSurfaceVariant,
                                      ),
                                    ),
                                    const SizedBox(height: 4),
                                    for (final item in visible!.active)
                                      _ExamCard(
                                        exam: item.exam,
                                        urgency: item.urgency,
                                        badgeLabel: item.badgeLabel,
                                        onMap: onMap,
                                      ),
                                    if (visible.completed.isNotEmpty) ...[
                                      if (visible.active.isNotEmpty)
                                        Padding(
                                          padding: const EdgeInsets.fromLTRB(
                                            2,
                                            12,
                                            2,
                                            4,
                                          ),
                                          child: Text(
                                            '已结束',
                                            style: Theme.of(
                                              context,
                                            ).textTheme.labelMedium?.copyWith(
                                              color:
                                                  Theme.of(context)
                                                      .colorScheme
                                                      .onSurfaceVariant,
                                            ),
                                          ),
                                        ),
                                      for (final exam in visible.completed)
                                        _ExamCard(
                                          exam: exam,
                                          urgency: _ExamUrgency.completed,
                                          badgeLabel: null,
                                          onMap: onMap,
                                        ),
                                    ],
                                  ],
                                ],
                              ),
                            ),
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

class _SemesterSelector extends StatelessWidget {
  final List<AcademicSemesterOption> semesters;
  final String? selectedSemester;
  final bool optionsFailed;
  final ValueChanged<String?> onChanged;
  final bool addBottomSpacing;

  const _SemesterSelector({
    required this.semesters,
    required this.selectedSemester,
    required this.optionsFailed,
    required this.onChanged,
    required this.addBottomSpacing,
  });

  @override
  Widget build(BuildContext context) {
    if (semesters.isEmpty) {
      if (!optionsFailed) return const SizedBox.shrink();
      return Padding(
        padding: EdgeInsets.only(bottom: addBottomSpacing ? 8 : 0),
        child: const Text('学期目录暂不可用，仅显示当前学期'),
      );
    }
    return Padding(
      padding: EdgeInsets.only(bottom: addBottomSpacing ? 8 : 0),
      child: AppSelectField<String?>(
        key: const ValueKey('exam-semester-selector'),
        label: '学期',
        value: selectedSemester,
        options: [
          for (final semester in semesters)
            AppSelectionOption(value: semester.id, label: semester.label),
        ],
        onChanged: onChanged,
      ),
    );
  }
}

enum _ExamUrgency { ongoing, withinWeek, upcoming, completed }

enum _ExamType {
  all('全部'),
  midterm('期中'),
  finalExam('期末'),
  other('其他');

  const _ExamType(this.label);

  final String label;

  bool matches(AcademicExam exam) => switch (this) {
    all => true,
    midterm => exam.examType.contains('期中'),
    finalExam => exam.examType.contains('期末'),
    other =>
      exam.examType.trim().isNotEmpty &&
          !exam.examType.contains('期中') &&
          !exam.examType.contains('期末'),
  };
}

class _ExamFilterStrip extends StatelessWidget {
  final _ExamType examType;
  final bool showExamTypeFilter;
  final bool showOtherExamType;
  final String? selectedBatchLabel;
  final bool? arrangedFilter;
  final ValueChanged<_ExamType> onExamTypeChanged;
  final VoidCallback onBatchCleared;
  final VoidCallback onArrangedFilterCleared;

  const _ExamFilterStrip({
    required this.examType,
    required this.showExamTypeFilter,
    required this.showOtherExamType,
    required this.selectedBatchLabel,
    required this.arrangedFilter,
    required this.onExamTypeChanged,
    required this.onBatchCleared,
    required this.onArrangedFilterCleared,
  });

  @override
  Widget build(BuildContext context) {
    final typeOptions = [
      _ExamType.all,
      _ExamType.midterm,
      _ExamType.finalExam,
      if (showOtherExamType) _ExamType.other,
    ];
    final hasSheetChip = selectedBatchLabel != null || arrangedFilter != null;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          if (showExamTypeFilter)
            for (var i = 0; i < typeOptions.length; i++) ...[
              if (i > 0) const SizedBox(width: 6),
              ChoiceChip(
                label: Text(typeOptions[i].label),
                selected: examType == typeOptions[i],
                visualDensity: VisualDensity.compact,
                onSelected: (_) => onExamTypeChanged(typeOptions[i]),
              ),
            ],
          if (showExamTypeFilter && hasSheetChip) ...[
            const SizedBox(width: 8),
            Container(
              width: 1,
              height: 20,
              color: Theme.of(context).colorScheme.outlineVariant,
            ),
            const SizedBox(width: 8),
          ],
          if (selectedBatchLabel != null) ...[
            InputChip(
              label: Text(selectedBatchLabel!),
              visualDensity: VisualDensity.compact,
              onDeleted: onBatchCleared,
            ),
            if (arrangedFilter != null) const SizedBox(width: 6),
          ],
          if (arrangedFilter != null)
            InputChip(
              label: Text(arrangedFilter! ? '已安排' : '未安排'),
              visualDensity: VisualDensity.compact,
              onDeleted: onArrangedFilterCleared,
            ),
        ],
      ),
    );
  }
}

class _ExamFilterSheet extends StatefulWidget {
  final List<AcademicExamBatchOption> batches;
  final String? initialBatch;
  final bool? initialArrangedFilter;

  const _ExamFilterSheet({
    required this.batches,
    required this.initialBatch,
    required this.initialArrangedFilter,
  });

  @override
  State<_ExamFilterSheet> createState() => _ExamFilterSheetState();
}

class _ExamFilterSheetState extends State<_ExamFilterSheet> {
  late String? _batchId = widget.initialBatch;
  late bool? _arrangedFilter = widget.initialArrangedFilter;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final selectableBatches = [
      for (final batch in widget.batches)
        if (batch.id != '0') batch,
    ];
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const AppSheetHeader(title: '筛选'),
            if (selectableBatches.isNotEmpty) ...[
              const SizedBox(height: 8),
              AppSelectField<String?>(
                key: const ValueKey('exam-batch-selector'),
                label: '考试批次',
                value: _batchId,
                options: [
                  const AppSelectionOption<String?>(
                    value: null,
                    label: '全部批次',
                  ),
                  for (final batch in selectableBatches)
                    AppSelectionOption<String?>(
                      value: batch.id,
                      label: batch.label,
                    ),
                ],
                onChanged: (value) => setState(() => _batchId = value),
              ),
              const SizedBox(height: 16),
            ] else
              const SizedBox(height: 8),
            Text(
              '排期状态',
              style: theme.textTheme.labelMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final option in const <bool?>[null, true, false])
                  ChoiceChip(
                    label: Text(switch (option) {
                      null => '全部',
                      true => '已安排',
                      false => '未安排',
                    }),
                    selected: _arrangedFilter == option,
                    onSelected: (_) => setState(() => _arrangedFilter = option),
                  ),
              ],
            ),
            const SizedBox(height: 20),
            Row(
              children: [
                TextButton(
                  onPressed:
                      () => Navigator.of(
                        context,
                      ).pop((batchId: null, arrangedFilter: null)),
                  child: const Text('重置'),
                ),
                const Spacer(),
                FilledButton(
                  onPressed:
                      () => Navigator.of(
                        context,
                      ).pop((batchId: _batchId, arrangedFilter: _arrangedFilter)),
                  child: const Text('应用'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _ExamStatusBadge extends StatelessWidget {
  final String label;

  const _ExamStatusBadge({required this.label});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: colors.primary,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: theme.textTheme.labelSmall?.copyWith(
          color: colors.onPrimary,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _ExamCard extends StatelessWidget {
  final AcademicExam exam;
  final _ExamUrgency urgency;
  final String? badgeLabel;
  final ValueChanged<AcademicExam> onMap;

  const _ExamCard({
    required this.exam,
    required this.urgency,
    required this.badgeLabel,
    required this.onMap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final cardColor = switch (urgency) {
      _ExamUrgency.ongoing => colors.primaryContainer,
      _ExamUrgency.withinWeek => colors.secondaryContainer,
      _ExamUrgency.upcoming => null,
      _ExamUrgency.completed => colors.surfaceContainerLow,
    };
    final foreground = switch (urgency) {
      _ExamUrgency.ongoing => colors.onPrimaryContainer,
      _ExamUrgency.withinWeek => colors.onSecondaryContainer,
      _ExamUrgency.upcoming => null,
      _ExamUrgency.completed => colors.onSurfaceVariant,
    };
    final secondaryColor = switch (urgency) {
      _ExamUrgency.ongoing => colors.onPrimaryContainer.withValues(alpha: 0.78),
      _ExamUrgency.withinWeek => colors.onSecondaryContainer.withValues(
        alpha: 0.78,
      ),
      _ExamUrgency.upcoming => colors.onSurfaceVariant,
      _ExamUrgency.completed => colors.onSurfaceVariant.withValues(alpha: 0.78),
    };
    final titleStyle = theme.textTheme.titleMedium?.copyWith(
      fontWeight: FontWeight.w600,
      color: foreground,
    );
    final bodyStyle = theme.textTheme.bodyMedium?.copyWith(color: foreground);
    final secondaryStyle = theme.textTheme.bodySmall?.copyWith(
      color: secondaryColor,
    );
    final dateTime = _join(exam.examDate, exam.arrangement);
    final location = exam.location.trim();
    final seat = exam.seat.trim();
    final locationLine = _join(location, seat.isEmpty ? '' : '座位 $seat');
    final rawStatus = exam.status.trim();
    final status = rawStatus == '正常' ? '' : rawStatus;
    final metaLine = _join(exam.examType, status);
    final note = exam.note.trim();
    final content = Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  exam.courseName.ifEmpty(exam.courseSequence),
                  style: titleStyle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (badgeLabel != null) ...[
                const SizedBox(width: 8),
                _ExamStatusBadge(label: badgeLabel!),
              ],
            ],
          ),
          if (dateTime.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Row(
                children: [
                  Icon(Icons.schedule_outlined, size: 16, color: secondaryColor),
                  const SizedBox(width: 6),
                  Expanded(child: Text(dateTime, style: bodyStyle)),
                ],
              ),
            ),
          if (locationLine.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Row(
                children: [
                  Icon(
                    Icons.location_on_outlined,
                    size: 16,
                    color: secondaryColor,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      locationLine,
                      style: bodyStyle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (location.isNotEmpty) ...[
                    const SizedBox(width: 4),
                    IconButton(
                      color: foreground ?? colors.onSurfaceVariant,
                      tooltip: '在地图中查看',
                      onPressed: () => onMap(exam),
                      icon: const Icon(Icons.map_outlined),
                      constraints: const BoxConstraints(
                        minWidth: 48,
                        minHeight: 48,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          if (metaLine.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(metaLine, style: secondaryStyle),
            ),
          if (note.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(note, style: secondaryStyle),
            ),
        ],
      ),
    );

    return Card(
      key: ValueKey<String>(
        'exam-card-${exam.courseSequence}-${exam.examDate}-${exam.courseName}',
      ),
      color: cardColor,
      surfaceTintColor: cardColor == null ? null : Colors.transparent,
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: content,
    );
  }

  static String _join(String left, String right) {
    final a = left.trim();
    final b = right.trim();
    if (a.isEmpty) return b;
    if (b.isEmpty) return a;
    return '$a · $b';
  }
}
