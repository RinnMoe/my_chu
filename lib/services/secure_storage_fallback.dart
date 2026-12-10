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
      final sealer = await SecureEnclaveSealer.probe();
      FlutterSecureStoragePlatform.instance = FileSecureStoragePlatform(
        File('${directory.path}/$fileName'),
        sealer: sealer,
        protectFile: SecureEnclaveSealer.protectFile,
      );
      AppLogger.warn(
        '钥匙串缺少权限（ad-hoc 签名的 Mac 运行），安全存储改用应用容器内文件'
        '${sealer == null ? '（Secure Enclave 不可用，未加密）' : '（Secure Enclave 加密）'}',
      );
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
/// 文件位于应用沙盒容器，权限为仅所有者可读写且不参与备份。提供 [sealer] 时，
/// 内容由 Secure Enclave 密钥加密，文件被复制到其他设备（备份恢复、磁盘镜像）
/// 后无法解开；它不能防御本机上已能读取容器的软件。所有操作串行执行，
/// 写入先落临时文件再原子替换，避免中途退出损坏已有会话。
class FileSecureStoragePlatform extends FlutterSecureStoragePlatform {
  FileSecureStoragePlatform(this._file, {this.sealer, this.protectFile});

  /// 外层信封的键。信封是 JSON 对象，不会与普通的字符串条目冲突。
  static const envelopeKey = '__mychu_storage__';
  static const scheme = 'secure-enclave-p256-v1';

  final File _file;
  final StorageSealer? sealer;
  final Future<void> Function(String path)? protectFile;
  SealingKey? _sealingKey;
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
    Map<String, String> data;
    var needsSealing = false;
    try {
      if (await _file.exists()) {
        final decoded = jsonDecode(await _file.readAsString());
        final envelope = (decoded as Map<String, dynamic>)[envelopeKey];
        if (envelope is Map<String, dynamic>) {
          data = await _openEnvelope(envelope);
        } else {
          data = decoded.map((key, value) => MapEntry(key, value as String));
          needsSealing = sealer != null;
        }
      } else {
        data = <String, String>{};
      }
    } catch (error, stackTrace) {
      // 无法解开（换了设备、文件损坏）：当作没有会话，让用户重新登录。
      AppLogger.error(
        error,
        stackTrace: stackTrace,
        context: '读取安全存储兜底文件失败，已忽略其内容',
      );
      data = <String, String>{};
    }
    _cache = data;
    if (needsSealing) {
      try {
        await _save(data);
      } catch (error, stackTrace) {
        AppLogger.error(error, stackTrace: stackTrace, context: '加密旧版明文兜底文件失败');
      }
    }
    return data;
  }

  Future<Map<String, String>> _openEnvelope(
    Map<String, dynamic> envelope,
  ) async {
    final active = sealer;
    if (active == null || envelope['scheme'] != scheme) {
      throw StateError('无法解密兜底文件：${envelope['scheme']}');
    }
    final key = SealingKey(
      blob: base64Decode(envelope['key'] as String),
      publicKey: base64Decode(envelope['publicKey'] as String),
    );
    final plain = await active.open(
      key,
      base64Decode(envelope['sealed'] as String),
    );
    _sealingKey = key;
    final decoded = jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
    return decoded.map((key, value) => MapEntry(key, value as String));
  }

  Future<String> _encode(Map<String, String> data) async {
    final active = sealer;
    if (active != null) {
      try {
        final key = _sealingKey ??= await active.createKey();
        final sealed = await active.seal(
          key,
          Uint8List.fromList(utf8.encode(jsonEncode(data))),
        );
        return jsonEncode({
          envelopeKey: {
            'scheme': scheme,
            'key': base64Encode(key.blob),
            'publicKey': base64Encode(key.publicKey),
            'sealed': base64Encode(sealed),
          },
        });
      } catch (error, stackTrace) {
        // 宁可退回明文也不让用户无法登录；文件权限仍为仅所有者可读。
        AppLogger.error(error, stackTrace: stackTrace, context: 'Secure Enclave 加密失败，改写明文');
      }
    }
    return jsonEncode(data);
  }

  Future<void> _save(Map<String, String> data) async {
    final temporary = File('${_file.path}.tmp');
    await temporary.writeAsString(await _encode(data), flush: true);
    try {
      await protectFile?.call(temporary.path);
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '收紧兜底文件权限失败');
    }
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

/// Secure Enclave 公钥句柄：[blob] 只能在本机的 Secure Enclave 里使用，
/// [publicKey] 用于不触碰 Secure Enclave 的加密。
class SealingKey {
  const SealingKey({required this.blob, required this.publicKey});

  final Uint8List blob;
  final Uint8List publicKey;
}

/// 把数据密封到绑定设备的密钥上。
abstract class StorageSealer {
  Future<SealingKey> createKey();
  Future<Uint8List> seal(SealingKey key, Uint8List plaintext);
  Future<Uint8List> open(SealingKey key, Uint8List sealed);
}

/// 通过原生通道调用 Secure Enclave（见 `ios/Runner/AppDelegate.swift`）。
class SecureEnclaveSealer implements StorageSealer {
  const SecureEnclaveSealer._();

  static const _channel = MethodChannel('mychu/host_environment');

  /// 仅当 Secure Enclave 存在且“创建密钥 → 加密 → 解密”自检通过时返回实例。
  /// PlayCover 等环境下该能力未必可用，此时调用方应退回普通文件。
  static Future<SecureEnclaveSealer?> probe() async {
    try {
      if (!(await _channel.invokeMethod<bool>('secureEnclaveAvailable') ??
          false)) {
        return null;
      }
      const sealer = SecureEnclaveSealer._();
      final key = await sealer.createKey();
      final probe = Uint8List.fromList(utf8.encode('mychu'));
      final opened = await sealer.open(key, await sealer.seal(key, probe));
      return listEquals(opened, probe) ? sealer : null;
    } on MissingPluginException {
      return null;
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: 'Secure Enclave 自检失败');
      return null;
    }
  }

  static Future<void> protectFile(String path) async {
    await _channel.invokeMethod<bool>('protectFile', {'path': path});
  }

  @override
  Future<SealingKey> createKey() async {
    final result = await _channel.invokeMapMethod<String, Object?>(
      'secureEnclaveCreateKey',
    );
    return SealingKey(
      blob: result!['blob']! as Uint8List,
      publicKey: result['publicKey']! as Uint8List,
    );
  }

  @override
  Future<Uint8List> seal(SealingKey key, Uint8List plaintext) async =>
      (await _channel.invokeMethod<Uint8List>('secureEnclaveSeal', {
        'publicKey': key.publicKey,
        'plaintext': plaintext,
      }))!;

  @override
  Future<Uint8List> open(SealingKey key, Uint8List sealed) async =>
      (await _channel.invokeMethod<Uint8List>('secureEnclaveOpen', {
        'keyBlob': key.blob,
        'sealed': sealed,
      }))!;
}
