import 'dart:convert';

import '../east8_time.dart';
import '../../apps/academic_affairs/academic_affairs_models.dart';
import '../../apps/academic_calendar/academic_calendar_models.dart';
import '../../services/teaching_schedule_service.dart';
import 'academic_schedule_utils.dart';

String recentScheduleDate(DateTime date) =>
    '${date.year.toString().padLeft(4, '0')}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';

enum RecentScheduleSource { roomis, roomisCache, academic, unavailable }

/// Identifier for a layer in the stacked daily schedule model.
///
/// Built-in layers are ordered top-to-bottom as [user] -> [roomis] ->
/// [academic], and callers can introduce additional [ScheduleLayerId] values
/// when inserting extra schedule sources.
class ScheduleLayerId {
  final String value;
  const ScheduleLayerId(this.value);

  static const user = ScheduleLayerId('user');
  static const roomis = ScheduleLayerId('roomis');
  static const academic = ScheduleLayerId('academic');

  @override
  bool operator ==(Object other) =>
      other is ScheduleLayerId && value == other.value;

  @override
  int get hashCode => value.hashCode;

  @override
  String toString() => 'ScheduleLayerId($value)';
}

/// Predicate allowing an upper [DailyScheduleLayer] to suppress specific
/// courses in a lower layer beyond direct time/period overlap (e.g. a user
/// deletion masking ROOMIS or a moved ROOMIS lesson deduplicating academic).
typedef ScheduleLayerLowerSuppressor =
    bool Function(
      RecentCourse lowerCourse,
      ScheduleLayerId lowerLayerId,
      List<RecentCourse> lowerDistinctCourses,
      List<RecentCourse> upperAcceptedCourses,
    );

/// One discrete schedule source layer in a top-to-bottom stack.
///
/// Higher layers render over lower layers; whenever a higher layer has no
/// course in a slot, lower layers show through.
class DailyScheduleLayer {
  final ScheduleLayerId id;
  final List<RecentCourse> courses;
  final bool occludesOverlappingLower;
  final List<ScheduleLayerLowerSuppressor> lowerSuppressors;
  final bool active;

  DailyScheduleLayer({
    required this.id,
    required List<RecentCourse> courses,
    this.occludesOverlappingLower = true,
    List<ScheduleLayerLowerSuppressor> lowerSuppressors = const [],
    this.active = true,
  }) : courses = List.unmodifiable(courses),
       lowerSuppressors = List.unmodifiable(lowerSuppressors);
}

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
  final ScheduleLayerId? layerId;

  const RecentCourse({
    required this.id,
    required this.name,
    required this.location,
    required this.start,
    required this.end,
    this.startPeriod,
    this.endPeriod,
    this.academicEntryKey,
    this.layerId,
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
        layerId: previous.layerId,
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
        layerId: ScheduleLayerId.roomis,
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
  final List<DailyScheduleLayer> layers;
  const RecentScheduleDay(
    this.source,
    this.courses, {
    this.fetchedAt,
    this.layers = const [],
  });
  bool get available => source != RecentScheduleSource.unavailable;
  String get sourceLabel => switch (source) {
    RecentScheduleSource.roomis => '',
    RecentScheduleSource.roomisCache => '课程待更新',
    RecentScheduleSource.academic => '课程可能未反映调休',
    RecentScheduleSource.unavailable => '课程暂不可用',
  };
}

/// Composes [layersTopToBottom] into a single chronological daily schedule.
///
/// Active layers are walked from top to bottom. Within any single layer,
/// courses never occlude each other; across layers, an accepted upper-layer
/// course occludes overlapping lower-layer courses (when
/// `occludesOverlappingLower` is true) and can suppress additional lower-layer
/// courses via `lowerSuppressors`.
List<RecentCourse> composeDailyScheduleLayers(
  List<DailyScheduleLayer> layersTopToBottom,
) {
  final composed = <RecentCourse>[];
  final occluders = <RecentCourse>[];
  final registeredSuppressors =
      <(ScheduleLayerLowerSuppressor, List<RecentCourse>)>[];

  for (final layer in layersTopToBottom) {
    if (!layer.active) continue;
    final distinct = _deduplicateLayerCourses(layer.courses);
    final accepted = <RecentCourse>[];
    for (final candidate in distinct) {
      final occluded = occluders.any(
        (upper) => _coursesOverlapInTimeOrPeriod(upper, candidate),
      );
      if (occluded) continue;
      final suppressed = registeredSuppressors.any(
        (entry) => entry.$1(candidate, layer.id, distinct, entry.$2),
      );
      if (suppressed) continue;
      accepted.add(candidate);
    }
    composed.addAll(accepted);
    if (layer.occludesOverlappingLower) {
      occluders.addAll(accepted);
    }
    if (layer.lowerSuppressors.isNotEmpty) {
      final snapshot = List<RecentCourse>.unmodifiable(accepted);
      for (final suppressor in layer.lowerSuppressors) {
        registeredSuppressors.add((suppressor, snapshot));
      }
    }
  }
  _sortRecentCourses(composed);
  return List.unmodifiable(composed);
}

/// Builds the default three-layer stack for [date]:
/// 1. Top (`user`): user-added, moved-in, and materially edited lessons.
/// 2. Middle (`roomis`): dated ROOMIS lessons when [window] covers [date].
/// 3. Bottom (`academic`): semester timetable lessons unless [hideAcademicLayer]
///    is true (e.g. statutory holidays and adjusted makeup workdays).
List<DailyScheduleLayer> buildDefaultDailyScheduleLayers({
  required DateTime date,
  RecentScheduleWindow? window,
  AcademicPersonalSchedule? academic,
  CurrentTeachingWeek? teachingWeek,
  TeachingSchedule? teaching,
  bool hideAcademicLayer = false,
  RecentScheduleUserEdits? userEdits,
}) {
  final week =
      academic != null && teachingWeek != null && teaching != null
          ? scheduleWeekForDate(academic, teachingWeek, date)
          : null;
  final hasUserEdits = userEdits != null && !userEdits.isEmpty && week != null;
  final edits =
      hasUserEdits
          ? _partitionDayEdits(
            date: date,
            week: week,
            academic: academic!,
            userEdits: userEdits,
          )
          : null;
  final hasRoomisWindow = window != null && window.covers(date);
  final roomisCourses = <RecentCourse>[
    if (hasRoomisWindow)
      for (final course in window.courses)
        if (recentScheduleDate(course.start) == recentScheduleDate(date))
          course,
  ]..sort((a, b) => a.start.compareTo(b.start));

  late final DailyScheduleLayer userLayer;
  if (edits == null) {
    userLayer = DailyScheduleLayer(
      id: ScheduleLayerId.user,
      courses: const [],
      active: false,
    );
  } else {
    final activeTeaching = teaching!;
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

    final activeSameDayOverrides = <AcademicPersonalScheduleEntry>[
      for (final item in edits.overriddenMaterialSameDay)
        if (!hideAcademicLayer ||
            roomisCourses.any(
              (rc) => _roomisMatchesRemoteEntry(
                rc,
                item.original,
                date,
                activeTeaching,
                uniqueNameAmongRemote: isUniqueSuppressedName(item.original),
              ),
            ))
          item.edited,
    ];

    final userCourses = <RecentCourse>[
      ..._entriesToRecentCourses(
        activeSameDayOverrides,
        date: date,
        week: edits.week,
        teaching: activeTeaching,
        layerId: ScheduleLayerId.user,
      ),
      ..._entriesToRecentCourses(
        edits.addedToday,
        date: date,
        week: edits.week,
        teaching: activeTeaching,
        idPrefix: 'user',
        layerId: ScheduleLayerId.user,
      ),
    ];

    bool userSuppressesRoomis(
      RecentCourse lowerCourse,
      ScheduleLayerId lowerLayerId,
      List<RecentCourse> _,
      List<RecentCourse> __,
    ) {
      if (lowerLayerId != ScheduleLayerId.roomis) return false;
      return suppressedOriginals.any(
        (orig) => _roomisMatchesRemoteEntry(
          lowerCourse,
          orig,
          date,
          activeTeaching,
          uniqueNameAmongRemote: isUniqueSuppressedName(orig),
        ),
      );
    }

    userLayer = DailyScheduleLayer(
      id: ScheduleLayerId.user,
      courses: userCourses,
      lowerSuppressors: [userSuppressesRoomis],
    );
  }

  final roomisLayer = DailyScheduleLayer(
    id: ScheduleLayerId.roomis,
    courses: roomisCourses,
    active: hasRoomisWindow,
    lowerSuppressors: [_roomisSameNameMovedSuppressor],
  );

  final academicActive =
      !hideAcademicLayer &&
      academic != null &&
      teachingWeek != null &&
      teaching != null &&
      week != null;
  final academicCourses =
      !academicActive
          ? const <RecentCourse>[]
          : edits == null
          ? _academicCoursesForDate(
            date,
            academic,
            teachingWeek,
            teaching,
            layerId: ScheduleLayerId.academic,
          )
          : _entriesToRecentCourses(
            edits.untouchedToday,
            date: date,
            week: edits.week,
            teaching: teaching,
            layerId: ScheduleLayerId.academic,
          );
  final academicLayer = DailyScheduleLayer(
    id: ScheduleLayerId.academic,
    courses: academicCourses,
    active: academicActive,
  );

  return [userLayer, roomisLayer, academicLayer];
}

/// Resolves the final schedule for [date] by composing the stacked layers
/// (`user` -> `roomis` -> `academic`). Lower layers show through whenever
/// higher layers have no course in that slot.
RecentScheduleDay resolveRecentScheduleDay({
  required DateTime date,
  RecentScheduleWindow? window,
  bool fresh = false,
  AcademicPersonalSchedule? academic,
  CurrentTeachingWeek? teachingWeek,
  TeachingSchedule? teaching,
  bool hideAcademicLayer = false,
  RecentScheduleUserEdits? userEdits,
  List<DailyScheduleLayer> Function(List<DailyScheduleLayer> defaultLayers)?
  customizeLayers,
}) {
  final defaultLayers = buildDefaultDailyScheduleLayers(
    date: date,
    window: window,
    academic: academic,
    teachingWeek: teachingWeek,
    teaching: teaching,
    hideAcademicLayer: hideAcademicLayer,
    userEdits: userEdits,
  );
  final layers =
      customizeLayers == null ? defaultLayers : customizeLayers(defaultLayers);
  final composed = composeDailyScheduleLayers(layers);

  if (window != null && window.covers(date)) {
    return RecentScheduleDay(
      fresh ? RecentScheduleSource.roomis : RecentScheduleSource.roomisCache,
      composed,
      fetchedAt: window.fetchedAt,
      layers: List.unmodifiable(layers),
    );
  }
  if (academic != null && teachingWeek != null && teaching != null) {
    return RecentScheduleDay(
      RecentScheduleSource.academic,
      composed,
      layers: List.unmodifiable(layers),
    );
  }
  return RecentScheduleDay(
    RecentScheduleSource.unavailable,
    const [],
    layers: List.unmodifiable(layers),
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
  ScheduleLayerId? layerId,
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
        layerId: layerId,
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

List<RecentCourse> _deduplicateLayerCourses(List<RecentCourse> courses) {
  // Multiple teachers may produce identical occurrences within a layer.
  final seen = <(String, String, String, DateTime, DateTime, int?, int?)>{};
  return [
    for (final course in courses)
      if (seen.add((
        course.id,
        course.name,
        course.location,
        course.start,
        course.end,
        course.startPeriod,
        course.endPeriod,
      )))
        course,
  ];
}

bool _coursesOverlapInTimeOrPeriod(RecentCourse left, RecentCourse right) {
  final periodOverlap =
      left.startPeriod != null &&
      left.endPeriod != null &&
      right.startPeriod != null &&
      right.endPeriod != null &&
      left.startPeriod! <= right.endPeriod! &&
      right.startPeriod! <= left.endPeriod!;
  return periodOverlap ||
      (left.start.isBefore(right.end) && right.start.isBefore(left.end));
}

bool _roomisSameNameMovedSuppressor(
  RecentCourse lowerCourse,
  ScheduleLayerId lowerLayerId,
  List<RecentCourse> lowerDistinctCourses,
  List<RecentCourse> upperAcceptedCourses,
) {
  if (lowerLayerId != ScheduleLayerId.academic) return false;
  final sameNameCount =
      lowerDistinctCourses
          .where((course) => _sameCourseName(course.name, lowerCourse.name))
          .length;
  return sameNameCount == 1 &&
      upperAcceptedCourses.any(
        (actual) => _sameCourseName(actual.name, lowerCourse.name),
      );
}

/// Prefer actual dated lessons when a course moved or a timetable slot was
/// replaced. A same-name match also prevents restoring its old time.
List<RecentCourse> supplementRecentCourses(
  List<RecentCourse> roomis,
  List<RecentCourse> academic,
) => composeDailyScheduleLayers([
  DailyScheduleLayer(
    id: ScheduleLayerId.roomis,
    courses: roomis,
    lowerSuppressors: [_roomisSameNameMovedSuppressor],
  ),
  DailyScheduleLayer(id: ScheduleLayerId.academic, courses: academic),
]);

String _normalizedCourseName(String name) =>
    name.replaceAll(RegExp(r'\s+'), '');

bool _sameCourseName(String left, String right) =>
    _normalizedCourseName(left) == _normalizedCourseName(right);

List<RecentCourse> _academicCoursesForDate(
  DateTime date,
  AcademicPersonalSchedule academic,
  CurrentTeachingWeek teachingWeek,
  TeachingSchedule teaching, {
  ScheduleLayerId? layerId,
}) {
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
        layerId: layerId,
      ),
    );
  }
  courses.sort((a, b) => a.start.compareTo(b.start));
  return courses;
}
