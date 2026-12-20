import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../session_storage_support.dart';
import 'chaoxing_models.dart';

/// 规范化学习通 Cookie，修复 Android WebView 返回 `domain == null` 导致的子域丢失问题。
class ChaoxingCookieNormalizer {
  const ChaoxingCookieNormalizer._();

  static const Set<String> sharedAuthCookieNames = <String>{
    '_uid',
    'UID',
    'vc3',
    'uf',
    '_d',
    'fid',
    'DSSTASH_LOG',
    'xxtenc',
    'lv',
    'sso_puid',
    'source',
    'cx_p_token',
    'p_auth_token',
  };

  static List<ChaoxingCookie> normalize(Iterable<ChaoxingCookie> raw) {
    final deduped = <String, ChaoxingCookie>{};
    for (final cookie in raw) {
      final name = cookie.name.trim();
      if (name.isEmpty || cookie.value.isEmpty) continue;
      final normalizedDomain =
          cookie.domain.trim().replaceFirst(RegExp(r'^\.'), '').toLowerCase();
      if (normalizedDomain != 'chaoxing.com' &&
          !normalizedDomain.endsWith('.chaoxing.com')) {
        continue;
      }
      final isSharedAuth = sharedAuthCookieNames.contains(name);
      final normalized = ChaoxingCookie(
        name: name,
        value: cookie.value,
        domain: isSharedAuth ? 'chaoxing.com' : normalizedDomain,
        hostOnly: isSharedAuth ? false : cookie.hostOnly,
        path:
            isSharedAuth
                ? '/'
                : (cookie.path.trim().isEmpty ? '/' : cookie.path.trim()),
        expires: cookie.expires?.toUtc(),
        secure: cookie.secure,
        httpOnly: cookie.httpOnly,
      );
      final key =
          '${normalized.name}|${normalized.domain}|${normalized.hostOnly}|${normalized.path}';
      deduped[key] = normalized;
    }
    return List<ChaoxingCookie>.unmodifiable(deduped.values);
  }

  static String? extractUid(Iterable<ChaoxingCookie> cookies) {
    for (final name in const ['_uid', 'UID']) {
      for (final cookie in cookies) {
        if (cookie.name == name && RegExp(r'^\d+$').hasMatch(cookie.value)) {
          return cookie.value;
        }
      }
    }
    return null;
  }

  static String headerFor(
    Iterable<ChaoxingCookie> cookies,
    Uri uri,
    DateTime now,
  ) {
    final matching =
        cookies.where((c) => c.matches(uri, now)).toList()
          ..sort((a, b) => b.path.length.compareTo(a.path.length));
    final seenNames = <String>{};
    final parts = <String>[];
    for (final cookie in matching) {
      if (!seenNames.add(cookie.name)) continue;
      parts.add('${cookie.name}=${cookie.value}');
    }
    return parts.join('; ');
  }
}

class ChaoxingStoredSession {
  const ChaoxingStoredSession({
    required this.uid,
    required this.cookies,
    required this.savedAt,
    this.displayName,
  });

  final String uid;
  final String? displayName;
  final DateTime savedAt;
  final List<ChaoxingCookie> cookies;

  Map<String, dynamic> toJson() => {
    'schema': 2,
    'uid': uid,
    'displayName': displayName,
    'savedAt': savedAt.toUtc().toIso8601String(),
    'cookies': cookies.map((c) => c.toJson()).toList(),
  };

  static ChaoxingStoredSession? fromJson(Map<String, dynamic> json) {
    final uid = json['uid'] as String?;
    final savedAtRaw = json['savedAt'] as String?;
    final cookiesRaw = json['cookies'];
    if (uid == null ||
        !RegExp(r'^\d+$').hasMatch(uid) ||
        savedAtRaw == null ||
        cookiesRaw is! List) {
      return null;
    }
    final savedAt = DateTime.tryParse(savedAtRaw);
    if (savedAt == null) return null;
    final cookies = <ChaoxingCookie>[];
    for (final item in cookiesRaw) {
      if (item is! Map) return null;
      try {
        cookies.add(ChaoxingCookie.fromJson(Map<String, dynamic>.from(item)));
      } on Object {
        return null;
      }
    }
    if (cookies.isEmpty) return null;
    return ChaoxingStoredSession(
      uid: uid,
      displayName: json['displayName'] as String?,
      savedAt: savedAt.toUtc(),
      cookies: ChaoxingCookieNormalizer.normalize(cookies),
    );
  }
}

/// 学习通加密会话存储，与校园 `CampusSessionStore` 完全独立。
class ChaoxingCookieStore {
  static const storageKey = 'mychu.chaoxing.session.v2';

  ChaoxingCookieStore({
    FlutterSecureStorage? storage,
    Future<String?> Function(String key)? secureRead,
    Future<void> Function(String key, String value)? secureWrite,
    Future<void> Function(String key)? secureDelete,
  }) : _readFn =
           secureRead ??
           ((key) => (storage ?? const FlutterSecureStorage()).read(key: key)),
       _writeFn =
           secureWrite ??
           ((key, value) => (storage ?? const FlutterSecureStorage()).write(
             key: key,
             value: value,
           )),
       _deleteFn =
           secureDelete ??
           ((key) =>
               (storage ?? const FlutterSecureStorage()).delete(key: key));

  final Future<String?> Function(String key) _readFn;
  final Future<void> Function(String key, String value) _writeFn;
  final Future<void> Function(String key) _deleteFn;

  Future<ChaoxingStoredSession?> read() =>
      AccountSessionStorageQueue.run(storageKey, () async {
        final raw = await _readFn(storageKey);
        if (raw == null || raw.isEmpty) return null;
        try {
          final decoded = jsonDecode(raw);
          if (decoded is! Map) return null;
          return ChaoxingStoredSession.fromJson(
            Map<String, dynamic>.from(decoded),
          );
        } on Object {
          return null;
        }
      });

  Future<void> save(ChaoxingStoredSession session) =>
      AccountSessionStorageQueue.run(
        storageKey,
        () => _writeFn(storageKey, jsonEncode(session.toJson())),
      );

  Future<void> clear() =>
      AccountSessionStorageQueue.run(storageKey, () => _deleteFn(storageKey));
}
