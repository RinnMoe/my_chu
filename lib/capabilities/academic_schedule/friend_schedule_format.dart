import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../east8_time.dart';

/// Wire identity of a self-contained friend timetable snapshot.
///
/// The format is deliberately self-contained: it carries its own calendar and
/// bell schedule so a receiver never has to consult its own academic calendar
/// to render the sender's weeks.
const String friendScheduleFormatId = 'mychu.schedule';
const int friendScheduleSchemaVersion = 1;
const String friendScheduleTimezone = 'Asia/Shanghai';

/// Storage layout. This namespace is intentionally separate from every
/// account-scoped cache so friend data survives login, logout and account
/// replacement.
const String friendScheduleStorageDirectory = 'friend_schedules';
const String friendScheduleIndexFileName = 'index.json';
const String friendScheduleIndexBackupFileName = 'index.json.bak';
const String friendScheduleTombstoneFileName = 'tombstones.json';
const int friendScheduleIndexSchemaVersion = 1;

/// Device-level preference keys. None of them accepts an account key.
const String friendScheduleLastSourceKey = 'friends.v1.last_source';

/// Account-scoped share identity metadata. This is a random opaque token, not a
/// credential; it is stored per campus account so a reinstall or account change
/// is visible as a new source instead of silently inheriting an old identity.
String friendScheduleShareSourceKey(String accountKey) =>
    'friends.v1.share_source.$accountKey';

/// Hard limits. Values marked provisional are revisited once real exports are
/// measured; they are centralized here so the validator, store and UI agree.
class FriendScheduleLimits {
  const FriendScheduleLimits._();

  /// Whole-document byte ceiling, checked before any parsing.
  static const int maxDocumentBytes = 1024 * 1024;

  static const int maxCourses = 1000;

  /// `TeachingPeriodTime` asserts `period <= 11`; a friend file cannot carry a
  /// bell schedule the app cannot represent.
  static const int maxPeriods = 11;

  static const int minMaxWeek = 1;
  static const int maxMaxWeek = 30;

  static const int maxSemesterLabelLength = 60;
  static const int maxSemesterKeyLength = 64;
  static const int maxCourseNameLength = 100;
  static const int maxTeacherLength = 100;
  static const int maxLocationLength = 100;
  static const int maxFriendNameLength = 40;
  static const int maxSourceIdLength = 64;
  static const int maxCourseIdLength = 32;

  /// Provisional storage budgets. Reaching them prompts management instead of
  /// silently evicting user data.
  static const int maxFriends = 30;
  static const int maxSemestersPerFriend = 12;
  static const int maxTotalSnapshotBytes = 32 * 1024 * 1024;
}

/// One bell-schedule entry. Minutes are minutes after local midnight.
class FriendSchedulePeriod {
  const FriendSchedulePeriod({
    required this.period,
    required this.startMinute,
    required this.endMinute,
  });

  final int period;
  final int startMinute;
  final int endMinute;

  String get startText => _formatMinute(startMinute);
  String get endText => _formatMinute(endMinute);

  Map<String, dynamic> toJson() => {
    'period': period,
    'start': startText,
    'end': endText,
  };

  @override
  bool operator ==(Object other) =>
      other is FriendSchedulePeriod &&
      other.period == period &&
      other.startMinute == startMinute &&
      other.endMinute == endMinute;

  @override
  int get hashCode => Object.hash(period, startMinute, endMinute);

  static String _formatMinute(int minute) {
    String two(int value) => value.toString().padLeft(2, '0');
    return '${two(minute ~/ 60)}:${two(minute % 60)}';
  }
}

/// Calendar facts that travel with the courses.
class FriendScheduleCalendar {
  const FriendScheduleCalendar({
    required this.firstWeekMonday,
    required this.timezone,
    required this.maxWeek,
    required this.periods,
  });

  /// Date-only wall clock for the Monday of teaching week 1.
  final DateTime firstWeekMonday;
  final String timezone;
  final int maxWeek;
  final List<FriendSchedulePeriod> periods;

  int get periodCount => periods.length;

  FriendSchedulePeriod? period(int number) {
    if (number < 1 || number > periods.length) return null;
    return periods[number - 1];
  }

  /// Monday of [week], derived only from this calendar.
  DateTime weekStart(int week) => _addDays(firstWeekMonday, (week - 1) * 7);

  /// Teaching week that contains [date], or null when the date falls outside
  /// this calendar's range.
  int? weekForDate(DateTime date) {
    final days = _daysBetween(firstWeekMonday, date);
    if (days < 0) return null;
    final week = days ~/ 7 + 1;
    if (week > maxWeek) return null;
    return week;
  }

  Map<String, dynamic> toJson() => {
    'firstWeekMonday': formatFriendScheduleDate(firstWeekMonday),
    'timezone': timezone,
    'maxWeek': maxWeek,
    'periods': [for (final period in periods) period.toJson()],
  };

  @override
  bool operator ==(Object other) =>
      other is FriendScheduleCalendar &&
      other.firstWeekMonday == firstWeekMonday &&
      other.timezone == timezone &&
      other.maxWeek == maxWeek &&
      _listEquals(other.periods, periods);

  @override
  int get hashCode => Object.hash(
    firstWeekMonday,
    timezone,
    maxWeek,
    Object.hashAll(periods),
  );
}

/// One course block in the shared file.
class FriendScheduleCourse {
  const FriendScheduleCourse({
    required this.id,
    required this.name,
    required this.weekday,
    required this.startPeriod,
    required this.endPeriod,
    required this.weeks,
    this.practiceWeeks = const [],
    this.teacher = '',
    this.location = '',
  });

  /// Local opaque identifier used for cell identity only. It is generated at
  /// export time and is not part of the content digest.
  final String id;
  final String name;
  final int weekday;
  final int startPeriod;
  final int endPeriod;
  final List<int> weeks;
  final List<int> practiceWeeks;
  final String teacher;
  final String location;

  /// Empty [weeks] and [practiceWeeks] mean "every teaching week", matching
  /// [AcademicPersonalScheduleEntry.isVisibleInWeek].
  bool occursInWeek(int week) {
    if (weeks.isEmpty && practiceWeeks.isEmpty) return true;
    return weeks.contains(week) || practiceWeeks.contains(week);
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'weekday': weekday,
    'startPeriod': startPeriod,
    'endPeriod': endPeriod,
    'weeks': weeks,
    if (practiceWeeks.isNotEmpty) 'practiceWeeks': practiceWeeks,
    if (teacher.isNotEmpty) 'teacher': teacher,
    if (location.isNotEmpty) 'location': location,
  };

  @override
  bool operator ==(Object other) =>
      other is FriendScheduleCourse &&
      other.id == id &&
      other.name == name &&
      other.weekday == weekday &&
      other.startPeriod == startPeriod &&
      other.endPeriod == endPeriod &&
      _listEquals(other.weeks, weeks) &&
      _listEquals(other.practiceWeeks, practiceWeeks) &&
      other.teacher == teacher &&
      other.location == location;

  @override
  int get hashCode => Object.hash(
    id,
    name,
    weekday,
    startPeriod,
    endPeriod,
    Object.hashAll(weeks),
    Object.hashAll(practiceWeeks),
    teacher,
    location,
  );
}

/// A validated friend schedule document.
class FriendScheduleDocument {
  const FriendScheduleDocument({
    required this.sourceId,
    required this.exportedAt,
    required this.semesterKey,
    required this.semesterLabel,
    required this.calendar,
    required this.courses,
  });

  /// Random opaque share-source token. Never derived from a student number,
  /// device identifier or account digest, and never proof of identity.
  final String sourceId;

  /// Absolute instant; serialized as an East-8 wall clock with offset.
  final DateTime exportedAt;

  /// Sender-side semester identity. Never rewritten by the receiver.
  final String semesterKey;
  final String semesterLabel;
  final FriendScheduleCalendar calendar;
  final List<FriendScheduleCourse> courses;

  int get courseCount => courses.length;

  Map<String, dynamic> toJson() => {
    'format': friendScheduleFormatId,
    'schemaVersion': friendScheduleSchemaVersion,
    'sourceId': sourceId,
    'exportedAt': formatFriendScheduleInstant(exportedAt),
    'semesterKey': semesterKey,
    'semesterLabel': semesterLabel,
    'calendar': calendar.toJson(),
    'courses': [for (final course in courses) course.toJson()],
  };
}

/// A snapshot as persisted on disk: the validated document plus local-only
/// bookkeeping that is never re-exported.
class FriendScheduleSnapshot {
  const FriendScheduleSnapshot({
    required this.document,
    required this.friendId,
    required this.importedAt,
  });

  final FriendScheduleDocument document;
  final String friendId;
  final DateTime importedAt;
}

/// Serializes a validated document. Compact JSON keeps payloads well inside
/// the byte ceiling for realistic timetables.
String encodeFriendSchedule(FriendScheduleDocument document) =>
    jsonEncode(document.toJson());

/// Stable content digest used only for duplicate detection.
///
/// The projection intentionally excludes the random course ids and the share
/// source, so two exports of the same timetable from two installs compare
/// equal. Duplicate course blocks are preserved in the projection so a
/// genuinely repeated block is not collapsed.
String friendScheduleContentDigest(FriendScheduleDocument document) {
  final courses = [...document.courses]..sort(_compareCourseContent);
  final projection = <String, Object?>{
    'calendar': <String, Object?>{
      'firstWeekMonday': formatFriendScheduleDate(document.calendar.firstWeekMonday),
      'timezone': document.calendar.timezone,
      'maxWeek': document.calendar.maxWeek,
      'periods': [
        for (final period in document.calendar.periods)
          <int>[period.period, period.startMinute, period.endMinute],
      ],
    },
    'courses': [
      for (final course in courses)
        <Object?>[
          course.name,
          course.weekday,
          course.startPeriod,
          course.endPeriod,
          [...course.weeks]..sort(),
          [...course.practiceWeeks]..sort(),
          course.teacher,
          course.location,
        ],
    ],
  };
  return sha256.convert(utf8.encode(jsonEncode(projection))).toString();
}

/// Deterministic ordering used by both the digest and the encoder.
int _compareCourseContent(FriendScheduleCourse left, FriendScheduleCourse right) {
  var result = left.weekday.compareTo(right.weekday);
  if (result != 0) return result;
  result = left.startPeriod.compareTo(right.startPeriod);
  if (result != 0) return result;
  result = left.endPeriod.compareTo(right.endPeriod);
  if (result != 0) return result;
  result = left.name.compareTo(right.name);
  if (result != 0) return result;
  result = left.teacher.compareTo(right.teacher);
  if (result != 0) return result;
  result = left.location.compareTo(right.location);
  if (result != 0) return result;
  result = left.weeks.join(',').compareTo(right.weeks.join(','));
  if (result != 0) return result;
  return left.practiceWeeks.join(',').compareTo(right.practiceWeeks.join(','));
}

/// Sorts courses into the canonical wire order.
List<FriendScheduleCourse> sortFriendScheduleCourses(
  Iterable<FriendScheduleCourse> courses,
) {
  final sorted = [...courses]..sort(_compareCourseContent);
  return List<FriendScheduleCourse>.unmodifiable(sorted);
}

/// Random opaque token, base64url without padding.
String friendScheduleRandomToken({int bytes = 16}) {
  final random = Random.secure();
  final buffer = List<int>.generate(bytes, (_) => random.nextInt(256));
  return base64UrlEncode(buffer).replaceAll('=', '');
}

/// Normalizes a sender-side semester identity into the wire charset.
///
/// Returns an empty string when nothing usable remains; callers must then fall
/// back to another stable sender-side value instead of inventing one.
String friendScheduleSemesterKey(String raw) {
  final cleaned = raw
      .trim()
      .replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '_')
      .replaceAll(RegExp(r'^_+|_+$'), '');
  if (cleaned.isEmpty) return '';
  return cleaned.length <= FriendScheduleLimits.maxSemesterKeyLength
      ? cleaned
      : cleaned.substring(0, FriendScheduleLimits.maxSemesterKeyLength);
}

/// `YYYY-MM-DD` for a date-only wall clock.
String formatFriendScheduleDate(DateTime value) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${value.year.toString().padLeft(4, '0')}-'
      '${two(value.month)}-${two(value.day)}';
}

/// East-8 wall clock with an explicit `+08:00` offset.
String formatFriendScheduleInstant(DateTime instant) {
  final wall = instant.toUtc().add(east8Offset);
  String two(int v) => v.toString().padLeft(2, '0');
  return '${formatFriendScheduleDate(wall)}T'
      '${two(wall.hour)}:${two(wall.minute)}:${two(wall.second)}+08:00';
}

/// East-8 wall clock for display: `YYYY-MM-DD HH:mm`.
String formatFriendScheduleDisplayTime(DateTime instant) {
  final wall = instant.toUtc().add(east8Offset);
  String two(int v) => v.toString().padLeft(2, '0');
  return '${formatFriendScheduleDate(wall)} '
      '${two(wall.hour)}:${two(wall.minute)}';
}

DateTime _addDays(DateTime date, int days) {
  final base = DateTime.utc(date.year, date.month, date.day);
  final shifted = base.add(Duration(days: days));
  return DateTime(shifted.year, shifted.month, shifted.day);
}

int _daysBetween(DateTime from, DateTime to) {
  final start = DateTime.utc(from.year, from.month, from.day);
  final end = DateTime.utc(to.year, to.month, to.day);
  return end.difference(start).inDays;
}

bool _listEquals<T>(List<T> left, List<T> right) {
  if (identical(left, right)) return true;
  if (left.length != right.length) return false;
  for (var index = 0; index < left.length; index++) {
    if (left[index] != right[index]) return false;
  }
  return true;
}
