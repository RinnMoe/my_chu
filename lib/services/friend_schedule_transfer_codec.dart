import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';
import 'package:crypto/crypto.dart' as hashes;

/// Random per-message AES-GCM key. Student numbers are never encryption keys.
class FriendScheduleTransferCipher {
  FriendScheduleTransferCipher(this.token, this.key) {
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(token) ||
        !_part.hasMatch(key) ||
        _decode(key).length != 32 ||
        _encode(_decode(key)) != key) {
      throw const FormatException('invalid_key');
    }
  }

  final String token;
  final String key;
  static final _part = RegExp(r'^[A-Za-z0-9_-]{43}$');
  static const maxPlaintextBytes = 1024 * 1024;
  static String randomToken() => _encode(_random(32));
  factory FriendScheduleTransferCipher.create() => FriendScheduleTransferCipher(
    hashes.sha256.convert(_random(32)).toString(),
    randomToken(),
  );

  String encrypt(List<int> plaintext) {
    if (plaintext.isEmpty || plaintext.length > maxPlaintextBytes) {
      throw const FormatException('payload_too_large');
    }
    final nonce = _random(12);
    final cipher = _cipher(true, nonce);
    return _encode(
      Uint8List.fromList([
        ...nonce,
        ...cipher.process(Uint8List.fromList(plaintext)),
      ]),
    );
  }

  Uint8List decrypt(String payload) {
    if (payload.length > 1400000 ||
        !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(payload)) {
      throw const FormatException('invalid_document');
    }
    final bytes = _decode(payload);
    if (bytes.length <= 28 || bytes.length > maxPlaintextBytes + 28) {
      throw const FormatException('invalid_document');
    }
    try {
      return _cipher(false, bytes.sublist(0, 12)).process(bytes.sublist(12));
    } on Object {
      throw const FormatException('invalid_document');
    }
  }

  GCMBlockCipher _cipher(bool encrypting, Uint8List nonce) =>
      GCMBlockCipher(AESEngine())..init(
        encrypting,
        AEADParameters(
          KeyParameter(_decode(key)),
          128,
          nonce,
          Uint8List.fromList(utf8.encode('mychu.schedule.mailbox.v1:$token')),
        ),
      );

  static Uint8List _random(int count) {
    final random = Random.secure();
    return Uint8List.fromList(List.generate(count, (_) => random.nextInt(256)));
  }

  static String _encode(List<int> bytes) =>
      base64UrlEncode(bytes).replaceAll('=', '');
  static Uint8List _decode(String text) =>
      base64Url.decode(base64Url.normalize(text));
}
