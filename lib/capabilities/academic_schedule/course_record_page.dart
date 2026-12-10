import 'dart:async';

import 'package:flutter/material.dart';

import '../../apps/academic_affairs/academic_affairs_models.dart';
import '../../apps/classroom_recording/classroom_recording_page.dart';
import '../../services/host_auth_state.dart';
import '../../services/logging/logger.dart';
import '../../services/platform_compatibility_service.dart';
import '../../services/reliability_event.dart';
import '../../services/teaching_schedule_service.dart';
import '../../services/usage_analytics_service.dart';
import '../../widgets/adaptive_feedback.dart';
import '../../widgets/app_bottom_sheet.dart';
import '../../widgets/app_search_field.dart';
import '../../widgets/app_selection.dart';
import '../../widgets/campus_auth_boundary.dart';
import '../east8_time.dart';
import 'classroom_live_engine.dart';
import 'classroom_playback_engine.dart';
import 'classroom_playback_store.dart';
import 'classroom_recording_repository.dart';
import 'course_record_ai_views.dart';
import 'course_record_live_panel.dart';
import 'course_record_playback_panel.dart';
import 'course_record_store.dart';
import 'recent_schedule.dart';

enum _ClassroomPhase { upcoming, live, replay, unavailable }

enum _LessonDetailTab { transcript, ppt, summary, notes }

class CourseRecordPage extends StatefulWidget {
  const CourseRecordPage({
    super.key,
    required this.entry,
    required this.semesterId,
    required this.date,
    required this.courses,
    required this.scheduleMode,
    this.occurrence,
    this.notesAvailable = true,
    this.store,
    this.repository = const ClassroomRecordingRepository(),
    this.clock = east8Now,
    this.pptImageProvider,
    this.playbackStore,
    this.enableNativePlayback,
    this.playbackCoordinator,
    this.liveCoordinator,
  });

  final AcademicPersonalScheduleEntry entry;
  final String semesterId;
  final DateTime date;
  final List<AcademicPersonalScheduleEntry> courses;
  final TeachingScheduleMode scheduleMode;
  final RecentCourse? occurrence;
  final bool notesAvailable;
  final CourseRecordStore? store;
  final ClassroomRecordingRepository repository;
  final DateTime Function() clock;
  final CourseRecordImageProvider? pptImageProvider;
  final ClassroomPlaybackStore? playbackStore;

  /// Test/override seam. Defaults to Android only; other platforms keep the
  /// authenticated school WebView.
  final bool? enableNativePlayback;

  /// Test seam for the native replay coordinator.
  final ClassroomPlaybackCoordinator? playbackCoordinator;

  /// Test seam for the native live coordinator.
  final ClassroomLiveCoordinator? liveCoordinator;

  @override
  State<CourseRecordPage> createState() => _CourseRecordPageState();
}

class _CourseRecordPageState extends State<CourseRecordPage>
    with TickerProviderStateMixin {
  final _contentKey = GlobalKey();
  int _authRevision = HostAuthState.snapshot.value.contentRevision;
  late TabController _tabs;
  late CourseRecordStore _store =
      (widget.store ?? CourseRecordStore()).forCurrentIdentity();
  late final ClassroomPlaybackStore _playbackStore =
      widget.playbackStore ?? ClassroomPlaybackStore();
  GlobalKey<CourseRecordPlaybackPanelState> _playbackKey =
      GlobalKey<CourseRecordPlaybackPanelState>();
  UniqueKey _liveKey = UniqueKey();
  double _playbackSpeed = 1;
  late DateTime _date = widget.date;
  List<CourseNote> _notes = const [];
  List<ClassroomLesson> _lessons = const [];
  ClassroomLesson? _selectedLesson;
  int? _focusedPositionMs;
  final GlobalKey _transcriptHeadingKey = GlobalKey();
  _LessonDetailTab _detailTab = _LessonDetailTab.transcript;
  ClassroomAiCapabilities _capabilities = ClassroomAiCapabilities.all;
  final Map<String, Future<ClassroomAiCapabilities>> _capabilityRequests = {};
  final _transcripts =
      <String, _MaterialState<List<ClassroomTranscriptLine>>>{};
  final _slidePositions = <String, int>{};
  final _slides = <String, _MaterialState<List<ClassroomPptSlide>>>{};
  final _summaries = <String, _MaterialState<ClassroomSummary>>{};
  String get _lessonId => _selectedLesson?.id ?? '';
  _MaterialState<List<ClassroomTranscriptLine>> get _transcriptState =>
      _transcripts.putIfAbsent(_lessonId, _MaterialState.new);
  _MaterialState<List<ClassroomPptSlide>> get _pptState =>
      _slides.putIfAbsent(_lessonId, _MaterialState.new);
  _MaterialState<ClassroomSummary> get _summaryState =>
      _summaries.putIfAbsent(_lessonId, _MaterialState.new);
  List<ClassroomTranscriptLine> get _transcript =>
      _transcriptState.data ?? const [];
  bool get _loadingTranscript => _transcriptState.loading;
  String? get _transcriptError => _transcriptState.error;
  bool get _loadingPpt => _pptState.loading;
  String? get _pptError => _pptState.error;
  bool get _loadingSummary => _summaryState.loading;
  String? get _summaryError => _summaryState.error;
  String? _platformError;
  bool _loadingPlatform = false;
  final TextEditingController _transcriptSearchController =
      TextEditingController();
  final ScrollController _episodeScrollController = ScrollController();
  String _transcriptQuery = '';
  int _requestGeneration = 0;
  int _lessonSelection = 0;

  CourseRecordLocation get _location => CourseRecordLocation(
    courseKey: CourseRecordLocation.courseKeyFor(
      widget.semesterId,
      widget.entry,
    ),
    date: _date,
  );

  bool get _isLiveSelected => _selectedLesson?.isLive == true;

  bool get _isReplaySelected =>
      _selectedLesson != null && !_isLiveSelected && _selectedLesson!.hasReplay;

  bool get _nativePlaybackEnabled =>
      _isReplaySelected &&
      (widget.enableNativePlayback ?? PlatformCompatibilityService.isAndroid);

  bool get _nativeLiveEnabled =>
      _isLiveSelected &&
      (widget.enableNativePlayback ?? PlatformCompatibilityService.isAndroid);

  /// Notes are local and always available; the three platform materials follow
  /// the switches the school exposes for this course and teaching class.
  List<_LessonDetailTab> get _visibleTabs {
    final capabilities = _capabilities;
    return [
      if (capabilities.transcript) _LessonDetailTab.transcript,
      if (capabilities.ppt) _LessonDetailTab.ppt,
      if (capabilities.summary) _LessonDetailTab.summary,
      _LessonDetailTab.notes,
    ];
  }

  static String _tabLabel(_LessonDetailTab tab) => switch (tab) {
    _LessonDetailTab.transcript => '字幕',
    _LessonDetailTab.ppt => '课件',
    _LessonDetailTab.summary => '摘要',
    _LessonDetailTab.notes => '笔记',
  };

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 4, vsync: this);
    HostAuthState.snapshot.addListener(_onIdentityChanged);
    final blocked =
        HostAuthState.initialized && HostAuthState.snapshot.value.blocksRequests;
    if (!blocked) {
      unawaited(_reloadNotes());
      unawaited(_reloadLessons());
    }
  }

  Future<void> _reloadNotes() async {
    if (!widget.notesAvailable) return;
    final location = _location;
    final revision = _authRevision;
    try {
      final notes = await _store.forLocation(location);
      if (mounted &&
          revision == _authRevision &&
          location.dayKey == _location.dayKey) {
        setState(() => _notes = notes);
      }
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '读取课程笔记失败');
      if (mounted &&
          revision == _authRevision &&
          location.dayKey == _location.dayKey) {
        _showMessage('课程记录读取失败');
      }
    }
  }

  ({DateTime start, DateTime end})? get _classTime {
    final occurrence = widget.occurrence;
    if (occurrence != null &&
        recentScheduleDate(occurrence.start) ==
            recentScheduleDate(widget.date)) {
      return (start: occurrence.start, end: occurrence.end);
    }
    final range = teachingScheduleFor(
      widget.scheduleMode,
    ).range(widget.entry.startPeriod, widget.entry.endPeriod);
    return range == null
        ? null
        : (start: range.startAt(widget.date), end: range.endAt(widget.date));
  }

  late _ClassroomPhase _phase = _phaseForTime;

  _ClassroomPhase get _phaseForTime {
    final time = _classTime;
    if (time == null) return _ClassroomPhase.unavailable;
    final now = widget.clock();
    if (now.isBefore(time.start)) return _ClassroomPhase.upcoming;
    if (now.isBefore(time.end)) return _ClassroomPhase.live;
    return _ClassroomPhase.replay;
  }

  Future<void> _reloadLessons() async {
    final generation = ++_requestGeneration;
    final phase = _phaseForTime;
    final previousId = _selectedLesson?.id;
    setState(() {
      if (phase != _phase) {
        _phase = phase;
        _selectedLesson = null;
        _lessons = const [];
        _focusedPositionMs = null;
        _playbackKey = GlobalKey<CourseRecordPlaybackPanelState>();
        _liveKey = UniqueKey();
        _capabilities = ClassroomAiCapabilities.all;
        _ensureVisibleTab();
        _syncTabs();
      }
      _loadingPlatform = true;
      _platformError = null;
    });
    final operation = UsageAnalyticsService.beginOperation(
      UserOperationId.courseRecordLessons,
    );
    try {
      final lessons =
          phase == _ClassroomPhase.live
              ? await _loadLiveAndReplayEpisodes()
              : await _loadReplayEpisodes(phase);
      if (!mounted || generation != _requestGeneration) {
        operation.cancel();
        return;
      }
      operation.succeed();
      setState(() {
        _lessons = lessons;
        _loadingPlatform = false;
      });
      if (_lessons.isNotEmpty) {
        final chosen = _pickInitialEpisode(_lessons, previousId: previousId);
        await _selectLesson(chosen);
      } else if (_selectedLesson != null) {
        setState(() {
          _selectedLesson = null;
          _focusedPositionMs = null;
          _capabilities = ClassroomAiCapabilities.all;
          _ensureVisibleTab();
          _syncTabs();
        });
      }
    } on ClassroomRecordingException catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '加载课堂实录列表失败');
      operation.fail(error);
      if (!mounted || generation != _requestGeneration) return;
      setState(() {
        _loadingPlatform = false;
        _platformError = error.message;
      });
    } on FormatException catch (_, stackTrace) {
      const error = FormatException('课堂信息格式异常');
      AppLogger.error(error, stackTrace: stackTrace, context: '解析课堂实录列表失败');
      operation.fail(error);
      if (!mounted || generation != _requestGeneration) return;
      setState(() {
        _loadingPlatform = false;
        _platformError = '课堂信息暂时不可用';
      });
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '加载课堂实录列表失败');
      operation.fail(error);
      if (!mounted || generation != _requestGeneration) return;
      setState(() {
        _loadingPlatform = false;
        _platformError = '连接失败，请重试';
      });
    }
  }

  Future<List<ClassroomLesson>> _loadLiveAndReplayEpisodes() async {
    final live = matchClassroomLessons(
      await widget.repository.liveLessons(now: widget.clock()),
      courseCode: widget.entry.courseCode,
      courseName: widget.entry.displayName,
    )..sort((a, b) => b.start.compareTo(a.start));
    final liveIds = {for (final item in live) item.id};
    final preferredTeclId =
        live
            .map((item) => item.teachingClassId.trim())
            .where((id) => id.isNotEmpty)
            .firstOrNull;
    var replays = <ClassroomLesson>[];
    try {
      replays = (await _loadTeachingClassReplayEpisodes(
            preferredTeclId: preferredTeclId,
          ))
          .where((item) => !liveIds.contains(item.id))
          .toList(growable: false);
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '加载课程回放选集失败');
    }
    return [...live, ...replays];
  }

  Future<List<ClassroomLesson>> _loadReplayEpisodes(
    _ClassroomPhase phase,
  ) async {
    if (phase != _ClassroomPhase.replay) {
      return _loadTeachingClassReplayEpisodes();
    }
    try {
      final episodes = await _loadTeachingClassReplayEpisodes();
      if (episodes.isNotEmpty) return episodes;
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '加载课程选集失败，回退按日查询');
    }
    final day = DateTime(widget.date.year, widget.date.month, widget.date.day);
    final daily =
        matchClassroomLessons(
            await widget.repository.lessons(
              from: day,
              to: day
                  .add(const Duration(days: 1))
                  .subtract(const Duration(seconds: 1)),
            ),
            courseCode: widget.entry.courseCode,
            courseName: widget.entry.displayName,
          )
          .where((lesson) => lesson.hasReplay)
          .toList(growable: false);
    if (daily.isEmpty) return const [];
    final teclId =
        daily
            .map((item) => item.teachingClassId.trim())
            .where((id) => id.isNotEmpty)
            .firstOrNull;
    if (teclId != null) {
      try {
        final expanded = await _loadTeachingClassReplayEpisodes(
          preferredTeclId: teclId,
        );
        if (expanded.isNotEmpty) return expanded;
      } catch (error, stackTrace) {
        AppLogger.error(error, stackTrace: stackTrace, context: '扩展教学班选集失败');
      }
    }
    return [...daily]..sort((a, b) => b.start.compareTo(a.start));
  }

  Future<List<ClassroomLesson>> _loadTeachingClassReplayEpisodes({
    String? preferredTeclId,
  }) async {
    final ids = <String>[];
    if (preferredTeclId != null && preferredTeclId.trim().isNotEmpty) {
      ids.add(preferredTeclId.trim());
    } else {
      final classes = await widget.repository.teachingClasses();
      final matched = matchClassroomTeachingClass(
        classes,
        courseSequence: widget.entry.courseSequence,
        courseCode: widget.entry.courseCode,
        courseName: widget.entry.displayName,
      );
      for (final item in matched) {
        final id = item.teachingClassId.trim();
        if (id.isNotEmpty && !ids.contains(id)) ids.add(id);
      }
    }
    if (ids.isEmpty) return const [];
    final byId = <String, ClassroomLesson>{};
    for (final id in ids) {
      final list = await widget.repository.teachingClassLessons(id);
      for (final lesson in list) {
        if (lesson.hasReplay) byId.putIfAbsent(lesson.id, () => lesson);
      }
    }
    return byId.values.toList(growable: false)
      ..sort((a, b) => b.start.compareTo(a.start));
  }

  ClassroomLesson _pickInitialEpisode(
    List<ClassroomLesson> lessons, {
    String? previousId,
  }) {
    if (previousId != null) {
      for (final item in lessons) {
        if (item.id == previousId) return item;
      }
    }
    for (final item in lessons) {
      if (item.isLive) return item;
    }
    final targetDate = DateTime(
      widget.date.year,
      widget.date.month,
      widget.date.day,
    );
    final sameDay =
        lessons
            .where(
              (item) =>
                  item.start.year == targetDate.year &&
                  item.start.month == targetDate.month &&
                  item.start.day == targetDate.day,
            )
            .toList();
    if (sameDay.isNotEmpty) {
      final targetStart = _classTime?.start;
      if (targetStart != null) {
        sameDay.sort(
          (a, b) => a.start
              .difference(targetStart)
              .abs()
              .compareTo(b.start.difference(targetStart).abs()),
        );
      }
      return sameDay.first;
    }
    return lessons.first;
  }

  bool get _canOpenSchoolPage =>
      _isLiveSelected || _isReplaySelected || _platformError != null;

  Future<void> _openSchoolPage({bool live = false}) async {
    if (!_canOpenSchoolPage) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ClassroomRecordingPage(live: live),
      ),
    );
    if (mounted && _phaseForTime != _phase) await _reloadLessons();
  }

  void _materialChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _selectLesson(ClassroomLesson lesson, {int? focusMs}) async {
    final selection = ++_lessonSelection;
    final generation = _requestGeneration;
    final lessonDate = DateTime(
      lesson.start.year,
      lesson.start.month,
      lesson.start.day,
    );
    final dateChanged =
        _date.year != lessonDate.year ||
        _date.month != lessonDate.month ||
        _date.day != lessonDate.day;
    final idChanged = _selectedLesson?.id != lesson.id;
    if (idChanged || _selectedLesson != lesson || dateChanged) {
      setState(() {
        _selectedLesson = lesson;
        if (dateChanged) {
          _date = lessonDate;
          _notes = const [];
        }
        if (idChanged) {
          _focusedPositionMs = null;
          _transcriptQuery = '';
          _transcriptSearchController.clear();
          _playbackKey = GlobalKey<CourseRecordPlaybackPanelState>();
          _liveKey = UniqueKey();
          // Never inherit the previous course's switches.
          _capabilities = ClassroomAiCapabilities.all;
          _ensureVisibleTab();
          _syncTabs();
        }
      });
    }
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _scrollEpisodeIntoView(lesson.id),
    );
    if (dateChanged) unawaited(_reloadNotes());
    if (!lesson.isLive && lesson.hasReplay) {
      await _loadCapabilities(lesson);
    }
    if (!mounted ||
        generation != _requestGeneration ||
        selection != _lessonSelection) {
      return;
    }
    if (focusMs != null) {
      _focusedPositionMs = focusMs;
      _selectTab(_LessonDetailTab.transcript);
    }
    await _loadCurrentMaterial();
  }

  void _scrollEpisodeIntoView(String lessonId) {
    if (!mounted || !_episodeScrollController.hasClients) return;
    final index = _lessons.indexWhere((lesson) => lesson.id == lessonId);
    if (index < 0) return;
    final (_, cardWidth) = _episodeMetrics(context);
    final max = _episodeScrollController.position.maxScrollExtent;
    if (max <= 0) return;
    final target = (index * (cardWidth + 10) - 36).clamp(0.0, max);
    unawaited(
      _episodeScrollController.animateTo(
        target,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      ),
    );
  }

  Future<void> _loadCapabilities(ClassroomLesson lesson) async {
    final revision = _authRevision;
    final request = _capabilityRequests.putIfAbsent(
      lesson.id,
      () => _resolveCapabilities(lesson),
    );
    final capabilities = await request;
    if (!mounted ||
        revision != _authRevision ||
        _selectedLesson?.id != lesson.id ||
        capabilities == _capabilities) {
      return;
    }
    setState(() {
      _capabilities = capabilities;
      _ensureVisibleTab();
      _syncTabs();
    });
  }

  /// Both switches narrow the result; an unreadable source leaves it unchanged,
  /// so a failed request keeps every material visible instead of hiding it.
  Future<ClassroomAiCapabilities> _resolveCapabilities(
    ClassroomLesson lesson,
  ) async {
    final results = await Future.wait([
      _capabilitiesOrNull(
        () => widget.repository.courseAiCapabilities(lesson.id),
      ),
      _capabilitiesOrNull(
        () => widget.repository.classAiCapabilities(lesson.teachingClassId),
      ),
    ]);
    var capabilities = ClassroomAiCapabilities.all;
    for (final value in results) {
      if (value != null) capabilities = capabilities.merge(value);
    }
    return capabilities;
  }

  static Future<ClassroomAiCapabilities?> _capabilitiesOrNull(
    Future<ClassroomAiCapabilities?> Function() load,
  ) async {
    try {
      return await load();
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '读取课堂 AI 开关失败');
      return null;
    }
  }

  void _ensureVisibleTab() {
    final tabs = _visibleTabs;
    if (tabs.contains(_detailTab)) return;
    _detailTab = tabs.first;
  }

  void _syncTabs() {
    final count = _visibleTabs.length;
    if (_tabs.length == count) return;
    final previous = _tabs;
    _tabs = TabController(length: count, vsync: this);
    final index = _visibleTabs.indexOf(_detailTab);
    if (index > 0) _tabs.index = index;
    // The mounted TabBar still references the old controller this frame.
    WidgetsBinding.instance.addPostFrameCallback((_) => previous.dispose());
  }

  ClassroomLesson? get _nextLesson {
    final current = _selectedLesson;
    if (current == null) return null;
    ClassroomLesson? next;
    for (final lesson in _lessons) {
      if (!lesson.hasReplay || lesson.isLive) continue;
      if (!lesson.start.isAfter(current.start)) continue;
      if (next == null || lesson.start.isBefore(next.start)) {
        next = lesson;
      }
    }
    return next;
  }

  Future<void> _playNextLesson(bool fullscreen) async {
    final next = _nextLesson;
    if (next == null) return;
    final revision = _authRevision;
    unawaited(_selectLesson(next));
    final selection = _lessonSelection;
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted ||
        revision != _authRevision ||
        selection != _lessonSelection ||
        _selectedLesson?.id != next.id) {
      return;
    }
    await _playbackKey.currentState?.playFromStart(fullscreen: fullscreen);
  }

  void _selectTab(_LessonDetailTab tab) {
    if (!_visibleTabs.contains(tab)) return;
    setState(() => _detailTab = tab);
    final index = _visibleTabs.indexOf(tab);
    if (_tabs.index != index) _tabs.animateTo(index);
    unawaited(_loadCurrentMaterial());
    unawaited(_revealMaterial());
  }

  Future<void> _loadCurrentMaterial({bool force = false}) async {
    final lesson = _selectedLesson;
    if (lesson == null || lesson.isLive || !lesson.hasReplay) return;
    if (!_visibleTabs.contains(_detailTab)) return;
    switch (_detailTab) {
      case _LessonDetailTab.transcript:
        await _loadTranscript(lesson, force: force);
      case _LessonDetailTab.ppt:
        await _loadPpt(lesson, force: force);
      case _LessonDetailTab.summary:
        await _loadSummary(lesson, force: force);
      case _LessonDetailTab.notes:
        if (force) await _reloadNotes();
    }
  }

  Future<void> _loadTranscript(ClassroomLesson lesson, {bool force = false}) =>
      _transcripts
          .putIfAbsent(lesson.id, _MaterialState.new)
          .load(
            () => widget.repository.transcript(lesson.id),
            _materialChanged,
            contextLabel: '字幕',
            force: force,
          );

  Future<void> _loadPpt(ClassroomLesson lesson, {bool force = false}) => _slides
      .putIfAbsent(lesson.id, _MaterialState.new)
      .load(
        () => widget.repository.ppt(lesson.id),
        _materialChanged,
        contextLabel: '课件',
        force: force,
      );

  Future<void> _loadSummary(ClassroomLesson lesson, {bool force = false}) =>
      _summaries
          .putIfAbsent(lesson.id, _MaterialState.new)
          .load(
            () => widget.repository.summary(lesson.id),
            _materialChanged,
            contextLabel: '摘要',
            force: force,
          );

  void _onIdentityChanged() {
    final snapshot = HostAuthState.snapshot.value;
    if (snapshot.contentRevision == _authRevision) return;
    _authRevision = snapshot.contentRevision;
    _store = (widget.store ?? CourseRecordStore()).forCurrentIdentity();
    ++_requestGeneration;
    setState(() {
      _notes = const [];
      _lessons = const [];
      _loadingPlatform = false;
      _platformError = null;
      _selectedLesson = null;
      _transcripts.clear();
      _slides.clear();
      _slidePositions.clear();
      _summaries.clear();
      _capabilities = ClassroomAiCapabilities.all;
      _capabilityRequests.clear();
      _ensureVisibleTab();
      _syncTabs();
      _playbackKey = GlobalKey<CourseRecordPlaybackPanelState>();
      _liveKey = UniqueKey();
    });
    if (!snapshot.blocksRequests) {
      unawaited(_reloadNotes());
      unawaited(_reloadLessons());
    }
  }

  Future<void> _revealMaterial() async {
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    final content = _contentKey.currentContext;
    final box = content?.findRenderObject();
    if (content == null ||
        !content.mounted ||
        box is! RenderBox ||
        !box.hasSize) {
      return;
    }
    if (box.localToGlobal(Offset.zero).dy >
        MediaQuery.sizeOf(context).height - 180) {
      await Scrollable.ensureVisible(
        content,
        alignment: .25,
        duration: const Duration(milliseconds: 180),
      );
    }
  }

  @override
  void dispose() {
    HostAuthState.snapshot.removeListener(_onIdentityChanged);
    _episodeScrollController.dispose();
    _transcriptSearchController.dispose();
    _tabs.dispose();
    super.dispose();
  }

  Future<void> _focusTranscriptSeconds(int seconds) async {
    final lesson = _selectedLesson;
    if (lesson == null) return;
    final positionMs = (seconds < 0 ? 0 : seconds) * 1000;
    // The transcript tab follows the school switch; a timestamp still seeks
    // playback when the course has no transcript material.
    final canFocusTranscript = _visibleTabs.contains(
      _LessonDetailTab.transcript,
    );
    setState(() {
      if (canFocusTranscript) {
        _detailTab = _LessonDetailTab.transcript;
        _tabs.animateTo(
          _visibleTabs.indexOf(_LessonDetailTab.transcript),
        );
        _transcriptQuery = '';
        _transcriptSearchController.clear();
      }
      _focusedPositionMs = positionMs;
    });
    if (canFocusTranscript) {
      if (_transcript.isEmpty && !_loadingTranscript) {
        await _loadTranscript(lesson);
      }
      if (!mounted) return;
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
    }
    final playback = _playbackKey.currentState;
    if (playback != null) {
      unawaited(playback.seekToSeconds(seconds));
    }
    if (canFocusTranscript) await _scrollToTranscriptHeading();
  }

  void _seekPlayback(int milliseconds) {
    final playback = _playbackKey.currentState;
    if (playback == null) return;
    unawaited(playback.seekToMilliseconds(milliseconds));
  }

  Future<void> _scrollToTranscriptHeading() async {
    final heading = _transcriptHeadingKey.currentContext;
    if (heading != null && heading.mounted) {
      await Scrollable.ensureVisible(
        heading,
        alignment: .12,
        duration: const Duration(milliseconds: 250),
      );
    }
  }

  Future<void> _openNoteAnchor(CourseNote note) async {
    ClassroomLesson? lesson;
    for (final candidate in _lessons) {
      if (candidate.id == note.lessonId) {
        lesson = candidate;
        break;
      }
    }
    if (lesson == null || note.positionMs == null) {
      _showMessage('关联课程实录暂不可用');
      return;
    }
    final generation = _requestGeneration;
    final pendingSelection = _selectLesson(lesson, focusMs: note.positionMs);
    final selection = _lessonSelection;
    bool isCurrent() =>
        mounted &&
        generation == _requestGeneration &&
        selection == _lessonSelection;
    await pendingSelection;
    if (!isCurrent()) return;
    await WidgetsBinding.instance.endOfFrame;
    if (!isCurrent()) return;
    final playback = _playbackKey.currentState;
    if (playback != null) {
      unawaited(playback.seekToMilliseconds(note.positionMs!));
    }
    await _scrollToTranscriptHeading();
  }

  List<ClassroomTranscriptLine> get _visibleTranscript {
    final position = _focusedPositionMs;
    if (position == null || _transcript.isEmpty) return _transcript;
    var index = _transcript.indexWhere(
      (line) => position >= line.startMs && position < line.endMs,
    );
    if (index < 0) {
      index = _transcript.indexWhere((line) => line.startMs >= position);
      if (index < 0) index = _transcript.length - 1;
    }
    return _transcript
        .skip((index - 2).clamp(0, _transcript.length))
        .take(5)
        .toList(growable: false);
  }

  Future<List<String>?> _chooseNoteTags(
    Set<String> current,
    Set<String> options,
  ) {
    final selected = {...current};
    var draft = '';
    return showAppBottomSheet<List<String>>(
      context: context,
      builder:
          (context) => StatefulBuilder(
            builder: (context, refresh) {
              void addTag() {
                final tag = draft.trim();
                if (tag.isEmpty) return;
                refresh(() {
                  options.add(tag);
                  selected.add(tag);
                  draft = '';
                });
              }

              return SafeArea(
                top: false,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    AppSheetHeader(
                      title: '标签',
                      actions: [
                        TextButton(
                          onPressed:
                              () => Navigator.pop(
                                context,
                                selected.toList(growable: false),
                              ),
                          child: const Text('完成'),
                        ),
                      ],
                    ),
                    Flexible(
                      child: ListView(
                        shrinkWrap: true,
                        children: [
                          for (final tag in options)
                            CheckboxListTile(
                              title: Text(tag),
                              value: selected.contains(tag),
                              onChanged:
                                  (checked) => refresh(() {
                                    if (checked == true) {
                                      selected.add(tag);
                                    } else {
                                      selected.remove(tag);
                                    }
                                  }),
                            ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                      child: Row(
                        children: [
                          Expanded(
                            child: TextFormField(
                              key: ValueKey('note-tag-input-${options.length}'),
                              maxLength: 24,
                              textInputAction: TextInputAction.done,
                              decoration: const InputDecoration(
                                hintText: '新标签',
                                counterText: '',
                              ),
                              onChanged:
                                  (value) => refresh(() => draft = value),
                              onFieldSubmitted: (_) => addTag(),
                            ),
                          ),
                          IconButton(
                            tooltip: '添加标签',
                            onPressed: draft.trim().isEmpty ? null : addTag,
                            icon: const Icon(Icons.add),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
    );
  }

  Future<void> _addNote({
    ClassroomTranscriptLine? line,
    CourseNote? existing,
  }) async {
    if (!widget.notesAvailable) return;
    var draft = existing?.text ?? '';
    final selectedTags = <String>{...existing?.tags ?? const <String>[]};
    final revision = _authRevision;
    final store = _store;
    final List<CourseNote> savedNotes;
    try {
      savedNotes = await store.all();
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '读取已有笔记标签失败');
      if (mounted && revision == _authRevision) _showMessage('课程记录读取失败');
      return;
    }
    if (!mounted || revision != _authRevision) return;
    final tagOptions = <String>{
      ...selectedTags,
      ...savedNotes.expand((note) => note.tags),
      '重点',
      '作业',
      '疑问',
      '待复习',
    };
    final result = await showAppBottomSheet<(List<String>, String)>(
      context: context,
      builder:
          (dialogContext) => StatefulBuilder(
            builder:
                (dialogContext, refresh) => SafeArea(
                  top: false,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      AppSheetHeader(
                        title: existing == null ? '记笔记' : '编辑笔记',
                        actions: [
                          FilledButton(
                            onPressed:
                                draft.trim().isEmpty
                                    ? null
                                    : () => Navigator.pop(dialogContext, (
                                      selectedTags.toList(growable: false),
                                      draft.trim(),
                                    )),
                            child: const Text('保存'),
                          ),
                        ],
                      ),
                      Flexible(
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  for (final tag in selectedTags)
                                    InputChip(
                                      label: Text(tag),
                                      onDeleted:
                                          () => refresh(
                                            () => selectedTags.remove(tag),
                                          ),
                                    ),
                                  ActionChip(
                                    avatar: const Icon(Icons.add, size: 18),
                                    label: const Text('标签'),
                                    onPressed: () async {
                                      final chosen = await _chooseNoteTags(
                                        selectedTags,
                                        tagOptions,
                                      );
                                      if (chosen != null &&
                                          dialogContext.mounted) {
                                        refresh(() {
                                          selectedTags
                                            ..clear()
                                            ..addAll(chosen);
                                        });
                                      }
                                    },
                                  ),
                                ],
                              ),
                              const SizedBox(height: 16),
                              TextFormField(
                                initialValue: existing?.text,
                                onChanged:
                                    (value) => refresh(() => draft = value),
                                autofocus: true,
                                keyboardType: TextInputType.multiline,
                                textCapitalization:
                                    TextCapitalization.sentences,
                                minLines: 10,
                                maxLines: null,
                                textAlignVertical: TextAlignVertical.top,
                                decoration: InputDecoration(
                                  hintText: '写下这节课的重点…',
                                  filled: true,
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(16),
                                    borderSide: BorderSide.none,
                                  ),
                                  enabledBorder: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(16),
                                    borderSide: BorderSide.none,
                                  ),
                                  focusedBorder: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(16),
                                    borderSide: BorderSide.none,
                                  ),
                                  contentPadding: const EdgeInsets.all(16),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
          ),
    );
    if (result == null || !mounted || revision != _authRevision) return;
    final now = DateTime.now().toUtc();
    try {
      await store.save(
        CourseNote(
          id: existing?.id ?? '${now.microsecondsSinceEpoch}',
          courseKey: _location.courseKey,
          dayKey: _location.dayKey,
          tags: result.$1,
          text: result.$2,
          createdAt: existing?.createdAt ?? now,
          lessonId:
              existing?.lessonId ?? (line == null ? null : _selectedLesson?.id),
          positionMs: existing?.positionMs ?? line?.startMs,
        ),
      );
      if (mounted && revision == _authRevision) await _reloadNotes();
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '保存课程笔记失败');
      if (mounted && revision == _authRevision) _showMessage('保存失败，请重试');
    }
  }

  Future<void> _moveNote(CourseNote note) async {
    final revision = _authRevision;
    final store = _store;
    final options = <AcademicPersonalScheduleEntry>[];
    final seen = <String>{};
    for (final entry in widget.courses) {
      final key = CourseRecordLocation.courseKeyFor(widget.semesterId, entry);
      if (seen.add(key)) options.add(entry);
    }
    final selectedOption = await showAppSelectionSheet<AcademicPersonalScheduleEntry>(
      context,
      title: '迁移到课程或日期',
      value: widget.entry,
      options: [
        for (final entry in options)
          AppSelectionOption(
            value: entry,
            label: entry.displayName,
            subtitle: entry.teacher.isEmpty ? null : entry.teacher,
          ),
      ],
    );
    final target = selectedOption?.value;
    if (target == null || !mounted || revision != _authRevision) return;
    final date = await showDatePicker(
      context: context,
      initialDate: _date,
      firstDate: DateTime(2020),
      lastDate: DateTime(east8Now().year + 2),
    );
    if (date == null || !mounted || revision != _authRevision) return;
    final location = CourseRecordLocation(
      courseKey: CourseRecordLocation.courseKeyFor(widget.semesterId, target),
      date: date,
    );
    try {
      await store.move(note.id, location);
      if (!mounted || revision != _authRevision) return;
      await _reloadNotes();
      if (mounted && revision == _authRevision) {
        _showMessage('已迁移到${target.displayName}');
      }
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '迁移课程笔记失败');
      if (mounted && revision == _authRevision) _showMessage('迁移失败，请重试');
    }
  }

  Future<void> _deleteNote(CourseNote note) async {
    final revision = _authRevision;
    final store = _store;
    try {
      await store.delete(note.id);
      if (!mounted || revision != _authRevision) return;
      await _reloadNotes();
      if (!mounted || revision != _authRevision) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: const Text('已删除笔记'),
            duration: const Duration(seconds: 4),
            persist: false,
            action: SnackBarAction(
              label: '撤销',
              onPressed: () async {
                if (!mounted || revision != _authRevision) return;
                try {
                  await store.save(note);
                  if (!mounted || revision != _authRevision) return;
                  await _reloadNotes();
                } catch (error, stackTrace) {
                  AppLogger.error(
                    error,
                    stackTrace: stackTrace,
                    context: '撤销删除课程笔记失败',
                  );
                  if (mounted && revision == _authRevision) {
                    _showMessage('恢复失败，请重试');
                  }
                }
              },
            ),
          ),
        );
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '删除课程笔记失败');
      if (mounted && revision == _authRevision) _showMessage('删除失败，请重试');
    }
  }

  void _showMessage(String message) => ScaffoldMessenger.of(
    context,
  ).showSnackBar(SnackBar(content: Text(message)));

  static String _time(int ms) {
    final seconds = ms ~/ 1000;
    return '${(seconds ~/ 60).toString().padLeft(2, '0')}:${(seconds % 60).toString().padLeft(2, '0')}';
  }

  Widget _buildTranscriptSection() {
    final theme = Theme.of(context);
    final query = _transcriptQuery.trim().toLowerCase();
    final matches = _filteredTranscript;
    return Column(
      key: _transcriptHeadingKey,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_transcript.isNotEmpty) ...[
          AppSearchField(
            controller: _transcriptSearchController,
            hintText: '搜索本节字幕',
            onChanged:
                (value) => setState(() {
                  _transcriptQuery = value;
                  _focusedPositionMs = null;
                }),
            onClear:
                () => setState(() {
                  _transcriptQuery = '';
                  _focusedPositionMs = null;
                }),
          ),
          const SizedBox(height: 12),
          if (query.isNotEmpty)
            Text(
              '找到 ${matches.length} 段字幕',
              style: theme.textTheme.labelMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
        ],
        if (_focusedPositionMs != null)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: () => setState(() => _focusedPositionMs = null),
              child: const Text('查看全部字幕'),
            ),
          ),
        if (_loadingTranscript)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 24),
            child: AdaptiveLoadingState(),
          ),
        if (_transcriptError != null)
          AdaptiveErrorState(
            title: _transcriptError!,
            onRetry: () => _loadTranscript(_selectedLesson!, force: true),
          ),
        if (!_loadingTranscript &&
            _transcript.isEmpty &&
            _transcriptError == null)
          const AdaptiveStatusState(
            icon: Icons.subtitles_off_outlined,
            message: '本节暂无可用字幕',
          ),
        if (query.isNotEmpty && matches.isEmpty)
          const AdaptiveStatusState(
            icon: Icons.search_off_outlined,
            message: '没有匹配的字幕，试试其他关键词',
          ),
      ],
    );
  }

  List<ClassroomTranscriptLine> get _filteredTranscript {
    final query = _transcriptQuery.trim().toLowerCase();
    return _visibleTranscript
        .where((line) => line.text.toLowerCase().contains(query))
        .toList();
  }

  Widget _buildTranscriptLine(ClassroomTranscriptLine line) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              if (_nativePlaybackEnabled)
                Tooltip(
                  message: '定位视频',
                  child: TextButton.icon(
                    onPressed: () => _seekPlayback(line.startMs),
                    style: TextButton.styleFrom(
                      padding: EdgeInsets.zero,
                      alignment: Alignment.centerLeft,
                    ),
                    icon: const Icon(Icons.play_arrow_rounded, size: 18),
                    label: Text(_time(line.startMs)),
                  ),
                )
              else
                Text(
                  _time(line.startMs),
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.primary,
                  ),
                ),
              const Spacer(),
              if (widget.notesAvailable)
                IconButton(
                  tooltip: '在此时间添加笔记',
                  icon: const Icon(Icons.add_comment_outlined, size: 20),
                  onPressed: () => _addNote(line: line),
                ),
            ],
          ),
          SelectableText(
            line.text,
            style: theme.textTheme.bodyLarge?.copyWith(height: 1.6),
          ),
        ],
      ),
    );
  }

  Widget _buildPptSection() {
    final lesson = _selectedLesson;
    if (lesson == null) return const SizedBox.shrink();
    final slides = _pptState.data;
    if (slides == null && (_loadingPpt || _pptError == null)) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 24),
        child: AdaptiveLoadingState(),
      );
    }
    if (_pptError != null && (slides == null || slides.isEmpty)) {
      return AdaptiveErrorState(
        title: _pptError!,
        onRetry: () => unawaited(_loadPpt(lesson, force: true)),
      );
    }
    if (slides == null || slides.isEmpty) {
      return const AdaptiveStatusState(
        icon: Icons.slideshow_outlined,
        message: '本节暂无课件',
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_loadingPpt) const LinearProgressIndicator(),
        if (_pptError != null)
          TextButton(
            onPressed: () => _loadPpt(lesson, force: true),
            child: const Text('更新失败，重试'),
          ),
        CourseRecordPptView(
          key: ValueKey('ppt-${lesson.id}'),
          initialIndex: _slidePositions[lesson.id] ?? 0,
          onPageChanged: (index) => _slidePositions[lesson.id] = index,
          slides: slides,
          imageProvider:
              widget.pptImageProvider ?? defaultCourseRecordImageProvider,
          onFocusSeconds: _focusTranscriptSeconds,
        ),
      ],
    );
  }

  Widget _buildSummarySection() {
    final lesson = _selectedLesson;
    if (lesson == null) return const SizedBox.shrink();
    final loaded = _summaryState.loaded;
    final summary = _summaryState.data;
    if (!loaded && (_loadingSummary || _summaryError == null)) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 24),
        child: AdaptiveLoadingState(),
      );
    }
    if (_summaryError != null &&
        (!loaded || summary == null || summary.isEmpty)) {
      return AdaptiveErrorState(
        title: _summaryError!,
        onRetry: () => unawaited(_loadSummary(lesson, force: true)),
      );
    }
    if (summary == null || summary.isEmpty) {
      return const AdaptiveStatusState(
        icon: Icons.auto_awesome_outlined,
        message: '本节暂无摘要',
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_loadingSummary) const LinearProgressIndicator(),
        if (_summaryError != null)
          TextButton(
            onPressed: () => _loadSummary(lesson, force: true),
            child: const Text('更新失败，重试'),
          ),
        CourseRecordSummaryView(
          summary: summary,
          onFocusSeconds: _focusTranscriptSeconds,
        ),
      ],
    );
  }

  Widget _buildNotes() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Row(
        children: [
          Expanded(
            child:
                _notes.isEmpty
                    ? const SizedBox.shrink()
                    : Text(
                      '${_notes.length} 条笔记',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
          ),
          FilledButton.tonalIcon(
            onPressed: _addNote,
            icon: const Icon(Icons.edit_note),
            label: const Text('记笔记'),
          ),
        ],
      ),
      const SizedBox(height: 12),
      if (_notes.isEmpty)
        const AdaptiveStatusState(
          icon: Icons.edit_note_outlined,
          message: '暂无笔记',
        ),
      for (final note in _notes)
        Card(
          margin: const EdgeInsets.only(bottom: 12),
          child: ListTile(
            contentPadding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
            minVerticalPadding: 12,
            title: Text(note.text),
            subtitle:
                note.tags.isEmpty && note.positionMs == null
                    ? null
                    : Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Wrap(
                        spacing: 10,
                        runSpacing: 4,
                        children: [
                          for (final tag in note.tags) Text('#$tag'),
                          if (note.positionMs != null)
                            Text(_time(note.positionMs!)),
                        ],
                      ),
                    ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (note.lessonId != null && note.positionMs != null)
                  IconButton(
                    tooltip: '定位字幕',
                    icon: const Icon(Icons.subtitles_outlined),
                    onPressed: () => _openNoteAnchor(note),
                  ),
                PopupMenuButton<String>(
                  tooltip: '笔记操作',
                  onSelected: (action) {
                    switch (action) {
                      case 'edit':
                        unawaited(_addNote(existing: note));
                      case 'move':
                        unawaited(_moveNote(note));
                      case 'delete':
                        unawaited(_deleteNote(note));
                    }
                  },
                  itemBuilder:
                      (context) => [
                        const PopupMenuItem(value: 'edit', child: Text('编辑')),
                        const PopupMenuItem(value: 'move', child: Text('迁移')),
                        PopupMenuItem(
                          value: 'delete',
                          child: Text(
                            '删除',
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            ),
                          ),
                        ),
                      ],
                ),
              ],
            ),
            onTap: () => _addNote(existing: note),
          ),
        ),
    ],
  );

  Future<void> _refreshVisible() async {
    final phase = _phaseForTime;
    if (phase != _phase || _selectedLesson == null) {
      await _reloadLessons();
      return;
    }
    if (_isLiveSelected || _detailTab == _LessonDetailTab.notes) {
      return _reloadNotes();
    }
    if (!_isReplaySelected) {
      return _reloadLessons();
    }
    await _loadCurrentMaterial(force: true);
  }

  String _lessonTime(ClassroomLesson lesson) =>
      '${_clockTime(lesson.start)}–${_clockTime(lesson.end)}';

  static String _clockTime(DateTime time) =>
      '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';

  static const _weekdays = ['', '一', '二', '三', '四', '五', '六', '日'];

  String _episodeTitle(ClassroomLesson lesson) {
    final base =
        lesson.weekNumber != null && lesson.periodNumber != null
            ? '第${lesson.weekNumber}周-周${_weekdays[(lesson.weekday ?? lesson.start.weekday).clamp(1, 7)]} 第${lesson.periodNumber}节'
            : lesson.periodNumber != null
            ? '第${lesson.periodNumber}节'
            : '${lesson.start.month}月${lesson.start.day}日 ${_lessonTime(lesson)}';
    return lesson.isLive ? '直播中 · $base' : base;
  }

  String _episodeSubtitle(ClassroomLesson lesson) {
    final y = lesson.start.year.toString().padLeft(4, '0');
    final m = lesson.start.month.toString().padLeft(2, '0');
    final d = lesson.start.day.toString().padLeft(2, '0');
    final time = _clockTime(lesson.start);
    return lesson.classroom.isEmpty
        ? '$y-$m-$d $time'
        : '$y-$m-$d $time ${lesson.classroom}';
  }

  (double height, double width) _episodeMetrics(BuildContext context) {
    final scale = (MediaQuery.textScalerOf(context).scale(14) / 14).clamp(
      1.0,
      1.5,
    );
    return (
      (74 * scale).clamp(74.0, 120.0),
      (196 * scale.clamp(1.0, 1.25)).clamp(196.0, 245.0),
    );
  }

  Widget _buildEpisodeCard(
    BuildContext context,
    ClassroomLesson lesson, {
    required bool selected,
    required VoidCallback onTap,
    required Key cardKey,
  }) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final titleColor = selected ? colors.onPrimary : colors.onSurface;
    final subtitleColor =
        selected
            ? colors.onPrimary.withValues(alpha: .88)
            : colors.onSurfaceVariant;
    return Semantics(
      selected: selected,
      button: true,
      child: Material(
        key: cardKey,
        color: selected ? colors.primary : colors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side:
              selected
                  ? BorderSide.none
                  : BorderSide(color: colors.outlineVariant),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    if (selected) ...[
                      Icon(
                        Icons.equalizer_rounded,
                        size: 16,
                        color: titleColor,
                      ),
                      const SizedBox(width: 6),
                    ],
                    Expanded(
                      child: Text(
                        _episodeTitle(lesson),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall?.copyWith(
                          color: titleColor,
                          fontWeight:
                              selected ? FontWeight.w600 : FontWeight.w500,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  _episodeSubtitle(lesson),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: subtitleColor,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _showEpisodeSheet() async {
    final chosen = await showAppBottomSheet<ClassroomLesson>(
      context: context,
      builder:
          (sheetContext) => SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                AppSheetHeader(title: '选集 · ${_lessons.length}'),
                Flexible(
                  child: ListView.separated(
                    shrinkWrap: true,
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
                    itemCount: _lessons.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 10),
                    itemBuilder: (context, index) {
                      final lesson = _lessons[index];
                      return _buildEpisodeCard(
                        context,
                        lesson,
                        selected: lesson.id == _selectedLesson?.id,
                        cardKey: ValueKey('course-episode-sheet-${lesson.id}'),
                        onTap: () => Navigator.pop(sheetContext, lesson),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
    );
    if (chosen != null && mounted) {
      await _selectLesson(chosen);
    }
  }

  Widget _buildEpisodeStrip(BuildContext context) {
    final theme = Theme.of(context);
    final (cardHeight, cardWidth) = _episodeMetrics(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 8, 8),
          child: Row(
            children: [
              Text(
                '选集',
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const Spacer(),
              TextButton(
                key: const ValueKey('course-episodes-all'),
                onPressed: _showEpisodeSheet,
                style: TextButton.styleFrom(
                  foregroundColor: theme.colorScheme.onSurfaceVariant,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('共计 ${_lessons.length} 节'),
                    const SizedBox(width: 2),
                    const Icon(Icons.chevron_right, size: 18),
                  ],
                ),
              ),
            ],
          ),
        ),
        SizedBox(
          height: cardHeight,
          child: ListView.separated(
            controller: _episodeScrollController,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            scrollDirection: Axis.horizontal,
            itemCount: _lessons.length,
            separatorBuilder: (_, _) => const SizedBox(width: 10),
            itemBuilder: (context, index) {
              final lesson = _lessons[index];
              return SizedBox(
                width: cardWidth,
                child: _buildEpisodeCard(
                  context,
                  lesson,
                  selected: lesson.id == _selectedLesson?.id,
                  cardKey: ValueKey('course-episode-${lesson.id}'),
                  onTap: () => unawaited(_selectLesson(lesson)),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildContent() {
    Widget notes() => widget.notesAvailable
        ? _buildNotes()
        : const AdaptiveStatusState(
          icon: Icons.sync_problem_outlined,
          message: '同步教务课表并匹配课程后可添加笔记',
        );
    if (!_isReplaySelected) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_selectedLesson == null &&
              (_loadingPlatform || _platformError != null))
            _buildPlatformStatus(),
          notes(),
        ],
      );
    }
    if (_detailTab == _LessonDetailTab.notes) return notes();
    return switch (_detailTab) {
      _LessonDetailTab.transcript => _buildTranscriptSection(),
      _LessonDetailTab.ppt => _buildPptSection(),
      _LessonDetailTab.summary => _buildSummarySection(),
      _LessonDetailTab.notes => notes(),
    };
  }

  Widget _buildPlatformStatus() {
    if (_loadingPlatform) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 24),
        child: AdaptiveLoadingState(),
      );
    }
    if (_platformError case final error?) {
      return AdaptiveErrorState(title: error, onRetry: _reloadLessons);
    }
    return const SizedBox.shrink();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final selected = _selectedLesson;
    final transcriptLines = _filteredTranscript;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.entry.displayName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          PopupMenuButton<String>(
            tooltip: '更多',
            onSelected: (value) {
              if (value == 'refresh') unawaited(_refreshVisible());
              if (value == 'web') {
                unawaited(
                  _openSchoolPage(
                    live: _isLiveSelected ||
                        (_selectedLesson == null &&
                            _phase == _ClassroomPhase.live),
                  ),
                );
              }
            },
            itemBuilder:
                (_) => [
                  const PopupMenuItem(value: 'refresh', child: Text('刷新')),
                  if (_canOpenSchoolPage)
                    const PopupMenuItem(value: 'web', child: Text('打开网页版')),
                ],
          ),
        ],
      ),
      body: CampusProtectedContent(
        title: '课程记录',
        icon: Icons.video_library_outlined,
        builder:
            (context) => Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 840),
                child: CustomScrollView(
                  slivers: [
                    if (selected != null)
                      SliverPadding(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                        sliver: SliverToBoxAdapter(
                          child:
                              _nativeLiveEnabled
                                  ? CourseRecordLivePanel(
                                    key: _liveKey,
                                    lesson: selected,
                                    repository: widget.repository,
                                    coordinator: widget.liveCoordinator,
                                    onOpenSchoolPage:
                                        () => unawaited(
                                          _openSchoolPage(live: true),
                                        ),
                                  )
                                  : _nativePlaybackEnabled
                                  ? CourseRecordPlaybackPanel(
                                    key: _playbackKey,
                                    lesson: selected,
                                    repository: widget.repository,
                                    store: _playbackStore,
                                    coordinator: widget.playbackCoordinator,
                                    initialSpeed: _playbackSpeed,
                                    onSpeedChanged:
                                        (speed) => _playbackSpeed = speed,
                                    onPlayNext:
                                        _nextLesson == null
                                            ? null
                                            : _playNextLesson,
                                    onOpenSchoolPage:
                                        () => unawaited(_openSchoolPage()),
                                  )
                                  : FilledButton.icon(
                                    onPressed:
                                        () => _openSchoolPage(
                                          live: _isLiveSelected,
                                        ),
                                    icon: const Icon(Icons.play_arrow),
                                    label: Text(
                                      _isLiveSelected ? '观看直播' : '观看回放',
                                    ),
                                  ),
                        ),
                      ),
                    if (_lessons.isNotEmpty)
                      SliverPadding(
                        padding: const EdgeInsets.only(bottom: 12),
                        sliver: SliverToBoxAdapter(
                          child: _buildEpisodeStrip(context),
                        ),
                      ),
                    if (_isReplaySelected)
                      SliverPersistentHeader(
                        pinned: true,
                        delegate: _CourseTabsHeader(
                          color: theme.colorScheme.surface,
                          tabs: TabBar(
                            controller: _tabs,
                            onTap: (index) => _selectTab(_visibleTabs[index]),
                            labelPadding: const EdgeInsets.symmetric(
                              horizontal: 4,
                            ),
                            tabs: [
                              for (final tab in _visibleTabs)
                                Tab(text: _tabLabel(tab)),
                            ],
                          ),
                        ),
                      ),
                    SliverPadding(
                      padding: EdgeInsets.fromLTRB(
                        20,
                        16,
                        20,
                        _detailTab == _LessonDetailTab.transcript &&
                                _isReplaySelected
                            ? 8
                            : 32,
                      ),
                      sliver: SliverToBoxAdapter(
                        child: SizedBox(
                          key: _contentKey,
                          child: _buildContent(),
                        ),
                      ),
                    ),
                    if (_detailTab == _LessonDetailTab.transcript &&
                        _isReplaySelected)
                      SliverPadding(
                        padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
                        sliver: SliverList.builder(
                          itemCount: transcriptLines.length,
                          itemBuilder:
                              (context, index) =>
                                  _buildTranscriptLine(transcriptLines[index]),
                        ),
                      ),
                    SliverToBoxAdapter(
                      child: SizedBox(
                        height: MediaQuery.paddingOf(context).bottom,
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

class _CourseTabsHeader extends SliverPersistentHeaderDelegate {
  _CourseTabsHeader({required this.tabs, required this.color});
  final TabBar tabs;
  final Color color;
  @override
  double get minExtent => tabs.preferredSize.height;
  @override
  double get maxExtent => minExtent;
  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) => Material(color: color, child: tabs);
  @override
  bool shouldRebuild(covariant _CourseTabsHeader oldDelegate) =>
      oldDelegate.tabs != tabs || oldDelegate.color != color;
}

/// Per-page resource state: independent retries and one in-flight load per lesson.
class _MaterialState<T> {
  T? data;
  bool loaded = false;
  bool loading = false;
  String? error;
  Future<void>? _pending;

  Future<void> load(
    Future<T?> Function() fetch,
    VoidCallback changed, {
    String contextLabel = '课堂资料',
    bool force = false,
  }) {
    if (_pending != null) return _pending!;
    if (!force && (loaded || error != null)) return Future.value();
    loading = true;
    error = null;
    changed();
    return _pending =
        (() async {
          try {
            data = await fetch();
            loaded = true;
          } catch (err, stackTrace) {
            AppLogger.error(
              err,
              stackTrace: stackTrace,
              context: '加载$contextLabel失败',
            );
            error = err is ClassroomRecordingException ? err.message : '暂时无法加载';
          } finally {
            loading = false;
            _pending = null;
            changed();
          }
        })();
  }
}
