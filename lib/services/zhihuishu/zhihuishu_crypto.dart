import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:pointycastle/asn1.dart';
import 'package:pointycastle/export.dart';

enum ZhihuishuCryptoModule {
  home(13, '7q9oko0vqb3la20r'),
  smart(6, 'hw2fdlwcj4cs1mx7'),
  exam(3, 'onbfhdyvz8x7otrp');

  const ZhihuishuCryptoModule(this.moduleId, this.defaultKey);

  final int moduleId;
  final String defaultKey;
}

class ZhihuishuCryptoException implements Exception {
  const ZhihuishuCryptoException(this.message);
  final String message;

  @override
  String toString() => 'ZhihuishuCryptoException($message)';
}

/// 智慧树请求体 AES-128-CBC/PKCS7 加解密与 RSA 动态密钥握手。
class ZhihuishuCrypto {
  const ZhihuishuCrypto._();

  static const String defaultIv = '1g3qqdh4jvbskb9x';
  static const String publicKeySpkiBase64 =
      'MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQCgfZmpLpPEpEFRKBe+ZjWJUjPe+7qg7pGq'
      'cfN3j2egJ8H2mrKwaEqZEnPnpi2O3hN8HRyaFozDOp8gwZiYfiIZjWy0Jr/FNAiiKYh5bq0G'
      'sEn+ieMmRyJg/+i1rqizhvCXvFdrdGhFTw5EBwTpsGdwe1utdlrvIJUAFWj9Yh4qbQIDAQAB';

  static String encryptJson(Map<String, dynamic> payload, String key) {
    return encryptRaw(jsonEncode(payload), key);
  }

  static String encryptRaw(String plainText, String key) {
    final plainBytes = Uint8List.fromList(utf8.encode(plainText));
    final keyBytes = Uint8List.fromList(utf8.encode(key));
    final ivBytes = Uint8List.fromList(utf8.encode(defaultIv));
    if (keyBytes.length != 16 || ivBytes.length != 16) {
      throw const ZhihuishuCryptoException('Invalid AES key or IV length');
    }
    if (plainBytes.length > 65536) {
      throw const ZhihuishuCryptoException('Payload exceeds 64KiB limit');
    }
    final padLen = 16 - (plainBytes.length % 16);
    final padded = Uint8List(plainBytes.length + padLen)
      ..setRange(0, plainBytes.length, plainBytes)
      ..fillRange(plainBytes.length, plainBytes.length + padLen, padLen);
    final cipher = CBCBlockCipher(AESEngine())
      ..init(
        true,
        ParametersWithIV<KeyParameter>(KeyParameter(keyBytes), ivBytes),
      );
    final out = Uint8List(padded.length);
    for (var offset = 0; offset < padded.length; offset += 16) {
      cipher.processBlock(padded, offset, out, offset);
    }
    return base64Encode(out);
  }

  static String encryptEmptySmartHeader(String smartKey) =>
      encryptRaw('', smartKey);

  @visibleForTesting
  static String decryptRaw(String base64Cipher, String key) {
    final cipherBytes = base64Decode(base64Cipher);
    final keyBytes = Uint8List.fromList(utf8.encode(key));
    final ivBytes = Uint8List.fromList(utf8.encode(defaultIv));
    if (keyBytes.length != 16 || ivBytes.length != 16) {
      throw const ZhihuishuCryptoException('Invalid AES key or IV length');
    }
    final cipher = PaddedBlockCipher('AES/CBC/PKCS7')
      ..init(
        false,
        PaddedBlockCipherParameters<CipherParameters, CipherParameters>(
          ParametersWithIV<KeyParameter>(KeyParameter(keyBytes), ivBytes),
          null,
        ),
      );
    return utf8.decode(cipher.process(cipherBytes));
  }

  static RSAPublicKey parsePublicKey([
    String spkiBase64 = publicKeySpkiBase64,
  ]) {
    try {
      final der = base64Decode(spkiBase64);
      final topParser = ASN1Parser(der);
      final topSeq = topParser.nextObject() as ASN1Sequence;
      final elements = topSeq.elements;
      if (elements == null || elements.length < 2) {
        throw const ZhihuishuCryptoException('Invalid SPKI sequence');
      }
      final bitString = elements[1] as ASN1BitString;
      final keyBytes = Uint8List.fromList(bitString.stringValues!);
      final keyParser = ASN1Parser(keyBytes);
      final rsaSeq = keyParser.nextObject() as ASN1Sequence;
      final rsaElems = rsaSeq.elements;
      if (rsaElems == null || rsaElems.length < 2) {
        throw const ZhihuishuCryptoException('Invalid RSA key sequence');
      }
      final modulus = (rsaElems[0] as ASN1Integer).integer;
      final exponent = (rsaElems[1] as ASN1Integer).integer;
      if (modulus == null || exponent == null) {
        throw const ZhihuishuCryptoException('Missing RSA modulus or exponent');
      }
      return RSAPublicKey(modulus, exponent);
    } on ZhihuishuCryptoException {
      rethrow;
    } on Object catch (error) {
      throw ZhihuishuCryptoException('Failed to parse SPKI key: $error');
    }
  }

  static String handshakeParameter(
    int module, {
    Random? random,
    RSAPublicKey? publicKey,
  }) {
    _validateModule(module);
    final key = publicKey ?? parsePublicKey();
    final engine = PKCS1Encoding(RSAEngine())..init(
      true,
      ParametersWithRandom<PublicKeyParameter<RSAPublicKey>>(
        PublicKeyParameter<RSAPublicKey>(key),
        _DartSecureRandom(random ?? Random.secure()),
      ),
    );
    final plain = Uint8List.fromList(utf8.encode(jsonEncode({'module': module})));
    return base64Encode(engine.process(plain));
  }

  static String recoverKey(
    String signedPayloadBase64,
    int expectedModule, {
    RSAPublicKey? publicKey,
  }) {
    _validateModule(expectedModule);
    if (signedPayloadBase64.length > 1024) {
      throw const ZhihuishuCryptoException('Invalid signed key size');
    }
    final key = publicKey ?? parsePublicKey();
    final n = key.modulus!;
    final e = key.exponent!;
    final modLen = (n.bitLength + 7) >> 3;
    final cipherBytes = base64Decode(signedPayloadBase64);
    if (cipherBytes.length != modLen) {
      throw const ZhihuishuCryptoException('Invalid RSA block length');
    }
    final c = _bytesToBigInt(cipherBytes);
    if (c >= n) {
      throw const ZhihuishuCryptoException('RSA representative out of range');
    }
    final restored = mToBytes(c.modPow(e, n), modLen);
    return keyFromBlock(restored, expectedModule);
  }

  @visibleForTesting
  static String keyFromBlock(Uint8List block, int expectedModule) {
    _validateModule(expectedModule);
    if (block.length != 128 || block[0] != 0 || block[1] != 1) {
      throw const ZhihuishuCryptoException('Invalid RSA PKCS#1 padding');
    }
    var i = 2;
    while (i < block.length && block[i] == 0xff) {
      i++;
    }
    if (i < 10 || i >= block.length - 1 || block[i] != 0) {
      throw const ZhihuishuCryptoException('Invalid RSA PKCS#1 separator');
    }
    try {
      final jsonText = utf8.decode(block.sublist(i + 1));
      final decoded = jsonDecode(jsonText);
      if (decoded is! Map) {
        throw const ZhihuishuCryptoException('Unexpected handshake payload');
      }
      final module = decoded['module'];
      final cKey = decoded['cKey'];
      if (module is! int || module != expectedModule || cKey is! String) {
        throw const ZhihuishuCryptoException('Mismatched handshake module');
      }
      if (utf8.encode(cKey).length != 16) {
        throw const ZhihuishuCryptoException('Invalid recovered AES key length');
      }
      return cKey;
    } on ZhihuishuCryptoException {
      rethrow;
    } on Object {
      throw const ZhihuishuCryptoException('Unexpected handshake JSON');
    }
  }

  static void _validateModule(int module) {
    if (module != 3 && module != 6 && module != 13) {
      throw ZhihuishuCryptoException('Unsupported module: $module');
    }
  }

  static BigInt _bytesToBigInt(Uint8List bytes) {
    var result = BigInt.zero;
    for (final byte in bytes) {
      result = (result << 8) | BigInt.from(byte);
    }
    return result;
  }

  @visibleForTesting
  static Uint8List mToBytes(BigInt value, int length) {
    final out = Uint8List(length);
    var v = value;
    for (var i = length - 1; i >= 0; i--) {
      out[i] = (v & BigInt.from(0xff)).toInt();
      v >>= 8;
    }
    return out;
  }
}

class _DartSecureRandom implements SecureRandom {
  _DartSecureRandom(this._random);

  final Random _random;

  @override
  String get algorithmName => 'DartSecureRandom';

  @override
  void seed(CipherParameters params) {}

  @override
  int nextUint8() => _random.nextInt(256);

  @override
  int nextUint16() => _random.nextInt(1 << 16);

  @override
  int nextUint32() => _random.nextInt(1 << 32);

  @override
  BigInt nextBigInteger(int bitLength) {
    final bytes = nextBytes((bitLength + 7) >> 3);
    var result = BigInt.zero;
    for (final b in bytes) {
      result = (result << 8) | BigInt.from(b);
    }
    return result;
  }

  @override
  Uint8List nextBytes(int count) {
    final out = Uint8List(count);
    for (var i = 0; i < count; i++) {
      out[i] = _random.nextInt(256);
    }
    return out;
  }
}
