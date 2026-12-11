import '../academic_schedule/recent_schedule.dart';
import '../academic_schedule/recent_schedule_repository.dart';
import '../public_holidays/public_holiday_capability.dart';
import '../public_holidays/public_holiday_models.dart';
import '../../apps/academic_affairs/academic_affairs_models.dart';
import '../../apps/academic_calendar/academic_calendar_models.dart';
import '../../apps/academic_calendar/academic_calendar_service.dart';
import '../../capabilities/academic_schedule/academic_schedule_appearance.dart';
import '../../capabilities/academic_schedule/academic_schedule_store.dart';
import '../../capabilities/academic_schedule/academic_schedule_utils.dart';
import '../../services/auth_service.dart';
import '../../services/campus_settings_service.dart';
import '../../services/logging/logger.dart';
import '../../services/privacy_agreement_service.dart';
import '../../services/teaching_schedule_service.dart';
import 'desktop_widget_models.dart';
import 'desktop_widget_preferences.dart';

String _formatDate(DateTime value) {
  String two(int number) => number.toString().padLeft(2, '0');
  return '${value.year}-${two(value.month)}-${two(value.day)}';
}

DesktopWidgetScheduleV1 projectDesktopWidgetSchedule({
  required bool signedIn,
  required AcademicPersonalSchedule? schedule,
  required DateTime? termStartDate,
  required TeachingSchedule teachingSchedule,
}) {
  if (!signedIn) {
    return DesktopWidgetScheduleV1(
      status: DesktopWidgetScheduleStatus.signedOut,
    );
  }
  if (schedule == null ||
      schedule.semesterId.trim().isEmpty ||
      schedule.semesterLabel.trim().isEmpty) {
    return DesktopWidgetScheduleV1(
      status: DesktopWidgetScheduleStatus.noSchedule,
    );
  }
  if (termStartDate == null) {
    return DesktopWidgetScheduleV1(
      status: DesktopWidgetScheduleStatus.calendarUnavailable,
    );
  }

  final firstWeekStart = DateTime.utc(
    termStartDate.year,
    termStartDate.month,
    termStartDate.day,
  );
  final occurrences = <DesktopWidgetOccurrenceV1>[];
  for (var week = 1; week <= schedule.maxWeek; week++) {
    for (
      var entryIndex = 0;
      entryIndex < schedule.entries.length;
      entryIndex++
    ) {
      final entry = schedule.entries[entryIndex];
      if (entry.weekday < DateTime.monday ||
          entry.weekday > DateTime.sunday ||
          entry.startPeriod < 1 ||
          entry.endPeriod < entry.startPeriod ||
          !entry.isVisibleInWeek(week)) {
        continue;
      }
      final courseName =
          entry.courseName.trim().isNotEmpty
              ? entry.courseName.trim()
              : entry.courseSequence.trim();
      if (courseName.isEmpty) continue;
      final date = firstWeekStart.add(
        Duration(days: (week - 1) * DateTime.daysPerWeek + entry.weekday - 1),
      );
      final dateText = _formatDate(date);
      final time = teachingSchedule.range(entry.startPeriod, entry.endPeriod);
      occurrences.add(
        DesktopWidgetOccurrenceV1(
          id: '$dateText|$entryIndex',
          date: dateText,
          courseName: courseName,
          location: cleanScheduleLocation(entry.location),
          startPeriod: entry.startPeriod,
          endPeriod: entry.endPeriod,
          periodLabel: _periodLabel(entry.startPeriod, entry.endPeriod),
          startTime: time?.startText,
          endTime: time?.endText,
        ),
      );
    }
  }
  occurrences.sort((left, right) {
    var result = left.date.compareTo(right.date);
    if (result != 0) return result;
    result = left.startPeriod.compareTo(right.startPeriod);
    if (result != 0) return result;
    result = left.endPeriod.compareTo(right.endPeriod);
    if (result != 0) return result;
    result = left.courseName.compareTo(right.courseName);
    if (result != 0) return result;
    return left.id.compareTo(right.id);
  });
  return DesktopWidgetScheduleV1(
    status: DesktopWidgetScheduleStatus.ready,
    semesterId: schedule.semesterId.trim(),
    firstWeekStartDate:
        firstWeekStart.weekday == DateTime.monday
            ? _formatDate(firstWeekStart)
            : null,
    maxWeek:
        firstWeekStart.weekday == DateTime.monday ? schedule.maxWeek : null,
    occurrences: occurrences,
    periodTimes: [
      for (final period in teachingSchedule.periods)
        DesktopWidgetPeriodTimeV1(
          period: period.period,
          startTime: period.startText,
          endTime: period.endText,
        ),
    ],
  );
}

String _periodLabel(int startPeriod, int endPeriod) {
  if (startPeriod == endPeriod) return '第$startPeriod节';
  return '第$startPeriod–$endPeriod节';
}

typedef DesktopWidgetAccountKeyReader = Future<String?> Function();
typedef DesktopWidgetScheduleReader =
    Future<AcademicPersonalSchedule?> Function(String accountKey);
typedef DesktopWidgetTermStartReader =
    Future<DateTime?> Function(String accountKey, String semesterLabel);
typedef DesktopWidgetScheduleModeReader =
    Future<TeachingScheduleMode> Function(String accountKey);
typedef DesktopWidgetUserEditsReader =
    Future<RecentScheduleUserEdits> Function(
      String accountKey,
      String semesterId,
    );
typedef DesktopWidgetStyleReader = Future<DesktopWidgetStyleV1> Function();

class DesktopWidgetProjectionService {
  final DesktopWidgetAccountKeyReader _readAccountKey;
  final DesktopWidgetScheduleReader _readSchedule;
  final DesktopWidgetTermStartReader _readTermStartDate;
  final DesktopWidgetScheduleModeReader _readScheduleMode;
  final DesktopWidgetUserEditsReader? _readUserEdits;
  final DateTime Function() _clock;
  final Future<RecentScheduleWindow?> Function(String)? _readRecentSchedule;
  final bool Function(String, RecentScheduleWindow)? _isRecentFresh;
  final Future<PublicHolidaySnapshot?> Function(DateTime start, DateTime end)?
  _readPublicHolidays;
  final DesktopWidgetStyleReader? _readStyle;

  DesktopWidgetProjectionService({
    required DesktopWidgetAccountKeyReader readAccountKey,
    required DesktopWidgetScheduleReader readSchedule,
    required DesktopWidgetTermStartReader readTermStartDate,
    required DesktopWidgetScheduleModeReader readScheduleMode,
    DesktopWidgetUserEditsReader? readUserEdits,
    DateTime Function()? clock,
    Future<RecentScheduleWindow?> Function(String)? readRecentSchedule,
    bool Function(String, RecentScheduleWindow)? isRecentFresh,
    Future<AcademicCalendarData?> Function(String, String)? readCalendar,
    Future<PublicHolidaySnapshot?> Function(DateTime start, DateTime end)?
    readPublicHolidays,
    DesktopWidgetStyleReader? readStyle,
  }) : _readAccountKey = readAccountKey,
       _readSchedule = readSchedule,
       _readTermStartDate = readTermStartDate,
       _readScheduleMode = readScheduleMode,
       _readUserEdits = readUserEdits,
       _clock = clock ?? DateTime.now,
       _readRecentSchedule = readRecentSchedule,
       _isRecentFresh = isRecentFresh,
       _readPublicHolidays = readPublicHolidays,
       _readStyle = readStyle;

  factory DesktopWidgetProjectionService.forHost({
    PublicHolidayReadCancellation? holidayCancellation,
  }) {
    final scheduleStore = AcademicScheduleStore();
    final calendarService = AcademicCalendarService();
    final campusSettings = CampusSettingsService();
    return DesktopWidgetProjectionService(
      readAccountKey:
          () async =>
              await PrivacyAgreementService.isAccepted()
                  ? (await AuthService.getCurrentAccount())?.accountKey
                  : null,
      readSchedule: scheduleStore.readCachedCurrentSchedule,
      readTermStartDate: calendarService.readCachedTermStartDateForSemester,
      readScheduleMode: (_) => campusSettings.scheduleModeFor(),
      readUserEdits: scheduleStore.readRecentScheduleUserEdits,
      readRecentSchedule: RecentScheduleRepository.instance.read,
      isRecentFresh: RecentScheduleRepository.instance.isFresh,
      readPublicHolidays:
          (start, end) => PublicHolidayCapability.readLocalRangeOffline(
            start,
            end,
            cancellation: holidayCancellation,
          ),
      readStyle: () async {
        final widgetPrefs = await DesktopWidgetPreferencesStore.read();
        final palette =
            (await AcademicScheduleAppearanceStore.read()).palette.id;
        return DesktopWidgetStyleV1(
          palette: palette,
          showWeekend: widgetPrefs.showWeekend,
          showTomorrowWhenDone: widgetPrefs.showTomorrowWhenDone,
          backgroundOpacity: widgetPrefs.backgroundOpacity,
          compatibilityMode: widgetPrefs.compatibilityMode,
        );
      },
    );
  }

  Future<DesktopWidgetSnapshotV1> build() async {
    final now = _clock();
    final accountKey = (await _readAccountKey())?.trim();
    RecentScheduleWindow? recent;
    if (accountKey != null && accountKey.isNotEmpty) {
      try {
        recent = await _readRecentSchedule?.call(accountKey);
      } catch (diagnosticError, diagnosticStack) {
        AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
        // A ROOMIS cache failure must not suppress the academic snapshot.
        recent = null;
      }
    }
    DesktopWidgetScheduleV1 scheduleProjection;
    AcademicPersonalSchedule? academicForRecent;
    DateTime? termStartForRecent;
    TeachingSchedule? teachingForRecent;
    if (accountKey == null || accountKey.isEmpty) {
      scheduleProjection = projectDesktopWidgetSchedule(
        signedIn: false,
        schedule: null,
        termStartDate: null,
        teachingSchedule: teachingScheduleFor(TeachingScheduleMode.weishui),
      );
    } else {
      try {
        final schedule = await _readSchedule(accountKey);
        if (schedule == null) {
          scheduleProjection = projectDesktopWidgetSchedule(
            signedIn: true,
            schedule: null,
            termStartDate: null,
            teachingSchedule: teachingScheduleFor(TeachingScheduleMode.weishui),
          );
        } else {
          final termStartDate = await _readTermStartDate(
            accountKey,
            schedule.semesterLabel,
          );
          if (termStartDate == null) {
            scheduleProjection = projectDesktopWidgetSchedule(
              signedIn: true,
              schedule: schedule,
              termStartDate: null,
              teachingSchedule: teachingScheduleFor(
                TeachingScheduleMode.weishui,
              ),
            );
          } else {
            final mode = await _readScheduleMode(accountKey);
            academicForRecent = schedule;
            termStartForRecent = termStartDate;
            teachingForRecent = teachingScheduleFor(mode);
            scheduleProjection = projectDesktopWidgetSchedule(
              signedIn: true,
              schedule: schedule,
              termStartDate: termStartDate,
              teachingSchedule: teachingForRecent,
            );
          }
        }
      } catch (diagnosticError, diagnosticStack) {
        AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
        scheduleProjection = DesktopWidgetScheduleV1(
          status: DesktopWidgetScheduleStatus.calendarUnavailable,
        );
      }
    }

    PublicHolidaySnapshot? publicHolidaysForRecent;
    RecentScheduleUserEdits? userEditsForRecent;
    if (recent != null) {
      if (_readPublicHolidays != null) {
        try {
          final parsedFirst = DateTime.parse(recent.startDate);
          final first = DateTime(
            parsedFirst.year,
            parsedFirst.month,
            parsedFirst.day,
          );
          publicHolidaysForRecent = await _readPublicHolidays(
            first,
            first.add(const Duration(days: 6)),
          );
        } on PublicHolidayReadInterrupted {
          rethrow;
        } catch (diagnosticError, diagnosticStack) {
          AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
        }
      }
      if (academicForRecent != null && _readUserEdits != null) {
        try {
          userEditsForRecent = await _readUserEdits(
            accountKey!,
            academicForRecent.semesterId,
          );
        } catch (diagnosticError, diagnosticStack) {
          AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
        }
      }
    }
    DesktopWidgetStyleV1 style = const DesktopWidgetStyleV1();
    if (_readStyle != null) {
      try {
        style = await _readStyle();
      } catch (diagnosticError, diagnosticStack) {
        AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      }
    }
    return DesktopWidgetSnapshotV1(
      generatedAt: now.toUtc(),
      schedule: scheduleProjection,
      recentSchedule:
          recent == null
              ? null
              : _projectRecentWindowForWidget(
                recent,
                academicForRecent,
                termStartForRecent,
                teachingForRecent,
                publicHolidaysForRecent,
                userEditsForRecent,
              ),
      recentScheduleFresh:
          recent != null &&
          (_isRecentFresh?.call(accountKey!, recent) ?? false),
      style: style,
    );
  }
}

RecentScheduleWindow _projectRecentWindowForWidget(
  RecentScheduleWindow window,
  AcademicPersonalSchedule? academic,
  DateTime? termStart,
  TeachingSchedule? teaching,
  PublicHolidaySnapshot? publicHolidays,
  RecentScheduleUserEdits? userEdits,
) {
  final parsedFirst = DateTime.parse(window.startDate);
  final first = DateTime.utc(
    parsedFirst.year,
    parsedFirst.month,
    parsedFirst.day,
  );
  final teachingWeek =
      academic == null || termStart == null
          ? null
          : CurrentTeachingWeek(
            term: academic.semesterLabel,
            week: 1,
            termStartDate: termStart,
          );
  final courses = <RecentCourse>[];
  for (var offset = 0; offset < 7; offset++) {
    final date = first.add(Duration(days: offset));
    final day = resolveRecentScheduleDay(
      date: date,
      window: window,
      academic: academic,
      teachingWeek: teachingWeek,
      teaching: teaching,
      hideAcademicLayer: publicHolidays?.hasArrangementOn(date) ?? false,
      userEdits: userEdits,
    );
    for (final course in groupRecentCourseRows(day.courses)) {
      courses.add(
        RecentCourse(
          id: course.id,
          name: course.name,
          location: cleanScheduleLocation(
            course.id.startsWith('roomis:')
                ? course.location.split(' · ').first
                : course.location,
          ),
          start: course.start,
          end: course.end,
          startPeriod: course.startPeriod,
          endPeriod: course.endPeriod,
        ),
      );
    }
  }
  return RecentScheduleWindow(
    startDate: window.startDate,
    endDate: window.endDate,
    fetchedAt: window.fetchedAt,
    courses: courses,
  );
}
