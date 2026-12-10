import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:path_provider/path_provider.dart';

import 'logging/logger.dart';

/// iOS 版在 Mac 上运行时的安全存储兜底。
///
/// 通过 PlayCover 等方式侧载到 Mac 的 iOS 应用是 ad-hoc 签名，没有
/// `application-identifier` / 钥匙串访问组权限，所有钥匙串写入都会返回
/// errSecMissingEntitlement (-34018)。会话迁移因此失败，宿主进入
/// `HostAuthStatus.storageError`，“登录校园账号”等入口全部失效。
///
/// 仅当“iOS 应用运行在 Mac 上”且探测确认钥匙串缺少权限时，才把
/// [FlutterSecureStoragePlatform.instance] 替换为应用沙盒容器内的文件存储；
/// iPhone/iPad 真机与正常签名的 Mac 运行永远继续使用钥匙串。
class SecureStorageFallback {
  SecureStorageFallback._();

  static const _channel = MethodChannel('mychu/host_environment');
  static const _probeKey = 'mychu.keychain_probe';
  static const _errSecMissingEntitlement = -34018;
  static const fileName = 'secure_storage_fallback.json';

  static Future<void>? _installation;

  /// 在任何安全存储读写之前调用；可重复调用，只执行一次。
  static Future<void> ensureInstalled() => _installation ??= _install();

  static Future<void> _install() async {
    if (kIsWeb || !Platform.isIOS) return;
    try {
      if (!await _isiOSAppOnMac()) return;
      if (await _keychainWritable()) return;
      final directory = await getApplicationSupportDirectory();
      await directory.create(recursive: true);
      FlutterSecureStoragePlatform.instance = FileSecureStoragePlatform(
        File('${directory.path}/$fileName'),
      );
      AppLogger.warn('钥匙串缺少权限（ad-hoc 签名的 Mac 运行），安全存储改用应用容器内文件');
    } catch (error, diagnosticStack) {
      AppLogger.error(
        error,
        stackTrace: diagnosticStack,
        context: '检测钥匙串可用性失败',
      );
    }
  }

  static Future<bool> _isiOSAppOnMac() async {
    try {
      return await _channel.invokeMethod<bool>('isiOSAppOnMac') ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<bool> _keychainWritable() async {
    const storage = FlutterSecureStorage();
    try {
      await storage.write(key: _probeKey, value: '1');
      await storage.delete(key: _probeKey);
      return true;
    } on PlatformException catch (error) {
      if (isMissingEntitlement(error)) return false;
      rethrow;
    }
  }

  @visibleForTesting
  static bool isMissingEntitlement(PlatformException error) =>
      error.details == _errSecMissingEntitlement ||
      '${error.details}' == '$_errSecMissingEntitlement' ||
      (error.message ?? '').contains('entitlement');
}

/// 以单个 JSON 文件保存键值对的 [FlutterSecureStoragePlatform]。
///
/// 文件位于应用沙盒容器（仅当前用户可读写）。所有操作串行执行，
/// 写入先落临时文件再原子替换，避免中途退出损坏已有会话。
class FileSecureStoragePlatform extends FlutterSecureStoragePlatform {
  FileSecureStoragePlatform(this._file);

  final File _file;
  Map<String, String>? _cache;
  Future<void> _tail = Future<void>.value();

  Future<T> _serialized<T>(Future<T> Function(Map<String, String> data) run) {
    final completer = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        completer.complete(await run(await _load()));
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }

  Future<Map<String, String>> _load() async {
    final cached = _cache;
    if (cached != null) return cached;
    final Map<String, String> data;
    if (await _file.exists()) {
      final decoded = jsonDecode(await _file.readAsString());
      data = (decoded as Map<String, dynamic>).map(
        (key, value) => MapEntry(key, value as String),
      );
    } else {
      data = <String, String>{};
    }
    return _cache = data;
  }

  Future<void> _save(Map<String, String> data) async {
    final temporary = File('${_file.path}.tmp');
    await temporary.writeAsString(jsonEncode(data), flush: true);
    await temporary.rename(_file.path);
  }

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) => _serialized((data) async {
    final next = Map<String, String>.of(data)..[key] = value;
    await _save(next);
    _cache = next;
  });

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) => _serialized((data) async => data[key]);

  @override
  Future<bool> containsKey({
    required String key,
    required Map<String, String> options,
  }) => _serialized((data) async => data.containsKey(key));

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) => _serialized((data) async {
    if (!data.containsKey(key)) return;
    final next = Map<String, String>.of(data)..remove(key);
    await _save(next);
    _cache = next;
  });

  @override
  Future<Map<String, String>> readAll({
    required Map<String, String> options,
  }) => _serialized((data) async => Map<String, String>.of(data));

  @override
  Future<void> deleteAll({required Map<String, String> options}) =>
      _serialized((data) async {
        if (data.isEmpty) return;
        await _save(const <String, String>{});
        _cache = <String, String>{};
      });
}
