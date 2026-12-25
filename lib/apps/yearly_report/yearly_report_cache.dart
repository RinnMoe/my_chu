import 'dart:convert';
import 'dart:io';

import '../../capabilities/account_file_cache.dart';
import 'wrapped_stats_service.dart';

class YearlyCachedReport {
  const YearlyCachedReport({
    required this.year,
    required this.generatedAt,
    required this.snapshot,
    required this.report,
  });

  final int year;
  final String generatedAt;
  final Map<String, Object?> snapshot;
  final Map<String, Object?> report;
}

class YearlyPkState {
  const YearlyPkState({
    required this.actorId,
    required this.joined,
    this.submittedAt,
  });

  final String actorId;
  final bool joined;
  final String? submittedAt;
}

/// Account-scoped atomic disk cache for annual report snapshots and view data.
class YearlyReportCache {
  YearlyReportCache({AccountFileCache? files})
    : _files = files ?? AccountFileCache(namespace: 'yearly_report');

  static const _cacheVersion = 1;
  final AccountFileCache _files;

  Future<File> _cacheFile(String accountKey, int year) async {
    final dir = await _files.accountDirectory(accountKey);
    return File('${dir.path}${Platform.pathSeparator}wrapped_$year.json');
  }

  Future<File> _pkStateFile(String accountKey, int year) async {
    final dir = await _files.accountDirectory(accountKey);
    return File('${dir.path}${Platform.pathSeparator}wrapped_pk_$year.json');
  }

  Future<YearlyPkState?> readPkState(String accountKey, int year) async {
    if (accountKey.trim().isEmpty) return null;
    try {
      final file = await _pkStateFile(accountKey, year);
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return null;
      final actorId = decoded['actorId'];
      if (actorId is! String || actorId.trim().isEmpty) return null;
      return YearlyPkState(
        actorId: actorId.trim(),
        joined: decoded['joined'] == true,
        submittedAt: decoded['submittedAt'] as String?,
      );
    } on Object {
      return null;
    }
  }

  Future<YearlyPkState> ensurePkActor(String accountKey, int year) async {
    final existing = await readPkState(accountKey, year);
    if (existing != null) return existing;
    final created = YearlyPkState(
      actorId: WrappedStatsService.generateActorId(),
      joined: false,
    );
    await writePkState(accountKey, year, created);
    return created;
  }

  Future<void> writePkState(
    String accountKey,
    int year,
    YearlyPkState state,
  ) async {
    if (accountKey.trim().isEmpty) return;
    final file = await _pkStateFile(accountKey, year);
    await _files.writeJson(file, <String, dynamic>{
      'actorId': state.actorId,
      'joined': state.joined,
      if (state.submittedAt != null) 'submittedAt': state.submittedAt,
    });
  }

  Future<YearlyCachedReport?> read(String accountKey, int year) async {
    if (accountKey.trim().isEmpty) return null;
    try {
      final file = await _cacheFile(accountKey, year);
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return null;
      if (decoded['cacheVersion'] != _cacheVersion) return null;
      if (decoded['year'] != year) return null;
      final generatedAt = decoded['generatedAt'];
      final snapshot = decoded['snapshot'];
      final report = decoded['report'];
      if (generatedAt is! String ||
          generatedAt.isEmpty ||
          snapshot is! Map ||
          report is! Map) {
        return null;
      }
      return YearlyCachedReport(
        year: year,
        generatedAt: generatedAt,
        snapshot: _stringKeyMap(snapshot),
        report: _stringKeyMap(report),
      );
    } on Object {
      return null;
    }
  }

  Future<void> write(
    String accountKey,
    int year, {
    required Map<String, Object?> snapshot,
    required Map<String, Object?> report,
    required String generatedAt,
  }) async {
    if (accountKey.trim().isEmpty) return;
    final file = await _cacheFile(accountKey, year);
    await _files.writeJson(file, <String, dynamic>{
      'cacheVersion': _cacheVersion,
      'year': year,
      'generatedAt': generatedAt,
      'snapshot': snapshot,
      'report': report,
    });
  }

  static Map<String, Object?> _stringKeyMap(Map<Object?, Object?> raw) =>
      <String, Object?>{
        for (final entry in raw.entries)
          if (entry.key is String) entry.key as String: entry.value,
      };
}
