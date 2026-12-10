import 'dart:convert';

import 'friend_schedule_format.dart';

/// Why a candidate document was rejected.
///
/// The kind is safe to map to a user-facing message; [FriendScheduleRejection.detail]
/// is developer-facing only and must never include file content, paths or names.
enum FriendScheduleRejectionKind {
  tooLarge,
  notUtf8,
  malformedJson,
  unsupportedFormat,
  unsupportedVersion,
  invalidSourceId,
  invalidText,
  invalidExportedAt,
  invalidSemester,
  invalidCalendar,
  invalidCourse,
  duplicateCourseId,
  tooManyCourses,
}

class FriendScheduleRejection {
  const FriendScheduleRejection(this.kind, this.detail);

  final FriendScheduleRejectionKind kind;
  final String detail;

  @override
  String toString() => 'FriendScheduleRejection(${kind.name}: $detail)';
}

/// Result of validating one candidate document.
class FriendScheduleValidation {
  const FriendScheduleValidation.valid(FriendScheduleDocument this.document)
    : rejection = null;

  const FriendScheduleValidation.invalid(FriendScheduleRejection this.rejection)
    : document = null;

  final FriendScheduleDocument? document;
  final FriendScheduleRejection? rejection;

  bool get isValid => document != null;
}

class _Reject implements Exception {
  const _Reject(this.kind, this.detail);

  final FriendScheduleRejectionKind kind;
  final String detail;
}

final RegExp _controlCharacters = RegExp(r'[\u0000-\u001F\u007F]');
final RegExp _datePattern = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$');
final RegExp _instantPattern = RegExp(
  r'^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d{1,6}))?(Z|[+-]\d{2}:\d{2})$',
);
final RegExp _clockPattern = RegExp(r'^([01]\d|2[0-3]):([0-5]\d)$');
final RegExp _tokenPattern = RegExp(r'^[A-Za-z0-9_-]+$');
final RegExp _semesterKeyPattern = RegExp(r'^[A-Za-z0-9._-]+$');

/// Validates raw document bytes.
///
/// Order matters: the byte ceiling is enforced before decoding, so an
/// oversized or hostile payload is never expanded into memory.
FriendScheduleValidation validateFriendScheduleBytes(List<int> bytes) {
  if (bytes.length > FriendScheduleLimits.maxDocumentBytes) {
    return const FriendScheduleValidation.invalid(
      FriendScheduleRejection(
        FriendScheduleRejectionKind.tooLarge,
        'bytes=${FriendScheduleLimits.maxDocumentBytes}+',
      ),
    );
  }
  late final String text;
  try {
    text = utf8.decode(bytes, allowMalformed: false);
  } on FormatException {
    return const FriendScheduleValidation.invalid(
      FriendScheduleRejection(
        FriendScheduleRejectionKind.notUtf8,
        'invalid utf8',
      ),
    );
  }
  if (text.isNotEmpty && text.codeUnitAt(0) == 0xFEFF) {
    return const FriendScheduleValidation.invalid(
      FriendScheduleRejection(
        FriendScheduleRejectionKind.malformedJson,
        'bom',
      ),
    );
  }
  late final Object? decoded;
  try {
    decoded = jsonDecode(text);
  } on FormatException {
    return const FriendScheduleValidation.invalid(
      FriendScheduleRejection(
        FriendScheduleRejectionKind.malformedJson,
        'invalid json',
      ),
    );
  }
  return validateFriendScheduleJson(decoded);
}

/// Validates an already decoded JSON value.
///
/// Used both for received documents and for snapshots read back from disk, so persisted
/// data is never trusted without passing the same rules as an import.
FriendScheduleValidation validateFriendScheduleJson(Object? json) {
  try {
    final document = _readDocument(json);
    return FriendScheduleValidation.valid(document);
  } on _Reject catch (rejection) {
    return FriendScheduleValidation.invalid(
      FriendScheduleRejection(rejection.kind, rejection.detail),
    );
  }
}

FriendScheduleDocument _readDocument(Object? json) {
  if (json is! Map) {
    throw const _Reject(FriendScheduleRejectionKind.malformedJson, 'root');
  }
  final map = json;

  final format = map['format'];
  if (format is! String || format != friendScheduleFormatId) {
    throw const _Reject(
      FriendScheduleRejectionKind.unsupportedFormat,
      'format',
    );
  }
  final version = map['schemaVersion'];
  if (version is! int) {
    throw const _Reject(
      FriendScheduleRejectionKind.unsupportedVersion,
      'schemaVersion type',
    );
  }
  if (version != friendScheduleSchemaVersion) {
    throw _Reject(
      FriendScheduleRejectionKind.unsupportedVersion,
      'schemaVersion=$version',
    );
  }

  final sourceId = _requiredToken(
    map['sourceId'],
    'sourceId',
    maxLength: FriendScheduleLimits.maxSourceIdLength,
  );
  final exportedAt = _requiredInstant(map['exportedAt'], 'exportedAt');

  final semesterKey = _requiredSemesterKey(map['semesterKey']);
  final semesterLabel = _requiredText(
    map['semesterLabel'],
    'semesterLabel',
    maxLength: FriendScheduleLimits.maxSemesterLabelLength,
  );

  final calendar = _readCalendar(map['calendar']);
  final courses = _readCourses(map['courses'], calendar);

  return FriendScheduleDocument(
    sourceId: sourceId,
    exportedAt: exportedAt,
    semesterKey: semesterKey,
    semesterLabel: semesterLabel,
    calendar: calendar,
    courses: sortFriendScheduleCourses(courses),
  );
}

FriendScheduleCalendar _readCalendar(Object? raw) {
  if (raw is! Map) {
    throw const _Reject(
      FriendScheduleRejectionKind.invalidCalendar,
      'calendar type',
    );
  }
  final firstWeekMonday = _requiredDate(
    raw['firstWeekMonday'],
    'calendar.firstWeekMonday',
  );
  if (firstWeekMonday.weekday != DateTime.monday) {
    throw const _Reject(
      FriendScheduleRejectionKind.invalidCalendar,
      'firstWeekMonday not monday',
    );
  }
  final timezone = raw['timezone'];
  if (timezone is! String || timezone != friendScheduleTimezone) {
    throw const _Reject(
      FriendScheduleRejectionKind.invalidCalendar,
      'timezone',
    );
  }
  final maxWeek = raw['maxWeek'];
  if (maxWeek is! int ||
      maxWeek < FriendScheduleLimits.minMaxWeek ||
      maxWeek > FriendScheduleLimits.maxMaxWeek) {
    throw const _Reject(
      FriendScheduleRejectionKind.invalidCalendar,
      'maxWeek',
    );
  }

  final rawPeriods = raw['periods'];
  if (rawPeriods is! List ||
      rawPeriods.isEmpty ||
      rawPeriods.length > FriendScheduleLimits.maxPeriods) {
    throw const _Reject(
      FriendScheduleRejectionKind.invalidCalendar,
      'periods length',
    );
  }
  final periods = <FriendSchedulePeriod>[];
  for (var index = 0; index < rawPeriods.length; index++) {
    final entry = rawPeriods[index];
    if (entry is! Map) {
      throw const _Reject(
        FriendScheduleRejectionKind.invalidCalendar,
        'period type',
      );
    }
    final period = entry['period'];
    if (period is! int || period != index + 1) {
      throw const _Reject(
        FriendScheduleRejectionKind.invalidCalendar,
        'period order',
      );
    }
    final start = _requiredClock(entry['start'], 'period.start');
    final end = _requiredClock(entry['end'], 'period.end');
    if (start >= end) {
      throw const _Reject(
        FriendScheduleRejectionKind.invalidCalendar,
        'period range',
      );
    }
    if (periods.isNotEmpty && start < periods.last.endMinute) {
      throw const _Reject(
        FriendScheduleRejectionKind.invalidCalendar,
        'period overlap',
      );
    }
    periods.add(
      FriendSchedulePeriod(period: period, startMinute: start, endMinute: end),
    );
  }

  return FriendScheduleCalendar(
    firstWeekMonday: firstWeekMonday,
    timezone: timezone,
    maxWeek: maxWeek,
    periods: List<FriendSchedulePeriod>.unmodifiable(periods),
  );
}

List<FriendScheduleCourse> _readCourses(
  Object? raw,
  FriendScheduleCalendar calendar,
) {
  if (raw is! List) {
    throw const _Reject(
      FriendScheduleRejectionKind.invalidCourse,
      'courses type',
    );
  }
  if (raw.length > FriendScheduleLimits.maxCourses) {
    throw const _Reject(
      FriendScheduleRejectionKind.tooManyCourses,
      'courses length',
    );
  }
  final courses = <FriendScheduleCourse>[];
  final ids = <String>{};
  for (final entry in raw) {
    if (entry is! Map) {
      throw const _Reject(
        FriendScheduleRejectionKind.invalidCourse,
        'course type',
      );
    }
    final id = _requiredToken(
      entry['id'],
      'course.id',
      maxLength: FriendScheduleLimits.maxCourseIdLength,
    );
    if (!ids.add(id)) {
      throw const _Reject(
        FriendScheduleRejectionKind.duplicateCourseId,
        'course.id',
      );
    }
    final name = _requiredText(
      entry['name'],
      'course.name',
      maxLength: FriendScheduleLimits.maxCourseNameLength,
    );
    final weekday = entry['weekday'];
    if (weekday is! int || weekday < 1 || weekday > 7) {
      throw const _Reject(
        FriendScheduleRejectionKind.invalidCourse,
        'course.weekday',
      );
    }
    final startPeriod = entry['startPeriod'];
    final endPeriod = entry['endPeriod'];
    if (startPeriod is! int ||
        endPeriod is! int ||
        startPeriod < 1 ||
        endPeriod > calendar.periodCount ||
        endPeriod < startPeriod) {
      throw const _Reject(
        FriendScheduleRejectionKind.invalidCourse,
        'course.periods',
      );
    }
    final weeks = _readWeekList(
      entry['weeks'],
      calendar.maxWeek,
      required: true,
    );
    final practiceWeeks = _readWeekList(
      entry['practiceWeeks'],
      calendar.maxWeek,
      required: false,
    );
    final teacher = _optionalText(
      entry['teacher'],
      'course.teacher',
      maxLength: FriendScheduleLimits.maxTeacherLength,
    );
    final location = _optionalText(
      entry['location'],
      'course.location',
      maxLength: FriendScheduleLimits.maxLocationLength,
    );
    courses.add(
      FriendScheduleCourse(
        id: id,
        name: name,
        weekday: weekday,
        startPeriod: startPeriod,
        endPeriod: endPeriod,
        weeks: weeks,
        practiceWeeks: practiceWeeks,
        teacher: teacher,
        location: location,
      ),
    );
  }
  return courses;
}

List<int> _readWeekList(
  Object? raw,
  int maxWeek, {
  required bool required,
}) {
  if (raw == null) {
    if (required) {
      throw const _Reject(
        FriendScheduleRejectionKind.invalidCourse,
        'course.weeks missing',
      );
    }
    return const <int>[];
  }
  if (raw is! List) {
    throw const _Reject(
      FriendScheduleRejectionKind.invalidCourse,
      'course.weeks type',
    );
  }
  final seen = <int>{};
  final weeks = <int>[];
  for (final value in raw) {
    if (value is! int || value < 1 || value > maxWeek) {
      throw const _Reject(
        FriendScheduleRejectionKind.invalidCourse,
        'course.weeks value',
      );
    }
    if (!seen.add(value)) {
      throw const _Reject(
        FriendScheduleRejectionKind.invalidCourse,
        'course.weeks duplicate',
      );
    }
    weeks.add(value);
  }
  weeks.sort();
  return List<int>.unmodifiable(weeks);
}

String _requiredToken(
  Object? raw,
  String field, {
  required int maxLength,
}) {
  if (raw is! String) {
    throw _Reject(FriendScheduleRejectionKind.invalidSourceId, field);
  }
  final value = raw.trim();
  if (value.isEmpty ||
      value.length > maxLength ||
      !_tokenPattern.hasMatch(value)) {
    throw _Reject(FriendScheduleRejectionKind.invalidSourceId, field);
  }
  return value;
}

String _requiredSemesterKey(Object? raw) {
  if (raw is! String) {
    throw const _Reject(
      FriendScheduleRejectionKind.invalidSemester,
      'semesterKey',
    );
  }
  final value = raw.trim();
  if (value.isEmpty ||
      value.length > FriendScheduleLimits.maxSemesterKeyLength ||
      !_semesterKeyPattern.hasMatch(value)) {
    throw const _Reject(
      FriendScheduleRejectionKind.invalidSemester,
      'semesterKey',
    );
  }
  return value;
}

String _requiredText(
  Object? raw,
  String field, {
  required int maxLength,
}) {
  final value = _optionalText(raw, field, maxLength: maxLength);
  if (value.isEmpty) {
    throw _Reject(FriendScheduleRejectionKind.invalidText, field);
  }
  return value;
}

String _optionalText(
  Object? raw,
  String field, {
  required int maxLength,
}) {
  if (raw == null) return '';
  if (raw is! String) {
    throw _Reject(FriendScheduleRejectionKind.invalidText, field);
  }
  final value = raw.trim();
  if (value.isEmpty) return '';
  if (value.runes.length > maxLength) {
    throw _Reject(FriendScheduleRejectionKind.invalidText, field);
  }
  if (_controlCharacters.hasMatch(value)) {
    throw _Reject(FriendScheduleRejectionKind.invalidText, field);
  }
  return value;
}

DateTime _requiredDate(Object? raw, String field) {
  if (raw is! String) {
    throw const _Reject(
      FriendScheduleRejectionKind.invalidCalendar,
      'date type',
    );
  }
  final match = _datePattern.firstMatch(raw);
  if (match == null) {
    throw const _Reject(
      FriendScheduleRejectionKind.invalidCalendar,
      'date format',
    );
  }
  final year = int.parse(match.group(1)!);
  final month = int.parse(match.group(2)!);
  final day = int.parse(match.group(3)!);
  final utc = DateTime.utc(year, month, day);
  if (utc.year != year || utc.month != month || utc.day != day) {
    throw const _Reject(
      FriendScheduleRejectionKind.invalidCalendar,
      'date overflow',
    );
  }
  return DateTime(year, month, day);
}

DateTime _requiredInstant(Object? raw, String field) {
  if (raw is! String) {
    throw const _Reject(
      FriendScheduleRejectionKind.invalidExportedAt,
      'instant type',
    );
  }
  final match = _instantPattern.firstMatch(raw);
  if (match == null) {
    throw const _Reject(
      FriendScheduleRejectionKind.invalidExportedAt,
      'instant format',
    );
  }
  final year = int.parse(match.group(1)!);
  final month = int.parse(match.group(2)!);
  final day = int.parse(match.group(3)!);
  final hour = int.parse(match.group(4)!);
  final minute = int.parse(match.group(5)!);
  final second = int.parse(match.group(6)!);
  if (hour > 23 || minute > 59 || second > 59) {
    throw const _Reject(
      FriendScheduleRejectionKind.invalidExportedAt,
      'instant range',
    );
  }
  final utc = DateTime.utc(year, month, day, hour, minute, second);
  if (utc.year != year || utc.month != month || utc.day != day) {
    throw const _Reject(
      FriendScheduleRejectionKind.invalidExportedAt,
      'instant overflow',
    );
  }
  final zone = match.group(8)!;
  var offsetMinutes = 0;
  if (zone != 'Z') {
    final offsetMatch = RegExp(r'^([+-])(\d{2}):(\d{2})$').firstMatch(zone)!;
    final sign = offsetMatch.group(1) == '-' ? -1 : 1;
    final offsetHours = int.parse(offsetMatch.group(2)!);
    final offsetMins = int.parse(offsetMatch.group(3)!);
    if (offsetHours > 14 || offsetMins > 59 || (offsetHours == 14 && offsetMins > 0)) {
      throw const _Reject(
        FriendScheduleRejectionKind.invalidExportedAt,
        'instant offset',
      );
    }
    offsetMinutes = sign * (offsetHours * 60 + offsetMins);
  }
  return utc.subtract(Duration(minutes: offsetMinutes));
}

int _requiredClock(Object? raw, String field) {
  if (raw is! String) {
    throw const _Reject(
      FriendScheduleRejectionKind.invalidCalendar,
      'clock type',
    );
  }
  final match = _clockPattern.firstMatch(raw);
  if (match == null) {
    throw const _Reject(
      FriendScheduleRejectionKind.invalidCalendar,
      'clock format',
    );
  }
  return int.parse(match.group(1)!) * 60 + int.parse(match.group(2)!);
}
