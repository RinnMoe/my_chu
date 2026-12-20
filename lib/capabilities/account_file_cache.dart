import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';

/// Shared on-disk layout for per-account feature caches.
///
/// This helper only owns cache-directory mechanics: account isolation, nested
/// paths, size accounting, recursive clearing and atomic JSON replacement.
/// Feature caches remain responsible for their schemas, TTLs and error policy.
class AccountFileCache {
  AccountFileCache({
    required this.namespace,
    this.digestLength = 64,
    Future<Directory> Function()? rootProvider,
  }) : assert(namespace.isNotEmpty),
       assert(digestLength > 0 && digestLength <= 64),
       _rootProvider = rootProvider ?? _defaultRootProvider(namespace);

  final String namespace;

  /// Existing caches may keep a shorter digest for directory-name
  /// compatibility; new caches should use the default full SHA-256 digest.
  final int digestLength;
  final Future<Directory> Function() _rootProvider;

  static int _tempSequence = 0;

  static Future<Directory> Function() _defaultRootProvider(String namespace) {
    return () async {
      Directory base;
      try {
        base = await getApplicationCacheDirectory();
      } on Object {
        base = await getApplicationSupportDirectory();
      }
      return Directory('${base.path}${Platform.pathSeparator}$namespace');
    };
  }

  /// Stable filesystem segment for an account or other cache identity.
  String digest(String value) =>
      sha256.convert(utf8.encode(value)).toString().substring(0, digestLength);

  Future<Directory> accountDirectory(
    String accountId, [
    Iterable<String> children = const <String>[],
  ]) async {
    final root = await _rootProvider();
    return Directory(
      <String>[
        root.path,
        digest(accountId),
        ...children,
      ].join(Platform.pathSeparator),
    );
  }

  Future<({int bytes, int files})> stats(String accountId) async {
    final directory = await accountDirectory(accountId);
    if (!await directory.exists()) return (bytes: 0, files: 0);
    var bytes = 0;
    var files = 0;
    await for (final entity in directory.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File) continue;
      files++;
      bytes += await entity.length();
    }
    return (bytes: bytes, files: files);
  }

  Future<void> clearAccount(String accountId) async {
    final directory = await accountDirectory(accountId);
    if (await directory.exists()) {
      await directory.delete(recursive: true);
    }
  }

  /// Replaces [file] with an encoded payload after writing a complete temp file.
  Future<void> writeJson(File file, Map<String, dynamic> payload) async {
    if (!await file.parent.exists()) {
      await file.parent.create(recursive: true);
    }
    final suffix =
        '${DateTime.now().microsecondsSinceEpoch}_${++_tempSequence}';
    final temporary = File('${file.path}.$suffix.tmp');
    try {
      await temporary.writeAsString(jsonEncode(payload), flush: true);
      // POSIX rename 可直接原子替换；Windows 上需先移走旧目标。
      if (Platform.isWindows && await file.exists()) await file.delete();
      await temporary.rename(file.path);
    } finally {
      try {
        if (await temporary.exists()) await temporary.delete();
      } on Object {
        // 清理临时文件失败不应掩盖原始写入结果。
      }
    }
  }
}
