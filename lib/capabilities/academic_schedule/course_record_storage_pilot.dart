import 'package:flutter/foundation.dart';

import '../typed/typed_bridge.g.dart';

/// Debug opt-in switch for the isolated CourseRecordStore Kotlin pilot.
///
/// Profile and Release builds always evaluate this to false regardless of
/// dart-define, and production CourseRecordStore never imports this client.
const bool useCourseRecordStoragePilot =
    kDebugMode && bool.fromEnvironment('MYCHU_COURSE_RECORD_PILOT');

const String courseRecordPilotSyntheticAccountPrefix = 'synthetic:rin30:';

/// Business-typed Dart client for the Debug-only synthetic storage pilot.
///
/// It never carries account keys in CRUD requests (only the opaque lease id
/// issued by the native host), never retries a mutation automatically, and
/// never reads the production legacy CourseRecordStore key.
class CourseRecordStoragePilotClient {
  CourseRecordStoragePilotClient({
    CourseRecordPilotHostApi? host,
    bool? enabled,
    int initialRequestId = 0,
  }) : _host = host ?? CourseRecordPilotHostApi(),
       _enabled = enabled ?? useCourseRecordStoragePilot,
       _nextRequestId = initialRequestId;

  static const int protocolVersion = 1;

  final CourseRecordPilotHostApi _host;
  final bool _enabled;
  int _nextRequestId;

  bool get enabled => _enabled;

  Future<CourseRecordPilotScopeDto?> grantScope({
    String? syntheticAccountKey,
  }) async {
    _requireEnabled();
    if (syntheticAccountKey != null &&
        !syntheticAccountKey.startsWith(
          courseRecordPilotSyntheticAccountPrefix,
        )) {
      throw ArgumentError.value(
        syntheticAccountKey,
        'syntheticAccountKey',
        'only synthetic:rin30: pilot scopes are allowed',
      );
    }
    return _host.grantPilotScope(
      _nextId(),
      protocolVersion,
      syntheticAccountKey,
    );
  }

  Future<bool> revokeScope() {
    _requireEnabled();
    return _host.revokePilotScope(_nextId(), protocolVersion);
  }

  Future<CourseRecordPilotReadResultDto> listNotes(String leaseId) {
    _requireEnabled();
    return _host.listNotes(_nextId(), protocolVersion, leaseId);
  }

  Future<CourseRecordPilotWriteResultDto> saveNote({
    required String leaseId,
    required String operationId,
    required CourseRecordPilotNoteDto note,
    bool retryOfUnknown = false,
    int? expectedRevision,
  }) {
    _requireEnabled();
    return _host.saveNote(
      _nextId(),
      protocolVersion,
      leaseId,
      operationId,
      retryOfUnknown,
      expectedRevision,
      note,
    );
  }

  Future<CourseRecordPilotWriteResultDto> moveNote({
    required String leaseId,
    required String operationId,
    required String noteId,
    required String courseKey,
    required String dayKey,
    bool retryOfUnknown = false,
    int? expectedRevision,
  }) {
    _requireEnabled();
    return _host.moveNote(
      _nextId(),
      protocolVersion,
      leaseId,
      operationId,
      retryOfUnknown,
      expectedRevision,
      noteId,
      courseKey,
      dayKey,
    );
  }

  Future<CourseRecordPilotWriteResultDto> deleteNote({
    required String leaseId,
    required String operationId,
    required String noteId,
    bool retryOfUnknown = false,
    int? expectedRevision,
  }) {
    _requireEnabled();
    return _host.deleteNote(
      _nextId(),
      protocolVersion,
      leaseId,
      operationId,
      retryOfUnknown,
      expectedRevision,
      noteId,
    );
  }

  Future<CourseRecordPilotWriteResultDto> importLegacySynthetic({
    required String leaseId,
    required String operationId,
    required String? legacyRaw,
    required int localOffsetMinutes,
  }) {
    _requireEnabled();
    return _host.importLegacySynthetic(
      _nextId(),
      protocolVersion,
      leaseId,
      operationId,
      legacyRaw,
      localOffsetMinutes,
    );
  }

  int _nextId() {
    _nextRequestId += 1;
    return _nextRequestId;
  }

  void _requireEnabled() {
    if (!_enabled) {
      throw StateError('course_record_storage_pilot_disabled');
    }
  }
}
