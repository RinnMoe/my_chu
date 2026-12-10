import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../../apps/academic_affairs/academic_affairs_models.dart';
import 'course_record_preferences.dart';

class CourseRecordLocation {
  const CourseRecordLocation({required this.courseKey, required this.date});

  final String courseKey;
  final DateTime date;

  String get dayKey =>
      '${date.year.toString().padLeft(4, '0')}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';

  static String courseKeyFor(
    String semesterId,
    AcademicPersonalScheduleEntry entry,
  ) {
    final identity =
        entry.courseCode.trim().isNotEmpty
            ? entry.courseCode.trim().toLowerCase()
            : '${entry.displayName.trim().toLowerCase()}|${entry.teacher.trim().toLowerCase()}';
    return '$semesterId|$identity';
  }
}

class CourseNote {
  const CourseNote({
    required this.id,
    required this.courseKey,
    required this.dayKey,
    required this.text,
    required this.createdAt,
    this.lessonId,
    this.positionMs,
    this.tags = const [],
  });

  final String id;
  final String courseKey;
  final String dayKey;
  final String text;
  final DateTime createdAt;
  final String? lessonId;
  final int? positionMs;
  final List<String> tags;

  CourseNote movedTo(CourseRecordLocation target) => CourseNote(
    id: id,
    courseKey: target.courseKey,
    dayKey: target.dayKey,
    text: text,
    createdAt: createdAt,
    lessonId: null,
    positionMs: null,
    tags: tags,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'courseKey': courseKey,
    'dayKey': dayKey,
    'text': text,
    'createdAt': createdAt.toIso8601String(),
    'tags': tags,
    if (lessonId != null) 'lessonId': lessonId,
    if (positionMs != null) 'positionMs': positionMs,
  };

  static CourseNote? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    final createdAt = DateTime.tryParse('${map['createdAt'] ?? ''}');
    final id = '${map['id'] ?? ''}'.trim();
    final courseKey = '${map['courseKey'] ?? ''}'.trim();
    final dayKey = '${map['dayKey'] ?? ''}'.trim();
    final text = '${map['text'] ?? ''}'.trim();
    if (createdAt == null ||
        id.isEmpty ||
        courseKey.isEmpty ||
        dayKey.isEmpty ||
        text.isEmpty) {
      return null;
    }
    return CourseNote(
      id: id,
      courseKey: courseKey,
      dayKey: dayKey,
      text: text,
      createdAt: createdAt,
      lessonId: map['lessonId'] is String ? map['lessonId'] as String : null,
      positionMs: map['positionMs'] is int ? map['positionMs'] as int : null,
      tags:
          map['tags'] is List
              ? (map['tags'] as List)
                  .whereType<String>()
                  .map((tag) => tag.trim())
                  .where((tag) => tag.isNotEmpty)
                  .toSet()
                  .toList(growable: false)
              : const [],
    );
  }
}

/// User-authored notes stay with their local account and survive profile updates.
class CourseRecordStore {
  CourseRecordStore({
    SharedPreferences? preferences,
    Future<String> Function()? ownerLoader,
  }) : _storage = CourseRecordPreferences(
         'academic.course_records',
         preferences: preferences,
         ownerLoader: ownerLoader,
       );

  CourseRecordStore._(this._storage);

  final CourseRecordPreferences _storage;

  CourseRecordStore forCurrentIdentity() =>
      CourseRecordStore._(_storage.forCurrentIdentity());

  Future<List<CourseNote>> all() async => _decode(await _storage.read());

  static List<CourseNote> _decode(String? source) {
    if (source == null) return [];
    try {
      final decoded = jsonDecode(source);
      if (decoded is! List) return [];
      return decoded.map(CourseNote.fromJson).whereType<CourseNote>().toList();
    } on FormatException {
      return [];
    }
  }

  Future<List<CourseNote>> forLocation(CourseRecordLocation location) async =>
      (await all())
          .where(
            (note) =>
                note.courseKey == location.courseKey &&
                note.dayKey == location.dayKey,
          )
          .toList(growable: false)
        ..sort((a, b) => a.createdAt.compareTo(b.createdAt));

  Future<void> save(CourseNote note) => _storage.update((source) {
    final notes =
        _decode(source)
          ..removeWhere((value) => value.id == note.id)
          ..add(note);
    return _encode(notes);
  });

  Future<void> move(String noteId, CourseRecordLocation target) =>
      _storage.update((source) {
        final notes = _decode(source);
        final index = notes.indexWhere((value) => value.id == noteId);
        if (index < 0) return null;
        if (notes[index].courseKey == target.courseKey &&
            notes[index].dayKey == target.dayKey) {
          return null;
        }
        notes[index] = notes[index].movedTo(target);
        return _encode(notes);
      });

  Future<void> delete(String noteId) => _storage.update((source) {
    final notes = _decode(source)..removeWhere((value) => value.id == noteId);
    return _encode(notes);
  });

  static String _encode(List<CourseNote> notes) =>
      jsonEncode(notes.map((note) => note.toJson()).toList());
}
