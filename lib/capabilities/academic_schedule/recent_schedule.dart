import 'dart:convert';

import '../east8_time.dart';
import '../../apps/academic_affairs/academic_affairs_models.dart';
import '../../apps/academic_calendar/academic_calendar_models.dart';
import '../../services/teaching_schedule_service.dart';
import 'academic_schedule_utils.dart';

String recentScheduleDate(DateTime date) =>
    '${date.year.toString().padLeft(4, '0')}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';

enum RecentScheduleSource { roomis, roomisCache, academic, unavailable }

/// A dated occurrence, independent of the editable semester timetable.
class RecentCourse {
  final String id;
  final String name;
  final String location;
  final DateTime start;
  final DateTime end;
  final int? startPeriod;
  final int? endPeriod;
  final String? academicEntryKey;

  const RecentCourse({
    required this.id,
    required this.name,
    required this.location,
    required this.start,
    required this.end,
    this.startPeriod,
    this.endPeriod,
    this.academicEntryKey,
  });

  String get timeLabel => '${_time(start)}–${_time(end)}';
  String get periodLabel =>
      startPeriod == null
          ? ''
          : startPeriod == endPeriod
          ? '第$startPeriod节'
          : '第$startPeriod–$endPeriod节';
  bool get isFirstPeriod => startPeriod == 1;
  String get earlyClassKey => academicEntryKey ?? id;

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'location': location,
    'start': east8WallClockToUtcInstant(start).toIso8601String(),
    'end': east8WallClockToUtcInstant(end).toIso8601String(),
    'startPeriod': startPeriod,
    'endPeriod': endPeriod,
  };

  factory RecentCourse.fromJson(Map<String, dynamic> json) {
    final start = parseEast8(json['start'] as String?);
    final end = parseEast8(json['end'] as String?);
    final id = json['id'];
    final name = json['name'];
    final location = json['location'];
    final begin = json['startPeriod'];
    final finish = json['endPeriod'];
    if (start == null ||
        end == null ||
        !end.isAfter(start) ||
        id is! String ||
        id.isEmpty ||
        name is! String ||
        name.trim().isEmpty ||
        location is! String ||
        (begin != null && (begin is! int || begin < 1)) ||
        (finish != null &&
            (finish is! int || begin == null || finish < begin)) ||
        ((begin == null) != (finish == null))) {
      throw const FormatException('近期课程数据无效');
    }
    return RecentCourse(
      id: id,
      name: name.trim(),
      location: location,
      start: start,
      end: end,
      startPeriod: begin as int?,
      endPeriod: finish as int?,
    );
  }
}

/// Group adjacent periods for compact presentation, without modifying the
/// independently cached occurrences used by reminders and live activities.
List<RecentCourse> groupRecentCourseRows(Iterable<RecentCourse> courses) {
  final sorted = courses.toList()..sort((a, b) => a.start.compareTo(b.start));
  final rows = <RecentCourse>[];
  for (final course in sorted) {
    final previous = rows.lastOrNull;
    final gap = previous == null ? null : course.start.difference(previous.end);
    if (previous != null &&
        previous.name == course.name &&
        previous.location == course.location &&
        recentScheduleDate(previous.start) ==
            recentScheduleDate(course.start) &&
        previous.endPeriod != null &&
        course.startPeriod == previous.endPeriod! + 1 &&
        gap! >= Duration.zero &&
        gap <= const Duration(minutes: 30)) {
      rows[rows.length - 1] = RecentCourse(
        id: previous.id,
        name: previous.name,
        location: previous.location,
        start: previous.start,
        end: course.end,
        startPeriod: previous.startPeriod,
        endPeriod: course.endPeriod,
        academicEntryKey: previous.academicEntryKey,
      );
    } else {
      rows.add(course);
    }
  }
  return List.unmodifiable(rows);
}

String _time(DateTime date) =>
    '${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';

class RecentScheduleWindow {
  final String startDate;
  final String endDate;
  final DateTime fetchedAt;
  final List<RecentCourse> courses;

  RecentScheduleWindow({
    required this.startDate,
    required this.endDate,
    required this.fetchedAt,
    required List<RecentCourse> courses,
  }) : courses = List.unmodifiable(courses);

  bool covers(DateTime date) {
    final key = recentScheduleDate(date);
    return key.compareTo(startDate) >= 0 && key.compareTo(endDate) <= 0;
  }

  Map<String, dynamic> toJson() => {
    'startDate': startDate,
    'endDate': endDate,
    'fetchedAt': fetchedAt.toUtc().toIso8601String(),
    'courses': courses.map((course) => course.toJson()).toList(),
  };

  factory RecentScheduleWindow.fromJson(Map<String, dynamic> json) {
    final start = json['startDate'] as String;
    final end = json['endDate'] as String;
    final first = DateTime.parse(start);
    final last = DateTime.parse(end);
    if (recentScheduleDate(first) != start ||
        recentScheduleDate(last) != end ||
        last.difference(first).inDays != 6) {
      throw const FormatException('近期排程日期范围无效');
    }
    final courses =
        (json['courses'] as List)
            .map(
              (raw) =>
                  RecentCourse.fromJson(Map<String, dynamic>.from(raw as Map)),
            )
            .toList();
    if (courses.any(
      (course) =>
          recentScheduleDate(course.start).compareTo(start) < 0 ||
          recentScheduleDate(course.start).compareTo(end) > 0,
    )) {
      throw const FormatException('近期课程超出日期范围');
    }
    return RecentScheduleWindow(
      startDate: start,
      endDate: end,
      fetchedAt: DateTime.parse(json['fetchedAt'] as String).toUtc(),
      courses: courses,
    );
  }
}

RecentScheduleWindow parseRoomisSchedule(
  String body,
  DateTime today, {
  required DateTime fetchedAt,
}) {
  final decoded = jsonDecode(body);
  if (decoded is! List) throw const FormatException('ROOMIS 排程响应无效');
  final courses = <RecentCourse>[];
  final ids = <String>{};
  for (final raw in decoded) {
    if (raw is! Map) throw const FormatException('ROOMIS 排程条目无效');
    if (raw['eventType'] != 'TIMETABLE') {
      if (raw['eventType'] is! String) {
        throw const FormatException('ROOMIS 排程类型缺失');
      }
      continue;
    }
    final start = parseEast8(raw['start'] as String?);
    final end = parseEast8(raw['end'] as String?);
    final title = raw['title'];
    final id = raw['id'];
    if (start == null ||
        end == null ||
        !end.isAfter(start) ||
        title is! String ||
        title.trim().isEmpty ||
        (id is! String && id is! int) ||
        raw['date'] != recentScheduleDate(start)) {
      throw const FormatException('ROOMIS 课程字段无效');
    }
    final begin = raw['beginSlot'];
    final finish = raw['endSlot'];
    final validPeriods =
        begin is int && finish is int && begin > 0 && finish >= begin;
    final displayRoom = raw['spaceDisplayName'];
    final room =
        displayRoom is String && displayRoom.trim().isNotEmpty
            ? displayRoom
            : raw['spaceName'] ?? '';
    final places = <String>[];
    var place = raw['location'];
    for (var depth = 0; depth < 8 && place is Map; depth++) {
      if (place['name'] is String) places.add(place['name'] as String);
      place = place['parent'];
    }
    final location = [
      if (room is String) room,
      ...places,
    ].where((part) => part.trim().isNotEmpty).toSet().join(' · ');
    if (room is! String) throw const FormatException('ROOMIS 教室字段无效');
    final key = 'roomis:$id:${recentScheduleDate(start)}';
    if (!ids.add(key)) continue;
    courses.add(
      RecentCourse(
        id: key,
        name: title.trim(),
        location: location,
        start: start,
        end: end,
        startPeriod: validPeriods ? begin : null,
        endPeriod: validPeriods ? finish : null,
      ),
    );
  }
  courses.sort((a, b) => a.start.compareTo(b.start));
  return RecentScheduleWindow.fromJson(
    RecentScheduleWindow(
      startDate: recentScheduleDate(today),
      endDate: recentScheduleDate(today.add(const Duration(days: 6))),
      fetchedAt: fetchedAt,
      courses: courses,
    ).toJson(),
  );
}

class RecentScheduleEntryOverride {
  final AcademicPersonalScheduleEntry original;
  final AcademicPersonalScheduleEntry edited;

  const RecentScheduleEntryOverride({
    required this.original,
    required this.edited,
  });
}

class RecentScheduleUserEdits {
  final List<AcademicPersonalScheduleEntry> addedEntries;
  final List<AcademicPersonalScheduleEntry> deletedRemoteEntries;
  final List<RecentScheduleEntryOverride> overriddenRemoteEntries;

  const RecentScheduleUserEdits({
    this.addedEntries = const [],
    this.deletedRemoteEntries = const [],
    this.overriddenRemoteEntries = const [],
  });

  bool get isEmpty =>
      addedEntries.isEmpty &&
      deletedRemoteEntries.isEmpty &&
      overriddenRemoteEntries.isEmpty;
}

class RecentScheduleDay {
  final RecentScheduleSource source;
  final List<RecentCourse> courses;
  final DateTime? fetchedAt;
  const RecentScheduleDay(this.source, this.courses, {this.fetchedAt});
  bool get available => source != RecentScheduleSource.unavailable;
  String get sourceLabel => switch (source) {
    RecentScheduleSource.roomis => '',
    RecentScheduleSource.roomisCache => '课程待更新',
    RecentScheduleSource.academic => '课程可能未反映调休',
    RecentScheduleSource.unavailable => '课程暂不可用',
  };
}

/// ROOMIS has the dated changes. The semester timetable fills only lessons
/// absent from a non-empty ROOMIS day; an empty day remains authoritative.
/// Explicit [userEdits] (local additions, deletions and edits) are applied on
/// top so user-managed courses are preserved even on empty days or holidays.
RecentScheduleDay resolveRecentScheduleDay({
  required DateTime date,
  RecentScheduleWindow? window,
  bool fresh = false,
  AcademicPersonalSchedule? academic,
  CurrentTeachingWeek? teachingWeek,
  TeachingSchedule? teaching,
  bool holiday = false,
  RecentScheduleUserEdits? userEdits,
}) {
  final week =
      academic != null && teachingWeek != null && teaching != null
          ? scheduleWeekForDate(academic, teachingWeek, date)
          : null;
  final hasUserEdits = userEdits != null && !userEdits.isEmpty && week != null;
  final _PartitionedDayEdits? edits =
      hasUserEdits
          ? _partitionDayEdits(
            date: date,
            week: week,
            academic: academic!,
            userEdits: userEdits,
          )
          : null;

  if (window != null && window.covers(date)) {
    final roomisCourses =
        window.courses
            .where(
              (course) =>
                  recentScheduleDate(course.start) == recentScheduleDate(date),
            )
            .toList()
          ..sort((a, b) => a.start.compareTo(b.start));
    if (edits == null) {
      final courses =
          roomisCourses.isEmpty ||
                  academic == null ||
                  teachingWeek == null ||
                  teaching == null ||
                  holiday
              ? roomisCourses
              : supplementRecentCourses(
                roomisCourses,
                _academicCoursesForDate(date, academic, teachingWeek, teaching),
              );
      return RecentScheduleDay(
        fresh ? RecentScheduleSource.roomis : RecentScheduleSource.roomisCache,
        courses,
        fetchedAt: window.fetchedAt,
      );
    }

    final suppressedOriginals = <AcademicPersonalScheduleEntry>[
      ...edits.deletedToday,
      for (final item in edits.overriddenRemovedFromToday) item.original,
      for (final item in edits.overriddenMaterialSameDay) item.original,
    ];
    final untouchedNames = <String>{
      for (final entry in edits.untouchedToday)
        _normalizedCourseName(entry.displayName),
    };
    final suppressedNameCounts = <String, int>{};
    for (final entry in suppressedOriginals) {
      final key = _normalizedCourseName(entry.displayName);
      suppressedNameCounts[key] = (suppressedNameCounts[key] ?? 0) + 1;
    }
    bool isUniqueSuppressedName(AcademicPersonalScheduleEntry entry) {
      final key = _normalizedCourseName(entry.displayName);
      return !untouchedNames.contains(key) && suppressedNameCounts[key] == 1;
    }

    final matchedOverrideIndices = <int>{};
    final filteredRoomis = <RecentCourse>[];
    for (final rc in roomisCourses) {
      var suppressed = false;
      for (var i = 0; i < edits.overriddenMaterialSameDay.length; i++) {
        final orig = edits.overriddenMaterialSameDay[i].original;
        if (_roomisMatchesRemoteEntry(
          rc,
          orig,
          date,
          teaching!,
          uniqueNameAmongRemote: isUniqueSuppressedName(orig),
        )) {
          matchedOverrideIndices.add(i);
          suppressed = true;
        }
      }
      if (!suppressed) {
        for (final orig in [
          ...edits.deletedToday,
          for (final item in edits.overriddenRemovedFromToday) item.original,
        ]) {
          if (_roomisMatchesRemoteEntry(
            rc,
            orig,
            date,
            teaching!,
            uniqueNameAmongRemote: isUniqueSuppressedName(orig),
          )) {
            suppressed = true;
            break;
          }
        }
      }
      if (!suppressed) filteredRoomis.add(rc);
    }

    final activeTeaching = teaching!;
    final matchedOverrides = <RecentScheduleEntryOverride>[];
    final unmatchedOverrides = <RecentScheduleEntryOverride>[];
    for (var i = 0; i < edits.overriddenMaterialSameDay.length; i++) {
      if (matchedOverrideIndices.contains(i)) {
        matchedOverrides.add(edits.overriddenMaterialSameDay[i]);
      } else {
        unmatchedOverrides.add(edits.overriddenMaterialSameDay[i]);
      }
    }

    final result = <RecentCourse>[
      if (roomisCourses.isNotEmpty && !holiday)
        ...supplementRecentCourses(
          filteredRoomis,
          _entriesToRecentCourses(
            [
              ...edits.untouchedToday,
              for (final item in unmatchedOverrides) item.edited,
            ],
            date: date,
            week: edits.week,
            teaching: activeTeaching,
          ),
        )
      else
        ...filteredRoomis,
      ..._entriesToRecentCourses(
        [for (final item in matchedOverrides) item.edited],
        date: date,
        week: edits.week,
        teaching: activeTeaching,
      ),
      ..._entriesToRecentCourses(
        edits.addedToday,
        date: date,
        week: edits.week,
        teaching: activeTeaching,
        idPrefix: 'user',
      ),
    ];
    _sortRecentCourses(result);
    return RecentScheduleDay(
      fresh ? RecentScheduleSource.roomis : RecentScheduleSource.roomisCache,
      List.unmodifiable(result),
      fetchedAt: window.fetchedAt,
    );
  }

  if (academic == null || teachingWeek == null || teaching == null) {
    return const RecentScheduleDay(RecentScheduleSource.unavailable, []);
  }
  if (edits == null) {
    return RecentScheduleDay(
      RecentScheduleSource.academic,
      holiday
          ? const []
          : _academicCoursesForDate(date, academic, teachingWeek, teaching),
    );
  }

  final fallbackCourses = <RecentCourse>[
    if (!holiday)
      ..._entriesToRecentCourses(
        [
          ...edits.untouchedToday,
          for (final item in edits.overriddenMaterialSameDay) item.edited,
        ],
        date: date,
        week: edits.week,
        teaching: teaching,
      ),
    ..._entriesToRecentCourses(
      edits.addedToday,
      date: date,
      week: edits.week,
      teaching: teaching,
      idPrefix: 'user',
    ),
  ];
  _sortRecentCourses(fallbackCourses);
  return RecentScheduleDay(
    RecentScheduleSource.academic,
    List.unmodifiable(fallbackCourses),
  );
}

class _PartitionedDayEdits {
  final int week;
  final List<AcademicPersonalScheduleEntry> untouchedToday;
  final List<AcademicPersonalScheduleEntry> deletedToday;
  final List<RecentScheduleEntryOverride> overriddenRemovedFromToday;
  final List<RecentScheduleEntryOverride> overriddenMaterialSameDay;
  final List<AcademicPersonalScheduleEntry> addedToday;

  const _PartitionedDayEdits({
    required this.week,
    required this.untouchedToday,
    required this.deletedToday,
    required this.overriddenRemovedFromToday,
    required this.overriddenMaterialSameDay,
    required this.addedToday,
  });
}

bool _entryRunsOnDate(
  AcademicPersonalScheduleEntry entry,
  DateTime date,
  int week,
) => entry.weekday == date.weekday && entry.isVisibleInWeek(week);

bool _sameVisibleScheduleFields(
  AcademicPersonalScheduleEntry left,
  AcademicPersonalScheduleEntry right,
) =>
    left.courseName.trim() == right.courseName.trim() &&
    left.location.trim() == right.location.trim() &&
    left.weekday == right.weekday &&
    left.startPeriod == right.startPeriod &&
    left.endPeriod == right.endPeriod;

_PartitionedDayEdits _partitionDayEdits({
  required DateTime date,
  required int week,
  required AcademicPersonalSchedule academic,
  required RecentScheduleUserEdits userEdits,
}) {
  final excludedKeys = <String>{
    for (final entry in userEdits.addedEntries) academicScheduleEntryKey(entry),
    for (final entry in userEdits.deletedRemoteEntries)
      academicScheduleEntryKey(entry),
    for (final item in userEdits.overriddenRemoteEntries) ...[
      academicScheduleEntryKey(item.original),
      academicScheduleEntryKey(item.edited),
    ],
  };
  final untouchedToday = <AcademicPersonalScheduleEntry>[
    for (final entry in academic.entries)
      if (!excludedKeys.contains(academicScheduleEntryKey(entry)) &&
          _entryRunsOnDate(entry, date, week))
        entry,
  ];
  final deletedToday = <AcademicPersonalScheduleEntry>[
    for (final entry in userEdits.deletedRemoteEntries)
      if (_entryRunsOnDate(entry, date, week)) entry,
  ];
  final overriddenRemovedFromToday = <RecentScheduleEntryOverride>[];
  final overriddenMovedToToday = <RecentScheduleEntryOverride>[];
  final overriddenMaterialSameDay = <RecentScheduleEntryOverride>[];
  for (final item in userEdits.overriddenRemoteEntries) {
    final origToday = _entryRunsOnDate(item.original, date, week);
    final editedToday = _entryRunsOnDate(item.edited, date, week);
    if (origToday && !editedToday) {
      overriddenRemovedFromToday.add(item);
    } else if (!origToday && editedToday) {
      overriddenMovedToToday.add(item);
    } else if (origToday && editedToday) {
      if (_sameVisibleScheduleFields(item.original, item.edited)) {
        untouchedToday.add(item.original);
      } else {
        overriddenMaterialSameDay.add(item);
      }
    }
  }
  final addedToday = <AcademicPersonalScheduleEntry>[
    for (final entry in userEdits.addedEntries)
      if (_entryRunsOnDate(entry, date, week)) entry,
    for (final item in overriddenMovedToToday) item.edited,
  ];
  return _PartitionedDayEdits(
    week: week,
    untouchedToday: untouchedToday,
    deletedToday: deletedToday,
    overriddenRemovedFromToday: overriddenRemovedFromToday,
    overriddenMaterialSameDay: overriddenMaterialSameDay,
    addedToday: addedToday,
  );
}

bool _roomisMatchesRemoteEntry(
  RecentCourse roomis,
  AcademicPersonalScheduleEntry orig,
  DateTime date,
  TeachingSchedule teaching, {
  required bool uniqueNameAmongRemote,
}) {
  if (!_sameCourseName(roomis.name, orig.displayName)) return false;
  final periodOverlap =
      roomis.startPeriod != null &&
      roomis.endPeriod != null &&
      roomis.startPeriod! <= orig.endPeriod &&
      orig.startPeriod <= roomis.endPeriod!;
  if (periodOverlap) return true;
  final range = teaching.range(orig.startPeriod, orig.endPeriod);
  if (range != null &&
      roomis.start.isBefore(range.endAt(date)) &&
      range.startAt(date).isBefore(roomis.end)) {
    return true;
  }
  return uniqueNameAmongRemote;
}

List<RecentCourse> _entriesToRecentCourses(
  Iterable<AcademicPersonalScheduleEntry> entries, {
  required DateTime date,
  required int week,
  required TeachingSchedule teaching,
  String? idPrefix,
}) {
  final courses = <RecentCourse>[];
  for (final entry in entries) {
    final time = teaching.range(entry.startPeriod, entry.endPeriod);
    if (time == null) continue;
    final entryKey = academicScheduleEntryKey(entry);
    final id =
        idPrefix == null
            ? '${entry.courseSequence}:$week:${entry.weekday}:${entry.startPeriod}'
            : '$idPrefix:$entryKey:$week:${entry.weekday}:${entry.startPeriod}';
    courses.add(
      RecentCourse(
        id: id,
        name: entry.displayName,
        location: entry.location,
        start: time.startAt(date),
        end: time.endAt(date),
        startPeriod: entry.startPeriod,
        endPeriod: entry.endPeriod,
        academicEntryKey: entryKey,
      ),
    );
  }
  return courses;
}

void _sortRecentCourses(List<RecentCourse> courses) {
  courses.sort((a, b) {
    var cmp = a.start.compareTo(b.start);
    if (cmp != 0) return cmp;
    cmp = (a.startPeriod ?? 0).compareTo(b.startPeriod ?? 0);
    if (cmp != 0) return cmp;
    cmp = (a.endPeriod ?? 0).compareTo(b.endPeriod ?? 0);
    if (cmp != 0) return cmp;
    cmp = a.name.compareTo(b.name);
    if (cmp != 0) return cmp;
    return a.id.compareTo(b.id);
  });
}

/// Prefer actual dated lessons when a course moved or a timetable slot was
/// replaced. A same-name match also prevents restoring its old time.
List<RecentCourse> supplementRecentCourses(
  List<RecentCourse> roomis,
  List<RecentCourse> academic,
) {
  final result = [...roomis];
  // Multiple teachers may produce identical academic occurrences. Count
  // distinct sessions before matching moved lessons against Roomis.
  final seen = <(String, String, String, DateTime, DateTime, int?, int?)>{};
  final sessions =
      academic
          .where(
            (course) => seen.add((
              course.id,
              course.name,
              course.location,
              course.start,
              course.end,
              course.startPeriod,
              course.endPeriod,
            )),
          )
          .toList();
  for (final candidate in sessions) {
    final sameNameCount =
        sessions
            .where((course) => _sameCourseName(course.name, candidate.name))
            .length;
    final duplicate = roomis.any((actual) {
      if (sameNameCount == 1 && _sameCourseName(actual.name, candidate.name)) {
        return true;
      }
      final periodOverlap =
          actual.startPeriod != null &&
          actual.endPeriod != null &&
          candidate.startPeriod != null &&
          candidate.endPeriod != null &&
          actual.startPeriod! <= candidate.endPeriod! &&
          candidate.startPeriod! <= actual.endPeriod!;
      return periodOverlap ||
          (actual.start.isBefore(candidate.end) &&
              candidate.start.isBefore(actual.end));
    });
    if (!duplicate) result.add(candidate);
  }
  result.sort((a, b) => a.start.compareTo(b.start));
  return List.unmodifiable(result);
}

String _normalizedCourseName(String name) =>
    name.replaceAll(RegExp(r'\s+'), '');

bool _sameCourseName(String left, String right) =>
    _normalizedCourseName(left) == _normalizedCourseName(right);

List<RecentCourse> _academicCoursesForDate(
  DateTime date,
  AcademicPersonalSchedule academic,
  CurrentTeachingWeek teachingWeek,
  TeachingSchedule teaching,
) {
  final week = scheduleWeekForDate(academic, teachingWeek, date);
  if (week == null) {
    return const [];
  }
  final courses = <RecentCourse>[];
  for (final entry in filterScheduleEntriesForDay(
    academic.entries,
    weekday: date.weekday,
    week: week,
  )) {
    final time = teaching.range(entry.startPeriod, entry.endPeriod);
    if (time == null) continue;
    courses.add(
      RecentCourse(
        id: '${entry.courseSequence}:$week:${entry.weekday}:${entry.startPeriod}',
        name: entry.displayName,
        location: entry.location,
        start: time.startAt(date),
        end: time.endAt(date),
        startPeriod: entry.startPeriod,
        endPeriod: entry.endPeriod,
        academicEntryKey: academicScheduleEntryKey(entry),
      ),
    );
  }
  courses.sort((a, b) => a.start.compareTo(b.start));
  return courses;
}
