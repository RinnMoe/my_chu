import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'course_record_preferences.dart';

/// Local replay progress partitioned by stable account identity and lesson id.
///
/// Only the position and update time are stored; signed media addresses and
/// school response bodies never enter this store.
class ClassroomPlaybackStore {
  static const int maxEntries = 200;

  ClassroomPlaybackStore({
    SharedPreferences? preferences,
    Future<String> Function()? ownerLoader,
  }) : _storage = CourseRecordPreferences(
         'academic.classroom.playback',
         preferences: preferences,
         ownerLoader: ownerLoader,
       );

  ClassroomPlaybackStore._(this._storage);

  final CourseRecordPreferences _storage;

  ClassroomPlaybackStore forCurrentIdentity() =>
      ClassroomPlaybackStore._(_storage.forCurrentIdentity());

  static Future<void> clearAll({SharedPreferences? preferences}) =>
      CourseRecordPreferences.clearNamespace(
        'academic.classroom.playback',
        preferences: preferences,
      );

  Future<Duration?> positionFor(String lessonId) async {
    if (lessonId.isEmpty) return null;
    final decoded = _decode(await _storage.read());
    final entry = decoded[lessonId];
    if (entry is! Map) return null;
    final raw = entry['positionMs'];
    final value = raw is int ? raw : int.tryParse('$raw');
    if (value == null || value < 0) return null;
    return Duration(milliseconds: value);
  }

  Future<void> save(String lessonId, Duration position) async {
    if (lessonId.isEmpty || position <= Duration.zero) return;
    await _storage.update((source) {
      final entries = _decode(source);
      entries[lessonId] = {
        'positionMs': position.inMilliseconds,
        'updatedAt': DateTime.now().toUtc().toIso8601String(),
      };
      _evictExcess(entries);
      return jsonEncode(entries);
    });
  }

  static void _evictExcess(Map<String, dynamic> entries) {
    if (entries.length <= maxEntries) return;
    final ordered = entries.entries.toList(growable: false)..sort((a, b) {
      final aTime = _updatedAt(a.value);
      final bTime = _updatedAt(b.value);
      return aTime.compareTo(bTime);
    });
    final removeCount = entries.length - maxEntries;
    for (var i = 0; i < removeCount; i++) {
      entries.remove(ordered[i].key);
    }
  }

  static DateTime _updatedAt(Object? raw) {
    if (raw is Map) {
      final parsed = DateTime.tryParse('${raw['updatedAt'] ?? ''}');
      if (parsed != null) return parsed.toUtc();
    }
    return DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  }

  Future<void> clear(String lessonId) async {
    if (lessonId.isEmpty) return;
    await _storage.update((source) {
      final entries = _decode(source);
      return entries.remove(lessonId) == null ? null : jsonEncode(entries);
    });
  }

  static Map<String, dynamic> _decode(String? source) {
    if (source == null) return {};
    try {
      final decoded = jsonDecode(source);
      return decoded is Map ? Map<String, dynamic>.from(decoded) : {};
    } on FormatException {
      return {};
    }
  }
}
