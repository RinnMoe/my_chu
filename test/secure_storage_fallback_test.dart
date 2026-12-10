import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mychu/services/secure_storage_fallback.dart';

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
}
