import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/auth_service.dart';
import '../../services/logging/logger.dart';

/// Account-scoped preferences shared by course notes and replay progress.
class CourseRecordPreferences {
  const CourseRecordPreferences(
    this.namespace, {
    this.preferences,
    this.ownerLoader,
    this.identityRevision,
  });

  final String namespace;
  final SharedPreferences? preferences;
  final Future<String> Function()? ownerLoader;
  final int? identityRevision;

  static final Map<String, Future<void>> _writeTails = {};

  CourseRecordPreferences forCurrentIdentity() => CourseRecordPreferences(
    namespace,
    preferences: preferences,
    ownerLoader: ownerLoader,
    identityRevision: identityRevision ?? AuthService.identityRevision,
  );

  Future<String> _owner() async {
    final loader = ownerLoader;
    if (loader != null) return loader();
    final account = await AuthService.getCurrentAccount();
    if (account == null) throw StateError('课程记录需要当前账号');
    return account.accountKey;
  }

  Future<({String owner, String key, SharedPreferences prefs})> _open(
    int revision,
  ) async {
    _requireCurrent(revision);
    final owner = await _owner();
    final prefs = preferences ?? await SharedPreferences.getInstance();
    _requireCurrent(revision);
    final key = '$namespace.v1.${sha256.convert(utf8.encode(owner))}';
    return (owner: owner, key: key, prefs: prefs);
  }

  static void _requireCurrent(int revision) {
    if (revision != AuthService.identityRevision) {
      throw StateError('课程记录账号已切换');
    }
  }

  Future<void> _verifyOwner(String owner, int revision) async {
    final current = await _owner();
    _requireCurrent(revision);
    if (current != owner) throw StateError('课程记录账号已切换');
  }

  Future<String?> read() async {
    final revision = identityRevision ?? AuthService.identityRevision;
    final scope = await _open(revision);
    await _writeTails[scope.key];
    _requireCurrent(revision);
    return scope.prefs.getString(scope.key);
  }

  Future<void> update(String? Function(String? source) change) async {
    final revision = identityRevision ?? AuthService.identityRevision;
    final scope = await _open(revision);
    final previous = _writeTails[scope.key] ?? Future<void>.value();
    final write = previous.then<void>((_) async {
      await _verifyOwner(scope.owner, revision);
      _requireCurrent(revision);
      final original = scope.prefs.getString(scope.key);
      final updated = change(original);
      if (updated == null) return;
      try {
        if (!await scope.prefs.setString(scope.key, updated)) {
          throw StateError('课程记录保存失败');
        }
      } catch (error, stackTrace) {
        AppLogger.error(error, stackTrace: stackTrace, context: '课程记录本地存储写入失败');
        // SharedPreferences updates its in-memory value before writing to disk.
        try {
          if (original == null) {
            await scope.prefs.remove(scope.key);
          } else {
            await scope.prefs.setString(scope.key, original);
          }
        } catch (rollbackError, rollbackStack) {
          AppLogger.error(
            rollbackError,
            stackTrace: rollbackStack,
            context: '课程记录本地存储回滚失败',
          );
          // Keep the original storage failure.
        }
        rethrow;
      }
    });
    final tail = write.then<void>((_) {}, onError: (Object _) {});
    _writeTails[scope.key] = tail;
    try {
      await write;
    } finally {
      if (identical(_writeTails[scope.key], tail)) {
        _writeTails.remove(scope.key);
      }
    }
  }

  /// Removes every persisted key under [namespace] across accounts after
  /// awaiting any active serialized writes.
  static Future<void> clearNamespace(
    String namespace, {
    SharedPreferences? preferences,
  }) async {
    final prefix = '$namespace.v1.';
    final pending = _writeTails.entries
        .where((entry) => entry.key.startsWith(prefix))
        .map((entry) => entry.value)
        .toList(growable: false);
    if (pending.isNotEmpty) {
      await Future.wait(pending);
    }
    final prefs = preferences ?? await SharedPreferences.getInstance();
    final keys = prefs
        .getKeys()
        .where((key) => key.startsWith(prefix))
        .toList(growable: false);
    for (final key in keys) {
      await prefs.remove(key);
    }
  }
}
