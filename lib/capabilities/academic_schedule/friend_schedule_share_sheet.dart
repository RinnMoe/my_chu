import 'package:flutter/material.dart';

import '../../apps/academic_affairs/academic_affairs_models.dart';
import '../../services/friend_schedule_transfer_service.dart';
import '../../services/teaching_schedule_service.dart';
import 'friend_schedule_format.dart';
import 'friend_schedule_share_identity.dart';
import 'friend_schedule_transfer_sheet.dart';

/// Share configuration and online student-number delivery in a single sheet.
Future<void> showFriendScheduleShareSheet(
  BuildContext context, {
  required AcademicPersonalSchedule schedule,
  required TeachingSchedule teachingSchedule,
  required DateTime firstWeekMonday,
  required String accountKey,
  FriendScheduleTransferService? service,
}) async {
  final fence = FriendScheduleShareIdentity.beginFence(accountKey);
  final courses = _shareableCourses(schedule, teachingSchedule);
  if (courses.isEmpty) {
    await _showMessage(context, '本学期没有可分享的课程');
    return;
  }
  final sourceId = await FriendScheduleShareIdentity.shareSourceId(accountKey);
  if (!fence.isStillValid(accountKey)) {
    if (context.mounted) await _showMessage(context, '账号已变化，请重新分享');
    return;
  }
  if (!context.mounted) return;

  final semesterLabel = _sanitizeCourseText(
    schedule.semesterLabel,
    FriendScheduleLimits.maxSemesterLabelLength,
  );

  await shareFriendScheduleOnline(
    context,
    sourceId: sourceId,
    semesterLabel: semesterLabel.isEmpty ? '课表' : semesterLabel,
    courseCount: courses.length,
    buildDocument:
        () => _buildDocument(
          schedule: schedule,
          teachingSchedule: teachingSchedule,
          firstWeekMonday: firstWeekMonday,
          sourceId: sourceId,
          courses: courses,
        ),
    identityValid: () => fence.isStillValid(accountKey),
    service: service,
  );
}

FriendScheduleDocument _buildDocument({
  required AcademicPersonalSchedule schedule,
  required TeachingSchedule teachingSchedule,
  required DateTime firstWeekMonday,
  required String sourceId,
  required List<AcademicPersonalScheduleEntry> courses,
}) {
  final maxWeek = schedule.maxWeek.clamp(
    FriendScheduleLimits.minMaxWeek,
    FriendScheduleLimits.maxMaxWeek,
  );
  final periods = <FriendSchedulePeriod>[
    for (final period in teachingSchedule.periods)
      if (period.period <= FriendScheduleLimits.maxPeriods)
        FriendSchedulePeriod(
          period: period.period,
          startMinute: period.startMinute,
          endMinute: period.endMinute,
        ),
  ];
  final semesterKey = friendScheduleSemesterKey(
    schedule.semesterId.isNotEmpty
        ? schedule.semesterId
        : schedule.semesterLabel,
  );
  final sanitizedLabel = _sanitizeCourseText(
    schedule.semesterLabel,
    FriendScheduleLimits.maxSemesterLabelLength,
  );
  return FriendScheduleDocument(
    sourceId: sourceId,
    exportedAt: DateTime.now().toUtc(),
    semesterKey:
        semesterKey.isEmpty
            ? 'semester-${formatFriendScheduleDate(firstWeekMonday)}'
            : semesterKey,
    semesterLabel: sanitizedLabel.isEmpty ? '课表' : sanitizedLabel,
    calendar: FriendScheduleCalendar(
      firstWeekMonday: DateTime(
        firstWeekMonday.year,
        firstWeekMonday.month,
        firstWeekMonday.day,
      ),
      timezone: friendScheduleTimezone,
      maxWeek: maxWeek,
      periods: periods,
    ),
    courses: [
      for (final entry in courses)
        FriendScheduleCourse(
          id: friendScheduleRandomToken(bytes: 9),
          name: _sanitizeCourseText(
            entry.displayName,
            FriendScheduleLimits.maxCourseNameLength,
          ),
          weekday: entry.weekday,
          startPeriod: entry.startPeriod,
          endPeriod: entry.endPeriod,
          weeks: [
            for (final week in (entry.weeks.toSet().toList()..sort()))
              if (week >= 1 && week <= maxWeek) week,
          ],
          practiceWeeks: [
            for (final week in (entry.practiceWeeks.toSet().toList()..sort()))
              if (week >= 1 && week <= maxWeek) week,
          ],
          teacher: _sanitizeCourseText(
            entry.teacher,
            FriendScheduleLimits.maxTeacherLength,
          ),
          location: _sanitizeCourseText(
            entry.location,
            FriendScheduleLimits.maxLocationLength,
          ),
        ),
    ],
  );
}

String _sanitizeCourseText(String raw, int maxLength) {
  final cleaned = raw.replaceAll(RegExp(r'[\u0000-\u001F\u007F]+'), ' ').trim();
  if (cleaned.runes.length <= maxLength) return cleaned;
  return String.fromCharCodes(cleaned.runes.take(maxLength));
}

/// Keeps only entries the wire format can represent, so an invalid local edit
/// never blocks sharing the rest of the timetable.
List<AcademicPersonalScheduleEntry> _shareableCourses(
  AcademicPersonalSchedule schedule,
  TeachingSchedule teachingSchedule,
) {
  return [
    for (final entry in schedule.entries)
      if (_sanitizeCourseText(
                entry.displayName,
                FriendScheduleLimits.maxCourseNameLength,
              ).isNotEmpty &&
          entry.weekday >= 1 &&
          entry.weekday <= 7 &&
          entry.startPeriod >= 1 &&
          entry.endPeriod >= entry.startPeriod &&
          entry.endPeriod <= teachingSchedule.periods.length &&
          teachingSchedule.periods.length <= FriendScheduleLimits.maxPeriods)
        entry,
  ];
}

Future<void> _showMessage(BuildContext context, String message) async {
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
}
