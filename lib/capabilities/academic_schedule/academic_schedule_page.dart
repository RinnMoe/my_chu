import '../../widgets/adaptive_feedback.dart';
import '../../widgets/app_selection.dart';
import '../../widgets/app_bottom_sheet.dart';
import '../../services/usage_analytics_service.dart';
import '../../services/reliability_event.dart';
import '../../services/host_auth_state.dart';
import 'package:mychu/widgets/campus_auth_boundary.dart';
import 'package:mychu/widgets/campus_auth_refresh.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:flutter/services.dart';

import 'package:mychu/widgets/dual_pane_placeholder.dart';

import '../campus_map/campus_map_capability.dart';
import '../../apps/academic_affairs/academic_affairs_models.dart';
import '../../apps/academic_affairs/academic_affairs_service.dart';
import '../../apps/academic_affairs/academic_affairs_widgets.dart';
import '../../services/auth_service.dart';
import '../../services/academic_affairs_backend.dart';
import '../../services/user_error_message.dart';
import '../../services/logging/logger.dart';
import '../../services/campus_settings_service.dart';
import '../../services/guide_preferences.dart';
import '../../services/onboarding_flow_service.dart';
import '../../services/file_save_service.dart';
import '../../services/teaching_schedule_service.dart';
import '../../services/temporal_change_service.dart';
import '../east8_time.dart';
import '../../services/platform_environment.dart';
import '../../widgets/glass_surface.dart';
import '../../theme/app_glass.dart';
import '../../theme/system_ui_style.dart';
import '../../widgets/adaptive_action_sheet.dart';
import '../../widgets/adaptive_confirmation_dialog.dart';
import '../../widgets/coach_mark_presenter.dart';
import '../../widgets/root_destination_active_scope.dart';
import '../../apps/academic_calendar/academic_calendar_models.dart';
import '../../apps/academic_calendar/academic_calendar_service.dart';
import '../desktop_widgets/desktop_widget_bridge.dart';
import '../../apps/academic_web/shuwei_schedule_importer.dart';
import 'academic_schedule_alerts.dart';
import 'academic_schedule_editor.dart';
import 'academic_schedule_export.dart';
import 'academic_schedule_store.dart';
import 'academic_schedule_source_sheet.dart';
import 'academic_schedule_utils.dart';
import 'academic_schedule_cell_colors.dart';
import 'academic_schedule_appearance.dart';
import 'academic_schedule_background.dart';
import 'academic_schedule_style.dart';
import 'course_record_page.dart';
import 'friend_schedule_format.dart';
import 'friend_schedule_manager_sheet.dart';
import 'friend_schedule_share_identity.dart';
import 'friend_schedule_share_sheet.dart';
import 'friend_schedule_store.dart';
import 'friend_schedule_view.dart';
import 'friend_schedule_transfer_sheet.dart';

typedef AcademicScheduleAccountKeyLoader = Future<String?> Function();
typedef AcademicScheduleCalendarLoader =
    Future<AcademicScheduleCalendarSelection?> Function(
      AcademicPersonalSchedule schedule, {
      bool force,
    });
typedef AcademicScheduleCurrentCalendarLoader =
    Future<AcademicCalendarData?> Function({bool force});
typedef AcademicScheduleAcquisitionLoader =
    Future<AcademicScheduleFetchResult> Function(
      String? semesterId,
      AcademicScheduleScope scope,
    );

bool _isLoginRequired(Object error) =>
    error is AcademicAffairsAuthenticationException ||
    error is CampusAuthenticationRequired;

/// Which source the timetable page is currently rendering.
///
/// This is deliberately separate from [AcademicScheduleScope]: the scope keeps
/// describing the campus network/cache namespace, while the source also covers
/// the device-local friend view that has no campus account at all.
enum AcademicScheduleSourceType { personal, administrativeClass, friend }

class AcademicScheduleCalendarSelection {
  final AcademicCalendarData calendar;
  final bool isCurrentTerm;

  const AcademicScheduleCalendarSelection({
    required this.calendar,
    required this.isCurrentTerm,
  });
}

const _scheduleLeftWidth = 28.0;

class AcademicSchedulePage extends StatefulWidget {
  final AcademicScheduleStore? store;
  final FriendScheduleStore? friendStore;
  final AcademicScheduleAccountKeyLoader? accountKeyLoader;
  final AcademicScheduleCalendarLoader? calendarLoader;
  final AcademicScheduleCurrentCalendarLoader? currentCalendarLoader;
  final AcademicScheduleAcquisitionLoader? acquisitionLoader;
  final DateTime Function()? clock;

  final AcademicAffairsBackend? backendOverride;

  const AcademicSchedulePage({
    super.key,
    this.store,
    this.friendStore,
    this.accountKeyLoader,
    this.calendarLoader,
    this.currentCalendarLoader,
    this.acquisitionLoader,
    this.clock,
    this.backendOverride,
  });

  @override
  State<AcademicSchedulePage> createState() => _AcademicSchedulePageState();
}

class _AcademicSchedulePageState extends State<AcademicSchedulePage>
    with CampusAuthRefresh<AcademicSchedulePage> {
  @override
  Future<void> onCampusAuthChanged() async {
    if (campusAuthGuest) {
      // Logging out removes account-owned content immediately, while
      // device-local friend data stays visible only if already viewing it.
      _personalSchedule = null;
      _personalWeekStartDates = const {};
      _accountKey = null;
      if (_isFriendSource) {
        await _switchToFriend(
          friendId: _friendSelection?.friendId,
          semesterKey: _friendSelection?.semesterKey,
        );
      } else if (mounted) {
        setState(() {
          _sourceType = AcademicScheduleSourceType.personal;
          _scope = AcademicScheduleScope.personal;
          _schedule = null;
          _semesters = const [];
          _loading = false;
          _error = null;
        });
      }
      return;
    }
    if (_isFriendSource) return;
    if (_schedule == null) {
      await _loadInitial();
    } else {
      await _refreshSchedule();
    }
  }

  late final AcademicScheduleStore _store;
  late final AcademicScheduleAccountKeyLoader _accountKeyLoader;
  late final AcademicScheduleCalendarLoader _calendarLoader;
  late final AcademicScheduleCurrentCalendarLoader? _currentCalendarLoader;
  late final DateTime Function() _clock;
  final _scheduleImporter = ShuweiScheduleImporter();
  PageController _weekController = PageController();
  int _controllerGeneration = 0;

  AcademicPersonalSchedule? _schedule;
  List<AcademicSemesterOption> _semesters = const [];
  AcademicScheduleScope _scope = AcademicScheduleScope.personal;
  AcademicScheduleSourceType _sourceType = AcademicScheduleSourceType.personal;
  FriendScheduleFriendSelection? _friendSelection;
  FriendScheduleSnapshot? _friendSnapshot;
  List<FriendScheduleFriend> _friends = const [];
  AcademicPersonalSchedule? _personalSchedule;
  Map<int, DateTime> _personalWeekStartDates = const {};
  Object? _friendError;
  bool _friendLoading = false;
  bool _friendExchangeBusy = false;
  late final FriendScheduleStore _friendStore;
  String? _accountKey;
  AcademicAffairsBackend? _academicBackend;
  AcademicCalendarData? _calendar;
  AcademicCalendarWeek? _currentCalendarWeek;
  bool _isHoliday = false;
  AcademicPersonalScheduleEntry? _selectedInspectorEntry;
  List<AcademicPersonalScheduleEntry>? _selectedInspectorSources;
  final Map<String, String> _personalConflictSelections = {};
  int _visiblePage = 0;
  bool _showNonCurrent = true;
  AcademicScheduleAppearance _appearance = const AcademicScheduleAppearance();
  bool _hideWeekend = false;
  Map<String, AcademicScheduleVisibility> _visibilityBySchedule = {};
  String get _displayScheduleKey =>
      _isFriendSource
          ? 'friend:${_friendSelection?.friendId ?? ''}'
          : '${_sourceType.name}:${_accountKey ?? ''}';
  AcademicScheduleVisibility get _visibility =>
      _visibilityBySchedule[_displayScheduleKey] ??
      AcademicScheduleVisibility(
        showNonCurrent: _appearance.style.showNonCurrent ?? _showNonCurrent,
        showSaturday: _appearance.style.showSaturday ?? !_hideWeekend,
        showSunday: _appearance.style.showSunday ?? !_hideWeekend,
      );
  bool get _effectiveNonCurrent => _visibility.showNonCurrent;
  List<int> get _visibleWeekdays => [
    1,
    2,
    3,
    4,
    5,
    if (_visibility.showSaturday) 6,
    if (_visibility.showSunday) 7,
  ];
  TeachingScheduleMode _scheduleMode = TeachingScheduleMode.weishui;
  Object? _error;
  bool _loading = true;
  bool _refreshing = false;
  bool _exporting = false;
  int _loadGeneration = 0;
  final GlobalKey _firstCourseKey = GlobalKey();
  final GlobalKey _scheduleSemesterKey = GlobalKey();
  final GlobalKey _scheduleWeekKey = GlobalKey();
  final GlobalKey _scheduleScopeKey = GlobalKey();
  final GuidePreferences _guidePreferences = GuidePreferences();
  bool _featureTourScheduled = false;
  bool _featureTourRunning = false;
  bool _unavailableAdvanceScheduled = false;

  @override
  void initState() {
    super.initState();
    CampusSettingsService.revision.addListener(_onCampusSettingsChanged);
    TemporalChangeService.revision.addListener(_onTemporalChange);
    AcademicScheduleDisplayPreferences.revision.addListener(
      _onDisplayPreferencesChanged,
    );
    FriendScheduleStore.revision.addListener(_onFriendStoreChanged);
    _store = widget.store ?? AcademicScheduleStore();
    _friendStore = widget.friendStore ?? FriendScheduleStore();
    _accountKeyLoader =
        widget.accountKeyLoader ??
        (() async => (await AuthService.getCurrentAccount())?.accountKey);
    _calendarLoader =
        widget.calendarLoader ??
        ((schedule, {force = false}) =>
            _fetchCalendarForSchedule(schedule, force: force));
    _currentCalendarLoader =
        widget.currentCalendarLoader ??
        ({bool force = false}) =>
            AcademicCalendarService().fetchCurrentCalendar(force: force);
    _clock = widget.clock ?? east8Now;
    _onDisplayPreferencesChanged();
    unawaited(_loadInitial());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _scheduleFeatureTour();
  }

  bool get _destinationActive =>
      RootDestinationActiveScope.activeOf(context) &&
      (ModalRoute.of(context)?.isCurrent ?? true);

  void _scheduleFeatureTour() {
    if (OnboardingFlowService.step != OnboardingFlowStep.schedule ||
        _featureTourScheduled ||
        _featureTourRunning ||
        _loading ||
        _refreshing ||
        !_destinationActive) {
      return;
    }
    if (_schedule == null || _error != null) {
      if (_unavailableAdvanceScheduled) return;
      _unavailableAdvanceScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _unavailableAdvanceScheduled = false;
        if (mounted &&
            !_loading &&
            !_refreshing &&
            (_schedule == null || _error != null) &&
            _destinationActive) {
          unawaited(OnboardingFlowService.finish());
        }
      });
      return;
    }
    _featureTourScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _featureTourScheduled = false;
      unawaited(_maybeShowFeatureTour());
    });
  }

  Future<void> _maybeShowFeatureTour() async {
    if (!mounted ||
        OnboardingFlowService.step != OnboardingFlowStep.schedule ||
        _featureTourRunning ||
        _loading ||
        _refreshing ||
        _schedule == null ||
        _error != null ||
        !_destinationActive) {
      return;
    }
    _featureTourRunning = true;
    var presented = false;
    try {
      const id = GuidePreferences.scheduleFeatureTourHintId;
      const version = GuidePreferences.currentHintVersion;
      if (!mounted ||
          OnboardingFlowService.step != OnboardingFlowStep.schedule ||
          !_destinationActive ||
          _scheduleScopeKey.currentContext == null) {
        return;
      }

      final steps = <CoachMarkStep>[];
      if (_scheduleSemesterKey.currentContext != null) {
        steps.add(
          CoachMarkStep(
            targetKey: _scheduleSemesterKey,
            title: '切换学期',
            message: '点击左上角的年份和春／秋标识，选择要查看的学期。',
          ),
        );
      }
      if (_scheduleWeekKey.currentContext != null) {
        steps.add(
          CoachMarkStep(
            targetKey: _scheduleWeekKey,
            title: '切换周次',
            message: '点按周次选择要查看的周，长按返回当前周，也可以左右滑动课表切周。',
          ),
        );
      }
      if (_firstCourseKey.currentContext != null) {
        steps.add(CoachMarkStep(targetKey: _firstCourseKey, title: '查看课程详情'));
      }
      if (_scheduleScopeKey.currentContext != null) {
        steps.add(
          CoachMarkStep(
            targetKey: _scheduleScopeKey,
            title: '课表与操作',
            message: '在这里切换课表，调整当前课表的显示设置，或添加、分享课程。',
          ),
        );
      }
      presented = CoachMarkPresenter.show(
        context,

        onFinished: () {
          _featureTourRunning = false;
          unawaited(_guidePreferences.markHintSeen(id, version));
          unawaited(OnboardingFlowService.finish());
        },
        steps: steps,
      );
    } finally {
      if (!presented) {
        _featureTourRunning = false;
        if (mounted &&
            OnboardingFlowService.step == OnboardingFlowStep.schedule &&
            _destinationActive &&
            _scheduleScopeKey.currentContext != null) {
          unawaited(OnboardingFlowService.finish());
        }
      }
    }
  }

  void _onCampusSettingsChanged() {
    final accountKey = _accountKey;
    if (!mounted || accountKey == null) return;
    unawaited(_refreshScheduleMode(accountKey));
  }

  void _onTemporalChange() {
    final schedule = _schedule;
    if (!mounted || schedule == null || _loading || _refreshing) return;
    if (_isFriendSource) {
      // The friend view only needs its own date-based highlight and notice.
      setState(() {});
      return;
    }
    final generation = _loadGeneration;
    unawaited(_loadCalendar(generation, schedule, force: true));
    if (_scope == AcademicScheduleScope.personal) {
      _refreshPersonalSurfaces();
    }
  }

  Future<void> _refreshScheduleMode(String accountKey) async {
    final mode = await campusSettingsService.scheduleModeFor();
    if (!mounted || _accountKey != accountKey || _scheduleMode == mode) return;
    setState(() => _scheduleMode = mode);
  }

  void _onDisplayPreferencesChanged() {
    if (!mounted) return;
    unawaited(() async {
      final values = await Future.wait([
        AcademicScheduleDisplayPreferences.readShowNonCurrent(),
        AcademicScheduleDisplayPreferences.readHideWeekend(),
      ]);
      final appearance = await AcademicScheduleAppearanceStore.read();
      final visibility =
          await AcademicScheduleDisplayPreferences.readVisibility();
      if (!mounted) return;
      final showNonCurrent = values[0];
      final hideWeekend = values[1];
      setState(() {
        _showNonCurrent = showNonCurrent;
        _hideWeekend = hideWeekend;
        _appearance = appearance;
        _visibilityBySchedule = visibility;
      });
    }());
  }

  @override
  void dispose() {
    CampusSettingsService.revision.removeListener(_onCampusSettingsChanged);
    TemporalChangeService.revision.removeListener(_onTemporalChange);
    AcademicScheduleDisplayPreferences.revision.removeListener(
      _onDisplayPreferencesChanged,
    );
    FriendScheduleStore.revision.removeListener(_onFriendStoreChanged);
    _weekController.dispose();
    super.dispose();
  }

  Future<void> _loadInitial({
    AcademicScheduleScope scope = AcademicScheduleScope.personal,
    bool restoreSource = true,
  }) async {
    if (campusAuthGuest) {
      await _loadGuestInitial();
      return;
    }
    final feedback = UsageAnalyticsService.beginOperation(
      UserOperationId.academicSchedule,
    );
    final generation = ++_loadGeneration;
    if (mounted) {
      setState(() {
        _sourceType = scope == AcademicScheduleScope.personal
            ? AcademicScheduleSourceType.personal
            : AcademicScheduleSourceType.administrativeClass;
        _scope = scope;
        _friendSnapshot = null;
        _friendSelection = null;
        _loading = true;
        _error = null;
      });
    }
    try {
      if (widget.acquisitionLoader == null) {
        _academicBackend =
            widget.backendOverride ??
            await AcademicAffairsBackendResolver.resolveCurrent();
      } else {
        _academicBackend = widget.backendOverride;
      }
      final accountKey = await _accountKeyLoader();
      if (accountKey == null || accountKey.trim().isEmpty) {
        throw const CampusAuthenticationRequired(HostAuthStatus.guest);
      }
      final scheduleMode = await campusSettingsService.scheduleModeFor();
      if (!mounted || generation != _loadGeneration) return;
      _scheduleMode = scheduleMode;

      final catalog = await _store.readCachedSemesterCatalog(accountKey);
      var semesters = academicSemestersNewestFirst(
        catalog?.semesters ?? const <AcademicSemesterOption>[],
      );
      AcademicPersonalSchedule? schedule;
      AcademicScheduleCalendarSelection? initialCalendarSelection;
      final currentCalendar = await _readCurrentCalendar();
      if (currentCalendar != null) {
        final currentSemesterId =
            semesters
                .where(
                  (semester) => academicSemesterLabelsMatch(
                    currentCalendar.term.label,
                    semester.label,
                  ),
                )
                .map((semester) => semester.id.trim())
                .where((id) => id.isNotEmpty)
                .firstOrNull;
        if (currentSemesterId != null) {
          schedule = await _store.readCachedSchedule(
            accountKey,
            currentSemesterId,
            scope: scope,
          );
        }
        if (schedule == null) {
          final cachedCurrent = await _store.readCachedCurrentSchedule(
            accountKey,
            scope: scope,
          );
          if (cachedCurrent != null &&
              _scheduleMatchesCalendar(cachedCurrent, currentCalendar)) {
            schedule = cachedCurrent;
          }
        }
        if (schedule == null) {
          try {
            final imported = await _acquireSchedule(
              accountKey,
              currentSemesterId,
              scope,
            );
            schedule = imported.schedule;
            semesters = imported.semesters;
          } catch (diagnosticError, diagnosticStack) {
            AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
            schedule = null;
          }
        }
        if (schedule != null &&
            _scheduleMatchesCalendar(schedule, currentCalendar)) {
          initialCalendarSelection = AcademicScheduleCalendarSelection(
            calendar: currentCalendar,
            isCurrentTerm: true,
          );
        } else {
          schedule = null;
        }
      }
      if (schedule == null) {
        for (final semester in semesters) {
          final id = semester.id.trim();
          if (id.isEmpty) continue;
          schedule = await _store.readCachedSchedule(
            accountKey,
            id,
            scope: scope,
          );
          if (schedule != null) break;
        }
      }
      schedule ??= await _store.readCachedCurrentSchedule(
        accountKey,
        scope: scope,
      );
      if (schedule == null) {
        final imported = await _acquireSchedule(accountKey, null, scope);
        schedule = imported.schedule;
        semesters = imported.semesters;
      }
      semesters = academicSemestersNewestFirst(semesters);

      final displayPreferences = await Future.wait([
        AcademicScheduleDisplayPreferences.readShowNonCurrent(),
        AcademicScheduleDisplayPreferences.readHideWeekend(),
      ]);
      final showNonCurrent = displayPreferences[0];
      final hideWeekend = displayPreferences[1];
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _accountKey = accountKey;
        _scope = scope;
        _sourceType = scope == AcademicScheduleScope.personal
            ? AcademicScheduleSourceType.personal
            : AcademicScheduleSourceType.administrativeClass;
        _schedule = schedule;
        if (scope == AcademicScheduleScope.personal) {
          _personalSchedule = schedule;
        }
        _semesters = semesters;
        _resetCalendarAndPager();
        _showNonCurrent = showNonCurrent;
        _hideWeekend = hideWeekend;
        _loading = false;
        _error = null;
      });
      scheduleAcademicCourseAlerts(accountKey);
      feedback.succeed();
      if (initialCalendarSelection == null && currentCalendar != null) {
        if (_scheduleMatchesCalendar(schedule, currentCalendar)) {
          initialCalendarSelection = AcademicScheduleCalendarSelection(
            calendar: currentCalendar,
            isCurrentTerm: true,
          );
        }
      }
      unawaited(
        _loadCalendar(
          generation,
          schedule,
          selection: initialCalendarSelection,
        ),
      );
      if (restoreSource) {
        unawaited(_restoreSavedSource());
      }
    } catch (error, diagnosticStack) {
      AppLogger.error(error, stackTrace: diagnosticStack);
      if (!mounted || generation != _loadGeneration) return;
      if (!_isLoginRequired(error)) {
        logUserFacingError(
          UserErrorContext.academic,
          error,
          stackTrace: diagnosticStack,
          operationId: UserOperationId.academicSchedule,
          feedbackAttempt: feedback,
        );
      } else if (error is AcademicAffairsAuthenticationException) {
        feedback.fail(error);
      }
      setState(() {
        _loading = false;
        _error = error;
      });
    } finally {
      feedback.cancel();
    }
  }

  // ---------------------------------------------------------------------------
  // Timetable sources
  // ---------------------------------------------------------------------------

  bool get _isFriendSource =>
      _sourceType == AcademicScheduleSourceType.friend;

  /// Friend data is read-only and never participates in personal edit, alert or
  /// widget flows.
  bool get _isReadOnlySource =>
      _sourceType != AcademicScheduleSourceType.personal;

  /// Single source of truth: the reason string drives both the disabled state
  /// and the message shown when the action is tapped.
  bool get _canShareOwnTimetable => _shareUnavailableReason == null;

  FriendScheduleViewContext? get _friendView {
    final calendar = _friendSnapshot?.document.calendar;
    if (!_isFriendSource || calendar == null) return null;
    return FriendScheduleViewContext(calendar, _clock());
  }

  TeachingSchedule get _effectiveTeachingSchedule =>
      _friendView?.teachingSchedule ?? teachingScheduleFor(_scheduleMode);

  DateTime? _effectiveWeekStartDate(int week) =>
      _isFriendSource ? _friendView?.weekStart(week) : _weekStartDate(week);

  int? get _effectiveCurrentWeek =>
      _isFriendSource ? _friendView?.currentWeek : _currentScheduleWeek;

  bool get _effectiveIsHoliday => !_isFriendSource && _isHoliday;

  String? _friendWeekNoticeFor(int? selectedWeek) =>
      _friendView?.weekNoticeForSelectedWeek(selectedWeek);

  String get _loadingStatusLabel => switch (_sourceType) {
    AcademicScheduleSourceType.personal => '正在加载课表…',
    AcademicScheduleSourceType.administrativeClass => '正在加载班级课表…',
    AcademicScheduleSourceType.friend => '正在加载好友课表…',
  };

  String get _allWeeksEmptyText => switch (_sourceType) {
    AcademicScheduleSourceType.personal => '本学期没有课程',
    AcademicScheduleSourceType.administrativeClass => '本学期没有班级课程',
    AcademicScheduleSourceType.friend => '该学期没有课程',
  };

  String get _weekEmptyText => switch (_sourceType) {
    AcademicScheduleSourceType.personal => '本周没有课程',
    AcademicScheduleSourceType.administrativeClass => '本周没有班级课程',
    AcademicScheduleSourceType.friend => '本周没有课程',
  };

  Future<void> _loadGuestInitial() async {
    // Guests start on the account-owned source, which the campus auth boundary
    // renders as a login prompt without touching the file system. The friend
    // source stays reachable from the source selector, and only that explicit
    // selection reads device-local data.
    if (!mounted) return;
    setState(() {
      _sourceType = AcademicScheduleSourceType.personal;
      _loading = false;
      _error = null;
    });
  }

  Future<void> _restoreSavedSource() async {
    if (!mounted || campusAuthGuest) return;
    final saved = await FriendScheduleDevicePreferences.readLastSource();
    if (!mounted) return;
    if (saved == 'friend') {
      await _switchToFriend(restoreSelection: true);
    } else if (saved == 'administrativeClass' &&
        _academicBackend == AcademicAffairsBackend.undergraduate) {
      await _loadInitial(
        scope: AcademicScheduleScope.administrativeClass,
        restoreSource: false,
      );
    }
  }

  Future<bool> _switchToCampusSource(AcademicScheduleScope scope) async {
    if (campusAuthGuest) {
      await _showSourceMessage('登录后可查看个人或班级课表');
      return false;
    }
    final switched = await _changeScope(scope);
    if (switched && mounted && !_isFriendSource && _scope == scope) {
      await FriendScheduleDevicePreferences.writeLastSource(_sourceType.name);
      return true;
    }
    return false;
  }

  Future<bool> _switchToFriend({
    bool restoreSelection = true,
    String? friendId,
    String? semesterKey,
  }) async {
    final generation = ++_loadGeneration;
    if (mounted) {
      setState(() {
        _sourceType = AcademicScheduleSourceType.friend;
        _friendLoading = true;
        _friendError = null;
        _error = null;
        if (_schedule == null) _loading = true;
      });
    }
    try {
      final friends = await _friendStore.listFriends();
      if (!mounted || generation != _loadGeneration) return false;

      FriendScheduleFriend? friend;
      String? resolvedSemester;
      if (friendId != null) {
        friend = _findFriend(friends, friendId);
        resolvedSemester = semesterKey;
      }
      if (friend == null && restoreSelection) {
        final last = await FriendScheduleDevicePreferences.readLastFriend();
        if (!mounted || generation != _loadGeneration) return false;
        if (last != null) {
          friend = _findFriend(friends, last.friendId);
          resolvedSemester = last.semesterKey;
        }
      }
      friend ??= friends.isNotEmpty ? friends.first : null;
      resolvedSemester ??= friend == null
          ? null
          : _newestSemesterKey(friend);

      FriendScheduleSnapshot? snapshot;
      if (friend != null && resolvedSemester != null) {
        snapshot = await _friendStore.readSnapshot(
          friend.friendId,
          resolvedSemester,
        );
      }
      if (!mounted || generation != _loadGeneration) return false;

      final selection = friend != null && snapshot != null
          ? FriendScheduleFriendSelection(
              friendId: friend.friendId,
              semesterKey: resolvedSemester!,
            )
          : null;
      setState(() {
        _friends = friends;
        _friendSelection = selection;
        _friendSnapshot = snapshot;
        _schedule = snapshot == null ? null : _friendScheduleView(snapshot);
        _selectedInspectorEntry = null;
        _selectedInspectorSources = null;
        _personalConflictSelections.clear();
        _resetCalendarAndPager();
        _loading = false;
        _friendLoading = false;
        _error = null;
        _friendError = null;
      });
      _syncFriendPager();
      if (selection != null) {
        unawaited(FriendScheduleDevicePreferences.writeLastFriend(selection));
        unawaited(FriendScheduleDevicePreferences.writeLastSource('friend'));
      }
      return true;
    } catch (error) {
      if (!mounted || generation != _loadGeneration) return false;
      setState(() {
        _friends = const [];
        _friendSelection = null;
        _friendSnapshot = null;
        _schedule = null;
        _loading = false;
        _friendLoading = false;
        _friendError = error;
      });
      return true;
    }
  }

  Future<void> _reloadFriendSource() async {
    if (!_isFriendSource) {
      await _reloadFriendsList();
      return;
    }
    await _switchToFriend(
      friendId: _friendSelection?.friendId,
      semesterKey: _friendSelection?.semesterKey,
    );
  }

  Future<void> _reloadFriendsList() async {
    try {
      final friends = await _friendStore.listFriends();
      if (!mounted) return;
      setState(() => _friends = friends);
    } catch (_) {
      // The manager sheet owns recovery messaging for an unreadable index.
    }
  }

  void _onFriendStoreChanged() {
    if (!mounted) return;
    unawaited(_reloadFriendSource());
  }

  void _syncFriendPager() {
    final week = _effectiveCurrentWeek;
    _setVisiblePage(week ?? 0, jump: true);
  }

  FriendScheduleFriend? _findFriend(
    List<FriendScheduleFriend> friends,
    String friendId,
  ) {
    for (final friend in friends) {
      if (friend.friendId == friendId) return friend;
    }
    return null;
  }

  String? _newestSemesterKey(FriendScheduleFriend friend) {
    if (friend.semesters.isEmpty) return null;
    final sorted = [...friend.semesters]
      ..sort((left, right) => right.importedAt.compareTo(left.importedAt));
    return sorted.first.semesterKey;
  }

  AcademicPersonalSchedule _friendScheduleView(
    FriendScheduleSnapshot snapshot,
  ) => friendScheduleToPersonalSchedule(snapshot);

  Future<void> _openShareFriend() async {
    if (_friendExchangeBusy) return;
    final reason = _shareUnavailableReason;
    if (reason != null) {
      await _showSourceMessage(reason);
      return;
    }
    final schedule =
        _sourceType == AcademicScheduleSourceType.personal
            ? (_schedule ?? _personalSchedule)
            : _personalSchedule;
    final accountKey = _accountKey;
    final firstWeekMonday = _personalWeekStartDates[1];
    if (schedule == null || accountKey == null || firstWeekMonday == null) {
      return;
    }
    setState(() => _friendExchangeBusy = true);
    try {
      await showFriendScheduleShareSheet(
        context,
        schedule: schedule,
        // The snapshot always carries the sender's own bell schedule, even
        // when sharing was started from the friend view.
        teachingSchedule: teachingScheduleFor(_scheduleMode),
        firstWeekMonday: firstWeekMonday,
        accountKey: accountKey,
      );
    } catch (_) {
      if (mounted) await _showSourceMessage('暂时无法分享课表，请重试');
    } finally {
      if (mounted) setState(() => _friendExchangeBusy = false);
    }
  }

  Future<void> _openImportFriend({String? targetFriendId}) async {
    if (_friendExchangeBusy) return;
    setState(() => _friendExchangeBusy = true);
    try {
      final outcome = await receiveFriendSchedule(
        context,
        store: _friendStore,
        targetFriendId: targetFriendId,
      );
      if (outcome == null || !mounted) return;
      await _switchToFriend(
        friendId: outcome.friendId,
        semesterKey: outcome.semesterKey,
        restoreSelection: false,
      );
      if (!mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      messenger.showSnackBar(
        SnackBar(
          content: Text(switch (outcome.kind) {
            FriendScheduleImportPlanKind.duplicate => '已打开“${outcome.name}”',
            FriendScheduleImportPlanKind.replaceSemester =>
              '已更新“${outcome.name}”',
            _ => '已保存“${outcome.name}”',
          }),
        ),
      );
    } finally {
      if (mounted) setState(() => _friendExchangeBusy = false);
    }
  }

  /// Semester switcher for the currently viewed friend.
  ///
  /// The header's semester control stays a pure picker: management actions are
  /// reachable from the timetable panel, so tapping "semester" never drops the
  /// user into a management screen.
  Future<void> _showFriendSemesterPicker() async {
    final selection = _friendSelection;
    final friend = selection == null
        ? null
        : _findFriend(_friends, selection.friendId);
    if (friend == null) {
      await _openFriendManager();
      return;
    }
    final semesters = [...friend.semesters]
      ..sort((left, right) => right.importedAt.compareTo(left.importedAt));
    if (semesters.length <= 1) {
      await _showSourceMessage('该好友目前只有一个学期');
      return;
    }
    final selected = await showAppSelectionSheet<String>(
      context,
      title: '选择学期',
      value: selection?.semesterKey ?? '',
      options: [
        for (final semester in semesters)
          AppSelectionOption(
            value: semester.semesterKey,
            label:
                semester.semesterLabel.isEmpty
                    ? semester.semesterKey
                    : semester.semesterLabel,
            subtitle:
                '${semester.courseCount} 项安排 · 分享于 '
                '${formatFriendScheduleDisplayTime(semester.exportedAt)}',
          ),
      ],
    );
    if (selected == null || !mounted) return;
    await _switchToFriend(
      friendId: friend.friendId,
      semesterKey: selected.value,
      restoreSelection: false,
    );
  }

  Future<void> _openFriendManager() async {
    await showFriendScheduleManager(
      context,
      store: _friendStore,
      onOpen: (friendId, semesterKey) => _switchToFriend(
        friendId: friendId,
        semesterKey: semesterKey,
        restoreSelection: false,
      ),
      onImport: (targetFriendId) =>
          _openImportFriend(targetFriendId: targetFriendId),
    );
  }

  Future<void> _showSourceMessage(String message) async {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _loadCalendar(
    int generation,
    AcademicPersonalSchedule schedule, {
    bool force = false,
    AcademicScheduleCalendarSelection? selection,
  }) async {
    try {
      selection ??= await _calendarLoader(schedule, force: force);
    } catch (error, diagnosticStack) {
      AppLogger.error(error, stackTrace: diagnosticStack);
      if (!mounted || generation != _loadGeneration) return;
      AppLogger.error(error, stackTrace: StackTrace.current);
      return;
    }
    if (!mounted || generation != _loadGeneration) return;
    final calendar = selection?.calendar;
    final currentWeek =
        selection?.isCurrentTerm == true ? calendar?.weekFor(_clock()) : null;
    final isHoliday = currentWeek?.isHoliday == true;
    // The calendar loader already decides which calendar belongs to the
    // selected schedule. Keep opening its current week for the pager, while
    // schedule↔teaching-week membership for highlights uses the shared
    // [scheduleWeekForTeachingWeek] helper below.
    final autoWeek =
        currentWeek == null || currentWeek.isHoliday
            ? null
            : currentWeek.week >= 1 && currentWeek.week <= schedule.maxWeek
            ? currentWeek.week
            : null;
    final wasSelectedHoliday = _selectedHoliday;
    final shouldAutoSelect = _visiblePage == 0 || (force && wasSelectedHoliday);
    setState(() {
      _calendar = calendar;
      _currentCalendarWeek = currentWeek;
      _isHoliday = isHoliday;
      // Keep the personal week dates even after switching to the friend source,
      // so "share my timetable" can still be generated from the friend view.
      if (calendar != null &&
          _sourceType == AcademicScheduleSourceType.personal) {
        _personalWeekStartDates = {
          for (final item in calendar.weeks)
            if (item.week >= 1) item.week: item.startDate,
        };
      }
    });
    if (isHoliday) {
      _setVisiblePage(_holidayPageIndex, jump: true);
    } else if (autoWeek != null && shouldAutoSelect) {
      _setVisiblePage(autoWeek, jump: true);
    }
    if (calendar != null) unawaited(DesktopWidgetSyncService.refresh());
  }

  Future<AcademicCalendarData?> _readCurrentCalendar() async {
    final loader = _currentCalendarLoader;
    if (loader == null) return null;
    try {
      return await loader(force: false);
    } catch (error, diagnosticStack) {
      AppLogger.error(error, stackTrace: diagnosticStack);
      if (!mounted) return null;
      AppLogger.error(error, stackTrace: StackTrace.current);
      return null;
    }
  }

  /// Recreates the week pager so it opens at [initialPage]. The outgoing
  /// controller is disposed after the frame, once the PageView has detached
  /// from it.
  void _recreateWeekController(int initialPage) {
    final maxPage = math.max(0, _pageCount - 1);
    final old = _weekController;
    _weekController = PageController(
      initialPage: initialPage.clamp(0, maxPage),
    );
    _controllerGeneration++;
    WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
  }

  /// Updates the single pager selection owner and optionally moves the
  /// existing controller to the selected page.
  void _setVisiblePage(int page, {bool jump = false}) {
    if (!mounted) return;
    final maxPage = math.max(0, _pageCount - 1);
    final next = page.clamp(0, maxPage).toInt();
    if (_visiblePage != next) {
      setState(() => _visiblePage = next);
    }
    if (!jump) return;
    if (_weekController.hasClients) {
      _weekController.jumpToPage(next);
    } else {
      _recreateWeekController(next);
    }
  }

  int get _pageCount {
    final maxWeek = math.max(1, _schedule?.maxWeek ?? 1);
    return 1 + maxWeek + (_effectiveIsHoliday ? 1 : 0);
  }

  int get _holidayPageIndex {
    final maxWeek = math.max(1, _schedule?.maxWeek ?? 1);
    return maxWeek + 1;
  }

  int? get _currentPageIndex {
    if (_effectiveIsHoliday) return _holidayPageIndex;
    return _effectiveCurrentWeek;
  }

  int get _selectedPageIndex => _visiblePage;

  bool get _selectedHoliday =>
      _effectiveIsHoliday && _visiblePage == _holidayPageIndex;

  int? get _selectedWeek {
    if (_visiblePage == 0 || _selectedHoliday) return null;
    return _visiblePage;
  }

  /// The current teaching week number from the selected school calendar.
  int? get _currentScheduleWeek {
    final schedule = _schedule;
    final currentWeek = _currentCalendarWeek;
    if (schedule == null || currentWeek == null || currentWeek.isHoliday) {
      return null;
    }
    final term = _calendar?.term.label;
    if (term == null) return null;
    return scheduleWeekForTeachingWeek(
      schedule,
      CurrentTeachingWeek(
        week: currentWeek.week,
        term: term,
        termStartDate: _calendar?.term.startDate,
      ),
    );
  }

  /// Returns the exact start date of [week] from the mobile-campus calendar.
  DateTime? _weekStartDate(int week) {
    return _calendar?.weeks
        .where((item) => item.week == week)
        .firstOrNull
        ?.startDate;
  }

  Future<AcademicScheduleCalendarSelection?> _fetchCalendarForSchedule(
    AcademicPersonalSchedule schedule, {
    bool force = false,
  }) async {
    final service = AcademicCalendarService();
    final current = await service.fetchCurrentCalendar(force: force);
    if (_scheduleMatchesCalendar(schedule, current)) {
      return AcademicScheduleCalendarSelection(
        calendar: current,
        isCurrentTerm: true,
      );
    }

    final terms = await service.fetchTerms(force: force);
    final term =
        terms
            .where(
              (candidate) => academicSemesterLabelsMatch(
                candidate.label,
                schedule.semesterLabel,
              ),
            )
            .firstOrNull;
    if (term == null) return null;
    return AcademicScheduleCalendarSelection(
      calendar: await service.fetchCalendar(term, force: force),
      isCurrentTerm: false,
    );
  }

  bool _scheduleMatchesCalendar(
    AcademicPersonalSchedule schedule,
    AcademicCalendarData calendar,
  ) => academicScheduleSemesterMatches(schedule, calendar.term.label);

  Future<AcademicScheduleFetchResult> _acquireSchedule(
    String accountKey,
    String? semesterId,
    AcademicScheduleScope scope,
  ) async {
    late final AcademicScheduleFetchResult imported;
    final acquisitionLoader = widget.acquisitionLoader;
    if (acquisitionLoader != null) {
      imported = await acquisitionLoader(semesterId, scope);
    } else {
      final backend =
          _academicBackend ??
          await AcademicAffairsBackendResolver.resolveCurrent();
      if (scope == AcademicScheduleScope.administrativeClass &&
          backend != AcademicAffairsBackend.undergraduate) {
        throw const AcademicAffairsException('当前身份暂不支持班级课表');
      }
      if (backend == AcademicAffairsBackend.graduate) {
        imported = await AcademicAffairsService().fetchGraduateSchedule(
          semesterId,
        );
      } else {
        imported = await _scheduleImporter.importSchedule(
          semesterId: semesterId,
          scope: scope,
        );
      }
    }
    return _store.saveFetchedSchedule(accountKey, imported, scope: scope);
  }

  /// Replaces the calendar context together with the pager's selection.
  ///
  /// This is intentionally a small page transition helper: the schedule has
  /// already been installed by the caller, so the pager is recreated against
  /// the new schedule's page count.
  void _resetCalendarAndPager() {
    _calendar = null;
    _currentCalendarWeek = null;
    _isHoliday = false;
    _visiblePage = 0;
    _recreateWeekController(0);
  }

  Future<void> _refreshSchedule() async {
    if (_isFriendSource) {
      await _reloadFriendSource();
      return;
    }
    if (campusAuthGuest) return;
    final scope = _scope;
    final accountKey = _accountKey ?? await _accountKeyLoader();
    if (accountKey == null || accountKey.trim().isEmpty) {
      if (mounted) {
        setState(
          () =>
              _error = const CampusAuthenticationRequired(HostAuthStatus.guest),
        );
      }
      return;
    }
    setState(() {
      _accountKey = accountKey;
      _refreshing = true;
      _error = null;
    });
    final feedback = UsageAnalyticsService.beginOperation(
      UserOperationId.academicSchedule,
    );

    try {
      try {
        final selectedSemester = _schedule?.semesterId.trim();
        final result = await _acquireSchedule(
          accountKey,
          selectedSemester?.isNotEmpty == true ? selectedSemester : null,
          scope,
        );
        final schedule = result.schedule;
        final generation = ++_loadGeneration;
        if (!mounted) return;
        setState(() {
          _accountKey = accountKey;
          _schedule = schedule;
          if (scope == AcademicScheduleScope.personal) {
            _personalSchedule = schedule;
          }
          _semesters = academicSemestersNewestFirst(result.semesters);
          _resetCalendarAndPager();
          _refreshing = false;
          _error = null;
        });
        unawaited(_loadCalendar(generation, schedule, force: true));
        feedback.succeed();
        if (scope == AcademicScheduleScope.personal) {
          _refreshPersonalSurfaces();
        }
      } catch (error, diagnosticStack) {
        AppLogger.error(error, stackTrace: diagnosticStack);
        if (!mounted) return;
        if (!_isLoginRequired(error)) {
          logUserFacingError(
            UserErrorContext.academic,
            error,
            stackTrace: diagnosticStack,
            operationId: UserOperationId.academicSchedule,
            feedbackAttempt: feedback,
          );
        } else if (error is AcademicAffairsAuthenticationException) {
          feedback.fail(error);
        }
        setState(() {
          _refreshing = false;
          _error = error;
        });
      }
    } finally {
      feedback.cancel();
    }
  }

  void _refreshPersonalSurfaces() {
    final account = _accountKey;
    if (account != null) unawaited(refreshRecentCourseAlerts(account));
  }

  Future<void> _changeSemester(String? semesterId) async {
    if (_isFriendSource) {
      await _showFriendSemesterPicker();
      return;
    }
    final scope = _scope;
    final targetSemester = semesterId?.trim() ?? '';
    if (targetSemester.isEmpty ||
        targetSemester == _schedule?.semesterId.trim() ||
        _loading ||
        _refreshing) {
      return;
    }
    final accountKey = _accountKey ?? await _accountKeyLoader();
    if (accountKey == null || accountKey.trim().isEmpty) return;

    final generation = ++_loadGeneration;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final result =
          await _store.activateCachedSchedule(
            accountKey,
            targetSemester,
            scope: scope,
          ) ??
          await _acquireSchedule(accountKey, targetSemester, scope);
      final schedule = result.schedule;
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _schedule = schedule;
        if (scope == AcademicScheduleScope.personal) {
          _personalSchedule = schedule;
        }
        _semesters = academicSemestersNewestFirst(result.semesters);
        _personalConflictSelections.clear();
        _resetCalendarAndPager();
        _loading = false;
        _error = null;
      });
      unawaited(_loadCalendar(generation, schedule));
      if (scope == AcademicScheduleScope.personal) {
        _refreshPersonalSurfaces();
      }
    } catch (error, diagnosticStack) {
      AppLogger.error(error, stackTrace: diagnosticStack);
      if (!mounted || generation != _loadGeneration) return;
      if (!_isLoginRequired(error)) {
        logUserFacingError(
          UserErrorContext.academic,
          error,
          stackTrace: diagnosticStack,
          operationId: UserOperationId.academicSchedule,
        );
      }
      setState(() {
        _loading = false;
        _error = error;
      });
    }
  }

  Future<bool> _changeScope(AcademicScheduleScope scope) async {
    if (scope == _scope && !_isFriendSource) return true;
    if (_loading || _refreshing) return false;
    if (scope == AcademicScheduleScope.administrativeClass &&
        _academicBackend != AcademicAffairsBackend.undergraduate) {
      return false;
    }
    final accountKey = _accountKey ?? await _accountKeyLoader();
    if (accountKey == null || accountKey.trim().isEmpty) return false;

    final requestedSemester =
        _isFriendSource ? '' : _schedule?.semesterId.trim() ?? '';
    final previousSemesters = _semesters;
    final generation = ++_loadGeneration;
    setState(() {
      _scope = scope;
      _sourceType = scope == AcademicScheduleScope.personal
          ? AcademicScheduleSourceType.personal
          : AcademicScheduleSourceType.administrativeClass;
      _friendSnapshot = null;
      _friendSelection = null;
      _schedule = null;
      _personalConflictSelections.clear();
      _loading = true;
      _error = null;
    });
    try {
      final catalog = await _store.readCachedSemesterCatalog(
        accountKey,
        scope: scope,
      );
      var semesters =
          catalog?.semesters.isNotEmpty == true
              ? catalog!.semesters
              : previousSemesters;
      final semesterId =
          requestedSemester.isNotEmpty
              ? requestedSemester
              : catalog?.selectedSemesterId.trim() ?? '';
      AcademicScheduleFetchResult? result;
      if (semesterId.isNotEmpty) {
        result = await _store.activateCachedSchedule(
          accountKey,
          semesterId,
          scope: scope,
        );
        if (result != null) semesters = result.semesters;
      }
      var schedule = result?.schedule;
      schedule ??= await _store.readCachedSchedule(
        accountKey,
        semesterId.isEmpty ? null : semesterId,
        scope: scope,
      );
      schedule ??= await _store.readCachedCurrentSchedule(
        accountKey,
        scope: scope,
      );
      if (schedule == null) {
        result = await _acquireSchedule(
          accountKey,
          semesterId.isEmpty ? null : semesterId,
          scope,
        );
        schedule = result.schedule;
        semesters = result.semesters;
      } else if (result == null) {
        final activated = await _store.activateCachedSchedule(
          accountKey,
          schedule.semesterId,
          scope: scope,
        );
        if (activated != null) {
          result = activated;
          schedule = activated.schedule;
          semesters = activated.semesters;
        }
      }
      final resolvedSchedule = schedule;
      if (!mounted || generation != _loadGeneration || _scope != scope) {
        return false;
      }
      setState(() {
        _schedule = resolvedSchedule;
        if (scope == AcademicScheduleScope.personal) {
          _personalSchedule = resolvedSchedule;
        }
        _semesters = academicSemestersNewestFirst(semesters);
        _resetCalendarAndPager();
        _loading = false;
        _error = null;
      });
      unawaited(_loadCalendar(generation, resolvedSchedule));
      return true;
    } catch (error, diagnosticStack) {
      AppLogger.error(error, stackTrace: diagnosticStack);
      if (!mounted || generation != _loadGeneration || _scope != scope) {
        return false;
      }
      if (!_isLoginRequired(error)) {
        logUserFacingError(
          UserErrorContext.academic,
          error,
          stackTrace: diagnosticStack,
          operationId: UserOperationId.academicSchedule,
        );
      }
      setState(() {
        _loading = false;
        _error = error;
      });
      return true;
    }
  }

  @override
  Widget build(BuildContext context) {
    _scheduleFeatureTour();

    // Friend data is device-local, so the campus auth boundary applies only to
    // the account-owned personal/class sources.
    final body = _isFriendSource
        ? _buildBody(context)
        : CampusProtectedContent(
            title: '课表',
            icon: Icons.calendar_month_outlined,
            builder: (_) => _buildBody(context),
          );
    return _appearancePage(context, body);
  }

  /// Paints the canvas and the optional background image behind the whole page
  /// so a photo continues through the title bar instead of meeting a solid
  /// app bar at a hard edge.
  Widget _appearancePage(BuildContext context, Widget body) {
    final theme = Theme.of(context);
    final canvas = _appearance.canvas(theme.colorScheme);
    final custom =
        theme.brightness == Brightness.dark
            ? _appearance.darkBackground
            : _appearance.lightBackground;
    final axis = _appearance.style.ink(
      ScheduleInk.axis,
      theme.brightness == Brightness.dark,
    );
    final foreground = axis ?? readableScheduleForeground(canvas);
    final image = _appearance.backgroundImage(
      theme.brightness == Brightness.dark,
    );
    final hasImage = image != null;
    final pageTheme =
        custom == null && axis == null
            ? theme
            : theme.copyWith(
              colorScheme: theme.colorScheme.copyWith(
                surface: canvas,
                onSurface: foreground,
                onSurfaceVariant: foreground,
              ),
              textTheme: theme.textTheme.apply(
                bodyColor: foreground,
                displayColor: foreground,
              ),
              iconTheme: theme.iconTheme.copyWith(color: foreground),
            );
    return AcademicScheduleAppearanceScope(
      appearance: _appearance,
      child: Theme(
        data: pageTheme,
        child: AcademicScheduleBackground(
          color: canvas,
          image: image,
          child: Builder(
            builder: (context) {
              final topInset = MediaQuery.paddingOf(context).top + 60;
              return AnnotatedRegion<SystemUiOverlayStyle>(
                value: appSystemUiOverlayStyleForTheme(
                  Theme.of(context),
                  statusBarIconBrightness:
                      foreground.computeLuminance() > .5
                          ? Brightness.light
                          : Brightness.dark,
                ),
                child: Scaffold(
                  backgroundColor: hasImage ? Colors.transparent : canvas,
                  body: ClipRect(
                    child: Stack(
                      children: [
                        Positioned.fill(
                          child: Padding(
                            padding: EdgeInsets.only(top: topInset),
                            child: body,
                          ),
                        ),
                        if ((_loading || _friendLoading) && _schedule != null)
                          Positioned.fill(
                            child: _ScheduleLoadingOverlay(
                              label: _loadingStatusLabel,
                            ),
                          ),
                        Positioned(
                          left: 12,
                          right: 12,
                          top: MediaQuery.paddingOf(context).top + 8,
                          child: _buildHeadbar(),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  /// 学期、周次与课表面板各自使用宿主玻璃控件。
  Widget _buildHeadbar() => Row(
    children: [
      if (_schedule != null || _semesters.isNotEmpty) ...[
        _buildMaterialSemesterButton(),
        const SizedBox(width: 8),
      ],
      _buildWeekTitle(),
      const SizedBox(width: 8),
      Expanded(
        child: Align(
          alignment: AlignmentDirectional.centerEnd,
          child: _buildSourceSelector(),
        ),
      ),
      if (_refreshing)
        const Padding(
          padding: EdgeInsets.only(left: 8),
          child: SizedBox.square(
            dimension: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
    ],
  );

  bool _canShowScheduleInspector(double width) {
    final days = _visibleWeekdays.length;
    final inspectorWidth = (width * 0.30).clamp(320.0, 360.0);
    return width - inspectorWidth - 1 - _scheduleLeftWidth >= days * 80;
  }

  Widget _buildBody(BuildContext context) => LayoutBuilder(
    builder:
        (context, constraints) => Padding(
          // 玻璃底栏浮在内容上，课表网格整体上移，避免最后一行被遮住。
          padding: EdgeInsets.only(
            bottom: MediaQuery.paddingOf(context).bottom,
          ),
          child: _buildBodyForWidth(context, constraints.maxWidth),
        ),
  );

  Widget _buildBodyForWidth(BuildContext context, double width) {
    final environment = PlatformEnvironment.fromContext(context);
    final expandedTablet =
        environment.deviceFamily == DeviceFamily.tablet &&
        environment.windowClass.isExpanded &&
        _canShowScheduleInspector(width);
    Widget buildScheduleStack() {
      return KeyedSubtree(
        key: const ValueKey('academic-schedule-canvas'),
        child: _buildContent(context),
      );
    }

    final showInspector = expandedTablet && _selectedInspectorEntry != null;
    Widget buildExpandedTabletBody() {
      return LayoutBuilder(
        builder: (context, constraints) {
          final inspectorWidth =
              (constraints.maxWidth * 0.30).clamp(320.0, 360.0).toDouble();
          return Row(
            children: [
              Expanded(child: buildScheduleStack()),
              const VerticalDivider(width: 1),
              SizedBox(
                width: inspectorWidth,
                child: KeyedSubtree(
                  key: const ValueKey('academic-schedule-inspector'),
                  child: _buildTabletInspector(context),
                ),
              ),
            ],
          );
        },
      );
    }

    return Column(
      children: [
        if ((_loading || _friendLoading) && _schedule == null)
          Expanded(child: _ScheduleLoadingState(label: _loadingStatusLabel))
        else ...[
          Expanded(
            child:
                showInspector
                    ? buildExpandedTabletBody()
                    : buildScheduleStack(),
          ),
        ],
      ],
    );
  }

  Widget _buildTabletInspector(BuildContext context) {
    final entry = _selectedInspectorEntry;
    if (entry == null) {
      return const DualPanePlaceholder(icon: Icons.touch_app_outlined);
    }
    final isReadOnly = _isReadOnlySource;
    return ColoredBox(
      color: Theme.of(context).colorScheme.surface,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(20, 24, 20, 32),
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '课程详情',
                  style: Theme.of(
                    context,
                  ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              IconButton(
                tooltip: '关闭详情',
                onPressed:
                    () => setState(() {
                      _selectedInspectorEntry = null;
                      _selectedInspectorSources = null;
                    }),
                icon: const Icon(Icons.close),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ..._buildGroupedCourseDetails(
            context,
            entry,

            isReadOnly: isReadOnly,
            sources: _selectedInspectorSources ?? [entry],
            closeOverlay: false,
          ),
        ],
      ),
    );
  }

  Future<void> _openCourseRecord(
    AcademicPersonalScheduleEntry entry, {
    BuildContext? overlayContext,
  }) async {
    final now = _clock();
    final monday = DateTime(
      now.year,
      now.month,
      now.day,
    ).subtract(Duration(days: now.weekday - 1));
    final weekStart = _selectedWeek == null
        ? monday
        : _weekStartDate(_selectedWeek!) ?? monday;
    final date = weekStart.add(Duration(days: entry.weekday.clamp(1, 7) - 1));
    if (overlayContext != null) Navigator.of(overlayContext).pop();
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => CourseRecordPage(
          entry: entry,
          semesterId: _schedule?.semesterId ?? '',
          date: date,
          courses: _schedule?.entries ?? const [],
          scheduleMode: _scheduleMode,
        ),
      ),
    );
  }

  Widget _buildSourceSelector() {
    final theme = Theme.of(context);
    final label = switch (_sourceType) {
      AcademicScheduleSourceType.personal => '个人',
      AcademicScheduleSourceType.administrativeClass => '班级',
      AcademicScheduleSourceType.friend => _friendSelectorLabel(),
    };
    final icon = switch (_sourceType) {
      AcademicScheduleSourceType.personal => Icons.person_outline,
      AcademicScheduleSourceType.administrativeClass => Icons.groups_outlined,
      AcademicScheduleSourceType.friend => Icons.people_alt_outlined,
    };
    final highlightColor = _isFriendSource ? theme.colorScheme.primary : null;
    return KeyedSubtree(
      key: _scheduleScopeKey,
      child: AppGlassButton(
        key: const ValueKey('academic-schedule-scope-selector'),
        tooltip: _isFriendSource ? '正在查看好友课表：$label' : '课表与操作',
        onPressed: _loading || _refreshing ? null : _showSourceSheet,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 16, color: highlightColor),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: highlightColor,
                    fontWeight: _isFriendSource ? FontWeight.w600 : null,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _friendSelectorLabel() {
    final selection = _friendSelection;
    if (selection == null) return '好友';
    for (final friend in _friends) {
      if (friend.friendId != selection.friendId) continue;
      final name = friend.name.trim();
      if (name.runes.length <= 6) return name;
      return '${String.fromCharCodes(name.runes.take(6))}…';
    }
    return '好友';
  }

  String? get _shareUnavailableReason {
    if (campusAuthGuest || _accountKey == null) return '登录后可分享';
    if (_personalSchedule == null) return '个人课表尚未加载';
    if (_personalWeekStartDates[1] == null) return '校历尚未加载';
    return null;
  }

  Widget _buildMaterialSemesterButton() {
    final label = _semesterDisplayLabel;
    return AppGlassButton(
      width: 44,
      key: const ValueKey('academic-schedule-semester-selector'),
      tooltip:
          _isFriendSource
              ? '选择好友学期：${label.inline}'
              : '选择学期：${label.inline}',
      onPressed:
          _loading || _refreshing
              ? null
              : (_isFriendSource
                  ? _showFriendSemesterPicker
                  : _showSemesterPicker),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label.primary,
              style: const TextStyle(
                fontSize: 13,
                height: 1.05,
                fontWeight: FontWeight.w500,
              ),
            ),
            if (label.secondary != null)
              Text(
                label.secondary!,
                style: const TextStyle(
                  fontSize: 12,
                  height: 1.05,
                  fontWeight: FontWeight.w500,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildWeekTitle() {
    final label = _weekDisplayLabel.semanticLabel;
    final canReturn = _currentPageIndex != null;
    return AppGlassButton(
      key: const ValueKey('academic-schedule-week-selector'),
      tooltip: '选择周次：$label${canReturn ? '，长按返回当前周' : ''}',
      onPressed: _schedule == null ? null : _showWeekPicker,
      onLongPress: canReturn ? _returnToCurrentWeek : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Text(label),
      ),
    );
  }

  _ScheduleTopBarLabelData get _semesterDisplayLabel {
    final schedule = _schedule;
    final source =
        schedule == null
            ? ''
            : schedule.semesterLabel.trim().isNotEmpty
            ? schedule.semesterLabel
            : schedule.semesterId;
    return _compactSemesterLabel(source);
  }

  _ScheduleTopBarLabelData get _weekDisplayLabel {
    if (_selectedHoliday) {
      return const _ScheduleTopBarLabelData(primary: '假期', semanticLabel: '假期');
    }
    final week = _selectedWeek;
    if (week == null) {
      return const _ScheduleTopBarLabelData(primary: '全部', semanticLabel: '全部');
    }
    return _ScheduleTopBarLabelData(
      primary: '$week',
      secondary: '周',
      semanticLabel: '第$week周',
    );
  }

  String get _panelSourceId => switch (_sourceType) {
    AcademicScheduleSourceType.personal => 'personal',
    AcademicScheduleSourceType.administrativeClass => 'administrativeClass',
    AcademicScheduleSourceType.friend =>
      _friendSelection == null
          ? 'personal'
          : 'friend:${_friendSelection!.friendId}',
  };

  FriendScheduleFriend? get _currentFriend {
    final selection = _friendSelection;
    if (!_isFriendSource || selection == null) return null;
    return _findFriend(_friends, selection.friendId);
  }

  Future<void> _showSourceSheet() async {
    await _reloadFriendsList();
    if (!mounted) return;
    final sources = <AcademicSchedulePanelSource>[
      AcademicSchedulePanelSource(
        id: 'personal',
        title: '个人课表',
        subtitle: campusAuthGuest ? '登录后可查看' : null,
        kind: AcademicScheduleSourceVisualKind.personal,
        enabled: !campusAuthGuest,
        onSelect: () => _switchToCampusSource(AcademicScheduleScope.personal),
      ),
      if (_academicBackend != AcademicAffairsBackend.graduate)
        AcademicSchedulePanelSource(
          id: 'administrativeClass',
          title: '班级课表',
          subtitle: campusAuthGuest ? '登录后可查看' : null,
          kind: AcademicScheduleSourceVisualKind.administrativeClass,
          enabled: !campusAuthGuest,
          onSelect:
              () => _switchToCampusSource(
                AcademicScheduleScope.administrativeClass,
              ),
        ),
      for (final friend in _friends)
        AcademicSchedulePanelSource(
          id: 'friend:${friend.friendId}',
          title: friend.name,
          subtitle: '好友课表',
          kind: AcademicScheduleSourceVisualKind.friend,
          onSelect: () async {
            if (_friendSelection?.friendId == friend.friendId &&
                _isFriendSource) {
              return true;
            }
            return _switchToFriend(
              friendId: friend.friendId,
              restoreSelection: false,
            );
          },
        ),
    ];
    final sourceId = _panelSourceId;
    final friendActions = <AcademicSchedulePanelItem>[
      AcademicSchedulePanelItem(
        action: AcademicSchedulePanelAction.importFriend,
        icon: Icons.download_outlined,
        title: '接收好友课表',
        subtitle: campusAuthGuest ? '登录后可接收' : null,
        enabled: !campusAuthGuest && !_friendExchangeBusy,
      ),
      AcademicSchedulePanelItem(
        action: AcademicSchedulePanelAction.shareFriend,
        icon: Icons.send_outlined,
        title: '分享我的课表',
        subtitle: _shareUnavailableReason,
        enabled: _canShareOwnTimetable && !_friendExchangeBusy,
      ),
      AcademicSchedulePanelItem(
        action: AcademicSchedulePanelAction.manageFriend,
        icon: Icons.people_outline,
        title: '管理好友课表',
        subtitle: _friends.isEmpty ? null : '已保存 ${_friends.length} 位好友',
      ),
    ];
    final action = await showAppBottomSheet<AcademicSchedulePanelAction>(
      context: context,
      builder:
          (_) => AcademicScheduleSourceSheet(
            sources: sources,
            selectedId:
                sources.any((source) => source.id == sourceId)
                    ? sourceId
                    : sources.first.id,
            itemsFor: _panelItems,
            friendActions: friendActions,
            onToggle: _toggleScheduleVisibility,
          ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case AcademicSchedulePanelAction.showNonCurrent:
      case AcademicSchedulePanelAction.hideWeekend:
        break;
      case AcademicSchedulePanelAction.export:
        await _showExportMenu();
      case AcademicSchedulePanelAction.shareFriend:
        await _openShareFriend();
      case AcademicSchedulePanelAction.importFriend:
        await _openImportFriend();
      case AcademicSchedulePanelAction.manageFriend:
        await _openFriendManager();
      case AcademicSchedulePanelAction.addCourse:
        await _openCourseEditor();
      case AcademicSchedulePanelAction.restoreOriginal:
        await _restoreOriginalSchedule();
      case AcademicSchedulePanelAction.refresh:
        await _refreshSchedule();
      case AcademicSchedulePanelAction.friendSemester:
        await _showFriendSemesterPicker();
      case AcademicSchedulePanelAction.renameCurrentFriend:
        await _renameCurrentFriend();
      case AcademicSchedulePanelAction.updateCurrentFriend:
        final friend = _currentFriend;
        if (friend != null) {
          await _openImportFriend(targetFriendId: friend.friendId);
        }
      case AcademicSchedulePanelAction.deleteCurrentFriend:
        await _deleteCurrentFriend();
    }
  }

  Future<void> _renameCurrentFriend() async {
    final friend = _currentFriend;
    if (friend == null) return;
    final nextName = await showRenameFriendScheduleDialog(
      context,
      currentName: friend.name,
    );
    if (nextName == null || !mounted) return;
    try {
      await _friendStore.renameFriend(friend.friendId, nextName);
      await _reloadFriendSource();
    } on FriendScheduleStoreException {
      if (mounted) await _showSourceMessage('课表名称保存失败，请重试');
    }
  }

  Future<void> _deleteCurrentFriend() async {
    final friend = _currentFriend;
    if (friend == null) return;
    final confirmed = await showAdaptiveConfirmationDialog(
      context,
      title: '删除好友课表？',
      message: '「${friend.name}」的课表及其所有学期都会从这台设备删除。如需找回，请让好友重新发送。',
      confirmLabel: '删除',
      destructive: true,
    );
    if (confirmed != true || !mounted) return;
    try {
      await _friendStore.deleteFriend(friend.friendId);
      final remaining = await _friendStore.listFriends();
      if (!mounted) return;
      if (remaining.isNotEmpty) {
        await _switchToFriend(
          friendId: remaining.first.friendId,
          restoreSelection: false,
        );
      } else if (!campusAuthGuest) {
        await _switchToCampusSource(AcademicScheduleScope.personal);
      } else {
        await _switchToFriend(restoreSelection: false);
      }
    } on FriendScheduleStoreException {
      if (mounted) await _showSourceMessage('删除失败，请重试');
    }
  }

  List<AcademicSchedulePanelItem> _panelItems(String sourceId) {
    final available =
        _schedule != null &&
        (_isFriendSource ? _friendError == null : _error == null);
    final isPersonal = _sourceType == AcademicScheduleSourceType.personal;
    final currentFriend = _currentFriend;
    final hasMultipleSemesters =
        currentFriend != null && currentFriend.semesters.length > 1;
    return [
      AcademicSchedulePanelItem(
        action: AcademicSchedulePanelAction.showNonCurrent,
        icon: Icons.visibility_outlined,
        title: '显示非本周课程',
        enabled: available,
        value: _effectiveNonCurrent,
      ),
      AcademicSchedulePanelItem(
        action: AcademicSchedulePanelAction.hideWeekend,
        icon: Icons.weekend_outlined,
        title: '不显示周末',
        enabled: available,
        value: _visibleWeekdays.length == 5,
      ),
      if (_isFriendSource) ...[
        if (hasMultipleSemesters)
          AcademicSchedulePanelItem(
            action: AcademicSchedulePanelAction.friendSemester,
            icon: Icons.date_range_outlined,
            title: '切换学期',
            subtitle: _friendSnapshot?.document.semesterLabel,
            enabled: available,
          ),
        if (currentFriend != null) ...[
          const AcademicSchedulePanelItem(
            action: AcademicSchedulePanelAction.renameCurrentFriend,
            icon: Icons.drive_file_rename_outline,
            title: '重命名课表',
          ),
          AcademicSchedulePanelItem(
            action: AcademicSchedulePanelAction.updateCurrentFriend,
            icon: Icons.system_update_alt_outlined,
            title: '更新课表',
            enabled: !campusAuthGuest && !_friendExchangeBusy,
            subtitle: campusAuthGuest ? '登录后可更新' : null,
          ),
          const AcademicSchedulePanelItem(
            action: AcademicSchedulePanelAction.deleteCurrentFriend,
            icon: Icons.delete_outline,
            title: '删除好友课表',
            destructive: true,
          ),
        ],
      ] else ...[
        AcademicSchedulePanelItem(
          action: AcademicSchedulePanelAction.export,
          icon: Icons.ios_share_outlined,
          title: '导出课表',
          enabled: available,
        ),
        if (isPersonal) ...[
          AcademicSchedulePanelItem(
            action: AcademicSchedulePanelAction.addCourse,
            icon: Icons.add_circle_outline,
            title: '添加课程',
            enabled: available,
          ),
          AcademicSchedulePanelItem(
            action: AcademicSchedulePanelAction.restoreOriginal,
            icon: Icons.restore,
            title: '恢复原始课表',
            enabled: available,
          ),
        ],
        AcademicSchedulePanelItem(
          action: AcademicSchedulePanelAction.refresh,
          icon: Icons.refresh,
          title: isPersonal ? '重新获取课程' : '重新获取班级课表',
          enabled: !campusAuthGuest,
        ),
      ],
    ];
  }

  Future<void> _toggleScheduleVisibility(
    AcademicSchedulePanelAction action,
  ) async {
    final key = _displayScheduleKey;
    final current = _visibility;
    final weekendVisible = _visibleWeekdays.length == 5;
    final next = AcademicScheduleVisibility(
      showNonCurrent:
          action == AcademicSchedulePanelAction.showNonCurrent
              ? !current.showNonCurrent
              : current.showNonCurrent,
      showSaturday:
          action == AcademicSchedulePanelAction.hideWeekend
              ? weekendVisible
              : current.showSaturday,
      showSunday:
          action == AcademicSchedulePanelAction.hideWeekend
              ? weekendVisible
              : current.showSunday,
    );
    try {
      await AcademicScheduleDisplayPreferences.saveVisibility(key, next);
      if (mounted) setState(() => _visibilityBySchedule[key] = next);
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('显示设置未能保存，请重试')));
      }
    }
  }

  bool get _supportsWakeUpExport =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  Map<int, DateTime> _exportWeekStartDates(AcademicPersonalSchedule schedule) {
    final maxWeek = schedule.maxWeek;
    return {
      for (final item in _calendar?.weeks ?? const <AcademicCalendarWeek>[])
        if (item.week >= 1 && item.week <= maxWeek) item.week: item.startDate,
    };
  }

  String _exportBaseName(AcademicPersonalSchedule schedule) {
    final semester =
        schedule.semesterLabel.trim().isEmpty
            ? '课表'
            : schedule.semesterLabel.trim();
    return 'MyCHU-$semester-全部周';
  }

  Future<void> _runExport(Future<void> Function() action) async {
    if (_exporting || !mounted) return;
    setState(() => _exporting = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _showExportMenu() async {
    final schedule = _schedule;
    if (schedule == null || !mounted) return;
    if (schedule.entries.isEmpty) {
      await _showExportMessage('本学期没有课程，无法导出。');
      return;
    }

    final selected = await showAdaptiveActionSheet<String>(
      context,
      title: '导出',

      options: [
        if (_supportsWakeUpExport)
          const AdaptiveActionSheetOption<String>(
            label: 'WakeUp 课表',
            value: 'wakeup',
          ),
        const AdaptiveActionSheetOption<String>(
          label: '日历文件（.ics）',
          value: 'ics',
        ),
      ],
    );
    if (!mounted || selected == null) return;
    if (selected == 'wakeup') {
      await _exportWakeUp(schedule);
    } else if (selected == 'ics') {
      await _exportIcs(schedule);
    }
  }

  Future<void> _exportIcs(AcademicPersonalSchedule schedule) async {
    if (_exporting) return;
    final weekStartDates = _exportWeekStartDates(schedule);
    late final String content;
    try {
      content = AcademicScheduleExportService.buildIcs(
        schedule: schedule,
        teachingSchedule: _effectiveTeachingSchedule,
        weekStartDates: weekStartDates,
      );
    } on AcademicScheduleExportDateMappingException catch (
      error,
      diagnosticStack
    ) {
      AppLogger.error(error, stackTrace: diagnosticStack);
      await _showExportMessage(error.message);
      return;
    }
    if (!mounted) return;
    await _runExport(() async {
      final fileName = '${_exportBaseName(schedule)}.ics';
      try {
        final path = await FileSaveService.saveToDownloads(
          fileName: fileName,
          bytes: utf8.encode(content),
        );
        if (!mounted) return;
        if (path == null) {
          await _showExportMessage('日历文件保存失败');
          return;
        }
        final opened = await FileSaveService.openFile(
          path: path,
          fileName: fileName,
        );
        if (!mounted) return;
        await _showExportMessage(
          opened ? '日历文件已保存，正在打开日历应用' : '日历文件已保存，但未找到可导入日历的应用',
        );
      } catch (diagnosticError, diagnosticStack) {
        AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
        if (mounted) await _showExportMessage('日历文件导出失败，请重试');
      }
    });
  }

  Future<void> _exportWakeUp(AcademicPersonalSchedule schedule) async {
    if (_exporting) return;
    final weekStartDates = _exportWeekStartDates(schedule);
    final firstWeekMonday = weekStartDates[1];
    if (firstWeekMonday == null) {
      await _showExportMessage('课表尚未加载完成，请稍后重试。');
      return;
    }
    if (!mounted) return;
    await _runExport(() async {
      final fileName = '${_exportBaseName(schedule)}.wakeup_schedule';
      try {
        final content = AcademicScheduleExportService.buildWakeUpSchedule(
          schedule: schedule,
          teachingSchedule: _effectiveTeachingSchedule,
          firstWeekMonday: firstWeekMonday,
        );
        final path = await FileSaveService.saveToDownloads(
          fileName: fileName,
          bytes: utf8.encode(content),
        );
        if (!mounted) return;
        if (path == null) {
          await _showExportMessage('WakeUp 课表保存失败');
          return;
        }
        final opened = await FileSaveService.openInWakeUp(
          path: path,
          fileName: fileName,
        );
        if (!mounted) return;
        await _showExportMessage(
          opened ? '完整课表已保存，正在打开 WakeUp' : '完整课表已保存，但未找到可用 WakeUp',
        );
      } catch (diagnosticError, diagnosticStack) {
        AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
        if (mounted) await _showExportMessage('WakeUp 课表导出失败，请重试');
      }
    });
  }

  Future<void> _showExportMessage(String message) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
    return Future<void>.value();
  }

  Future<void> _openCourseEditor([AcademicPersonalScheduleEntry? entry]) async {
    if (_sourceType != AcademicScheduleSourceType.personal) return;
    final schedule = _schedule;
    final accountKey = _accountKey;
    if (schedule == null || accountKey == null || accountKey.trim().isEmpty) {
      return;
    }

    final editor = AcademicScheduleEditor(
      initialEntry: entry,
      maxWeek: schedule.maxWeek,

      onSave: (edited) => _saveEditedEntry(accountKey, schedule, entry, edited),
      onDelete:
          entry == null
              ? null
              : () => _deleteEditedEntry(accountKey, schedule, entry),
    );

    await showAppBottomSheet<void>(context: context, builder: (_) => editor);
  }

  Future<void> _restoreOriginalSchedule() async {
    if (_sourceType != AcademicScheduleSourceType.personal ||
        _accountKey == null ||
        _schedule == null ||
        !mounted) {
      return;
    }

    final confirmed = await showAdaptiveConfirmationDialog(
      context,
      title: '恢复原始课表？',
      message: '本学期的课程修改、新增和删除记录都会清除，远程课表内容会重新显示。',
      confirmLabel: '恢复',
    );
    if (confirmed != true || !mounted) return;
    final accountKey = _accountKey!;
    final semesterId = _schedule!.semesterId;
    final restored = await _store.clearUserLayer(
      accountKey,
      semesterId: semesterId,
    );
    if (!mounted) return;
    if (restored != null && _accountKey == accountKey) {
      setState(() {
        _schedule = restored;
        _personalSchedule = restored;
      });
      _refreshPersonalSurfaces();
    }
    await _showExportMessage('已恢复原始课表');
  }

  Future<bool> _saveEditedEntry(
    String accountKey,
    AcademicPersonalSchedule schedule,
    AcademicPersonalScheduleEntry? original,
    AcademicPersonalScheduleEntry edited,
  ) async {
    final hasConflict = academicScheduleEntryConflicts(
      schedule,
      edited,
      excluding: original,
    );
    if (hasConflict && mounted) {
      final confirmed = await showAdaptiveConfirmationDialog(
        context,
        title: '存在时间冲突',
        message: '这门课程与已有课程的星期、节次和周次重叠，仍要保存吗？',
        confirmLabel: '仍然保存',
      );
      if (confirmed != true) return false;
    }
    final refreshed = await _store.saveUserEntry(
      accountKey,
      schedule,
      original: original,
      edited: edited,
    );
    if (!mounted || refreshed == null || _accountKey != accountKey) {
      return false;
    }
    setState(() {
      _schedule = refreshed;
      _personalSchedule = refreshed;
    });
    _refreshPersonalSurfaces();
    return true;
  }

  Future<bool> _deleteEditedEntry(
    String accountKey,
    AcademicPersonalSchedule schedule,
    AcademicPersonalScheduleEntry original,
  ) async {
    final refreshed = await _store.deleteUserEntry(
      accountKey,
      schedule,
      original,
    );
    if (!mounted || refreshed == null || _accountKey != accountKey) {
      return false;
    }
    setState(() {
      _schedule = refreshed;
      _personalSchedule = refreshed;
    });
    _refreshPersonalSurfaces();
    return true;
  }

  void _returnToCurrentWeek() {
    final pageIndex = _currentPageIndex;
    if (pageIndex == null || !mounted) return;
    HapticFeedback.selectionClick();
    _setVisiblePage(pageIndex, jump: true);
  }

  Future<void> _showSemesterPicker() async {
    final semesters = _semesters
        .where((semester) => semester.id.trim().isNotEmpty)
        .toList(growable: false);
    if (semesters.isEmpty) return;
    final selectedId = _schedule?.semesterId.trim() ?? '';

    final selected = await showAppSelectionSheet<String>(
      context,
      title: '学期',
      value: selectedId,
      options: [
        for (final semester in semesters)
          AppSelectionOption(
            value: semester.id,
            label: semester.label.isNotEmpty ? semester.label : semester.id,
          ),
      ],
    );
    if (selected != null && mounted) {
      await _changeSemester(selected.value);
    }
  }

  Future<void> _showWeekPicker() async {
    final selected = await showAppBottomSheet<int>(
      context: context,
      builder:
          (_) => SafeArea(
            child: _WeekPickerSheet(
              pageCount: _pageCount,
              selectedPage: _selectedPageIndex,
              currentPage: _currentPageIndex,
              holidayPageIndex: _holidayPageIndex,
              isHoliday: _effectiveIsHoliday,
            ),
          ),
    );
    if (selected == null || !mounted) return;
    _applyWeekSelection(selected);
  }

  void _applyWeekSelection(int selected) {
    _setVisiblePage(selected, jump: true);
  }

  Widget _buildFriendEmptyState(BuildContext context) {
    final error = _friendError;
    final canReceiveDirectly = error == null && !campusAuthGuest;
    return AdaptiveStatusState(
      icon: Icons.people_outline,
      error: error != null,
      message:
          error != null
              ? '好友课表读取失败\n请稍后重试，或在“管理好友课表”中尝试恢复。'
              : campusAuthGuest
              ? '还没有好友课表\n登录后可接收好友分享的课表。'
              : '还没有好友课表\n请好友先发到你的学号，再输入好友学号接收。',
      action: FilledButton.icon(
        onPressed:
            _loading || _friendExchangeBusy
                ? null
                : (canReceiveDirectly ? _openImportFriend : _openFriendManager),
        icon: Icon(
          canReceiveDirectly ? Icons.download_outlined : Icons.people_outline,
        ),
        label: Text(canReceiveDirectly ? '接收好友课表' : '管理好友课表'),
      ),
    );
  }

  Widget _buildContent(BuildContext context) {
    final schedule = _schedule;
    if (schedule == null) {
      if (_loading) return const _ScheduleLoadingState();
      if (_isFriendSource) return _buildFriendEmptyState(context);
      return AcademicErrorState(
        error: _error ?? const AcademicAffairsException('课表暂无数据'),
        onRetry: _refreshSchedule,
      );
    }

    final maxPeriod = math.max(
      11,
      schedule.entries.fold<int>(
        0,
        (current, entry) => math.max(current, entry.endPeriod),
      ),
    );
    final isReadOnly = _isReadOnlySource;
    final visibleWeekdays = _visibleWeekdays;
    final mergeResult =
        _sourceType == AcademicScheduleSourceType.administrativeClass
            ? mergeClassScheduleEntries(schedule.entries)
            : mergeScheduleEntries(schedule.entries);
    final courseColorIndices = _buildCourseColorIndices(mergeResult.entries);
    final weekNotice = _friendWeekNoticeFor(_selectedWeek);
    final noticeHeight = weekNotice == null ? 0.0 : 32.0;
    return Column(
      children: [
        if (_error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: AcademicInlineError(
              error: _error!,
              onRetry: _refreshSchedule,
            ),
          ),
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final tablet =
                  PlatformEnvironment.fromContext(context).deviceFamily ==
                  DeviceFamily.tablet;
              final scale = MediaQuery.textScalerOf(context).scale(12) / 12;
              final periodHeight =
                  tablet && _appearance.style.cellHeight == 68
                      ? ((constraints.maxHeight - 44 - noticeHeight) /
                              maxPeriod)
                          .clamp(40.0 * scale, math.max(56.0, 40.0 * scale))
                          .toDouble()
                      : _appearance.style.cellHeight;
              final columnWidth = math.max(
                0.0,
                (constraints.maxWidth - _scheduleLeftWidth) /
                    visibleWeekdays.length,
              );
              final pager = PageView.builder(
                // Keep vertical overflow visible behind the fixed page chrome.
                // The page-level ClipRect still clips at the screen edges.
                clipBehavior: Clip.none,
                key: ValueKey('schedule-pager-$_controllerGeneration'),
                controller: _weekController,
                itemCount: _pageCount,
                onPageChanged: _onPageChanged,
                itemBuilder: (context, index) {
                  if (index == 0) {
                    return _ScheduleWeekPage(
                      split: AcademicScheduleWeekSplit(
                        current: mergeResult.entries,
                        faded: const [],
                        hidden: const [],
                      ),
                      showNonCurrent: false,
                      maxPeriod: maxPeriod,
                      columnWidth: columnWidth,
                      periodHeight: periodHeight,
                      visibleWeekdays: visibleWeekdays,
                      selectedWeek: null,
                      teachingSchedule: _effectiveTeachingSchedule,
                      isReadOnly: isReadOnly,
                      firstCourseKey:
                          index == _visiblePage ? _firstCourseKey : null,
                      mergeSources: mergeResult.sources,
                      courseColorIndices: courseColorIndices,
                      personalConflictSelections: _personalConflictSelections,
                      onCellTap: _showCellDetails,
                      emptyText: _allWeeksEmptyText,
                    );
                  }
                  if (_effectiveIsHoliday && index == _holidayPageIndex) {
                    return _ScheduleWeekPage(
                      split: const AcademicScheduleWeekSplit(
                        current: [],
                        faded: [],
                        hidden: [],
                      ),
                      showNonCurrent: false,
                      maxPeriod: maxPeriod,
                      columnWidth: columnWidth,
                      periodHeight: periodHeight,
                      visibleWeekdays: visibleWeekdays,
                      selectedWeek: null,
                      teachingSchedule: _effectiveTeachingSchedule,
                      isReadOnly: isReadOnly,
                      firstCourseKey:
                          index == _visiblePage ? _firstCourseKey : null,
                      mergeSources: const {},
                      courseColorIndices: courseColorIndices,
                      personalConflictSelections: _personalConflictSelections,
                      onCellTap: _showCellDetails,
                      emptyText: '假期中',
                    );
                  }
                  final week = index;
                  return _ScheduleWeekPage(
                    split: classifyScheduleEntriesForWeek(
                      mergeResult.entries,
                      week,
                    ),
                    showNonCurrent: _effectiveNonCurrent,
                    maxPeriod: maxPeriod,
                    columnWidth: columnWidth,
                    periodHeight: periodHeight,
                    visibleWeekdays: visibleWeekdays,
                    selectedWeek: week,
                    teachingSchedule: _effectiveTeachingSchedule,
                    isReadOnly: isReadOnly,
                    firstCourseKey:
                        index == _visiblePage ? _firstCourseKey : null,
                    mergeSources: mergeResult.sources,
                    courseColorIndices: courseColorIndices,
                    personalConflictSelections: _personalConflictSelections,
                    onCellTap: _showCellDetails,
                    emptyText: _weekEmptyText,
                  );
                },
              );
              final topInset = MediaQuery.paddingOf(context).top + 60;
              final theme = Theme.of(context);
              return Stack(
                clipBehavior: Clip.none,
                children: [
                  Positioned.fill(
                    child: Padding(
                      padding: EdgeInsets.only(top: noticeHeight),
                      child: pager,
                    ),
                  ),
                  Positioned(
                    top: -topInset,
                    left: 0,
                    right: 0,
                    height: topInset + 44 + noticeHeight,
                    child: const IgnorePointer(child: _ScheduleTopGlass()),
                  ),
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    height: 44,
                    child: IgnorePointer(
                      child: AnimatedBuilder(
                        animation: _weekController,
                        builder: (context, _) {
                          final page =
                              _weekController.positions.length == 1 &&
                                      _weekController
                                          .position
                                          .hasContentDimensions
                                  ? _weekController.page ??
                                      _visiblePage.toDouble()
                                  : _visiblePage.toDouble();
                          final direction =
                              Directionality.of(context) == TextDirection.rtl
                                  ? -1.0
                                  : 1.0;
                          return Stack(
                            clipBehavior: Clip.none,
                            children: [
                              for (
                                var index = math.max(0, page.floor());
                                index <= math.min(_pageCount - 1, page.ceil());
                                index++
                              )
                                Positioned(
                                  top: 0,
                                  left:
                                      (index - page) *
                                      constraints.maxWidth *
                                      direction,
                                  width: constraints.maxWidth,
                                  child: _ScheduleWeekHeader(
                                    visibleWeekdays: visibleWeekdays,
                                    columnWidth: columnWidth,
                                    weekStartDate:
                                        index == 0
                                            ? null
                                            : _effectiveIsHoliday &&
                                                index == _holidayPageIndex
                                            ? _currentCalendarWeek?.startDate
                                            : _effectiveWeekStartDate(index),
                                    highlightToday:
                                        index == _effectiveCurrentWeek,
                                    todayWeekday: _clock().weekday,
                                  ),
                                ),
                            ],
                          );
                        },
                      ),
                    ),
                  ),
                  if (weekNotice != null)
                    Positioned(
                      top: 44,
                      left: 16,
                      right: 16,
                      height: noticeHeight,
                      child: IgnorePointer(
                        child: Center(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 4,
                            ),
                            decoration: ShapeDecoration(
                              color: theme.colorScheme.surfaceContainerHigh
                                  .withValues(alpha: 0.9),
                              shape: const StadiumBorder(),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.event_note_outlined,
                                  size: 14,
                                  color: theme.colorScheme.onSurfaceVariant,
                                ),
                                const SizedBox(width: 6),
                                Flexible(
                                  child: Text(
                                    weekNotice,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.labelMedium
                                        ?.copyWith(
                                          color:
                                              theme
                                                  .colorScheme
                                                  .onSurfaceVariant,
                                        ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  void _onPageChanged(int index) {
    _setVisiblePage(index);
  }

  List<AcademicPersonalScheduleEntry> _detailSourcesForSelectedWeek(
    AcademicPersonalScheduleEntry entry,
    Iterable<AcademicPersonalScheduleEntry> sources,
  ) {
    final all = _uniqueScheduleSourceEntries(
      sources.isEmpty ? [entry] : sources,
    );
    final week = _selectedWeek;
    if (week == null || _selectedHoliday) return all;
    final current = [
      for (final source in all)
        if (source.isVisibleInWeek(week)) source,
    ];
    // A non-current/faded cell can still be opened for context. Keep its
    // original source list when no record belongs to the selected week.
    return current.isEmpty ? all : current;
  }

  String _detailWeeksText(
    AcademicPersonalScheduleEntry entry,
    Iterable<AcademicPersonalScheduleEntry> sources, {
    required bool isSpecificWeek,
  }) {
    if (!isSpecificWeek) return entry.weeksText;
    final values = _distinctScheduleValues(
      sources.map((source) => source.weeksText),
    );
    return values.isEmpty ? entry.weeksText : values.join('、');
  }

  List<int> _detailPracticeWeeks(
    AcademicPersonalScheduleEntry entry,
    Iterable<AcademicPersonalScheduleEntry> sources, {
    required bool isSpecificWeek,
  }) {
    if (!isSpecificWeek) return entry.practiceWeeks;
    final values = <int>{for (final source in sources) ...source.practiceWeeks};
    if (values.isEmpty) return entry.practiceWeeks;
    return values.toList()..sort();
  }

  Future<void> _showPersonalConflictDetails(
    List<AcademicPersonalScheduleEntry> courses, {
    required bool isNonCurrent,
    required List<AcademicPersonalScheduleEntry> companions,
    required Map<
      AcademicPersonalScheduleEntry,
      List<AcademicPersonalScheduleEntry>
    >
    mergeSources,
  }) async {
    final selectedKey =
        _personalConflictSelections[_scheduleConflictGroupKey(courses)];
    var selectedCourse = courses.firstWhere(
      (course) =>
          selectedKey != null &&
          _scheduleEntrySelectionKey(course) == selectedKey,
      orElse: () => courses.first,
    );
    final uniqueCompanions = _uniqueScheduleSourceEntries(companions);

    Widget buildContent(BuildContext sheetContext) => StatefulBuilder(
      builder: (context, setSheetState) {
        final selectedSources =
            mergeSources[selectedCourse] ?? [selectedCourse];
        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (isNonCurrent)
                  Text(
                    '非本周课程',
                    style: Theme.of(sheetContext).textTheme.labelMedium,
                  ),
                ..._buildGroupedCourseDetails(
                  sheetContext,
                  selectedCourse,

                  isReadOnly: false,
                  sources: selectedSources,
                ),
                const Divider(height: 24),
                Text(
                  '时间冲突课程',
                  style: Theme.of(sheetContext).textTheme.titleSmall,
                ),
                const SizedBox(height: 8),
                Column(
                  children: [
                    for (final course in courses)
                      AppSelectionTile(
                        key: ValueKey(
                          'academic-schedule-conflict-option-${_scheduleEntrySelectionKey(course)}',
                        ),
                        title: Text(course.displayName),
                        subtitle: Text(_entryTimeLabel(course)),
                        selected: identical(course, selectedCourse),
                        onTap: () {
                          _rememberPersonalConflictSelection(courses, course);
                          setSheetState(() => selectedCourse = course);
                        },
                      ),
                  ],
                ),
                if (uniqueCompanions.isNotEmpty) ...[
                  const Divider(height: 24),
                  Text(
                    '非本周课程',
                    style: Theme.of(sheetContext).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 8),
                  for (final companion in uniqueCompanions)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            companion.displayName,
                            style: Theme.of(sheetContext).textTheme.titleSmall,
                          ),
                          const SizedBox(height: 4),
                          _DetailLine(label: '教师', value: companion.teacher),
                          _DetailLine(label: '地点', value: companion.location),
                          _DetailLine(
                            label: '时间',
                            value: _entryTimeLabel(companion),
                          ),
                          _DetailLine(label: '周次', value: companion.weeksText),
                        ],
                      ),
                    ),
                ],
              ],
            ),
          ),
        );
      },
    );

    {
      await showAppBottomSheet<void>(context: context, builder: buildContent);
    }
  }

  void _rememberPersonalConflictSelection(
    List<AcademicPersonalScheduleEntry> courses,
    AcademicPersonalScheduleEntry selected,
  ) {
    final conflictKey = _scheduleConflictGroupKey(courses);
    final courseKey = _scheduleEntrySelectionKey(selected);
    if (!mounted || conflictKey.isEmpty || courseKey.isEmpty) return;
    if (_personalConflictSelections[conflictKey] == courseKey) return;
    setState(() => _personalConflictSelections[conflictKey] = courseKey);
  }

  Future<void> _showCellDetails(
    List<AcademicPersonalScheduleEntry> entries, {
    required bool isNonCurrent,
    required List<AcademicPersonalScheduleEntry> companions,
    required Map<
      AcademicPersonalScheduleEntry,
      List<AcademicPersonalScheduleEntry>
    >
    mergeSources,
  }) async {
    final courses = _uniqueScheduleSourceEntries(entries);
    if (courses.isEmpty) return;
    final environment = PlatformEnvironment.fromContext(context);
    if (environment.deviceFamily == DeviceFamily.tablet &&
        environment.windowClass.isExpanded &&
        _canShowScheduleInspector(context.size?.width ?? 0) &&
        courses.length == 1) {
      final selected = courses.single;
      setState(() {
        _selectedInspectorEntry = selected;
        _selectedInspectorSources = mergeSources[selected] ?? [selected];
      });
      return;
    }
    if (courses.length == 1) {
      final entry = courses.single;
      await _showEntryDetails(
        entry,
        isNonCurrent: isNonCurrent,
        companions: companions,
        sources: mergeSources[entry] ?? [entry],
      );
      return;
    }

    final isReadOnly = _isReadOnlySource;
    if (!isReadOnly) {
      await _showPersonalConflictDetails(
        courses,
        isNonCurrent: isNonCurrent,
        companions: companions,
        mergeSources: mergeSources,
      );
      return;
    }

    Widget buildContent(BuildContext sheetContext) => SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (isNonCurrent)
              Text(
                '非本周课程',
                style: Theme.of(sheetContext).textTheme.labelMedium,
              ),
            Text(
              '共 ${courses.length} 门课程',
              style: Theme.of(
                sheetContext,
              ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            for (var index = 0; index < courses.length; index++) ...[
              if (index > 0) const Divider(height: 24),
              ..._buildGroupedCourseDetails(
                sheetContext,
                courses[index],

                isReadOnly: isReadOnly,
                sources: mergeSources[courses[index]] ?? [courses[index]],
              ),
            ],
            if (companions.isNotEmpty) ...[
              const Divider(height: 24),
              Text('非本周课程', style: Theme.of(sheetContext).textTheme.titleSmall),
              const SizedBox(height: 8),
              for (final companion in _uniqueScheduleSourceEntries(companions))
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        companion.displayName,
                        style: Theme.of(sheetContext).textTheme.titleSmall,
                      ),
                      const SizedBox(height: 4),
                      _DetailLine(label: '教师', value: companion.teacher),
                      _DetailLine(label: '地点', value: companion.location),
                      _DetailLine(
                        label: '时间',
                        value: _entryTimeLabel(companion),
                      ),
                      _DetailLine(label: '周次', value: companion.weeksText),
                      if (companion.courseCode.isNotEmpty)
                        _DetailLine(label: '课程代码', value: companion.courseCode),
                    ],
                  ),
                ),
            ],
          ],
        ),
      ),
    );
    {
      await showAppBottomSheet<void>(context: context, builder: buildContent);
    }
  }

  List<Widget> _buildGroupedCourseDetails(
    BuildContext sheetContext,
    AcademicPersonalScheduleEntry entry, {

    required bool isReadOnly,
    required List<AcademicPersonalScheduleEntry> sources,
    bool closeOverlay = true,
  }) {
    final detailSources = _uniqueScheduleSourceEntries(
      _detailSourcesForSelectedWeek(entry, sources),
    );
    final detailTeachers = _distinctScheduleValues(
      detailSources.map((source) => source.teacher),
    );
    final detailLocations = _distinctScheduleValues(
      detailSources.map((source) => cleanScheduleLocation(source.location)),
    );
    final isSpecificWeek = _selectedWeek != null && !_selectedHoliday;
    final mapLocation =
        isReadOnly
            ? detailLocations.firstOrNull ??
                cleanScheduleLocation(entry.location)
            : isSpecificWeek
            ? detailLocations.join(' / ')
            : cleanScheduleLocation(entry.location);
    final detailWeeks = _detailWeeksText(
      entry,
      detailSources,
      isSpecificWeek: isSpecificWeek,
    );
    final detailPracticeWeeks = _detailPracticeWeeks(
      entry,
      detailSources,
      isSpecificWeek: isSpecificWeek,
    );
    final courseName = entry.displayName;
    return [
      Text(courseName, style: Theme.of(sheetContext).textTheme.titleMedium),
      const SizedBox(height: 6),
      _DetailLine(
        label: '教师',
        value: isReadOnly ? detailTeachers.join('、') : entry.teacher,
      ),
      _DetailLine(
        label: '地点',
        value:
            isReadOnly
                ? detailLocations.join('、')
                : isSpecificWeek
                ? detailLocations.join(' / ')
                : entry.location,
      ),
      _DetailLine(label: '时间', value: _entryTimeLabel(entry)),
      _DetailLine(label: '周次', value: detailWeeks),
      if (detailPracticeWeeks.isNotEmpty)
        _DetailLine(label: '实践周', value: detailPracticeWeeks.join('、')),
      if (entry.courseCode.isNotEmpty)
        _DetailLine(label: '课程代码', value: entry.courseCode),
      if (mapLocation.isNotEmpty || !isReadOnly)
        Align(
          alignment: Alignment.centerRight,
          child: Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            runSpacing: 8,
            children: [
              if (!isReadOnly)
                OutlinedButton.icon(
                  onPressed: () => unawaited(_openCourseRecord(
                    entry,
                    overlayContext: closeOverlay ? sheetContext : null,
                  )),
                  icon: const Icon(Icons.edit_note_outlined),
                  label: const Text('课程记录'),
                ),
              if (!isReadOnly)
                OutlinedButton.icon(
                  onPressed: () {
                    if (closeOverlay) Navigator.of(sheetContext).pop();
                    unawaited(_openCourseEditor(detailSources.first));
                  },
                  icon: const Icon(Icons.edit_outlined),
                  label: const Text('编辑课程'),
                ),
              if (mapLocation.isNotEmpty)
                FilledButton.icon(
                  onPressed: () {
                    Navigator.of(sheetContext).pop();
                    unawaited(
                      campusMapCapability.openRequest(
                        context,
                        UnifiedPlaceRequest(rawText: mapLocation.trim()),
                      ),
                    );
                  },
                  icon: const Icon(Icons.map_outlined),
                  label: const Text('在地图中查看'),
                ),
            ],
          ),
        ),
      if (isReadOnly && detailSources.length > 1) ...[
        const SizedBox(height: 8),
        Text('授课安排', style: Theme.of(sheetContext).textTheme.titleSmall),
        const SizedBox(height: 8),
        for (final source in detailSources)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _DetailLine(label: '教师', value: source.teacher),
                _DetailLine(label: '周次', value: source.weeksText),
                _DetailLine(label: '地点', value: source.location),
              ],
            ),
          ),
      ],
    ];
  }

  Future<void> _showEntryDetails(
    AcademicPersonalScheduleEntry entry, {
    required bool isNonCurrent,
    required List<AcademicPersonalScheduleEntry> companions,
    required List<AcademicPersonalScheduleEntry> sources,
  }) async {
    final isReadOnly = _isReadOnlySource;
    final detailSources = _uniqueScheduleSourceEntries(
      _detailSourcesForSelectedWeek(entry, sources),
    );
    final isSpecificWeek = _selectedWeek != null && !_selectedHoliday;
    final detailTeachers = _distinctScheduleValues(
      detailSources.map((source) => source.teacher),
    );
    final detailLocations = _distinctScheduleValues(
      detailSources.map((source) => cleanScheduleLocation(source.location)),
    );
    final mapLocation =
        isReadOnly
            ? detailLocations.firstOrNull ??
                cleanScheduleLocation(entry.location)
            : isSpecificWeek
            ? detailLocations.join(' / ')
            : cleanScheduleLocation(entry.location);
    final detailWeeks = _detailWeeksText(
      entry,
      detailSources,
      isSpecificWeek: isSpecificWeek,
    );
    final detailPracticeWeeks = _detailPracticeWeeks(
      entry,
      detailSources,
      isSpecificWeek: isSpecificWeek,
    );

    Widget buildContent(BuildContext sheetContext) => SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (isNonCurrent)
              Text(
                '非本周课程',
                style: Theme.of(sheetContext).textTheme.labelMedium,
              ),
            Text(
              entry.displayName,
              style: Theme.of(
                sheetContext,
              ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 12),
            _DetailLine(
              label: '教师',
              value: isReadOnly ? detailTeachers.join('、') : entry.teacher,
            ),
            _DetailLine(
              label: '地点',
              value:
                  isReadOnly
                      ? detailLocations.join('、')
                      : isSpecificWeek
                      ? detailLocations.join(' / ')
                      : entry.location,
            ),
            _DetailLine(label: '时间', value: _entryTimeLabel(entry)),
            _DetailLine(label: '周次', value: detailWeeks),
            if (detailPracticeWeeks.isNotEmpty)
              _DetailLine(label: '实践周', value: detailPracticeWeeks.join('、')),
            if (entry.courseCode.isNotEmpty)
              _DetailLine(label: '课程代码', value: entry.courseCode),
            if (mapLocation.isNotEmpty || !isReadOnly)
              Align(
                alignment: Alignment.centerRight,
                child: Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    if (!isReadOnly)
                      OutlinedButton.icon(
                        onPressed: () => unawaited(_openCourseRecord(
                          entry,
                          overlayContext: sheetContext,
                        )),
                        icon: const Icon(Icons.edit_note_outlined),
                        label: const Text('课程记录'),
                      ),
                    if (!isReadOnly)
                      OutlinedButton.icon(
                        onPressed: () {
                          Navigator.of(sheetContext).pop();
                          unawaited(_openCourseEditor(detailSources.first));
                        },
                        icon: const Icon(Icons.edit_outlined),
                        label: const Text('编辑课程'),
                      ),
                    if (mapLocation.isNotEmpty)
                      FilledButton.icon(
                        onPressed: () {
                          Navigator.of(sheetContext).pop();
                          unawaited(
                            campusMapCapability.openRequest(
                              context,
                              UnifiedPlaceRequest(rawText: mapLocation.trim()),
                            ),
                          );
                        },
                        icon: const Icon(Icons.map_outlined),
                        label: const Text('在地图中查看'),
                      ),
                  ],
                ),
              ),
            if (detailSources.length > 1) ...[
              const Divider(height: 24),
              Text(
                isReadOnly ? '授课安排' : '课程分段',
                style: Theme.of(sheetContext).textTheme.titleSmall,
              ),
              const SizedBox(height: 8),
              for (final source in detailSources)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (isReadOnly)
                        _DetailLine(label: '教师', value: source.teacher),
                      _DetailLine(label: '周次', value: source.weeksText),
                      _DetailLine(label: '地点', value: source.location),
                    ],
                  ),
                ),
            ],
            if (companions.isNotEmpty) ...[
              const Divider(height: 24),
              Text('非本周课程', style: Theme.of(sheetContext).textTheme.titleSmall),
              const SizedBox(height: 8),
              for (final companion in companions)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        companion.displayName,
                        style: Theme.of(sheetContext).textTheme.titleSmall,
                      ),
                      const SizedBox(height: 4),
                      _DetailLine(label: '教师', value: companion.teacher),
                      _DetailLine(label: '地点', value: companion.location),
                      _DetailLine(
                        label: '时间',
                        value: _entryTimeLabel(companion),
                      ),
                      _DetailLine(label: '周次', value: companion.weeksText),
                    ],
                  ),
                ),
            ],
          ],
        ),
      ),
    );
    {
      await showAppBottomSheet<void>(context: context, builder: buildContent);
    }
  }

  String _entryTimeLabel(AcademicPersonalScheduleEntry entry) {
    // A friend's timetable carries its own bell schedule, so the detail line
    // must resolve clock times from the same source the grid renders.
    final time = _effectiveTeachingSchedule.range(
      entry.startPeriod,
      entry.endPeriod,
    );
    return [
      '星期${_weekdayLabel(entry.weekday)}',
      '第${entry.startPeriod}-${entry.endPeriod}节',
      if (time != null) time.rangeText,
    ].join(' · ');
  }
}

class _ScheduleTopBarLabelData {
  final String primary;
  final String? secondary;
  final String semanticLabel;

  const _ScheduleTopBarLabelData({
    required this.primary,
    this.secondary,
    String? semanticLabel,
  }) : semanticLabel = semanticLabel ?? primary;

  String get inline {
    final secondary = this.secondary;
    return secondary == null ? primary : '$primary $secondary';
  }
}

_ScheduleTopBarLabelData _compactSemesterLabel(String value) {
  final source = value.trim();
  if (source.isEmpty) {
    return const _ScheduleTopBarLabelData(
      primary: '选择',
      secondary: '学期',
      semanticLabel: '选择学期',
    );
  }

  final normalized = source
      .replaceAll('－', '-')
      .replaceAll('—', '-')
      .replaceAll('–', '-');
  final yearRange = RegExp(
    r'(?<!\d)(\d{4})\s*-\s*(\d{4})(?!\d)',
  ).firstMatch(normalized);
  final singleYear = RegExp(r'(?<!\d)(\d{4})(?!\d)').firstMatch(normalized);

  String? season;
  var usesEndYear = false;
  if (RegExp(
    r'短(?:学期)?|夏(?:季)?学期|(?:第\s*)?(?:3|三)\s*学期|学期\s*(?:3|三)',
  ).hasMatch(normalized)) {
    season = '短';
    usesEndYear = true;
  } else if (RegExp(
    r'春(?:季)?学期|(?:第\s*)?(?:2|二|两)\s*学期|学期\s*(?:2|二|两)',
  ).hasMatch(normalized)) {
    season = '春';
    usesEndYear = true;
  } else if (RegExp(
    r'秋(?:季)?学期|(?:第\s*)?(?:1|一)\s*学期|学期\s*(?:1|一)',
  ).hasMatch(normalized)) {
    season = '秋';
  }

  if (season != null) {
    final year =
        yearRange == null
            ? singleYear?.group(1)
            : yearRange.group(usesEndYear ? 2 : 1);
    return _ScheduleTopBarLabelData(
      primary: year ?? season,
      secondary: year == null ? null : season,
      semanticLabel: year == null ? season : '$year $season',
    );
  }

  final fallback =
      source
          .replaceAll(RegExp(r'\s*学年\s*'), ' ')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
  return _ScheduleTopBarLabelData(
    primary: fallback.isEmpty ? source : fallback,
  );
}

typedef _ScheduleCellTapCallback =
    void Function(
      List<AcademicPersonalScheduleEntry> entries, {
      required bool isNonCurrent,
      required List<AcademicPersonalScheduleEntry> companions,
      required Map<
        AcademicPersonalScheduleEntry,
        List<AcademicPersonalScheduleEntry>
      >
      mergeSources,
    });

/// Week picker that opens at the week the timetable is already showing instead
/// of always starting from the first week.
class _WeekPickerSheet extends StatefulWidget {
  const _WeekPickerSheet({
    required this.pageCount,
    required this.selectedPage,
    required this.currentPage,
    required this.holidayPageIndex,
    required this.isHoliday,
  });

  final int pageCount;
  final int selectedPage;
  final int? currentPage;
  final int holidayPageIndex;
  final bool isHoliday;

  @override
  State<_WeekPickerSheet> createState() => _WeekPickerSheetState();
}

class _WeekPickerSheetState extends State<_WeekPickerSheet> {
  final GlobalKey _selectedKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _revealSelectedPage());
  }

  /// Centers the selected page once the sheet has been laid out; scrolling is
  /// clamped at both ends, so the first weeks stay at the top.
  void _revealSelectedPage() {
    final context = _selectedKey.currentContext;
    if (!mounted || context == null) return;
    Scrollable.ensureVisible(context, alignment: .5);
  }

  @override
  Widget build(BuildContext context) {
    final canReturn =
        widget.currentPage != null && widget.selectedPage != widget.currentPage;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        AppSheetHeader(
          title: '选择周次',
          actions: [
            if (canReturn)
              TextButton.icon(
                onPressed: () => Navigator.of(context).pop(widget.currentPage),
                icon: const Icon(Icons.today_outlined, size: 18),
                label: Text(widget.isHoliday ? '回到假期' : '回到本周'),
              ),
          ],
        ),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.only(bottom: 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var index = 0; index < widget.pageCount; index++)
                  _buildWeekTile(context, index),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildWeekTile(BuildContext context, int index) {
    final isAllItem = index == 0;
    final isHolidayItem = widget.isHoliday && index == widget.holidayPageIndex;
    final title =
        isAllItem
            ? '全部'
            : isHolidayItem
            ? '假期'
            : '第$index周';
    return ListTile(
      key: index == widget.selectedPage ? _selectedKey : null,
      title: Text(title),
      subtitle:
          index == widget.currentPage
              ? Text(isHolidayItem ? '当前' : '本周')
              : null,
      trailing: index == widget.selectedPage ? const Icon(Icons.check) : null,
      onTap: () => Navigator.of(context).pop(index),
    );
  }
}

/// One vertically scrollable period grid, below the shared header layers.
/// Horizontal paging is owned by the enclosing PageView.
class _ScheduleWeekPage extends StatelessWidget {
  static const _leftWidth = _scheduleLeftWidth;
  final double periodHeight;

  final AcademicScheduleWeekSplit split;
  final bool showNonCurrent;
  final int maxPeriod;
  final int? selectedWeek;
  final TeachingSchedule teachingSchedule;
  final double columnWidth;
  final List<int> visibleWeekdays;
  final bool isReadOnly;
  final GlobalKey? firstCourseKey;
  final Map<AcademicPersonalScheduleEntry, List<AcademicPersonalScheduleEntry>>
  mergeSources;
  final Map<String, int> courseColorIndices;
  final Map<String, String> personalConflictSelections;
  final _ScheduleCellTapCallback onCellTap;
  final String emptyText;

  const _ScheduleWeekPage({
    required this.split,
    required this.showNonCurrent,
    required this.maxPeriod,
    required this.selectedWeek,
    required this.teachingSchedule,
    required this.columnWidth,
    required this.periodHeight,
    required this.visibleWeekdays,
    required this.isReadOnly,
    required this.firstCourseKey,
    required this.mergeSources,
    required this.courseColorIndices,
    required this.personalConflictSelections,
    required this.onCellTap,
    this.emptyText = '本周没有课程',
  });

  @override
  Widget build(BuildContext context) {
    final visible = <AcademicPersonalScheduleEntry>[
      ...split.current,
      if (showNonCurrent) ...split.faded,
    ];
    final groups = [
      for (final group in groupScheduleEntriesByOverlap(visible))
        if (visibleWeekdays.contains(group.weekday)) group,
    ];
    final fadedEntries =
        showNonCurrent
            ? split.faded.toSet()
            : const <AcademicPersonalScheduleEntry>{};
    final height = periodHeight * maxPeriod;
    final style = AcademicScheduleAppearanceScope.of(context).style;
    final colors = Theme.of(context).colorScheme;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Positioned.fill(
          top: 44,
          child: SingleChildScrollView(
            clipBehavior: Clip.none,
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.only(bottom: 24),
            child: SizedBox(
              height: height,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  if (style.showGrid)
                    Positioned.fill(
                      child: IgnorePointer(
                        child: CustomPaint(
                          painter: _ScheduleGridPainter(
                            left: _leftWidth,
                            columnWidth: columnWidth,
                            periodHeight: periodHeight,
                            days: visibleWeekdays.length,
                            periods: maxPeriod,
                            color: colors.onSurfaceVariant.withValues(
                              alpha: .18,
                            ),
                          ),
                        ),
                      ),
                    ),
                  for (var period = 0; period < maxPeriod; period++)
                    Positioned(
                      left: 0,
                      top: period * periodHeight,
                      width: _leftWidth,
                      height: periodHeight,
                      child: _PeriodLabel(
                        period: period + 1,
                        teachingSchedule: teachingSchedule,
                      ),
                    ),
                  for (
                    var groupIndex = 0;
                    groupIndex < groups.length;
                    groupIndex++
                  )
                    _buildCoursePositioned(
                      groups[groupIndex],
                      groupIndex,
                      visibleWeekdays,
                      columnWidth,
                      selectedWeek,
                      fadedEntries,
                    ),
                  if (groups.isEmpty)
                    Positioned.fill(
                      child: Center(
                        child: Text(
                          emptyText,
                          style: TextStyle(
                            color: colors.onSurfaceVariant,
                            fontSize: 14,
                          ),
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

  Widget _buildCoursePositioned(
    AcademicScheduleCellGroup group,
    int groupIndex,
    List<int> visibleWeekdays,
    double columnWidth,
    int? selectedWeek,
    Set<AcademicPersonalScheduleEntry> fadedEntries,
  ) {
    final courseBlock = _CourseBlock(
      group: group,
      blockHeight: math.max(
        12.0,
        (group.endPeriod - group.startPeriod + 1) * periodHeight - 4,
      ),
      mergeSources: mergeSources,
      selectedWeek: selectedWeek,
      isReadOnly: isReadOnly,
      courseColorIndices: courseColorIndices,
      personalConflictSelections: personalConflictSelections,
      faded: group.entries.every(fadedEntries.contains),
      onTap: () => _onBlockTap(group, fadedEntries),
    );
    final child =
        firstCourseKey != null && groupIndex == 0
            ? KeyedSubtree(key: firstCourseKey, child: courseBlock)
            : courseBlock;
    return Positioned(
      left:
          _leftWidth + visibleWeekdays.indexOf(group.weekday) * columnWidth + 2,
      top: (group.startPeriod - 1) * periodHeight + 2,
      width: math.max(12.0, columnWidth - 4),
      height: math.max(
        12.0,
        (group.endPeriod - group.startPeriod + 1) * periodHeight - 4,
      ),
      child: child,
    );
  }

  void _onBlockTap(
    AcademicScheduleCellGroup group,
    Set<AcademicPersonalScheduleEntry> fadedEntries,
  ) {
    final isFaded = group.entries.every(fadedEntries.contains);
    onCellTap(
      group.entries,
      isNonCurrent: isFaded,
      companions:
          isFaded
              ? const <AcademicPersonalScheduleEntry>[]
              : [
                for (final other in split.hidden)
                  if (group.overlaps(other)) other,
              ],
      mergeSources: mergeSources,
    );
  }
}

/// Week labels paint above the shared backdrop and follow the pager offset.
class _ScheduleWeekHeader extends StatelessWidget {
  const _ScheduleWeekHeader({
    required this.visibleWeekdays,
    required this.columnWidth,
    required this.weekStartDate,
    required this.highlightToday,
    required this.todayWeekday,
  });

  static const _leftWidth = _scheduleLeftWidth;
  static const _weekdays = ['一', '二', '三', '四', '五', '六', '日'];
  final List<int> visibleWeekdays;
  final double columnWidth;
  final DateTime? weekStartDate;
  final bool highlightToday;
  final int todayWeekday;

  @override
  Widget build(BuildContext context) {
    final style = AcademicScheduleAppearanceScope.of(context).style;
    final colors = Theme.of(context).colorScheme;
    final isDarkTheme = Theme.of(context).brightness == Brightness.dark;
    final highlightColor = colors.primary.withValues(
      alpha: isDarkTheme ? 0.18 : 0.07,
    );
    final weekStartDate = this.weekStartDate;

    return SizedBox(
      key: const ValueKey('academic-schedule-week-header'),
      height: 44,
      child: Row(
        children: [
          SizedBox(
            width: _leftWidth,
            child: Center(
              child:
                  weekStartDate != null
                      ? Text(
                        '${weekStartDate.month}月',
                        style: TextStyle(
                          fontSize: math.max(8, style.headerFontSize - 2),
                          height: 1.2,
                          color: colors.onSurfaceVariant,
                        ),
                      )
                      : null,
            ),
          ),
          for (final day in visibleWeekdays)
            SizedBox(
              width: columnWidth,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color:
                      highlightToday && day == todayWeekday
                          ? highlightColor
                          : null,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(
                        '周${_weekdays[day - 1]}',
                        style: TextStyle(
                          fontSize: style.headerFontSize,
                          height: 1.2,
                        ),
                      ),
                      if (weekStartDate != null)
                        Text(
                          () {
                            final date = weekStartDate.add(
                              Duration(days: day - 1),
                            );
                            return '${date.day}';
                          }(),
                          style: TextStyle(
                            fontSize: math.max(8, style.headerFontSize - 2),
                            height: 1.2,
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Native graduated backdrop blur behind the separate refractive controls.
class _ScheduleTopGlass extends StatelessWidget {
  const _ScheduleTopGlass();
  @override
  Widget build(BuildContext context) {
    final tint = AppGlassMaterial.backgroundTintFor(
      Theme.of(context).colorScheme,
    );
    return Stack(
      fit: StackFit.expand,
      children: [
        const ProgressiveBlur(maxSigma: AppGlassMaterial.backgroundBlur),
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [tint, tint, tint.withValues(alpha: 0)],
              stops: const [0, .55, 1],
            ),
          ),
        ),
      ],
    );
  }
}

class _PeriodLabel extends StatelessWidget {
  final int period;
  final TeachingSchedule teachingSchedule;

  const _PeriodLabel({required this.period, required this.teachingSchedule});

  @override
  Widget build(BuildContext context) {
    final style = AcademicScheduleAppearanceScope.of(context).style;
    final time = teachingSchedule.period(period);
    final secondary = Theme.of(context).colorScheme.onSurfaceVariant;
    return FittedBox(
      fit: BoxFit.scaleDown,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            '$period',
            style: TextStyle(fontSize: style.headerFontSize + 1, height: 1.2),
          ),
          if (time != null && style.showPeriodTime) ...[
            Text(
              time.startText,
              style: TextStyle(
                fontSize: math.max(8, style.headerFontSize - 2),
                height: 1.2,
                color: secondary,
              ),
            ),
            Text(
              time.endText,
              style: TextStyle(
                fontSize: math.max(8, style.headerFontSize - 2),
                height: 1.2,
                color: secondary,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _CourseBlock extends StatelessWidget {
  final AcademicScheduleCellGroup group;
  final double blockHeight;
  final Map<AcademicPersonalScheduleEntry, List<AcademicPersonalScheduleEntry>>
  mergeSources;
  final int? selectedWeek;
  final bool isReadOnly;
  final Map<String, int> courseColorIndices;
  final Map<String, String> personalConflictSelections;
  final bool faded;
  final VoidCallback onTap;

  const _CourseBlock({
    required this.group,
    required this.blockHeight,
    required this.mergeSources,
    required this.selectedWeek,
    required this.isReadOnly,
    required this.courseColorIndices,
    required this.personalConflictSelections,
    required this.faded,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final firstEntry = group.entries.first;
    final conflictKey =
        !isReadOnly && group.entries.length > 1
            ? _scheduleConflictGroupKey(group.entries)
            : null;
    final selectedKey =
        conflictKey == null ? null : personalConflictSelections[conflictKey];
    final entry = group.entries.firstWhere(
      (candidate) =>
          selectedKey != null &&
          _scheduleEntrySelectionKey(candidate) == selectedKey,
      orElse: () => firstEntry,
    );
    final colorIndex =
        courseColorIndices[_scheduleCourseColorKey(entry)] ??
        stableCourseColorIndex(
          _scheduleCourseColorKey(entry),
          colorCount: academicScheduleCellPalettes.length,
        );
    final style = AcademicScheduleAppearanceScope.of(context).style;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cellColors = academicScheduleCellColors(
      colorIndex,
      dark: isDark,
      nonCurrent: faded,
      appearance: AcademicScheduleAppearanceScope.of(context),
    );
    final cardBackground = cellColors.background;
    final textColor = cellColors.foreground;
    final isMultiple = group.entries.length > 1;
    final allSources =
        mergeSources[entry] ?? <AcademicPersonalScheduleEntry>[entry];
    final sourceEntries =
        selectedWeek == null
            ? allSources
            : allSources
                .where((source) => source.isVisibleInWeek(selectedWeek!))
                .toList(growable: false);
    final location = cleanScheduleLocation(
      sourceEntries.firstOrNull?.location ?? entry.location,
    );
    final courseName = entry.displayName;
    final teachers = _distinctScheduleValues(
      sourceEntries.map((source) => source.teacher),
    );
    final locations = _distinctScheduleValues(
      sourceEntries.map((source) => cleanScheduleLocation(source.location)),
    );
    final displayLocation =
        isReadOnly
            ? locations.length > 1
                ? '${locations.length}个地点'
                : locations.firstOrNull ?? ''
            : location;
    final displayTeacher =
        isReadOnly
            ? teachers.length > 1
                ? '${teachers.length}位教师'
                : teachers.firstOrNull ?? ''
            : entry.teacher;
    final title = courseName;
    final locationText = displayLocation;
    final statusText =
        isMultiple
            ? '${group.entries.length}门冲突'
            : faded
            ? '非本周'
            : '';
    final lineBudget = _CourseBlockLineBudget.calculate(
      blockHeight: blockHeight,
      periodSpan: group.endPeriod - group.startPeriod + 1,
      textScaler: TextScaler.linear(
        MediaQuery.textScalerOf(context).scale(style.courseFontSize) / 12,
      ),
      hasStatus: statusText.isNotEmpty,
      hasLocation: locationText.isNotEmpty,
      hasTeacher: displayTeacher.isNotEmpty,
    );
    final isCompactRoomCode = RegExp(
      r'^[A-Za-z]{2}\d{4}$',
    ).hasMatch(locationText);
    final locationLineCount = isCompactRoomCode ? 1 : lineBudget.locationLines;
    return Stack(
      children: [
        Positioned.fill(
          child: Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(style.cornerRadius),
            clipBehavior: Clip.antiAlias,
            child: Ink(
              decoration: BoxDecoration(
                color: cardBackground,
                borderRadius: BorderRadius.circular(style.cornerRadius),
              ),
              child: InkWell(
                onTap: onTap,
                child: ClipRect(
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(1, 2, 1, 3),
                        child: LayoutBuilder(
                          builder: (context, constraints) {
                            final locationLineHeight =
                                MediaQuery.textScalerOf(
                                  context,
                                ).scale(style.courseFontSize * .75) *
                                1.1;
                            final roomText = Text(
                              locationText,
                              maxLines:
                                  locationLineCount > 0 ? locationLineCount : 1,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: textColor,
                                fontSize: style.courseFontSize * .75,
                                height: 1.1,
                                fontWeight: FontWeight.w500,
                              ),
                            );
                            final locationHeight =
                                locationLineCount == 0
                                    ? 0.0
                                    : math
                                        .min(
                                          constraints.maxHeight,
                                          locationLineHeight *
                                              locationLineCount,
                                        )
                                        .toDouble();
                            final locationGap =
                                locationLineCount == 0
                                    ? 0.0
                                    : math
                                        .min(
                                          2.0,
                                          math.max(
                                            0.0,
                                            constraints.maxHeight -
                                                locationHeight,
                                          ),
                                        )
                                        .toDouble();
                            final statusHeight =
                                statusText.isEmpty
                                    ? 0.0
                                    : math
                                        .min(
                                          constraints.maxHeight,
                                          MediaQuery.textScalerOf(
                                                context,
                                              ).scale(
                                                style.courseFontSize * .75,
                                              ) *
                                              1.1,
                                        )
                                        .toDouble();
                            final statusGap =
                                statusText.isEmpty
                                    ? 0.0
                                    : math
                                        .min(
                                          2.0,
                                          math.max(
                                            0.0,
                                            constraints.maxHeight -
                                                statusHeight,
                                          ),
                                        )
                                        .toDouble();
                            final middleAvailableHeight = math.max(
                              0.0,
                              constraints.maxHeight -
                                  statusHeight -
                                  statusGap -
                                  locationHeight -
                                  locationGap,
                            );
                            final middleContentHeight =
                                math
                                    .min(
                                      middleAvailableHeight,
                                      constraints.maxHeight * 0.62,
                                    )
                                    .toDouble();
                            final middleContentTop =
                                statusHeight +
                                statusGap +
                                (middleAvailableHeight - middleContentHeight) /
                                    2;
                            return Stack(
                              fit: StackFit.expand,
                              children: [
                                if (statusText.isNotEmpty)
                                  Positioned(
                                    left: 0,
                                    right: 0,
                                    top: 0,
                                    height: statusHeight,
                                    child: Center(
                                      child: FittedBox(
                                        fit: BoxFit.scaleDown,
                                        child: Text(
                                          statusText,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          textAlign: TextAlign.center,
                                          style: TextStyle(
                                            color: textColor,
                                            fontSize:
                                                style.courseFontSize * .75,
                                            height: 1.1,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                Positioned(
                                  left: 0,
                                  right: 0,
                                  top: middleContentTop,
                                  height: middleContentHeight,
                                  child: Center(
                                    child: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: SizedBox(
                                        width: constraints.maxWidth,
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          crossAxisAlignment:
                                              CrossAxisAlignment.center,
                                          children: [
                                            Text(
                                              title,
                                              maxLines: lineBudget.titleLines,
                                              overflow: TextOverflow.ellipsis,
                                              textAlign: TextAlign.center,
                                              style: TextStyle(
                                                color: textColor,
                                                fontSize: style.courseFontSize,
                                                height: 1.15,
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                            if (lineBudget.teacherLines >
                                                0) ...[
                                              const SizedBox(height: 2),
                                              Text(
                                                displayTeacher,
                                                maxLines:
                                                    lineBudget.teacherLines,
                                                overflow: TextOverflow.ellipsis,
                                                textAlign: TextAlign.center,
                                                style: TextStyle(
                                                  color: textColor,
                                                  fontSize:
                                                      style.courseFontSize *
                                                      (10 / 12),
                                                  height: 1.1,
                                                ),
                                              ),
                                            ],
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                if (locationLineCount > 0)
                                  Positioned(
                                    left: 0,
                                    right: 0,
                                    bottom: 0,
                                    height: locationHeight,
                                    child: Align(
                                      alignment: Alignment.bottomCenter,
                                      child: FittedBox(
                                        fit: BoxFit.scaleDown,
                                        alignment: Alignment.bottomCenter,
                                        child:
                                            isCompactRoomCode
                                                ? roomText
                                                : SizedBox(
                                                  width: constraints.maxWidth,
                                                  child: roomText,
                                                ),
                                      ),
                                    ),
                                  ),
                              ],
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        Positioned.fill(
          child: IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                border: Border.all(color: cellColors.border),
                borderRadius: BorderRadius.circular(style.cornerRadius),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _CourseBlockLineBudget {
  final int titleLines;
  final int locationLines;
  final int teacherLines;

  const _CourseBlockLineBudget({
    required this.titleLines,
    required this.locationLines,
    required this.teacherLines,
  });

  static _CourseBlockLineBudget calculate({
    required double blockHeight,
    required int periodSpan,
    required TextScaler textScaler,
    required bool hasStatus,
    required bool hasLocation,
    required bool hasTeacher,
  }) {
    final span = math.max(1, periodSpan).toInt();
    var titleLines = 2;
    var locationLines =
        hasLocation && span >= 2
            ? 2
            : hasLocation
            ? 1
            : 0;
    var teacherLines =
        hasTeacher && span >= 2
            ? 2
            : hasTeacher
            ? 1
            : 0;
    final availableHeight = math.max(0.0, blockHeight - 7);

    while (_estimatedHeight(
              textScaler: textScaler,
              hasStatus: hasStatus,
              titleLines: titleLines,
              locationLines: locationLines,
              teacherLines: teacherLines,
            ) >
            availableHeight &&
        titleLines > 1) {
      titleLines--;
    }
    while (_estimatedHeight(
              textScaler: textScaler,
              hasStatus: hasStatus,
              titleLines: titleLines,
              locationLines: locationLines,
              teacherLines: teacherLines,
            ) >
            availableHeight &&
        teacherLines > 0) {
      teacherLines--;
    }
    while (_estimatedHeight(
              textScaler: textScaler,
              hasStatus: hasStatus,
              titleLines: titleLines,
              locationLines: locationLines,
              teacherLines: teacherLines,
            ) >
            availableHeight &&
        locationLines > 1) {
      locationLines--;
    }

    return _CourseBlockLineBudget(
      titleLines: titleLines,
      locationLines: locationLines,
      teacherLines: teacherLines,
    );
  }

  static double _estimatedHeight({
    required TextScaler textScaler,
    required bool hasStatus,
    required int titleLines,
    required int locationLines,
    required int teacherLines,
  }) {
    final lineHeights = <double>[
      if (hasStatus) textScaler.scale(9) * 1.1,
      textScaler.scale(12) * 1.15 * titleLines,
      if (locationLines > 0) textScaler.scale(11) * 1.1 * locationLines,
      if (teacherLines > 0) textScaler.scale(10) * 1.1 * teacherLines,
    ];
    if (lineHeights.isEmpty) return 0;
    return lineHeights.fold<double>(0, (sum, value) => sum + value) +
        (lineHeights.length - 1) * 2;
  }
}

String _scheduleCourseColorKey(AcademicPersonalScheduleEntry entry) {
  final code = entry.courseCode.trim();
  if (code.isNotEmpty) return code;
  final name = entry.courseName.trim();
  if (name.isNotEmpty) return name;
  return entry.courseSequence.trim();
}

String _scheduleEntrySelectionKey(AcademicPersonalScheduleEntry entry) =>
    academicScheduleEntryKey(entry);

String _scheduleConflictGroupKey(
  Iterable<AcademicPersonalScheduleEntry> entries,
) {
  final values = entries.toList(growable: false);
  if (values.isEmpty) return '';
  final courseKeys = values.map(_scheduleEntrySelectionKey).toList()..sort();
  final startPeriod = values.map((entry) => entry.startPeriod).reduce(math.min);
  final endPeriod = values.map((entry) => entry.endPeriod).reduce(math.max);
  return '${values.first.weekday}|$startPeriod|$endPeriod|${courseKeys.join('|')}';
}

Map<String, int> _buildCourseColorIndices(
  Iterable<AcademicPersonalScheduleEntry> entries,
) {
  final courseKeys = <String>{};
  for (final entry in entries) {
    final key = _scheduleCourseColorKey(entry);
    if (key.isNotEmpty) courseKeys.add(key);
  }
  final sortedKeys = courseKeys.toList()..sort();
  final usedIndices = <int>{};
  final colorIndices = <String, int>{};
  for (final key in sortedKeys) {
    final preferredIndex = stableCourseColorIndex(
      key,
      colorCount: academicScheduleCellPalettes.length,
    );
    var colorIndex = preferredIndex;
    if (usedIndices.length < academicScheduleCellPalettes.length) {
      for (
        var offset = 0;
        offset < academicScheduleCellPalettes.length;
        offset++
      ) {
        final candidate =
            (preferredIndex + offset) % academicScheduleCellPalettes.length;
        if (!usedIndices.contains(candidate)) {
          colorIndex = candidate;
          break;
        }
      }
      usedIndices.add(colorIndex);
    }
    colorIndices[key] = colorIndex;
  }
  return colorIndices;
}

class _DetailLine extends StatelessWidget {
  final String label;
  final String value;

  const _DetailLine({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    if (value.trim().isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Text('$label：$value', style: null),
    );
  }
}

class _ScheduleLoadingState extends StatelessWidget {
  final String label;

  const _ScheduleLoadingState({this.label = '正在加载课表…'});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(),
          const SizedBox(height: 16),
          Text(label),
        ],
      ),
    );
  }
}

class _ScheduleLoadingOverlay extends StatelessWidget {
  final String label;

  const _ScheduleLoadingOverlay({required this.label});

  @override
  Widget build(BuildContext context) {
    final surface = Theme.of(context).colorScheme.surface;
    return ClipRect(
      child: AbsorbPointer(
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  surface.withValues(alpha: .08),
                  surface.withValues(alpha: .52),
                  surface.withValues(alpha: .52),
                ],
                stops: const [0, .16, 1],
              ),
            ),
            child: _ScheduleLoadingState(label: label),
          ),
        ),
      ),
    );
  }
}

List<String> _distinctScheduleValues(Iterable<String> values) {
  final result = <String>[];
  final seen = <String>{};
  for (final value in values) {
    final normalized = value.trim();
    if (normalized.isEmpty || !seen.add(normalized)) continue;
    result.add(normalized);
  }
  return result;
}

List<AcademicPersonalScheduleEntry> _uniqueScheduleSourceEntries(
  Iterable<AcademicPersonalScheduleEntry> entries,
) {
  final result = <AcademicPersonalScheduleEntry>[];
  final seen = <String>{};
  for (final entry in entries) {
    final key = [
      entry.courseSequence.trim(),
      entry.courseCode.trim(),
      entry.courseName.trim(),
      entry.teacher.trim(),
      cleanScheduleLocation(entry.location).trim(),
      entry.weekday,
      entry.startPeriod,
      entry.endPeriod,
      _normalizedScheduleWeekList(entry.weeks),
      _normalizedScheduleWeekList(entry.practiceWeeks),
    ].join('\u0000');
    if (seen.add(key)) result.add(entry);
  }
  return result;
}

String _normalizedScheduleWeekList(Iterable<int> weeks) {
  final normalized = weeks.toSet().toList()..sort();
  return normalized.join(',');
}

String _weekdayLabel(int weekday) {
  const labels = ['一', '二', '三', '四', '五', '六', '日'];
  return weekday >= 1 && weekday <= labels.length
      ? labels[weekday - 1]
      : '$weekday';
}

class _ScheduleGridPainter extends CustomPainter {
  const _ScheduleGridPainter({
    required this.left,
    required this.columnWidth,
    required this.periodHeight,
    required this.days,
    required this.periods,
    required this.color,
  });
  final double left, columnWidth, periodHeight;
  final int days, periods;
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    final paint =
        Paint()
          ..color = color
          ..strokeWidth = .5;
    for (var day = 0; day <= days; day++) {
      final x = left + columnWidth * day;
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    for (var period = 0; period <= periods; period++) {
      final y = period * periodHeight;
      canvas.drawLine(Offset(left, y), Offset(size.width, y), paint);
    }
  }

  @override
  bool shouldRepaint(_ScheduleGridPainter old) =>
      left != old.left ||
      columnWidth != old.columnWidth ||
      periodHeight != old.periodHeight ||
      days != old.days ||
      periods != old.periods ||
      color != old.color;
}
