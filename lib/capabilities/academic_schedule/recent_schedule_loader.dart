import '../../services/read_cancellation.dart';
import '../../apps/academic_affairs/academic_affairs_models.dart';
import '../../apps/academic_calendar/academic_calendar_models.dart';
import '../../apps/academic_calendar/academic_calendar_service.dart';
import '../../services/campus_settings_service.dart';
import '../../services/host_auth_state.dart';
import '../../services/teaching_schedule_service.dart';
import '../public_holidays/public_holiday_capability.dart';
import '../public_holidays/public_holiday_models.dart';
import 'academic_schedule_store.dart';
import 'recent_schedule.dart';
import 'recent_schedule_repository.dart';

import '../../services/logging/logger.dart';

/// All dated consumers share this precedence. Academic dependencies are lazy:
/// a covered ROOMIS day works even when the semester/calendar is unavailable.
Future<List<RecentScheduleDay>> loadRecentScheduleDays(
  String accountKey,
  List<DateTime> dates, {
  Future<AcademicPersonalSchedule?> Function(String)? readSchedule,
  Future<CurrentTeachingWeek?> Function(String)? readTeachingWeek,
  Future<DateTime?> Function(String, String)? readTermStartDate,
  Future<TeachingScheduleMode> Function(String)? readMode,
  Future<RecentScheduleUserEdits> Function(String, String)? readUserEdits,
  Future<PublicHolidaySnapshot?> Function(DateTime start, DateTime end)?
  readPublicHolidays,
  RecentScheduleRepository? repository,
  ReadCancellation? readCancellation,
  void Function(Object)? onAcademicFailure,
}) async {
  final auth = HostAuthState.snapshot;
  final owner = auth.value;
  final store = repository ?? RecentScheduleRepository.instance;
  readCancellation?.check();
  final window = readCancellation == null
      ? await store.read(accountKey)
      : await store.readCancellable(accountKey, readCancellation);
  readCancellation?.check();
  final scheduleStore = AcademicScheduleStore(readCancellation: readCancellation);
  AcademicPersonalSchedule? academic;
  CurrentTeachingWeek? week;
  TeachingSchedule? teaching;
  AcademicCalendarData? cachedCalendar;
  RecentScheduleUserEdits? userEdits;
  PublicHolidaySnapshot? publicHolidays;
  if (dates.isNotEmpty) {
    var minDate = DateTime(
      dates.first.year,
      dates.first.month,
      dates.first.day,
    );
    var maxDate = minDate;
    for (final date in dates.skip(1)) {
      final normalized = DateTime(date.year, date.month, date.day);
      if (normalized.isBefore(minDate)) minDate = normalized;
      if (normalized.isAfter(maxDate)) maxDate = normalized;
    }
    final cancellation = PublicHolidayReadCancellation();
    readCancellation?.whenCancelled.then((_) => cancellation.cancel());
    void invalidateOnIdentityChange() {
      if ((owner.accountKey != null && owner.accountKey != accountKey) ||
          auth.value.accountKey != owner.accountKey ||
          auth.value.contentRevision != owner.contentRevision) {
        cancellation.cancel();
      }
    }

    auth.addListener(invalidateOnIdentityChange);
    try {
      invalidateOnIdentityChange();
      publicHolidays = await cancellation.run(
        () =>
            readPublicHolidays != null
                ? readPublicHolidays(minDate, maxDate)
                : PublicHolidayCapability.readLocalRangeOffline(
                  minDate,
                  maxDate,
                  cancellation: cancellation,
                ),
      );
    } on PublicHolidayReadInterrupted {
      rethrow;
    } on ReadCancelled {
      rethrow;
    } catch (error, diagnosticStack) {
      AppLogger.error(error, stackTrace: diagnosticStack);
      // Public holiday unavailability must not block or hide schedule layers.
    } finally {
      auth.removeListener(invalidateOnIdentityChange);
    }
    try {
      readCancellation?.check();
      academic = await (readSchedule ??
          scheduleStore.readCachedCurrentSchedule)(accountKey);
      readCancellation?.check();
      if (academic != null) {
        if (readUserEdits != null) {
          userEdits = await readUserEdits(accountKey, academic.semesterId);
        } else if (readSchedule == null) {
          userEdits = await scheduleStore.readRecentScheduleUserEdits(
            accountKey,
            academic.semesterId,
          );
        }
        readCancellation?.check();
        final hasUncoveredDate = dates.any(
          (date) => window?.covers(date) != true,
        );
        if (hasUncoveredDate && readTeachingWeek != null) {
          week = await readTeachingWeek(accountKey);
        } else {
          final calendarService = AcademicCalendarService(cancellation: readCancellation);
          if (hasUncoveredDate) {
            final calendar = await calendarService.fetchCurrentCalendarState();
            week = calendar.teachingWeek;
          }
          try {
            readCancellation?.check();
            cachedCalendar = await calendarService
                .readCachedCalendarForSemester(
                  accountKey,
                  academic.semesterLabel,
                );
          } on ReadCancelled {
            rethrow;
          } catch (diagnosticError, diagnosticStack) {
            AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
            // A missing local calendar must not discard a valid dated window.
          }
          readCancellation?.check();
          if (!hasUncoveredDate) {
            final termStart =
                cachedCalendar?.term.startDate ??
                await (readTermStartDate ??
                    calendarService.readCachedTermStartDateForSemester)(
                  accountKey,
                  academic.semesterLabel,
                );
            if (termStart != null) {
              week = CurrentTeachingWeek(
                term: academic.semesterLabel,
                week: 1,
                termStartDate: termStart,
              );
            }
          }
        }
        readCancellation?.check();
        teaching = teachingScheduleFor(
          await (readMode ?? (_) => campusSettingsService.scheduleModeFor())(
            accountKey,
          ),
        );
      }
    } on ReadCancelled {
      rethrow;
    } catch (error, diagnosticStack) {
      AppLogger.error(error, stackTrace: diagnosticStack);
      onAcademicFailure?.call(error);
      // An unavailable academic fallback must not hide covered ROOMIS days.
    }
  }
  readCancellation?.check();
  return [
    for (final date in dates)
      resolveRecentScheduleDay(
        date: date,
        window: window,
        fresh: window != null && store.isFresh(accountKey, window),
        academic: academic,
        teachingWeek: week,
        teaching: teaching,
        hideAcademicLayer: publicHolidays?.hasArrangementOn(date) ?? false,
        userEdits: userEdits,
      ),
  ];
}
