import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'friend_schedule_format.dart';
import 'friend_schedule_validator.dart';

/// Local-only failure raised by the friend timetable store.
///
/// Codes are stable so the UI can map them to messages without parsing strings;
/// they never contain file content, names or paths.
class FriendScheduleStoreException implements Exception {
  const FriendScheduleStoreException(this.code);

  final String code;

  @override
  String toString() => 'FriendScheduleStoreException($code)';
}

/// Raised when a confirmed import was planned against an older store state.
class FriendSchedulePlanStaleException extends FriendScheduleStoreException {
  const FriendSchedulePlanStaleException() : super('plan_stale');
}

/// Raised when a storage budget would be exceeded.
class FriendScheduleQuotaExceededException extends FriendScheduleStoreException {
  const FriendScheduleQuotaExceededException(this.budget)
    : super('quota_exceeded');

  final String budget;
}

/// Raised when neither the index nor its backup can be trusted.
class FriendScheduleIndexUnreadableException
    extends FriendScheduleStoreException {
  const FriendScheduleIndexUnreadableException() : super('index_unreadable');
}

enum FriendScheduleImportPlanKind {
  newFriend,
  newSemester,
  replaceSemester,
  duplicate,
}

/// One semester snapshot referenced by the index.
class FriendScheduleSemesterEntry {
  const FriendScheduleSemesterEntry({
    required this.semesterKey,
    required this.semesterLabel,
    required this.snapshotId,
    required this.exportedAt,
    required this.importedAt,
    required this.courseCount,
    required this.digest,
  });

  final String semesterKey;
  final String semesterLabel;
  final String snapshotId;
  final DateTime exportedAt;
  final DateTime importedAt;
  final int courseCount;
  final String digest;

  Map<String, dynamic> toJson() => {
    'semesterKey': semesterKey,
    'semesterLabel': semesterLabel,
    'snapshotId': snapshotId,
    'exportedAt': exportedAt.toUtc().toIso8601String(),
    'importedAt': importedAt.toUtc().toIso8601String(),
    'courseCount': courseCount,
    'digest': digest,
  };

  static FriendScheduleSemesterEntry? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final semesterKey = raw['semesterKey'];
    final semesterLabel = raw['semesterLabel'];
    final snapshotId = raw['snapshotId'];
    final exportedAt = _tryInstant(raw['exportedAt']);
    final importedAt = _tryInstant(raw['importedAt']);
    final courseCount = raw['courseCount'];
    final digest = raw['digest'];
    if (semesterKey is! String ||
        semesterLabel is! String ||
        snapshotId is! String ||
        exportedAt == null ||
        importedAt == null ||
        courseCount is! int ||
        digest is! String) {
      return null;
    }
    if (!_token.hasMatch(semesterKey) ||
        !_token.hasMatch(snapshotId) ||
        !_digest.hasMatch(digest) ||
        courseCount < 0) {
      return null;
    }
    return FriendScheduleSemesterEntry(
      semesterKey: semesterKey,
      semesterLabel: semesterLabel,
      snapshotId: snapshotId,
      exportedAt: exportedAt,
      importedAt: importedAt,
      courseCount: courseCount,
      digest: digest,
    );
  }
}

/// One local friend record. [sourceIds] is a confirmed alias set: several
/// share identities can legitimately point at the same person after a
/// reinstall, but only through an explicit user action.
class FriendScheduleFriend {
  const FriendScheduleFriend({
    required this.friendId,
    required this.name,
    required this.sourceIds,
    required this.createdAt,
    required this.semesters,
  });

  final String friendId;
  final String name;
  final List<String> sourceIds;
  final DateTime createdAt;
  final List<FriendScheduleSemesterEntry> semesters;

  DateTime get latestImportedAt => semesters.isEmpty
      ? createdAt
      : semesters
            .map((entry) => entry.importedAt)
            .reduce((left, right) => left.isAfter(right) ? left : right);

  FriendScheduleSemesterEntry? semester(String semesterKey) {
    for (final entry in semesters) {
      if (entry.semesterKey == semesterKey) return entry;
    }
    return null;
  }

  Map<String, dynamic> toJson() => {
    'friendId': friendId,
    'note': name,
    'sourceIds': sourceIds,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'semesters': [for (final entry in semesters) entry.toJson()],
  };

  static FriendScheduleFriend? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final friendId = raw['friendId'];
    final name = raw['note'];
    final rawSourceIds = raw['sourceIds'];
    final createdAt = _tryInstant(raw['createdAt']);
    final rawSemesters = raw['semesters'];
    if (friendId is! String ||
        name is! String ||
        rawSourceIds is! List ||
        createdAt == null ||
        rawSemesters is! List) {
      return null;
    }
    if (!_token.hasMatch(friendId) ||
        name.trim().isEmpty ||
        name.runes.length > FriendScheduleLimits.maxFriendNameLength ||
        RegExp(r'[\u0000-\u001F\u007F]').hasMatch(name)) {
      return null;
    }
    final sourceIds = <String>[];
    for (final value in rawSourceIds) {
      if (value is! String || !_token.hasMatch(value)) return null;
      sourceIds.add(value);
    }
    if (sourceIds.isEmpty) return null;
    final semesters = <FriendScheduleSemesterEntry>[];
    final seenKeys = <String>{};
    for (final value in rawSemesters) {
      final entry = FriendScheduleSemesterEntry.tryParse(value);
      if (entry == null || !seenKeys.add(entry.semesterKey)) return null;
      semesters.add(entry);
    }
    return FriendScheduleFriend(
      friendId: friendId,
      name: name,
      sourceIds: List<String>.unmodifiable(sourceIds),
      createdAt: createdAt,
      semesters: List<FriendScheduleSemesterEntry>.unmodifiable(semesters),
    );
  }
}

/// Plan produced before showing the import preview.
class FriendScheduleImportPlan {
  const FriendScheduleImportPlan({
    required this.kind,
    required this.digest,
    required this.storeRevision,
    this.targetFriendId,
    this.existingFriendName,
    this.oldExportedAt,
    this.oldCourseCount,
    this.existingSemesterCount = 0,
  });

  final FriendScheduleImportPlanKind kind;
  final String digest;
  final int storeRevision;
  final String? targetFriendId;
  final String? existingFriendName;
  final DateTime? oldExportedAt;
  final int? oldCourseCount;
  final int existingSemesterCount;

}

class FriendScheduleImportResult {
  const FriendScheduleImportResult({
    required this.friendId,
    required this.semesterKey,
    required this.kind,
    required this.name,
  });

  final String friendId;
  final String semesterKey;
  final FriendScheduleImportPlanKind kind;
  final String name;
}

/// Result of reading the on-disk index.
class FriendScheduleStoreHealth {
  const FriendScheduleStoreHealth({
    required this.status,
    required this.friendCount,
  });

  final FriendScheduleStoreStatus status;
  final int friendCount;
}

enum FriendScheduleStoreStatus { ok, recoveredFromBackup, indexUnreadable }

/// Device-local storage for imported friend timetables.
///
/// Guarantees that matter for the feature:
/// * every write is serialized inside this store;
/// * snapshots are immutable and addressed by a local random id, so a
///   received semester key never becomes a path segment;
/// * the index write is the commit point, and a valid backup is kept so a
///   crash cannot resurrect deleted data;
/// * snapshots are re-validated with the same rules as an import when read;
/// * nothing here is registered with `PersistentCacheRegistry`, so logging out
///   never deletes friend data.
class FriendScheduleStore {
  FriendScheduleStore({
    Future<Directory> Function()? directoryProvider,
    DateTime Function()? clock,
    int? maxFriends,
    int? maxSemestersPerFriend,
    int? maxTotalSnapshotBytes,
  }) : _directoryProvider = directoryProvider ?? _defaultDirectory,
       _clock = clock ?? (() => DateTime.now().toUtc()),
       _maxFriends = maxFriends ?? FriendScheduleLimits.maxFriends,
       _maxSemestersPerFriend =
           maxSemestersPerFriend ?? FriendScheduleLimits.maxSemestersPerFriend,
       _maxTotalSnapshotBytes =
           maxTotalSnapshotBytes ?? FriendScheduleLimits.maxTotalSnapshotBytes;

  /// Bumped after every committed mutation so pages can refresh.
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);
  static int _storeRevision = 0;

  final Future<Directory> Function() _directoryProvider;
  final DateTime Function() _clock;
  final int _maxFriends;
  final int _maxSemestersPerFriend;
  final int _maxTotalSnapshotBytes;

  Future<void> _tail = Future<void>.value();
  bool _cleanedTemporaryFiles = false;

  static Future<Directory> _defaultDirectory() async {
    final root = await getApplicationSupportDirectory();
    return Directory('${root.path}${Platform.pathSeparator}$friendScheduleStorageDirectory');
  }

  Future<Directory> _root() async {
    final directory = await _directoryProvider();
    if (!await directory.exists()) {
      await directory.create(recursive: true);
    }
    return directory;
  }

  Future<File> _indexFile() async =>
      File('${(await _root()).path}${Platform.pathSeparator}$friendScheduleIndexFileName');

  Future<File> _backupFile() async =>
      File('${(await _root()).path}${Platform.pathSeparator}$friendScheduleIndexBackupFileName');

  Future<File> _tombstoneFile() async =>
      File('${(await _root()).path}${Platform.pathSeparator}$friendScheduleTombstoneFileName');

  Future<T> _serialized<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        await _ensureTemporaryFilesCleaned();
        completer.complete(await action());
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }

  Future<void> _ensureTemporaryFilesCleaned() async {
    if (_cleanedTemporaryFiles) return;
    _cleanedTemporaryFiles = true;
    try {
      final root = await _root();
      final cutoff = _clock().subtract(const Duration(hours: 24));
      await for (final entity in root.list(followLinks: false)) {
        if (entity is! File) continue;
        if (!entity.path.contains('.tmp.')) continue;
        try {
          final stat = await entity.stat();
          if (stat.modified.isBefore(cutoff)) await entity.delete();
        } catch (_) {
          // Cleanup is best effort and never blocks a read or write.
        }
      }
    } catch (_) {
      // Ignore: a failed sweep must not break the store.
    }
  }

  /// Lists every friend record. Throws when the index cannot be trusted so the
  /// UI can offer an explicit recovery flow instead of silently importing
  /// orphaned snapshots.
  Future<List<FriendScheduleFriend>> listFriends() => _serialized(() async {
    final read = await _readIndex();
    if (read.status == FriendScheduleStoreStatus.indexUnreadable) {
      throw const FriendScheduleIndexUnreadableException();
    }
    return read.index.friends;
  });

  Future<FriendScheduleStoreHealth> inspectHealth() => _serialized(() async {
    final read = await _readIndex();
    return FriendScheduleStoreHealth(
      status: read.status,
      friendCount: read.index.friends.length,
    );
  });

  /// Restores the primary index from the backup after the user confirms the
  /// recovery flow. Refuses to invent an index when no valid backup exists.
  Future<void> recoverFromBackup() => _serialized(() async {
    final read = await _readIndex();
    if (read.status == FriendScheduleStoreStatus.ok) return;
    if (read.status == FriendScheduleStoreStatus.indexUnreadable) {
      throw const FriendScheduleIndexUnreadableException();
    }
    await _publishIndex(read.index);
    _bumpRevision();
  });

  Future<FriendScheduleSnapshot?> readSnapshot(
    String friendId,
    String semesterKey,
  ) => _serialized(() async {
    final read = await _readIndex();
    if (read.status == FriendScheduleStoreStatus.indexUnreadable) {
      throw const FriendScheduleIndexUnreadableException();
    }
    final friend = read.index.friend(friendId);
    final entry = friend?.semester(semesterKey);
    if (friend == null || entry == null) return null;
    return _readSnapshotFile(friend, entry);
  });

  Future<FriendScheduleImportPlan> planImport(
    FriendScheduleDocument document, {
    String? targetFriendId,
  }) => _serialized(() async {
    final read = await _readIndex();
    if (read.status == FriendScheduleStoreStatus.indexUnreadable) {
      throw const FriendScheduleIndexUnreadableException();
    }
    return _plan(read.index, document, targetFriendId: targetFriendId);
  });

  Future<FriendScheduleImportResult> commitImport(
    FriendScheduleDocument document, {
    required FriendScheduleImportPlan plan,
    String? name,
  }) => _serialized(() async {
    final read = await _readIndex();
    if (read.status == FriendScheduleStoreStatus.indexUnreadable) {
      throw const FriendScheduleIndexUnreadableException();
    }
    if (read.index.revision != plan.storeRevision) {
      throw const FriendSchedulePlanStaleException();
    }
    final freshPlan = _plan(
      read.index,
      document,
      targetFriendId: plan.targetFriendId,
    );
    if (freshPlan.kind != plan.kind ||
        freshPlan.targetFriendId != plan.targetFriendId ||
        freshPlan.digest != plan.digest) {
      throw const FriendSchedulePlanStaleException();
    }
    if (freshPlan.kind == FriendScheduleImportPlanKind.duplicate) {
      final existing = read.index.friend(freshPlan.targetFriendId!)!;
      // A duplicate import can still carry a new confirmed share identity (for
      // example after the sender reinstalled). Record the alias so future snapshots
      // from that identity match the same friend, without rewriting content.
      if (!existing.sourceIds.contains(document.sourceId)) {
        final next = read.index
            .withFriend(
              FriendScheduleFriend(
                friendId: existing.friendId,
                name: existing.name,
                sourceIds: _mergeSourceIds(
                  existing.sourceIds,
                  document.sourceId,
                ),
                createdAt: existing.createdAt,
                semesters: existing.semesters,
              ),
            )
            .withRevision(read.index.revision + 1);
        await _publishIndex(next);
        _bumpRevision();
      }
      return FriendScheduleImportResult(
        friendId: freshPlan.targetFriendId!,
        semesterKey: document.semesterKey,
        kind: freshPlan.kind,
        name: existing.name,
      );
    }

    final localName =
        freshPlan.targetFriendId == null ? _validatedName(name ?? '') : null;
    final index = read.index;
    final now = _clock();
    final friendId =
        freshPlan.targetFriendId ?? friendScheduleRandomToken();
    final snapshotId = friendScheduleRandomToken();
    final digest = freshPlan.digest;

    final existingFriend = index.friend(friendId);
    final isNewFriend = existingFriend == null;
    if (isNewFriend && index.friends.length >= _maxFriends) {
      throw const FriendScheduleQuotaExceededException('friends');
    }
    if (!isNewFriend &&
        existingFriend.semester(document.semesterKey) == null &&
        existingFriend.semesters.length >= _maxSemestersPerFriend) {
      throw const FriendScheduleQuotaExceededException('semesters');
    }
    await _ensureByteBudget(snapshotId, document);

    final snapshot = FriendScheduleSnapshot(
      document: document,
      friendId: friendId,
      importedAt: now,
    );
    await _writeSnapshotFile(friendId, snapshotId, snapshot);

    final semesterEntry = FriendScheduleSemesterEntry(
      semesterKey: document.semesterKey,
      semesterLabel: document.semesterLabel,
      snapshotId: snapshotId,
      exportedAt: document.exportedAt,
      importedAt: now,
      courseCount: document.courseCount,
      digest: digest,
    );

    final nextFriend =
        isNewFriend
            ? FriendScheduleFriend(
              friendId: friendId,
              name: localName!,
              sourceIds: List<String>.unmodifiable([document.sourceId]),
              createdAt: now,
              semesters: List<FriendScheduleSemesterEntry>.unmodifiable([
                semesterEntry,
              ]),
            )
            : FriendScheduleFriend(
              friendId: existingFriend.friendId,
              name: existingFriend.name,
              sourceIds: _mergeSourceIds(
                existingFriend.sourceIds,
                document.sourceId,
              ),
              createdAt: existingFriend.createdAt,
              semesters: _mergeSemesterEntry(existingFriend, semesterEntry),
            );

    final nextIndex = index
        .withFriend(nextFriend)
        .withRevision(index.revision + 1);
    await _publishIndex(nextIndex);
    _bumpRevision();

    return FriendScheduleImportResult(
      friendId: friendId,
      semesterKey: document.semesterKey,
      kind: freshPlan.kind,
      name: nextFriend.name,
    );
  });

  Future<void> renameFriend(String friendId, String name) =>
      _serialized(() async {
        final read = await _readIndex();
        if (read.status == FriendScheduleStoreStatus.indexUnreadable) {
          throw const FriendScheduleIndexUnreadableException();
        }
        final friend = read.index.friend(friendId);
        if (friend == null) return;
        final trimmed = _validatedName(name);
        final next = FriendScheduleFriend(
          friendId: friend.friendId,
          name: trimmed,
          sourceIds: friend.sourceIds,
          createdAt: friend.createdAt,
          semesters: friend.semesters,
        );
        final nextIndex = read.index
            .withFriend(next)
            .withRevision(read.index.revision + 1);
        await _publishIndex(nextIndex);
        _bumpRevision();
      });

  /// Deletes one friend. The index commit happens before snapshot recycling, and
  /// tombstones are written first so a backup restore cannot resurrect the
  /// record.
  Future<void> deleteFriend(String friendId) => _serialized(() async {
    final read = await _readIndex();
    if (read.status == FriendScheduleStoreStatus.indexUnreadable) {
      throw const FriendScheduleIndexUnreadableException();
    }
    final friend = read.index.friend(friendId);
    if (friend == null) return;
    await _appendTombstones([
      for (final entry in friend.semesters) entry.snapshotId,
    ]);
    final nextIndex = read.index
        .withoutFriend(friendId)
        .withRevision(read.index.revision + 1);
    await _publishIndex(nextIndex);
    try {
      final directory = Directory(
        '${(await _root()).path}${Platform.pathSeparator}$friendId',
      );
      if (await directory.exists()) await directory.delete(recursive: true);
    } catch (_) {
      // Recycling is best effort; the index no longer references the files.
    }
    _bumpRevision();
  });

  FriendScheduleImportPlan _plan(
    _FriendScheduleIndex index,
    FriendScheduleDocument document, {
    String? targetFriendId,
  }) {
    final digest = friendScheduleContentDigest(document);
    FriendScheduleFriend? friend;
    if (targetFriendId != null) {
      friend = index.friend(targetFriendId);
    } else {
      for (final candidate in index.friends) {
        if (candidate.sourceIds.contains(document.sourceId)) {
          friend = candidate;
          break;
        }
      }
    }
    if (friend == null) {
      return FriendScheduleImportPlan(
        kind: FriendScheduleImportPlanKind.newFriend,
        digest: digest,
        storeRevision: index.revision,
      );
    }
    final existing = friend.semester(document.semesterKey);
    if (existing == null) {
      return FriendScheduleImportPlan(
        kind: FriendScheduleImportPlanKind.newSemester,
        digest: digest,
        storeRevision: index.revision,
        targetFriendId: friend.friendId,
        existingFriendName: friend.name,
        existingSemesterCount: friend.semesters.length,
      );
    }
    if (existing.digest == digest) {
      return FriendScheduleImportPlan(
        kind: FriendScheduleImportPlanKind.duplicate,
        digest: digest,
        storeRevision: index.revision,
        targetFriendId: friend.friendId,
        existingFriendName: friend.name,
        oldExportedAt: existing.exportedAt,
        oldCourseCount: existing.courseCount,
        existingSemesterCount: friend.semesters.length,
      );
    }
    return FriendScheduleImportPlan(
      kind: FriendScheduleImportPlanKind.replaceSemester,
      digest: digest,
      storeRevision: index.revision,
      targetFriendId: friend.friendId,
      existingFriendName: friend.name,
      oldExportedAt: existing.exportedAt,
      oldCourseCount: existing.courseCount,
      existingSemesterCount: friend.semesters.length,
    );
  }

  List<FriendScheduleSemesterEntry> _mergeSemesterEntry(
    FriendScheduleFriend friend,
    FriendScheduleSemesterEntry entry,
  ) {
    final entries = <FriendScheduleSemesterEntry>[];
    var replaced = false;
    for (final existing in friend.semesters) {
      if (existing.semesterKey == entry.semesterKey) {
        entries.add(entry);
        replaced = true;
      } else {
        entries.add(existing);
      }
    }
    if (!replaced) entries.add(entry);
    return List<FriendScheduleSemesterEntry>.unmodifiable(entries);
  }

  List<String> _mergeSourceIds(List<String> existing, String sourceId) {
    if (existing.contains(sourceId)) return existing;
    return List<String>.unmodifiable([...existing, sourceId]);
  }

  Future<void> _ensureByteBudget(
    String snapshotId,
    FriendScheduleDocument document,
  ) async {
    var total = 0;
    final root = await _root();
    try {
      await for (final entity in root.list(recursive: true, followLinks: false)) {
        if (entity is File && entity.path.endsWith('.json')) {
          total += await entity.length();
        }
      }
    } catch (_) {
      // A failed scan must not block an import.
      return;
    }
    final projected = utf8.encode(encodeFriendSchedule(document)).length;
    if (total + projected > _maxTotalSnapshotBytes) {
      throw const FriendScheduleQuotaExceededException('bytes');
    }
  }

  Future<void> _writeSnapshotFile(
    String friendId,
    String snapshotId,
    FriendScheduleSnapshot snapshot,
  ) async {
    final root = await _root();
    final directory = Directory(
      '${root.path}${Platform.pathSeparator}$friendId',
    );
    if (!await directory.exists()) {
      await directory.create(recursive: true);
    }
    final target = File(
      '${directory.path}${Platform.pathSeparator}$snapshotId.json',
    );
    final temporary = File('${target.path}.tmp.${_clock().microsecondsSinceEpoch}');
    final payload = jsonEncode({
      'schemaVersion': friendScheduleIndexSchemaVersion,
      'friendId': snapshot.friendId,
      'importedAt': snapshot.importedAt.toUtc().toIso8601String(),
      'document': snapshot.document.toJson(),
    });
    try {
      await temporary.writeAsString(payload, flush: true);
      await temporary.rename(target.path);
    } finally {
      try {
        if (await temporary.exists()) await temporary.delete();
      } catch (_) {
        // Ignore cleanup failures; the sweep removes stale temp files.
      }
    }
  }

  Future<FriendScheduleSnapshot?> _readSnapshotFile(
    FriendScheduleFriend friend,
    FriendScheduleSemesterEntry entry,
  ) async {
    final root = await _root();
    final file = File(
      '${root.path}${Platform.pathSeparator}${friend.friendId}'
      '${Platform.pathSeparator}${entry.snapshotId}.json',
    );
    if (!await file.exists()) return null;
    late final Object? decoded;
    try {
      decoded = jsonDecode(await file.readAsString());
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    if (decoded['schemaVersion'] != friendScheduleIndexSchemaVersion) {
      return null;
    }
    if (decoded['friendId'] != friend.friendId) return null;
    final importedAt = _tryInstant(decoded['importedAt']);
    if (importedAt == null) return null;
    final validation = validateFriendScheduleJson(decoded['document']);
    final document = validation.document;
    if (document == null) return null;
    if (friendScheduleContentDigest(document) != entry.digest) return null;
    return FriendScheduleSnapshot(
      document: document,
      friendId: friend.friendId,
      importedAt: importedAt,
    );
  }

  Future<_IndexRead> _readIndex() async {
    final indexFile = await _indexFile();
    final primaryExists = await indexFile.exists();
    final primary = await _tryReadIndex(indexFile);
    if (primary != null) {
      return _IndexRead(primary, FriendScheduleStoreStatus.ok);
    }
    final backupFile = await _backupFile();
    final backupExists = await backupFile.exists();
    if (!primaryExists && !backupExists) {
      // A fresh install has no index yet; that is not corruption.
      return _IndexRead(
        _FriendScheduleIndex.empty(),
        FriendScheduleStoreStatus.ok,
      );
    }
    final backup = await _tryReadIndex(backupFile);
    if (backup != null) {
      // A backup can predate a deletion, so tombstoned snapshots must be
      // filtered out before the recovered index is trusted.
      final tombstones = await _readTombstones();
      return _IndexRead(
        _applyTombstones(backup, tombstones),
        FriendScheduleStoreStatus.recoveredFromBackup,
      );
    }
    return _IndexRead(
      _FriendScheduleIndex.empty(),
      FriendScheduleStoreStatus.indexUnreadable,
    );
  }

  Future<Set<String>> _readTombstones() async {
    final file = await _tombstoneFile();
    if (!await file.exists()) return const <String>{};
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return const <String>{};
      final raw = decoded['snapshotIds'];
      if (raw is! List) return const <String>{};
      return {
        for (final value in raw)
          if (value is String && _token.hasMatch(value)) value,
      };
    } catch (_) {
      return const <String>{};
    }
  }

  _FriendScheduleIndex _applyTombstones(
    _FriendScheduleIndex index,
    Set<String> tombstones,
  ) {
    if (tombstones.isEmpty) return index;
    final friends = <FriendScheduleFriend>[];
    for (final friend in index.friends) {
      final semesters = [
        for (final entry in friend.semesters)
          if (!tombstones.contains(entry.snapshotId)) entry,
      ];
      if (semesters.isEmpty) continue;
      friends.add(
        FriendScheduleFriend(
          friendId: friend.friendId,
          name: friend.name,
          sourceIds: friend.sourceIds,
          createdAt: friend.createdAt,
          semesters: List<FriendScheduleSemesterEntry>.unmodifiable(semesters),
        ),
      );
    }
    return _FriendScheduleIndex(
      friends: List<FriendScheduleFriend>.unmodifiable(friends),
      revision: index.revision,
    );
  }

  Future<_FriendScheduleIndex?> _tryReadIndex(File file) async {
    if (!await file.exists()) return null;
    try {
      final decoded = jsonDecode(await file.readAsString());
      return _FriendScheduleIndex.tryParse(decoded);
    } on FormatException {
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Publishes [index] as the new primary index and refreshes the backup.
  ///
  /// Order: write the new payload to a temporary file, rename it over the
  /// primary (the commit point), then copy the committed payload into the
  /// backup. A crash before the rename leaves the previous primary and backup
  /// readable; a crash before the backup refresh leaves a backup that is at most
  /// one commit old, which tombstones keep from resurrecting deletions.
  Future<void> _publishIndex(_FriendScheduleIndex index) async {
    final root = await _root();
    final stamp = _clock().microsecondsSinceEpoch;
    final primary = File(
      '${root.path}${Platform.pathSeparator}$friendScheduleIndexFileName',
    );
    final backup = File(
      '${root.path}${Platform.pathSeparator}$friendScheduleIndexBackupFileName',
    );
    final temporary = File('${primary.path}.tmp.$stamp');
    await temporary.writeAsString(jsonEncode(index.toJson()), flush: true);
    try {
      await temporary.rename(primary.path);
    } finally {
      try {
        if (await temporary.exists()) await temporary.delete();
      } catch (_) {
        // Ignore cleanup failures.
      }
    }
    final backupTemporary = File('${backup.path}.tmp.$stamp');
    try {
      await backupTemporary.writeAsBytes(
        await primary.readAsBytes(),
        flush: true,
      );
      await backupTemporary.rename(backup.path);
    } catch (_) {
      // Backup refresh is best effort; the committed primary stays valid.
    } finally {
      try {
        if (await backupTemporary.exists()) await backupTemporary.delete();
      } catch (_) {
        // Ignore cleanup failures.
      }
    }
  }

  Future<void> _appendTombstones(List<String> snapshotIds) async {
    if (snapshotIds.isEmpty) return;
    final file = await _tombstoneFile();
    final existing = <String>[];
    if (await file.exists()) {
      try {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is Map && decoded['snapshotIds'] is List) {
          for (final value in decoded['snapshotIds'] as List) {
            if (value is String && _token.hasMatch(value)) existing.add(value);
          }
        }
      } catch (_) {
        // A corrupt tombstone file is replaced by the new set below.
      }
    }
    final merged = <String>{...existing, ...snapshotIds};
    final temporary = File(
      '${file.path}.tmp.${_clock().microsecondsSinceEpoch}',
    );
    try {
      await temporary.writeAsString(
        jsonEncode({'snapshotIds': merged.toList(growable: false)}),
        flush: true,
      );
      await temporary.rename(file.path);
    } finally {
      try {
        if (await temporary.exists()) await temporary.delete();
      } catch (_) {
        // Ignore cleanup failures.
      }
    }
  }

  String _validatedName(String value) {
    final name = value.trim();
    if (name.isEmpty ||
        name.runes.length > FriendScheduleLimits.maxFriendNameLength ||
        RegExp(r'[\u0000-\u001F\u007F]').hasMatch(name)) {
      throw const FriendScheduleStoreException('invalid_name');
    }
    return name;
  }

  void _bumpRevision() {
    _storeRevision++;
    revision.value = _storeRevision;
  }
}

class _IndexRead {
  const _IndexRead(this.index, this.status);

  final _FriendScheduleIndex index;
  final FriendScheduleStoreStatus status;
}

class _FriendScheduleIndex {
  const _FriendScheduleIndex({
    required this.friends,
    required this.revision,
  });

  factory _FriendScheduleIndex.empty() =>
      const _FriendScheduleIndex(friends: [], revision: 0);

  final List<FriendScheduleFriend> friends;
  final int revision;

  FriendScheduleFriend? friend(String friendId) {
    for (final entry in friends) {
      if (entry.friendId == friendId) return entry;
    }
    return null;
  }

  _FriendScheduleIndex withFriend(FriendScheduleFriend friend) {
    final next = <FriendScheduleFriend>[];
    var replaced = false;
    for (final entry in friends) {
      if (entry.friendId == friend.friendId) {
        next.add(friend);
        replaced = true;
      } else {
        next.add(entry);
      }
    }
    if (!replaced) next.add(friend);
    return _FriendScheduleIndex(
      friends: List<FriendScheduleFriend>.unmodifiable(next),
      revision: revision,
    );
  }

  _FriendScheduleIndex withoutFriend(String friendId) => _FriendScheduleIndex(
    friends: List<FriendScheduleFriend>.unmodifiable([
      for (final entry in friends)
        if (entry.friendId != friendId) entry,
    ]),
    revision: revision,
  );

  _FriendScheduleIndex withRevision(int value) =>
      _FriendScheduleIndex(friends: friends, revision: value);

  Map<String, dynamic> toJson() => {
    'schemaVersion': friendScheduleIndexSchemaVersion,
    'revision': revision,
    'friends': [for (final entry in friends) entry.toJson()],
  };

  static _FriendScheduleIndex? tryParse(Object? raw) {
    if (raw is! Map) return null;
    if (raw['schemaVersion'] != friendScheduleIndexSchemaVersion) return null;
    final revision = raw['revision'];
    final rawFriends = raw['friends'];
    if (revision is! int || revision < 0 || rawFriends is! List) return null;
    final friends = <FriendScheduleFriend>[];
    final friendIds = <String>{};
    for (final value in rawFriends) {
      final friend = FriendScheduleFriend.tryParse(value);
      if (friend == null || !friendIds.add(friend.friendId)) return null;
      friends.add(friend);
    }
    return _FriendScheduleIndex(
      friends: List<FriendScheduleFriend>.unmodifiable(friends),
      revision: revision,
    );
  }
}

final RegExp _token = RegExp(r'^[A-Za-z0-9_-]+$');
final RegExp _digest = RegExp(r'^[0-9a-f]{64}$');

DateTime? _tryInstant(Object? raw) {
  if (raw is! String) return null;
  final parsed = DateTime.tryParse(raw);
  return parsed?.toUtc();
}
