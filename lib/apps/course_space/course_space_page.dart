import 'dart:async';

import 'package:flutter/material.dart';

import '../../apps/academic_affairs/academic_affairs_models.dart';
import '../../apps/academic_affairs/academic_affairs_service.dart';
import '../../apps/academic_web/shuwei_schedule_importer.dart';
import '../../capabilities/academic_schedule/academic_schedule_store.dart';
import '../../capabilities/academic_schedule/course_record_page.dart';
import '../../capabilities/academic_schedule/course_record_store.dart';
import '../../capabilities/east8_time.dart';
import '../../services/academic_affairs_backend.dart';
import '../../services/auth_service.dart';
import '../../services/campus_settings_service.dart';
import '../../services/demo_data_service.dart';
import '../../services/host_auth_state.dart';
import '../../services/logging/logger.dart';
import '../../services/reliability_event.dart';
import '../../services/teaching_schedule_service.dart';
import '../../services/usage_analytics_service.dart';
import '../../services/user_error_message.dart';
import '../../widgets/adaptive_feedback.dart';
import '../../widgets/app_search_field.dart';
import '../../widgets/campus_auth_boundary.dart';

typedef CourseSpaceAccountKeyLoader = Future<String?> Function();
typedef CourseSpaceScheduleFetcher =
    Future<AcademicScheduleFetchResult> Function(String? semesterId);
typedef CourseSpaceScheduleModeLoader = Future<TeachingScheduleMode> Function();
typedef CourseSpaceRecordPageBuilder =
    Widget Function(
      BuildContext context, {
      required AcademicPersonalScheduleEntry entry,
      required String semesterId,
      required DateTime date,
      required List<AcademicPersonalScheduleEntry> courses,
      required TeachingScheduleMode scheduleMode,
    });

/// Aggregated course item shown in the Course Space catalog.
class CourseSpaceCourse {
  const CourseSpaceCourse({
    required this.courseKey,
    required this.displayName,
    required this.courseCode,
    required this.teachers,
    required this.entries,
    required this.noteCount,
    this.latestNoteDate,
  });

  final String courseKey;
  final String displayName;
  final String courseCode;
  final String teachers;
  final List<AcademicPersonalScheduleEntry> entries;
  final int noteCount;
  final DateTime? latestNoteDate;

  /// Canonical slot used when no same-day slot takes precedence.
  AcademicPersonalScheduleEntry get primaryEntry {
    final sorted = [...entries]..sort((a, b) {
      final weekday = a.weekday.compareTo(b.weekday);
      if (weekday != 0) return weekday;
      final start = a.startPeriod.compareTo(b.startPeriod);
      if (start != 0) return start;
      return a.endPeriod.compareTo(b.endPeriod);
    });
    return sorted.first;
  }

  bool matchesQuery(String normalizedQuery) {
    if (normalizedQuery.isEmpty) return true;
    return displayName.toLowerCase().contains(normalizedQuery) ||
        teachers.toLowerCase().contains(normalizedQuery) ||
        courseCode.toLowerCase().contains(normalizedQuery);
  }
}

/// Deduplicates timetable slots into per-course entries sorted in dictionary order.
List<CourseSpaceCourse> buildCourseSpaceCourses(
  AcademicPersonalSchedule schedule,
  List<CourseNote> notes,
) {
  final groupedEntries = <String, List<AcademicPersonalScheduleEntry>>{};
  for (final entry in schedule.entries) {
    if (entry.displayName.trim().isEmpty) continue;
    final key = CourseRecordLocation.courseKeyFor(schedule.semesterId, entry);
    groupedEntries.putIfAbsent(key, () => []).add(entry);
  }

  final noteCounts = <String, int>{};
  final latestNotes = <String, CourseNote>{};
  for (final note in notes) {
    noteCounts[note.courseKey] = (noteCounts[note.courseKey] ?? 0) + 1;
    final existing = latestNotes[note.courseKey];
    if (existing == null || note.createdAt.isAfter(existing.createdAt)) {
      latestNotes[note.courseKey] = note;
    }
  }

  final courses = <CourseSpaceCourse>[];
  for (final group in groupedEntries.entries) {
    final slots = List<AcademicPersonalScheduleEntry>.unmodifiable(group.value);
    final first = slots.first;
    final teachers = <String>{};
    for (final slot in slots) {
      final teacher = slot.teacher.trim();
      if (teacher.isNotEmpty) teachers.add(teacher);
    }
    final latestNote = latestNotes[group.key];
    courses.add(
      CourseSpaceCourse(
        courseKey: group.key,
        displayName: first.displayName,
        courseCode: first.courseCode.trim(),
        teachers: teachers.join('、'),
        entries: slots,
        noteCount: noteCounts[group.key] ?? 0,
        latestNoteDate:
            latestNote == null ? null : _parseDayKey(latestNote.dayKey),
      ),
    );
  }

  courses.sort((a, b) {
    final nameOrder = a.displayName.toLowerCase().compareTo(
      b.displayName.toLowerCase(),
    );
    if (nameOrder != 0) return nameOrder;
    return a.courseKey.compareTo(b.courseKey);
  });
  return List<CourseSpaceCourse>.unmodifiable(courses);
}

/// Picks the initial slot and date when opening [CourseRecordPage]:
/// 1) currently live slot today -> today
/// 2) any slot today -> today
/// 3) primary slot + most recent note date when present
/// 4) primary slot + today
({AcademicPersonalScheduleEntry entry, DateTime date})
resolveCourseSpaceTarget(
  CourseSpaceCourse course, {
  required DateTime now,
  required TeachingScheduleMode scheduleMode,
}) {
  final today = DateTime(now.year, now.month, now.day);
  final schedule = teachingScheduleFor(scheduleMode);
  final todaySlots = course.entries
      .where((slot) => slot.weekday == now.weekday)
      .toList(growable: false);

  for (final slot in todaySlots) {
    final range = schedule.range(slot.startPeriod, slot.endPeriod);
    if (range == null) continue;
    final start = range.startAt(today);
    final end = range.endAt(today);
    if (!now.isBefore(start) && now.isBefore(end)) {
      return (entry: slot, date: today);
    }
  }

  if (todaySlots.isNotEmpty) {
    final sorted = [...todaySlots]
      ..sort((a, b) => a.startPeriod.compareTo(b.startPeriod));
    AcademicPersonalScheduleEntry? chosen;
    for (final slot in sorted) {
      final range = schedule.range(slot.startPeriod, slot.endPeriod);
      if (range != null && !range.endAt(today).isBefore(now)) {
        chosen = slot;
        break;
      }
    }
    return (entry: chosen ?? sorted.last, date: today);
  }

  if (course.latestNoteDate case final noteDate?) {
    return (entry: course.primaryEntry, date: noteDate);
  }
  return (entry: course.primaryEntry, date: today);
}

DateTime? _parseDayKey(String dayKey) {
  final parts = dayKey.trim().split('-');
  if (parts.length != 3) return null;
  final year = int.tryParse(parts[0]);
  final month = int.tryParse(parts[1]);
  final day = int.tryParse(parts[2]);
  if (year == null || month == null || day == null) return null;
  final parsed = DateTime(year, month, day);
  if (parsed.year != year || parsed.month != month || parsed.day != day) {
    return null;
  }
  return parsed;
}

class CourseSpacePage extends StatefulWidget {
  const CourseSpacePage({
    super.key,
    this.store,
    this.noteStore,
    this.accountKeyLoader,
    this.scheduleFetcher,
    this.scheduleModeLoader,
    this.clock = east8Now,
    this.recordPageBuilder,
  });

  final AcademicScheduleStore? store;
  final CourseRecordStore? noteStore;
  final CourseSpaceAccountKeyLoader? accountKeyLoader;
  final CourseSpaceScheduleFetcher? scheduleFetcher;
  final CourseSpaceScheduleModeLoader? scheduleModeLoader;
  final DateTime Function() clock;
  final CourseSpaceRecordPageBuilder? recordPageBuilder;

  @override
  State<CourseSpacePage> createState() => _CourseSpacePageState();
}

class _CourseSpacePageState extends State<CourseSpacePage> {
  late final AcademicScheduleStore _store =
      widget.store ?? AcademicScheduleStore();
  late CourseRecordStore _noteStore =
      (widget.noteStore ?? CourseRecordStore()).forCurrentIdentity();
  final _importer = ShuweiScheduleImporter();
  final _searchController = TextEditingController();

  int _authRevision = HostAuthState.snapshot.value.contentRevision;
  int _generation = 0;
  bool _loading = true;
  bool _refreshing = false;
  bool _demoMode = false;
  bool _savingSchedule = false;
  Object? _error;
  String _query = '';
  TeachingScheduleMode _scheduleMode = TeachingScheduleMode.weishui;
  AcademicPersonalSchedule? _schedule;
  List<CourseSpaceCourse> _courses = const [];

  @override
  void initState() {
    super.initState();
    AcademicScheduleStore.revision.addListener(_onScheduleChanged);
    DemoDataService.revision.addListener(_onScheduleChanged);
    CampusSettingsService.revision.addListener(_onCampusSettingsChanged);
    HostAuthState.snapshot.addListener(_onAuthChanged);
    final blocked =
        !DemoDataService.instance.enabled &&
        HostAuthState.initialized &&
        HostAuthState.snapshot.value.blocksRequests;
    if (!blocked) {
      unawaited(_load());
    } else {
      _loading = false;
    }
  }

  @override
  void dispose() {
    AcademicScheduleStore.revision.removeListener(_onScheduleChanged);
    DemoDataService.revision.removeListener(_onScheduleChanged);
    CampusSettingsService.revision.removeListener(_onCampusSettingsChanged);
    HostAuthState.snapshot.removeListener(_onAuthChanged);
    _searchController.dispose();
    super.dispose();
  }

  void _onAuthChanged() {
    final snapshot = HostAuthState.snapshot.value;
    if (snapshot.contentRevision == _authRevision) return;
    _authRevision = snapshot.contentRevision;
    _noteStore = (widget.noteStore ?? CourseRecordStore()).forCurrentIdentity();
    ++_generation;
    setState(() {
      _schedule = null;
      _courses = const [];
      _error = null;
      _loading = false;
      _refreshing = false;
    });
    if (DemoDataService.instance.enabled || !snapshot.blocksRequests) {
      unawaited(_load());
    }
  }

  void _onScheduleChanged() {
    if (!mounted || _savingSchedule) return;
    unawaited(_load());
  }

  void _onCampusSettingsChanged() {
    if (!mounted || DemoDataService.instance.enabled) return;
    unawaited(_refreshScheduleMode());
  }

  Future<void> _refreshScheduleMode() async {
    final loader =
        widget.scheduleModeLoader ?? campusSettingsService.scheduleModeFor;
    final mode = await loader();
    if (!mounted || mode == _scheduleMode) return;
    setState(() => _scheduleMode = mode);
  }

  Future<List<CourseNote>> _readNotesSafely() async {
    try {
      return await _noteStore.all();
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '读取课程笔记失败');
      return const [];
    }
  }

  Future<void> _reloadNotes() async {
    final schedule = _schedule;
    if (schedule == null || _demoMode) return;
    final generation = _generation;
    final authRevision = _authRevision;
    final identityRevision = AuthService.identityRevision;
    final notes = await _readNotesSafely();
    if (!mounted ||
        generation != _generation ||
        authRevision != _authRevision ||
        identityRevision != AuthService.identityRevision ||
        _demoMode ||
        _schedule == null) {
      return;
    }
    setState(() {
      _courses = buildCourseSpaceCourses(schedule, notes);
    });
  }

  Future<String?> _resolveAccountKey() async {
    if (widget.accountKeyLoader != null) return widget.accountKeyLoader!();
    return (await AuthService.getCurrentAccount())?.accountKey;
  }

  Future<AcademicScheduleFetchResult> _fetchRemoteSchedule(
    String? semesterId,
  ) async {
    if (widget.scheduleFetcher != null) {
      return widget.scheduleFetcher!(semesterId);
    }
    final backend = await AcademicAffairsBackendResolver.resolveCurrent();
    if (backend == AcademicAffairsBackend.graduate) {
      return AcademicAffairsService().fetchGraduateSchedule(semesterId);
    }
    return _importer.importSchedule(
      semesterId: semesterId,
      scope: AcademicScheduleScope.personal,
    );
  }

  Future<void> _load({bool forceRefresh = false}) async {
    final generation = ++_generation;
    final demo = DemoDataService.instance;
    if (demo.enabled) {
      if (!mounted) return;
      if (demo.config.scheduleError) {
        setState(() {
          _demoMode = true;
          _loading = false;
          _refreshing = false;
          _schedule = null;
          _courses = const [];
          _error = const AcademicAffairsException('Demo 课程加载失败');
        });
        return;
      }
      final schedule = AcademicPersonalSchedule(
        semesterId: 'demo',
        semesterLabel: '',
        maxWeek: 20,
        entries: demo.todayCourses() ?? const [],
        fetchedAt: demo.now,
      );
      setState(() {
        _demoMode = true;
        _loading = false;
        _refreshing = false;
        _error = null;
        _scheduleMode = TeachingScheduleMode.weishui;
        _schedule = schedule;
        _courses = buildCourseSpaceCourses(schedule, const []);
      });
      return;
    }

    if (mounted) {
      setState(() {
        _demoMode = false;
        if (_schedule == null || forceRefresh) {
          _loading = _schedule == null;
          _refreshing = _schedule != null && forceRefresh;
          _error = null;
        }
      });
    }

    AnalyticsOperation? operation;
    final authRevision = _authRevision;
    final identityRevision = AuthService.identityRevision;
    bool isStale() =>
        !mounted ||
        generation != _generation ||
        authRevision != _authRevision ||
        identityRevision != AuthService.identityRevision ||
        DemoDataService.instance.enabled;

    try {
      final accountKey = await _resolveAccountKey();
      if (isStale()) return;
      if (accountKey == null || accountKey.trim().isEmpty) {
        throw const CampusAuthenticationRequired(HostAuthStatus.guest);
      }
      final modeLoader =
          widget.scheduleModeLoader ?? campusSettingsService.scheduleModeFor;
      final scheduleMode = await modeLoader();
      if (isStale()) return;

      var schedule =
          forceRefresh
              ? null
              : await _store.readCachedCurrentSchedule(accountKey);
      if (isStale()) return;
      if (schedule == null) {
        operation = UsageAnalyticsService.beginOperation(
          UserOperationId.academicSchedule,
        );
        final targetSemester = forceRefresh ? _schedule?.semesterId : null;
        final fetched = await _fetchRemoteSchedule(targetSemester);
        if (isStale()) {
          operation.cancel();
          return;
        }
        final currentKey = await _resolveAccountKey();
        if (isStale()) {
          operation.cancel();
          return;
        }
        if (currentKey != accountKey) {
          operation.cancel();
          if (currentKey == null || currentKey.trim().isEmpty) {
            setState(() {
              _loading = false;
              _refreshing = false;
              _schedule = null;
              _courses = const [];
              _error = null;
            });
          } else {
            unawaited(_load(forceRefresh: forceRefresh));
          }
          return;
        }
        late final AcademicScheduleFetchResult persisted;
        _savingSchedule = true;
        try {
          persisted = await _store.saveFetchedSchedule(
            accountKey,
            fetched,
            scope: AcademicScheduleScope.personal,
          );
        } finally {
          _savingSchedule = false;
        }
        if (isStale()) {
          operation.cancel();
          return;
        }
        schedule = persisted.schedule;
        operation.succeed();
      }

      final notes = await _readNotesSafely();
      if (isStale()) {
        operation?.cancel();
        return;
      }
      setState(() {
        _scheduleMode = scheduleMode;
        _schedule = schedule;
        _courses = buildCourseSpaceCourses(schedule!, notes);
        _loading = false;
        _refreshing = false;
        _error = null;
      });
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '加载课程空间失败');
      if (isStale()) {
        operation?.cancel();
        return;
      }
      if (operation != null) {
        if (error is! AcademicAffairsAuthenticationException &&
            error is! CampusAuthenticationRequired) {
          logUserFacingError(
            UserErrorContext.academic,
            error,
            stackTrace: stackTrace,
            operationId: UserOperationId.academicSchedule,
            feedbackAttempt: operation,
          );
        } else {
          operation.fail(error);
        }
      }
      setState(() {
        _loading = false;
        _refreshing = false;
        if (_schedule == null) {
          _error = error;
        } else {
          ScaffoldMessenger.of(context)
            ..hideCurrentSnackBar()
            ..showSnackBar(
              SnackBar(
                content: Text(
                  userFacingError(UserErrorContext.academic, error),
                ),
              ),
            );
        }
      });
    } finally {
      operation?.cancel();
    }
  }

  Future<void> _openCourse(CourseSpaceCourse course) async {
    if (_demoMode) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('课程记录仅支持正式校园账号')));
      return;
    }
    final schedule = _schedule;
    if (schedule == null) return;
    final target = resolveCourseSpaceTarget(
      course,
      now: widget.clock(),
      scheduleMode: _scheduleMode,
    );
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder:
            (context) =>
                widget.recordPageBuilder != null
                    ? widget.recordPageBuilder!(
                      context,
                      entry: target.entry,
                      semesterId: schedule.semesterId,
                      date: target.date,
                      courses: schedule.entries,
                      scheduleMode: _scheduleMode,
                    )
                    : CourseRecordPage(
                      entry: target.entry,
                      semesterId: schedule.semesterId,
                      date: target.date,
                      courses: schedule.entries,
                      scheduleMode: _scheduleMode,
                      clock: widget.clock,
                    ),
      ),
    );
    if (mounted) unawaited(_reloadNotes());
  }

  List<CourseSpaceCourse> get _filteredCourses {
    final query = _query.trim().toLowerCase();
    if (query.isEmpty) return _courses;
    return _courses
        .where((course) => course.matchesQuery(query))
        .toList(growable: false);
  }

  Widget _buildBody(BuildContext context) {
    if (_loading && _schedule == null) {
      return const AdaptiveLoadingState();
    }
    if (_error != null && _schedule == null) {
      return AdaptiveErrorState(
        title: userFacingError(UserErrorContext.academic, _error!),
        onRetry: () => unawaited(_load(forceRefresh: true)),
      );
    }

    final filtered = _filteredCourses;
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 840),
        child: RefreshIndicator(
          onRefresh: () => _load(forceRefresh: true),
          child: CustomScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            slivers: [
              if (_refreshing)
                const SliverToBoxAdapter(child: LinearProgressIndicator()),
              if (_courses.isNotEmpty)
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                  sliver: SliverToBoxAdapter(
                    child: AppSearchField(
                      controller: _searchController,
                      hintText: '搜索课程或教师',
                      onChanged: (value) => setState(() => _query = value),
                      onClear: () => setState(() => _query = ''),
                    ),
                  ),
                ),
              if (_courses.isEmpty)
                const SliverFillRemaining(
                  hasScrollBody: false,
                  child: AdaptiveStatusState(
                    icon: Icons.auto_stories_outlined,
                    message: '当前学期暂无课程',
                  ),
                )
              else if (filtered.isEmpty)
                const SliverFillRemaining(
                  hasScrollBody: false,
                  child: AdaptiveStatusState(
                    icon: Icons.search_off_outlined,
                    message: '没有匹配的课程',
                  ),
                )
              else
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                  sliver: SliverList.separated(
                    itemCount: filtered.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 10),
                    itemBuilder:
                        (context, index) => _buildCourseCard(filtered[index]),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCourseCard(CourseSpaceCourse course) {
    final theme = Theme.of(context);
    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        title: Text(
          course.displayName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle:
            course.teachers.isEmpty
                ? null
                : Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    course.teachers,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (course.noteCount > 0) ...[
              Text(
                '${course.noteCount} 条笔记',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 4),
            ],
            Icon(
              Icons.chevron_right,
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ],
        ),
        onTap: () => unawaited(_openCourse(course)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('课程空间'),
        actions: [
          IconButton(
            tooltip: '刷新',
            icon: const Icon(Icons.refresh),
            onPressed:
                _loading || _refreshing
                    ? null
                    : () => unawaited(_load(forceRefresh: true)),
          ),
        ],
      ),
      body:
          _demoMode
              ? _buildBody(context)
              : CampusProtectedContent(
                title: '课程空间',
                icon: Icons.auto_stories_outlined,
                builder: _buildBody,
              ),
    );
  }
}
