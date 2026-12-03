import '../../apps/academic_affairs/academic_affairs_models.dart';
import '../../services/teaching_schedule_service.dart';
import 'friend_schedule_format.dart';

/// Pure projections from a validated friend snapshot to the widgets' view
/// models.
///
/// Keeping these out of the page makes the read-only guarantees testable
/// without a widget tree or file system: a friend snapshot never produces an
/// editable entry, and its weeks and bell schedule come only from the snapshot.
AcademicPersonalSchedule friendScheduleToPersonalSchedule(
  FriendScheduleSnapshot snapshot,
) {
  final document = snapshot.document;
  return AcademicPersonalSchedule(
    semesterId: 'friend:${snapshot.friendId}:${document.semesterKey}',
    semesterLabel: document.semesterLabel,
    entries: [
      for (final course in document.courses)
        AcademicPersonalScheduleEntry(
          sourceId: course.id,
          courseSequence: course.id,
          courseCode: '',
          courseName: course.name,
          teacher: course.teacher,
          location: course.location,
          weekday: course.weekday,
          startPeriod: course.startPeriod,
          endPeriod: course.endPeriod,
          weeksText: friendScheduleWeeksText(
            course.weeks,
            course.practiceWeeks,
          ),
          weeks: course.weeks,
          practiceWeeks: course.practiceWeeks,
        ),
    ],
    maxWeek: document.calendar.maxWeek,
    fetchedAt: document.exportedAt,
  );
}

/// Bell schedule carried by the snapshot, so a friend's periods render with the
/// sender's own times instead of the receiver's campus setting.
TeachingSchedule friendScheduleTeachingSchedule(
  FriendScheduleCalendar calendar,
) => TeachingSchedule(
  // `mode` is not used for rendering; periods come from the snapshot.
  mode: TeachingScheduleMode.weishui,
  periods: [
    for (final period in calendar.periods)
      TeachingPeriodTime(
        period: period.period,
        startMinute: period.startMinute,
        endMinute: period.endMinute,
      ),
  ],
);

/// Calendar and bell schedule used together by the read-only friend view.
class FriendScheduleViewContext {
  FriendScheduleViewContext(this.calendar, DateTime now)
    : _today = DateTime(now.year, now.month, now.day);

  final FriendScheduleCalendar calendar;
  final DateTime _today;

  TeachingSchedule get teachingSchedule =>
      friendScheduleTeachingSchedule(calendar);

  DateTime? weekStart(int week) =>
      week < 1 || week > calendar.maxWeek ? null : calendar.weekStart(week);

  int get currentWeek {
    if (_today.isBefore(calendar.weekStart(1))) return 1;
    return calendar.weekForDate(_today) ?? calendar.maxWeek;
  }

  String? get weekNotice {
    if (_today.isBefore(calendar.weekStart(1))) {
      return '该学期尚未开始，当前显示第 1 周';
    }
    final end = calendar
        .weekStart(calendar.maxWeek)
        .add(const Duration(days: 7));
    if (!_today.isBefore(end)) {
      return '该学期已结束，当前显示第 ${calendar.maxWeek} 周';
    }
    return null;
  }

  /// Banner text tailored to the currently viewed page so swiping to another
  /// week or "all weeks" never falsely claims "currently showing week 1/N".
  String? weekNoticeForSelectedWeek(int? selectedWeek) {
    if (_today.isBefore(calendar.weekStart(1))) {
      return selectedWeek == 1 ? '该学期尚未开始 · 当前第 1 周' : '该学期尚未开始';
    }
    final end = calendar
        .weekStart(calendar.maxWeek)
        .add(const Duration(days: 7));
    if (!_today.isBefore(end)) {
      return selectedWeek == calendar.maxWeek
          ? '该学期已结束 · 当前第 ${calendar.maxWeek} 周'
          : '该学期已结束';
    }
    return null;
  }
}

/// Human-readable week label for the read-only detail sheet.
String friendScheduleWeeksText(
  List<int> weeks,
  List<int> practiceWeeks,
) {
  if (weeks.isEmpty && practiceWeeks.isEmpty) return '每周';
  final parts = <String>[];
  if (weeks.isNotEmpty) parts.add('${_weekRanges(weeks)}周');
  if (practiceWeeks.isNotEmpty) {
    parts.add('实践周 ${_weekRanges(practiceWeeks)}');
  }
  return parts.join('；');
}

String _weekRanges(List<int> values) {
  final sorted = values.toSet().toList()..sort();
  if (sorted.isEmpty) return '';
  final ranges = <String>[];
  var start = sorted.first;
  var previous = start;
  for (final value in sorted.skip(1)) {
    if (value == previous + 1) {
      previous = value;
      continue;
    }
    ranges.add(start == previous ? '$start' : '$start-$previous');
    start = previous = value;
  }
  ranges.add(start == previous ? '$start' : '$start-$previous');
  return ranges.join('、');
}
