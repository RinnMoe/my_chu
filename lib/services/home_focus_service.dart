import '../apps/academic_affairs/academic_affairs_models.dart';
import '../apps/academic_affairs/academic_affairs_service.dart';
import '../apps/academic_affairs/academic_affairs_utils.dart';
import '../apps/academic_calendar/academic_calendar_models.dart';
import '../apps/academic_calendar/academic_calendar_service.dart';
import '../apps/library/library_seat_apps.dart';
import '../apps/portal_notices/mobile_campus_notice_service.dart';
import '../apps/portal_notices/portal_notices_models.dart';
import '../apps/tronclass/tronclass_models.dart';
import '../apps/tronclass/tronclass_service.dart';
import '../apps/tronclass_rollcall/tronclass_rollcall_models.dart';
import '../capabilities/academic_schedule/academic_schedule_store.dart';
import '../capabilities/academic_schedule/recent_schedule_loader.dart';
import '../capabilities/account_scoped_cache.dart';
import '../capabilities/east8_time.dart';
import '../capabilities/public_holidays/public_holidays.dart';
import '../capabilities/text_utils.dart';
import 'chaoxing/chaoxing_endpoints.dart';
import 'chaoxing/chaoxing_focus_source.dart';
import 'chaoxing/chaoxing_models.dart';
import 'chaoxing/library_seat_focus_source.dart';
import 'demo_data_service.dart';
import 'logging/logger.dart';
import 'auth_service.dart';
import 'mail/mail_focus_source.dart';
import 'remote_feature_policy/feature_access_guard.dart';
import 'second_classroom/second_classroom_focus_source.dart';
import 'zhihuishu/zhihuishu_endpoints.dart';
import 'zhihuishu/zhihuishu_focus_source.dart';

typedef _CurrentTeachingWeekLoader =
    Future<CurrentTeachingWeek?> Function(String accountKey);
typedef _ScheduleLoader =
    Future<AcademicPersonalSchedule?> Function(String accountKey);
typedef _SourceAlertEvaluator =
    Future<void> Function(
      String accountKey,
      List<AcademicExam> exams,
      List<TronclassTodo> todos,
    );

/// 首页 Focus 类型。类型只用于图标、优先级和点击行为，不用于分栏展示。
enum HomeFocusKind {
  rollcall,
  todo,
  campusNotice,
  exam,
  dataChange,
  serviceAlert,
  importantReminder,
  publicHoliday,
  mail,
  chaoxing,
  librarySeat,
  zhihuishu,
  secondClassroom,
}

enum HomeFocusPriority { p0, p1, p2, p3 }

/// Focus 点击目标，由聚合层负责把内部来源收敛成首页可消费的动作。
sealed class HomeFocusDestination {
  const HomeFocusDestination();
}

class HomeFocusRollcallDestination extends HomeFocusDestination {
  const HomeFocusRollcallDestination();
}

class HomeFocusAppDestination extends HomeFocusDestination {
  final String? appId;

  const HomeFocusAppDestination({this.appId});
}

/// 学校公告的 Focus 点击目标：打开校园公告列表，不直达单条详情。
class HomeFocusNoticeDestination extends HomeFocusDestination {
  const HomeFocusNoticeDestination();
}

class HomeFocusItem {
  final String id;
  final HomeFocusKind kind;
  final String title;
  final String subtitle;
  final String? tertiaryText;
  final HomeFocusPriority priority;
  final DateTime? eventTime;
  final DateTime createdAt;
  final String source;
  final HomeFocusDestination destination;

  const HomeFocusItem({
    required this.id,
    required this.kind,
    required this.title,
    required this.subtitle,
    required this.priority,
    required this.createdAt,
    required this.source,
    required this.destination,
    this.tertiaryText,
    this.eventTime,
  });
}

class HomeFocusSnapshot {
  final List<HomeFocusItem> items;
  final DateTime fetchedAt;
  final bool hasError;
  final DateTime? nextRefreshAt;

  const HomeFocusSnapshot({
    required this.items,
    required this.fetchedAt,
    this.hasError = false,
    this.nextRefreshAt,
  }) : assert(items.length <= 3);

  bool get isEmpty => items.isEmpty;
}

/// 聚合考试、待办、课程与公告，输出首页 Focus。
///
/// 聚合层负责 eligibility、优先级、基础去重与 Top 3；首页不再感知各来源
/// 的内部模型。
class HomeFocusService {
  /// Project live attendance over the ordinary Top 3 without refetching sources.
  static HomeFocusSnapshot withRollcalls(
    HomeFocusSnapshot base,
    List<TronclassRollcall> rollcalls, {
    bool failed = false,
  }) {
    final first = rollcalls.firstOrNull;
    final item =
        first == null
            ? null
            : HomeFocusItem(
              id: 'rollcall:active',
              kind: HomeFocusKind.rollcall,
              title:
                  rollcalls.length == 1
                      ? first.typeLabel
                      : '${rollcalls.length} 项待应答点名',
              subtitle: [
                if (rollcalls.length == 1 && first.courseTitle.isNotEmpty)
                  first.courseTitle,
                if (rollcalls.length > 1) '选择课程完成应答',
                if (failed) '状态未更新',
              ].join(' · '),
              priority: HomeFocusPriority.p0,
              createdAt: base.fetchedAt,
              source: '畅课',
              destination: const HomeFocusRollcallDestination(),
            );
    return HomeFocusSnapshot(
      items: [
        if (item != null) item,
        ...base.items,
      ].take(3).toList(growable: false),
      fetchedAt: base.fetchedAt,
      hasError: base.hasError || failed,
      nextRefreshAt: base.nextRefreshAt,
    );
  }

  HomeFocusService({
    Future<List<AcademicExam>> Function()? examsLoader,
    Future<List<TronclassTodo>> Function()? todosLoader,
    Future<CurrentTeachingWeek?> Function(String accountKey)? currentWeekLoader,
    Future<AcademicPersonalSchedule?> Function(String accountKey)?
    scheduleLoader,
    Future<void> Function(
      String accountKey,
      List<AcademicExam> exams,
      List<TronclassTodo> todos,
    )?
    alertEvaluator,
    Future<List<PortalNotice>> Function()? noticesLoader,
    Future<MailFocusCandidate?> Function()? mailLoader,
    bool Function()? mailVisible,
    Future<ChaoxingFocusSnapshot?> Function()? chaoxingLoader,
    bool Function()? chaoxingVisible,
    Future<LibrarySeatFocusSnapshot?> Function(bool force)? librarySeatLoader,
    bool Function(ChaoxingLibrarySeatKind kind)? librarySeatVisible,
    Future<ZhihuishuFocusSnapshot?> Function()? zhihuishuLoader,
    bool Function()? zhihuishuVisible,
    Future<SecondClassroomFocusSnapshot?> Function(bool force)?
    secondClassroomLoader,
    bool Function()? secondClassroomVisible,
    PublicHolidayProvider? publicHolidayProvider,
    DateTime Function()? clock,
  }) : _examsLoader =
           examsLoader == null
               ? ((force) =>
                   AcademicAffairsService().fetchAllExams(null, false, force))
               : ((_) => examsLoader()),
       _todosLoader =
           todosLoader ??
           (() => TronclassService().fetchTodos(evaluateAlerts: false)),
       _currentWeekLoader = currentWeekLoader ?? _defaultCurrentWeekLoader,
       _scheduleLoader = scheduleLoader ?? _defaultScheduleLoader,
       _alertEvaluator = alertEvaluator ?? _evaluateSourceAlerts,
       _noticesLoader =
           noticesLoader ?? (() => MobileCampusNoticeService().fetchNotices()),
       _mailLoader = mailLoader ?? MailFocusSource.instance.load,
       _mailVisible =
           mailVisible ??
           (() => FeatureEntryVisibility.isVisibleById('feature.mail')),
       _chaoxingLoader = chaoxingLoader ?? ChaoxingFocusSource.instance.load,
       _chaoxingVisible =
           chaoxingVisible ??
           (() => FeatureEntryVisibility.isVisibleById(
             ChaoxingEndpoints.featureId,
           )),
       _librarySeatLoader =
           librarySeatLoader ??
           ((force) => LibrarySeatFocusSource.instance.load(force: force)),
       _librarySeatVisible =
           librarySeatVisible ??
           ((kind) =>
               FeatureEntryVisibility.isVisibleById(librarySeatAppId) &&
               FeatureEntryVisibility.isVisibleById(kind.featureId)),
       _zhihuishuLoader = zhihuishuLoader ?? ZhihuishuFocusSource.instance.load,
       _zhihuishuVisible =
           zhihuishuVisible ??
           (() => FeatureEntryVisibility.isVisibleById(
             ZhihuishuEndpoints.featureId,
           )),
       _secondClassroomLoader =
           secondClassroomLoader ??
           ((force) => SecondClassroomFocusSource.instance.load(force: force)),
       _secondClassroomVisible =
           secondClassroomVisible ??
           (() => FeatureEntryVisibility.isVisibleById(
             SecondClassroomFocusSource.featureId,
           )),
       _publicHolidayProvider = publicHolidayProvider,
       _clock = clock ?? east8Now;

  static final AccountScopedCache<_FocusSourceSnapshot> _sourceCache =
      AccountScopedCache<_FocusSourceSnapshot>(
        ttl: const Duration(seconds: 60),
        allowStale: false,
      );

  final Future<List<AcademicExam>> Function(bool force) _examsLoader;
  final Future<List<TronclassTodo>> Function() _todosLoader;
  final _CurrentTeachingWeekLoader _currentWeekLoader;
  final _ScheduleLoader _scheduleLoader;
  final _SourceAlertEvaluator _alertEvaluator;
  final Future<List<PortalNotice>> Function() _noticesLoader;
  final Future<MailFocusCandidate?> Function() _mailLoader;
  final bool Function() _mailVisible;
  final Future<ChaoxingFocusSnapshot?> Function() _chaoxingLoader;
  final bool Function() _chaoxingVisible;
  final Future<LibrarySeatFocusSnapshot?> Function(bool force)
  _librarySeatLoader;
  final bool Function(ChaoxingLibrarySeatKind kind) _librarySeatVisible;
  final Future<ZhihuishuFocusSnapshot?> Function() _zhihuishuLoader;
  final bool Function() _zhihuishuVisible;
  final Future<SecondClassroomFocusSnapshot?> Function(bool force)
  _secondClassroomLoader;
  final bool Function() _secondClassroomVisible;
  final PublicHolidayProvider? _publicHolidayProvider;
  final DateTime Function() _clock;

  /// 首页焦点是首屏可见内容：来源本身已有 HTTP 超时，这里不再叠加更短的
  /// 截止时间。1.2–1.5 秒的硬截止会在校园网冷启动时把正常但稍慢的接口
  /// 判成失败，导致焦点持续显示“加载失败”。

  Future<HomeFocusSnapshot> load(
    String accountKey, {
    bool force = false,
    bool evaluateAlerts = true,
  }) async {
    final demo = DemoDataService.instance;
    if (demo.enabled) {
      return _demoSnapshot();
    }
    final earlyClassTiming = await _resolveEarlyClassTiming(accountKey);
    final now = earlyClassTiming.evaluatedAt;
    final results = await Future.wait<Object?>([
      _capture(
        () => _loadSourceCandidates(
          accountKey,
          force: force,
          evaluateAlerts: evaluateAlerts,
          now: now,
          earlyClassTiming: earlyClassTiming,
        ),
        code: 'home.focus.today.failed',
        message: '首页今日焦点加载失败',
      ),
      _capture(
        () => _noticesLoader(),
        code: 'home.focus.notices.failed',
        message: '首页公告焦点加载失败',
      ),
      _capture(
        () => _loadPublicHolidayItems(now, force: force),
        code: 'home.focus.public_holidays.failed',
        message: '首页公共节假日焦点加载失败',
      ),
      _capture<MailFocusCandidate?>(
        _mailVisible() ? _mailLoader : () async => null,
        code: 'home.focus.mail.failed',
        message: '首页邮箱焦点加载失败',
      ),
      _capture<ChaoxingFocusSnapshot?>(
        _chaoxingVisible() ? _chaoxingLoader : () async => null,
        code: 'home.focus.chaoxing.failed',
        message: '首页学习通焦点加载失败',
      ),
      _capture<LibrarySeatFocusSnapshot?>(
        _librarySeatVisible(ChaoxingLibrarySeatKind.short) ||
                _librarySeatVisible(ChaoxingLibrarySeatKind.long)
            ? () => _librarySeatLoader(force)
            : () async => null,
        code: 'home.focus.library_seat.failed',
        message: '首页图书馆座位预约焦点加载失败',
      ),
      _capture<ZhihuishuFocusSnapshot?>(
        _zhihuishuVisible() ? _zhihuishuLoader : () async => null,
        code: 'home.focus.zhihuishu.failed',
        message: '首页智慧树焦点加载失败',
      ),
      _capture<SecondClassroomFocusSnapshot?>(
        _secondClassroomVisible()
            ? () => _secondClassroomLoader(force)
            : () async => null,
        code: 'home.focus.second_classroom.failed',
        message: '首页第二课堂焦点加载失败',
      ),
    ]);
    final focus = results[0] as _FocusLoadResult<_FocusSourceSnapshot>;
    final notices = results[1] as _FocusLoadResult<List<PortalNotice>>;
    final publicHolidays = results[2] as _FocusLoadResult<List<HomeFocusItem>>;
    final mail = results[3] as _FocusLoadResult<MailFocusCandidate?>;
    final chaoxing = results[4] as _FocusLoadResult<ChaoxingFocusSnapshot?>;
    final librarySeat =
        results[5] as _FocusLoadResult<LibrarySeatFocusSnapshot?>;
    final zhihuishu = results[6] as _FocusLoadResult<ZhihuishuFocusSnapshot?>;
    final secondClassroom =
        results[7] as _FocusLoadResult<SecondClassroomFocusSnapshot?>;
    final mailItem = mail.value == null ? null : _fromMail(mail.value!, now);
    final items = <HomeFocusItem>[
      if (focus.value != null) ...focus.value!.candidates,
      if (notices.value != null) ..._fromNotices(notices.value!, now),
      if (publicHolidays.value != null) ...publicHolidays.value!,
      if (mailItem != null) mailItem,
      if (chaoxing.value != null) ..._fromChaoxing(chaoxing.value!, now),
      if (librarySeat.value != null)
        ..._fromLibrarySeat(librarySeat.value!, now),
      if (zhihuishu.value != null) ..._fromZhihuishu(zhihuishu.value!, now),
      if (secondClassroom.value != null)
        ..._fromSecondClassroom(secondClassroom.value!, now),
    ];
    final unique = _deduplicate(items);
    final capped = _applyTypeCaps(unique);
    capped.sort(_compare);
    return HomeFocusSnapshot(
      items: capped.take(3).toList(growable: false),
      fetchedAt: now,
      hasError:
          focus.error != null ||
          notices.error != null ||
          focus.value?.hasError == true,
      nextRefreshAt: earlyClassTiming.nextRefreshAt,
    );
  }

  Future<_FocusSourceSnapshot> _loadSourceCandidates(
    String accountKey, {
    required bool force,
    required bool evaluateAlerts,
    required DateTime now,
    required _EarlyClassFocusTiming earlyClassTiming,
  }) async {
    final previous = _sourceCache.peek(accountKey);
    try {
      return await _sourceCache.load(
        accountKey,
        () => _collectSourceCandidates(
          accountKey,
          force: force,
          evaluateAlerts: evaluateAlerts,
          now: now,
          earlyClassTiming: earlyClassTiming,
        ),
        force: force,
      );
    } catch (error, diagnosticStack) {
      AppLogger.error(error, stackTrace: diagnosticStack);
      final now = _clock();
      if (previous == null) {
        return _FocusSourceSnapshot(
          candidates: const [],
          fetchedAt: now,
          hasError: true,
        );
      }
      final marked = _FocusSourceSnapshot(
        candidates: previous.candidates,
        fetchedAt: previous.fetchedAt,
        hasError: true,
      );
      _sourceCache.seed(accountKey, marked, fetchedAt: previous.fetchedAt);
      return marked;
    }
  }

  Future<_FocusSourceSnapshot> _collectSourceCandidates(
    String accountKey, {
    required bool force,
    required bool evaluateAlerts,
    required DateTime now,
    required _EarlyClassFocusTiming earlyClassTiming,
  }) async {
    final session = AuthService.sessionRevision;
    final results = await Future.wait<Object?>([
      _examsLoader(force),
      _todosLoader(),
      _loadNextDayFirstClass(accountKey, now, earlyClassTiming),
    ]);
    final exams = results[0] as List<AcademicExam>;
    final todos = results[1] as List<TronclassTodo>;
    final earlyClass = results[2] as HomeFocusItem?;
    if (evaluateAlerts && session == AuthService.sessionRevision) {
      await _alertEvaluator(accountKey, exams, todos);
    }
    return _FocusSourceSnapshot(
      candidates: _buildSourceCandidates(
        exams,
        todos,
        now,
        earlyClass: earlyClass,
      ),
      fetchedAt: now,
    );
  }

  static Future<void> _evaluateSourceAlerts(
    String accountKey,
    List<AcademicExam> exams,
    List<TronclassTodo> todos,
  ) async {
    await Future.wait<void>([
      AcademicAffairsService.scheduleExamReminders(accountKey, exams),
      TronclassService.scheduleTodoReminders(accountKey, todos),
    ]);
  }

  Future<_EarlyClassFocusTiming> _resolveEarlyClassTiming(
    String accountKey,
  ) async {
    try {
      final now = _clock();
      const reminderHour = 21;
      var nextRefreshAt = DateTime(now.year, now.month, now.day, reminderHour);
      if (!nextRefreshAt.isAfter(now)) {
        nextRefreshAt = DateTime(
          now.year,
          now.month,
          now.day + 1,
          reminderHour,
        );
      }
      return _EarlyClassFocusTiming(
        evaluatedAt: now,
        visibleNow: now.hour >= reminderHour,
        nextRefreshAt: nextRefreshAt,
      );
    } catch (error, diagnosticStack) {
      AppLogger.error(error, stackTrace: diagnosticStack);
      _recordEarlyClassFailure(error);
      return _EarlyClassFocusTiming(evaluatedAt: _clock());
    }
  }

  Future<HomeFocusItem?> _loadNextDayFirstClass(
    String accountKey,
    DateTime now,
    _EarlyClassFocusTiming timing,
  ) async {
    if (!timing.visibleNow) return null;
    try {
      final tomorrow = DateTime(now.year, now.month, now.day + 1);
      final day =
          (await loadRecentScheduleDays(
            accountKey,
            [tomorrow],
            readSchedule: _scheduleLoader,
            readTeachingWeek: _currentWeekLoader,
            onAcademicFailure: _recordEarlyClassFailure,
          )).single;
      final first = day.courses.firstOrNull;
      if (first == null || !first.isFirstPeriod) return null;
      final startsAt = first.start;
      return HomeFocusItem(
        id: 'early-class:${_dateKey(tomorrow)}:${first.earlyClassKey}',
        kind: HomeFocusKind.serviceAlert,
        title: '明日早八',
        subtitle: '第${first.startPeriod}-${first.endPeriod}节 ${first.name}',
        tertiaryText: [
          '${_two(startsAt.hour)}:${_two(startsAt.minute)}',
          if (first.location.trim().isNotEmpty) first.location.trim(),
        ].join(' · '),
        priority: HomeFocusPriority.p1,
        eventTime: startsAt,
        createdAt: now,
        source: day.sourceLabel,
        destination: const HomeFocusAppDestination(
          appId: 'feature.academic.schedule',
        ),
      );
    } catch (error, diagnosticStack) {
      AppLogger.error(error, stackTrace: diagnosticStack);
      _recordEarlyClassFailure(error);
      return null;
    }
  }

  static void _recordEarlyClassFailure(Object error) {
    AppLogger.error(error, stackTrace: StackTrace.current);
  }

  static Future<CurrentTeachingWeek?> _defaultCurrentWeekLoader(
    String _,
  ) async {
    try {
      return (await AcademicCalendarService().fetchCurrentCalendarState())
          .teachingWeek;
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      return null;
    }
  }

  static Future<AcademicPersonalSchedule?> _defaultScheduleLoader(
    String accountKey,
  ) async {
    return AcademicScheduleStore().readCachedCurrentSchedule(accountKey);
  }

  List<HomeFocusItem> _buildSourceCandidates(
    List<AcademicExam> exams,
    List<TronclassTodo> todos,
    DateTime now, {
    HomeFocusItem? earlyClass,
  }) {
    final nowInstant = east8WallClockToUtcInstant(now);
    final examWindowEnd = nowInstant.add(const Duration(days: 7));
    final todoWindowEnd = now.add(const Duration(hours: 72));
    final overdueWindowStart = now.subtract(const Duration(hours: 24));
    final items = <HomeFocusItem>[if (earlyClass != null) earlyClass];

    for (final exam in exams) {
      final explicitStart = academicExamStart(exam, requireExplicitTime: true);
      final start = explicitStart ?? academicExamStart(exam);
      if (start == null) continue;
      final startInstant = east8WallClockToUtcInstant(start);
      final endInstant = east8WallClockToUtcInstant(
        academicExamEnd(exam, start),
      );
      if (!endInstant.isAfter(nowInstant) ||
          startInstant.isAfter(examWindowEnd)) {
        continue;
      }
      final examKey = 'exam:${exam.courseSequence}:${exam.examDate}';
      items.add(
        HomeFocusItem(
          id: examKey,
          kind: HomeFocusKind.exam,
          title: exam.courseName.ifEmpty(exam.courseSequence),
          subtitle: [
            _actionDeadline(start, now, includeTime: explicitStart != null),
            if (exam.location.isNotEmpty) exam.location,
          ].join(' · '),
          priority: HomeFocusPriority.p1,
          eventTime: start,
          createdAt: start,
          source: '教务',
          destination: const HomeFocusAppDestination(
            appId: 'feature.academic.exams',
          ),
        ),
      );
    }

    for (final todo in todos) {
      final endTime = todo.endTime;
      if (endTime == null ||
          endTime.isBefore(overdueWindowStart) ||
          endTime.isAfter(todoWindowEnd) ||
          todo.submitRate >= 100) {
        continue;
      }
      items.add(
        HomeFocusItem(
          id: 'todo:${todo.id}',
          kind: HomeFocusKind.todo,
          title: todo.title,
          subtitle: [
            _actionDeadline(endTime, now),
            if (todo.courseName.isNotEmpty) _homeActivityLabel(todo.courseName),
          ].join(' · '),
          priority: _todoPriority(endTime, now),
          eventTime: endTime,
          createdAt: endTime,
          source: '畅课',
          destination: const HomeFocusAppDestination(
            appId: 'feature.portal.personal',
          ),
        ),
      );
    }

    return items;
  }

  static HomeFocusPriority _todoPriority(DateTime endTime, DateTime now) {
    final within24h = endTime.isBefore(now.add(const Duration(hours: 24)));
    if (!endTime.isAfter(now) || within24h) return HomeFocusPriority.p0;
    return HomeFocusPriority.p1;
  }

  static String _timeLabel(DateTime time) {
    String two(int value) => value.toString().padLeft(2, '0');
    return '${two(time.hour)}:${two(time.minute)}';
  }

  static String _two(int value) => value.toString().padLeft(2, '0');

  static String _dateKey(DateTime date) =>
      '${date.year.toString().padLeft(4, '0')}-'
      '${date.month.toString().padLeft(2, '0')}-'
      '${date.day.toString().padLeft(2, '0')}';

  static String _actionDeadline(
    DateTime time,
    DateTime now, {
    bool includeTime = true,
  }) {
    final today = DateTime(now.year, now.month, now.day);
    final target = DateTime(time.year, time.month, time.day);
    final days = target.difference(today).inDays;
    final dateLabel = switch (days) {
      0 => '今天',
      1 => '明天',
      _ => '${time.month}月${time.day}日',
    };
    return includeTime ? '$dateLabel ${_timeLabel(time)}' : dateLabel;
  }

  static String _homeActivityLabel(String raw) {
    var text = raw.trim();
    text = text.replaceFirst(
      RegExp(r'^\d{4}(暑期|寒假|春季学期|夏季学期|秋季学期|冬季学期|春|夏|秋|冬)?'),
      '',
    );
    text = text.replaceFirst(RegExp(r'^全国大学生'), '');
    return text.ifEmpty(raw.trim());
  }

  Future<List<HomeFocusItem>> _loadPublicHolidayItems(
    DateTime now, {
    bool force = false,
  }) async {
    final provider = _publicHolidayProvider;
    if (provider == null) return const [];
    final today = DateTime(now.year, now.month, now.day);
    final tomorrow = today.add(const Duration(days: 1));
    final snapshot = await provider.loadRange(today, tomorrow, force: force);
    final todayHolidayNames =
        snapshot
            .daysFor(today)
            .where((day) => day.isOffDay)
            .map((day) => day.name.trim())
            .where((name) => name.isNotEmpty)
            .toSet();
    final days = snapshot.daysFor(tomorrow);
    final makeup = days.where((day) => !day.isOffDay).toList(growable: false);
    final holidays = days.where((day) => day.isOffDay).toList(growable: false);
    final holidayNames = _publicHolidayNames(holidays);
    final holidayStartsTomorrow = holidays.any(
      (holiday) => !todayHolidayNames.contains(holiday.name.trim()),
    );
    return [
      if (makeup.isNotEmpty)
        HomeFocusItem(
          id: _publicHolidayId(tomorrow, 'makeup'),
          kind: HomeFocusKind.publicHoliday,
          title: '明日调休上课',
          subtitle:
              '${_publicHolidayNames(makeup)}调休 · 星期${_weekdayLabel(tomorrow.weekday)}',
          priority: HomeFocusPriority.p1,
          eventTime: tomorrow,
          createdAt: now,
          source: '公共节假日',
          destination: const HomeFocusAppDestination(
            appId: 'feature.academic.calendar',
          ),
        ),
      if (holidays.isNotEmpty)
        HomeFocusItem(
          id: _publicHolidayId(tomorrow, 'holiday'),
          kind: HomeFocusKind.publicHoliday,
          title: '$holidayNames假期',
          subtitle: holidayStartsTomorrow ? '明天开始' : '假期中',
          priority: HomeFocusPriority.p1,
          eventTime: tomorrow,
          createdAt: now,
          source: '公共节假日',
          destination: const HomeFocusAppDestination(
            appId: 'feature.academic.calendar',
          ),
        ),
    ];
  }

  static String _publicHolidayId(DateTime date, String kind) =>
      'public-holiday:${date.year}-${date.month.toString().padLeft(2, '0')}-'
      '${date.day.toString().padLeft(2, '0')}:$kind';

  static String _publicHolidayNames(List<PublicHolidayDay> days) {
    final names = <String>[];
    final seen = <String>{};
    for (final day in days) {
      final name = day.name.trim();
      if (name.isEmpty || !seen.add(name)) continue;
      names.add(name);
    }
    return names.join('、');
  }

  static String _weekdayLabel(int weekday) =>
      const ['一', '二', '三', '四', '五', '六', '日'][weekday - 1];

  HomeFocusSnapshot _demoSnapshot() {
    final demo = DemoDataService.instance;
    final now = demo.now;
    const seeds = <(String, String, HomeFocusKind, HomeFocusPriority)>[
      (
        '考试：高等数学',
        '今天 14:00 · WM3101',
        HomeFocusKind.exam,
        HomeFocusPriority.p1,
      ),
      ('待办：提交课程作业', '剩余 3 小时', HomeFocusKind.todo, HomeFocusPriority.p0),
      (
        '校园卡余额不足',
        '当前余额 8.50 元',
        HomeFocusKind.serviceAlert,
        HomeFocusPriority.p1,
      ),
    ];
    final count = demo.config.focusCount.clamp(0, 3);
    return HomeFocusSnapshot(
      items: [
        for (var index = 0; index < count && index < seeds.length; index++)
          HomeFocusItem(
            id: 'demo-focus-$index',
            kind: seeds[index].$3,
            title: seeds[index].$1,
            subtitle: seeds[index].$2,
            priority: seeds[index].$4,
            createdAt: now,
            source: 'Demo',
            destination: const HomeFocusAppDestination(),
          ),
      ],
      fetchedAt: now,
      hasError: demo.config.focusError,
    );
  }

  Future<_FocusLoadResult<T>> _capture<T>(
    Future<T> Function() loader, {
    required String code,
    required String message,
  }) async {
    try {
      return _FocusLoadResult(value: await loader());
    } catch (error, diagnosticStack) {
      AppLogger.error(error, stackTrace: diagnosticStack);
      return _FocusLoadResult(error: error);
    }
  }

  /// 普通学校公告统一为最低优先级（P3），只生成候选；最终“最多 1 条”的
  /// 配额由聚合层在 Top 3 之前执行。
  List<HomeFocusItem> _fromNotices(List<PortalNotice> notices, DateTime now) {
    final sorted = [...notices]
      ..sort((a, b) => _noticeTime(b, now).compareTo(_noticeTime(a, now)));
    return [
      for (final notice in sorted)
        HomeFocusItem(
          id: 'notice:${notice.id}',
          kind: HomeFocusKind.campusNotice,
          title: notice.title,
          subtitle: notice.department,
          tertiaryText: _formatNoticeTime(notice.publishedAt),
          priority: HomeFocusPriority.p3,
          createdAt: _noticeTime(notice, now),
          source: '校园通知',
          destination: const HomeFocusNoticeDestination(),
        ),
    ];
  }

  HomeFocusItem? _fromMail(MailFocusCandidate candidate, DateTime now) {
    if (candidate.unread <= 0) return null;
    return HomeFocusItem(
      id: 'mail:unread',
      kind: HomeFocusKind.mail,
      title: '校园邮箱有 ${candidate.unread} 封未读',
      subtitle: '',
      tertiaryText:
          candidate.checkedAt == null
              ? null
              : '更新于 ${_timeLabel(candidate.checkedAt!)}',
      priority: HomeFocusPriority.p2,
      createdAt: now,
      source: '校园邮箱',
      destination: const HomeFocusAppDestination(appId: 'feature.mail'),
    );
  }

  List<HomeFocusItem> _fromChaoxing(
    ChaoxingFocusSnapshot snapshot,
    DateTime now,
  ) {
    final nowUtc = east8WallClockToUtcInstant(now);
    return [
      for (final candidate in snapshot.items)
        () {
          final dueWallClock = east8WallClock(candidate.dueAt);
          return HomeFocusItem(
            id: 'chaoxing:${candidate.id}',
            kind: HomeFocusKind.chaoxing,
            title: candidate.title,
            subtitle: candidate.courseName,
            tertiaryText:
                '${candidate.isExactTime ? '' : '约 '}${_actionDeadline(dueWallClock, now)} 截止',
            priority:
                candidate.dueAt.toUtc().difference(nowUtc) <=
                        const Duration(hours: 24)
                    ? HomeFocusPriority.p1
                    : HomeFocusPriority.p2,
            eventTime: dueWallClock,
            createdAt: now,
            source:
                candidate.section == ChaoxingSection.exams ? '学习通考试' : '学习通作业',
            destination: const HomeFocusAppDestination(
              appId: ChaoxingEndpoints.featureId,
            ),
          );
        }(),
    ];
  }

  List<HomeFocusItem> _fromLibrarySeat(
    LibrarySeatFocusSnapshot snapshot,
    DateTime now,
  ) {
    final nowUtc = east8WallClockToUtcInstant(now);
    final items = <HomeFocusItem>[];
    for (final reservation in snapshot.items) {
      if (!_librarySeatVisible(reservation.kind)) continue;
      if (reservation.status == ChaoxingLibrarySeatStatus.unknown) continue;
      if (!reservation.endAt.isAfter(nowUtc)) continue;
      final location = [
        if (reservation.location.isNotEmpty) reservation.location,
        reservation.seatLabel,
      ].join(' · ');
      items.add(
        HomeFocusItem(
          id: 'library-seat:${reservation.kind.name}:${reservation.id}',
          kind: HomeFocusKind.librarySeat,
          title:
              '${reservation.kind.label} · '
              '${reservation.status.labelFor(reservation.kind)}',
          subtitle: location,
          tertiaryText: _librarySeatTimeText(reservation, now, nowUtc),
          priority: _librarySeatPriority(reservation, nowUtc),
          eventTime: east8WallClock(_librarySeatEventAt(reservation, nowUtc)),
          createdAt: now,
          source: reservation.kind.label,
          destination: HomeFocusAppDestination(
            appId: reservation.kind.featureId,
          ),
        ),
      );
    }
    items.sort(_compare);
    return items;
  }

  static HomeFocusPriority _librarySeatPriority(
    ChaoxingLibrarySeatReservation reservation,
    DateTime nowUtc,
  ) {
    if (reservation.status.isInProgress ||
        reservation.status == ChaoxingLibrarySeatStatus.frozen) {
      return HomeFocusPriority.p1;
    }
    final startDay = reservation.startDay;
    final endDay = reservation.endDay;
    if (reservation.kind == ChaoxingLibrarySeatKind.long &&
        startDay != null &&
        endDay != null) {
      final today = east8WallClock(nowUtc);
      final todayDate = DateTime(today.year, today.month, today.day);
      if (!todayDate.isBefore(startDay) && !todayDate.isAfter(endDay)) {
        return HomeFocusPriority.p1;
      }
    }
    DateTime? next;
    if (reservation.status.isPending) {
      if (reservation.startAt.isAfter(nowUtc)) {
        next = reservation.startAt;
      } else if (reservation.signInDeadline?.isAfter(nowUtc) == true) {
        next = reservation.signInDeadline;
      }
    }
    next ??=
        reservation.startAt.isAfter(nowUtc)
            ? reservation.startAt
            : reservation.endAt;
    return next.difference(nowUtc) <= const Duration(hours: 24)
        ? HomeFocusPriority.p1
        : HomeFocusPriority.p2;
  }

  static DateTime _librarySeatEventAt(
    ChaoxingLibrarySeatReservation reservation,
    DateTime nowUtc,
  ) {
    if (reservation.status.isPending) {
      if (reservation.startAt.isAfter(nowUtc)) return reservation.startAt;
      final deadline = reservation.signInDeadline;
      if (deadline != null && deadline.isAfter(nowUtc)) return deadline;
    }
    return reservation.endAt;
  }

  static String _librarySeatTimeText(
    ChaoxingLibrarySeatReservation reservation,
    DateTime now,
    DateTime nowUtc,
  ) {
    final deadline = reservation.signInDeadline;
    final deadlineText =
        reservation.status.isPending &&
                deadline != null &&
                deadline.isAfter(nowUtc)
            ? '${_actionDeadline(east8WallClock(deadline), now)} 前签到'
            : null;
    final startDay = reservation.startDay;
    final endDay = reservation.endDay;
    if (reservation.kind == ChaoxingLibrarySeatKind.long &&
        startDay != null &&
        endDay != null) {
      final range =
          '${_librarySeatDateLabel(startDay, now)}–'
          '${_librarySeatDateLabel(endDay, now)}';
      return deadlineText == null ? range : '$range · $deadlineText';
    }
    final startWall = east8WallClock(reservation.startAt);
    final endWall = east8WallClock(reservation.endAt);
    final sameDay =
        startWall.year == endWall.year &&
        startWall.month == endWall.month &&
        startWall.day == endWall.day;
    final range =
        sameDay
            ? '${_actionDeadline(startWall, now, includeTime: false)} '
                '${_timeLabel(startWall)}–${_timeLabel(endWall)}'
            : '${_actionDeadline(startWall, now)}–'
                '${_actionDeadline(endWall, now)}';
    return deadlineText == null ? range : '$range · $deadlineText';
  }

  static String _librarySeatDateLabel(DateTime date, DateTime now) {
    final prefix = date.year == now.year ? '' : '${date.year}年';
    return '$prefix${date.month}月${date.day}日';
  }

  List<HomeFocusItem> _fromZhihuishu(
    ZhihuishuFocusSnapshot snapshot,
    DateTime now,
  ) {
    final nowUtc = east8WallClockToUtcInstant(now);
    return [
      for (final candidate in snapshot.items)
        () {
          final dueWallClock = east8WallClock(candidate.dueAt);
          return HomeFocusItem(
            id: 'zhihuishu:${candidate.id}',
            kind: HomeFocusKind.zhihuishu,
            title: candidate.title,
            subtitle: candidate.courseName,
            tertiaryText: '${_actionDeadline(dueWallClock, now)} 截止',
            priority:
                candidate.dueAt.toUtc().difference(nowUtc) <=
                        const Duration(hours: 24)
                    ? HomeFocusPriority.p1
                    : HomeFocusPriority.p2,
            eventTime: dueWallClock,
            createdAt: now,
            source: candidate.isExam ? '智慧树考试' : '智慧树作业',
            destination: const HomeFocusAppDestination(
              appId: ZhihuishuEndpoints.featureId,
            ),
          );
        }(),
    ];
  }

  List<HomeFocusItem> _fromSecondClassroom(
    SecondClassroomFocusSnapshot snapshot,
    DateTime now,
  ) {
    final nowUtc = east8WallClockToUtcInstant(now);
    return [
      for (final candidate in snapshot.items)
        () {
          final startWallClock = east8WallClock(candidate.startTime);
          final isSoon =
              candidate.isOngoing ||
              candidate.startTime.toUtc().difference(nowUtc) <=
                  const Duration(hours: 24);
          return HomeFocusItem(
            id: 'second_classroom:${candidate.id}',
            kind: HomeFocusKind.secondClassroom,
            title: candidate.title,
            subtitle:
                candidate.address.trim().isNotEmpty
                    ? candidate.address.trim()
                    : '第二课堂已报名活动',
            tertiaryText:
                candidate.isOngoing
                    ? '进行中'
                    : '${_actionDeadline(startWallClock, now)} 开始',
            priority: isSoon ? HomeFocusPriority.p1 : HomeFocusPriority.p2,
            eventTime: startWallClock,
            createdAt: now,
            source: '第二课堂',
            destination: const HomeFocusAppDestination(
              appId: SecondClassroomFocusSource.featureId,
            ),
          );
        }(),
    ];
  }

  List<HomeFocusItem> _deduplicate(List<HomeFocusItem> items) {
    final result = <HomeFocusItem>[];
    final seenIds = <String>{};
    for (final item in items) {
      if (seenIds.contains(item.id)) continue;
      if (item.kind == HomeFocusKind.campusNotice &&
          result.any((existing) => existing.title == item.title)) {
        continue;
      }
      seenIds.add(item.id);
      result.add(item);
    }
    return result;
  }

  /// 普通学校公告和邮件各最多 1 条，配额先于 Top 3 执行。
  static const _typeCaps = <HomeFocusKind, int>{
    HomeFocusKind.campusNotice: 1,
    HomeFocusKind.mail: 1,
    HomeFocusKind.chaoxing: 2,
    HomeFocusKind.librarySeat: 2,
    HomeFocusKind.zhihuishu: 2,
    HomeFocusKind.secondClassroom: 2,
  };

  List<HomeFocusItem> _applyTypeCaps(List<HomeFocusItem> items) {
    final counts = <HomeFocusKind, int>{};
    final result = <HomeFocusItem>[];
    for (final item in items) {
      final count = counts[item.kind] ?? 0;
      final cap = _typeCaps[item.kind];
      if (cap != null && count >= cap) continue;
      counts[item.kind] = count + 1;
      result.add(item);
    }
    return result;
  }

  static int _compare(HomeFocusItem left, HomeFocusItem right) {
    final priorityCompare = left.priority.index.compareTo(right.priority.index);
    if (priorityCompare != 0) return priorityCompare;
    final leftTime = left.eventTime;
    final rightTime = right.eventTime;
    if (leftTime != null && rightTime != null) {
      final timeCompare = leftTime.compareTo(rightTime);
      if (timeCompare != 0) return timeCompare;
    } else if (leftTime == null && rightTime != null) {
      return 1;
    } else if (leftTime != null && rightTime == null) {
      return -1;
    }
    if (left.kind == HomeFocusKind.publicHoliday &&
        right.kind == HomeFocusKind.publicHoliday) {
      final leftOrder = left.title == '明日调休上课' ? 0 : 1;
      final rightOrder = right.title == '明日调休上课' ? 0 : 1;
      if (leftOrder != rightOrder) return leftOrder.compareTo(rightOrder);
    }
    return right.createdAt.compareTo(left.createdAt);
  }

  static DateTime _noticeTime(PortalNotice notice, DateTime fallback) {
    return parseEast8(notice.publishedAt) ?? fallback;
  }

  /// 展示时间统一为 `yyyy-MM-dd HH:mm`（不显示秒）；解析失败时保留原文，
  /// 由 UI 单行省略兜底。
  static String _formatNoticeTime(String raw) {
    final parsed = parseEast8(raw);
    if (parsed == null) return raw;
    String two(int value) => value.toString().padLeft(2, '0');
    return '${parsed.year}-${two(parsed.month)}-${two(parsed.day)} '
        '${two(parsed.hour)}:${two(parsed.minute)}';
  }
}

class _FocusSourceSnapshot {
  final List<HomeFocusItem> candidates;
  final DateTime fetchedAt;
  final bool hasError;

  const _FocusSourceSnapshot({
    required this.candidates,
    required this.fetchedAt,
    this.hasError = false,
  });
}

class _EarlyClassFocusTiming {
  final DateTime evaluatedAt;
  final bool visibleNow;
  final DateTime? nextRefreshAt;

  const _EarlyClassFocusTiming({
    required this.evaluatedAt,
    this.visibleNow = false,
    this.nextRefreshAt,
  });
}

class _FocusLoadResult<T> {
  final T? value;
  final Object? error;

  const _FocusLoadResult({this.value, this.error});
}
