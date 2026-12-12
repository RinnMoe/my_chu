import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mychu/services/secure_storage_fallback.dart';

/// 测试用密封器：对字节做 XOR 并校验尾部标记，模拟“只有持有密钥块才能打开”。
class _FakeSealer implements StorageSealer {
  _FakeSealer({this.failSeal = false});

  final bool failSeal;
  int created = 0;

  @override
  Future<SealingKey> createKey() async {
    created++;
    return SealingKey(
      blob: Uint8List.fromList([created, 7]),
      publicKey: Uint8List.fromList([created, 9]),
    );
  }

  @override
  Future<Uint8List> seal(SealingKey key, Uint8List plaintext) async {
    if (failSeal) throw StateError('seal failed');
    return Uint8List.fromList([...plaintext.map((b) => b ^ key.blob[0]), 0xAA]);
  }

  @override
  Future<Uint8List> open(SealingKey key, Uint8List sealed) async {
    if (sealed.last != 0xAA || key.blob[0] != sealed.first ^ 0x7B) {
      // 0x7B == '{'：明文总以 '{' 开头，借此判断密钥块是否匹配。
      throw StateError('wrong key');
    }
    return Uint8List.fromList(
      sealed.sublist(0, sealed.length - 1).map((b) => b ^ key.blob[0]).toList(),
    );
  }
}

void main() {
  test('file platform round-trips through FlutterSecureStorage', () async {
    final dir = await Directory.systemTemp.createTemp('mychu_secure');
    final file = File('${dir.path}/${SecureStorageFallback.fileName}');
    FlutterSecureStoragePlatform.instance = FileSecureStoragePlatform(file);
    const storage = FlutterSecureStorage();
    await Future.wait([
      storage.write(key: 'a', value: '1'),
      storage.write(key: 'b', value: '2'),
    ]);
    expect(await storage.read(key: 'a'), '1');
    await storage.delete(key: 'a');
    expect(await storage.readAll(), {'b': '2'});

    // A fresh instance reads the persisted file.
    FlutterSecureStoragePlatform.instance = FileSecureStoragePlatform(file);
    expect(await storage.read(key: 'b'), '2');
    expect(await storage.containsKey(key: 'a'), isFalse);
    await storage.deleteAll();
    expect(await storage.readAll(), isEmpty);
    await dir.delete(recursive: true);
  });

  test('recognizes errSecMissingEntitlement', () {
    expect(
      SecureStorageFallback.isMissingEntitlement(
        PlatformException(code: 'Unexpected security result code', details: -34018),
      ),
      isTrue,
    );
    expect(
      SecureStorageFallback.isMissingEntitlement(
        PlatformException(code: 'Unexpected security result code', details: -25300),
      ),
      isFalse,
    );
  });

  group('sealed file', () {
    late Directory dir;
    late File file;
    const storage = FlutterSecureStorage();

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('mychu_sealed');
      file = File('${dir.path}/${SecureStorageFallback.fileName}');
    });
    tearDown(() => dir.delete(recursive: true));

    test('writes an envelope that hides the secrets and reopens it', () async {
      final sealer = _FakeSealer();
      FlutterSecureStoragePlatform.instance = FileSecureStoragePlatform(
        file,
        sealer: sealer,
      );
      await storage.write(key: 'password', value: 'hunter2-secret');
      final raw = await file.readAsString();
      expect(raw, isNot(contains('hunter2')));
      expect(raw, isNot(contains('password')));
      final envelope = jsonDecode(raw)[FileSecureStoragePlatform.envelopeKey];
      expect(envelope['scheme'], FileSecureStoragePlatform.scheme);

      await storage.write(key: 'other', value: '2');
      expect(sealer.created, 1, reason: 'the sealing key is reused');

      FlutterSecureStoragePlatform.instance = FileSecureStoragePlatform(
        file,
        sealer: sealer,
      );
      expect(await storage.read(key: 'password'), 'hunter2-secret');
      expect(await storage.read(key: 'other'), '2');
    });

    test('migrates an existing plain file to a sealed one', () async {
      await file.writeAsString(jsonEncode({'a': '1'}));
      FlutterSecureStoragePlatform.instance = FileSecureStoragePlatform(
        file,
        sealer: _FakeSealer(),
      );
      expect(await storage.read(key: 'a'), '1');
      final raw = await file.readAsString();
      expect(jsonDecode(raw), contains(FileSecureStoragePlatform.envelopeKey));
      expect(raw, isNot(contains('"a"')));
    });

    test('treats an unopenable file as empty instead of throwing', () async {
      FlutterSecureStoragePlatform.instance = FileSecureStoragePlatform(
        file,
        sealer: _FakeSealer(),
      );
      await storage.write(key: 'a', value: '1');

      // Same file, but a different device key / no sealer at all.
      FlutterSecureStoragePlatform.instance = FileSecureStoragePlatform(file);
      expect(await storage.readAll(), isEmpty);
      await storage.write(key: 'b', value: '2');
      expect(await storage.readAll(), {'b': '2'});
    });

    test('falls back to plain text when sealing fails', () async {
      FlutterSecureStoragePlatform.instance = FileSecureStoragePlatform(
        file,
        sealer: _FakeSealer(failSeal: true),
      );
      await storage.write(key: 'a', value: '1');
      expect(jsonDecode(await file.readAsString()), {'a': '1'});
    });

    test('hardens the temporary file before it replaces the target', () async {
      final protected = <String>[];
      FlutterSecureStoragePlatform.instance = FileSecureStoragePlatform(
        file,
        protectFile: (path) async => protected.add(path),
      );
      await storage.write(key: 'a', value: '1');
      expect(protected, ['${file.path}.tmp']);
    });
  });
}
