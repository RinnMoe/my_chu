import 'dart:convert';
import 'dart:io';

import '../../capabilities/account_file_cache.dart';
import '../logging/logger.dart';
import 'chaoxing_models.dart';

class ChaoxingCacheStats {
  const ChaoxingCacheStats({required this.bytes, required this.files});

  final int bytes;
  final int files;

  static const empty = ChaoxingCacheStats(bytes: 0, files: 0);

  @override
  bool operator ==(Object other) =>
      other is ChaoxingCacheStats &&
      other.bytes == bytes &&
      other.files == files;

  @override
  int get hashCode => Object.hash(bytes, files);
}

/// 学习通本地缓存：按 UID 哈希隔离，磁盘保留 7 天，新鲜窗口 2 分钟。
class ChaoxingCache {
  ChaoxingCache({Future<Directory> Function()? rootProvider})
    : _files = AccountFileCache(
        namespace: 'chaoxing',
        rootProvider: rootProvider,
      );

  static const freshWindow = Duration(minutes: 2);
  static const maxAge = Duration(days: 7);

  final AccountFileCache _files;

  Future<File> _sectionFile(String uid, ChaoxingSection section) async {
    final dir = await _files.accountDirectory(uid);
    return File('${dir.path}${Platform.pathSeparator}${section.name}.json');
  }

  bool isFresh(ChaoxingPageData data, {required DateTime now}) =>
      now.toUtc().difference(data.fetchedAt.toUtc()) < freshWindow;

  Future<void> writeSection(
    String uid,
    ChaoxingSection section,
    ChaoxingPageData data,
  ) async {
    try {
      final file = await _sectionFile(uid, section);
      await _files.writeJson(file, data.toJson());
    } on Object catch (error, stackTrace) {
      _logError(error, stackTrace, '学习通缓存写入失败');
      // 缓存写入失败不影响主流程。
    }
  }

  Future<ChaoxingPageData?> readSection(
    String uid,
    ChaoxingSection section, {
    required DateTime now,
  }) async {
    try {
      final file = await _sectionFile(uid, section);
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return null;
      final page = ChaoxingPageData.fromJson(
        Map<String, dynamic>.from(decoded),
      );
      if (now.toUtc().difference(page.fetchedAt.toUtc()) > maxAge) {
        await file.delete();
        return null;
      }
      return page;
    } on Object catch (error, stackTrace) {
      _logError(error, stackTrace, '学习通缓存读取失败');
      return null;
    }
  }

  Future<ChaoxingCacheStats> stats(String uid) async {
    try {
      final stats = await _files.stats(uid);
      return ChaoxingCacheStats(bytes: stats.bytes, files: stats.files);
    } on Object catch (error, stackTrace) {
      _logError(error, stackTrace, '学习通缓存统计失败');
      return ChaoxingCacheStats.empty;
    }
  }

  Future<void> clear(String uid) async {
    try {
      await _files.clearAccount(uid);
    } on Object catch (error, stackTrace) {
      _logError(error, stackTrace, '学习通缓存清理失败');
      rethrow;
    }
  }

  static void _logError(Object error, StackTrace stackTrace, String context) {
    AppLogger.error(error, stackTrace: stackTrace, context: context);
  }
}
