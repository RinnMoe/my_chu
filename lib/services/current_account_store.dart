import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../models/account.dart';

/// Owns the single active account profile. Session cookies, tokens and
/// path-scoped sessions are owned by [CampusSessionStore].
class CurrentAccountStore {
  CurrentAccountStore({FlutterSecureStorage? storage})
    : _storage = storage ?? _defaultStorage;

  static const _defaultStorage = FlutterSecureStorage();
  final FlutterSecureStorage _storage;

  static const accountsKey = 'accounts.v2';
  static Account? _cachedAccount;
  static int _cacheGeneration = 0;
  static Future<Account?>? _inFlightRead;

  bool get _usesDefaultStorage => identical(_storage, _defaultStorage);

  static void invalidateCache() {
    _cacheGeneration++;
    _cachedAccount = null;
    _inFlightRead = null;
  }

  Future<Account?> readCached() async {
    if (!_usesDefaultStorage) return read();
    final cached = _cachedAccount;
    if (cached != null) return cached;
    final pending = _inFlightRead;
    if (pending != null) return pending;
    final generation = _cacheGeneration;
    final future = _readAndCache(generation);
    _inFlightRead = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlightRead, future)) _inFlightRead = null;
    }
  }

  Future<Account?> _readAndCache(int generation) async {
    final account = await read();
    if (generation == _cacheGeneration && account != null) {
      _cachedAccount = account;
    }
    return account;
  }

  Future<Account?> read() async {
    final raw = await _storage.read(key: accountsKey);
    if (raw == null) return null;
    if (raw.isEmpty) {
      throw const FormatException('v2 account storage is empty');
    }
    final decoded = jsonDecode(raw);
    if (decoded is! List) {
      throw const FormatException('v2 accounts must be a JSON list');
    }
    if (decoded.isEmpty) return null;
    if (decoded.length != 1) {
      throw const FormatException(
        'v2 account storage must contain one account',
      );
    }
    final item = decoded.single;
    if (item is! Map) {
      throw const FormatException('v2 account profile must be an object');
    }
    return Account.fromProfileJson(Map<String, dynamic>.from(item));
  }

  Future<void> write(Account account) async {
    if (account.accountKey.trim().isEmpty) {
      throw const FormatException('invalid current account');
    }
    final useCache = _usesDefaultStorage;
    int? writeGeneration;
    if (useCache) {
      invalidateCache();
      writeGeneration = _cacheGeneration;
    }
    await _storage.write(
      key: accountsKey,
      value: jsonEncode([account.toProfileJson()]),
    );
    if (useCache && writeGeneration == _cacheGeneration) {
      _cachedAccount = account;
    }
  }

  Future<void> clear() async {
    final useCache = _usesDefaultStorage;
    if (useCache) invalidateCache();
    await _storage.delete(key: accountsKey);
    if (useCache) invalidateCache();
  }

  Future<bool> matches(Account expected) async {
    final actual = await read();
    return actual != null &&
        jsonEncode(actual.toProfileJson()) ==
            jsonEncode(expected.toProfileJson());
  }
}
