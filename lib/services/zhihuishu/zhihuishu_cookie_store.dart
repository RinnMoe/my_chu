import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../session_storage_support.dart';
import 'zhihuishu_models.dart';

/// 规范化与匹配智慧树 Cookie，严格按主机隔离微服务 `SESSION` / `JSESSIONID`。
class ZhihuishuCookieNormalizer {
  const ZhihuishuCookieNormalizer._();

  static const Set<String> sharedRootCookieNames = <String>{
    'CASTGC',
    'CASLOGC',
    'jt-cas',
  };

  /// 按 `Set-Cookie` 响应头解析并合并进现有列表。
  static List<ZhihuishuCookie> mergeSetCookies(
    Iterable<ZhihuishuCookie> existing,
    Uri requestUri,
    List<String> setCookieHeaders, {
    DateTime? now,
  }) {
    final map = <String, ZhihuishuCookie>{};
    for (final cookie in normalize(existing)) {
      map[_cookieKey(cookie)] = cookie;
    }
    final checkNow = (now ?? DateTime.now()).toUtc();
    for (final raw in setCookieHeaders) {
      Cookie parsed;
      try {
        parsed = Cookie.fromSetCookieValue(raw);
      } on Object {
        continue;
      }
      final name = parsed.name.trim();
      if (name.isEmpty) continue;
      final explicitDomain =
          parsed.domain?.trim().replaceFirst(RegExp(r'^\.'), '').toLowerCase();
      final isSharedRoot = sharedRootCookieNames.contains(name);
      final domain =
          isSharedRoot
              ? 'zhihuishu.com'
              : (explicitDomain != null && explicitDomain.isNotEmpty)
              ? explicitDomain
              : requestUri.host.toLowerCase();
      if (!_isAllowedDomain(domain)) continue;
      final hostOnly =
          isSharedRoot ? false : (explicitDomain == null || explicitDomain.isEmpty);
      final rawPath = (parsed.path ?? '/').trim();
      final path = isSharedRoot || rawPath.isEmpty ? '/' : rawPath;
      final maxAgeZero = parsed.maxAge != null && parsed.maxAge! <= 0;
      DateTime? expires = parsed.expires?.toUtc();
      if (parsed.maxAge != null && parsed.maxAge! > 0) {
        expires = checkNow.add(Duration(seconds: parsed.maxAge!));
      }

      final candidate = ZhihuishuCookie(
        name: name,
        value: parsed.value,
        domain: domain,
        hostOnly: hostOnly,
        path: path,
        expires: expires,
        secure: parsed.secure,
        httpOnly: parsed.httpOnly,
      );
      final key = _cookieKey(candidate);
      if (parsed.value.isEmpty || maxAgeZero || candidate.isExpired(checkNow)) {
        map.remove(key);
      } else {
        map[key] = candidate;
      }
    }
    return List<ZhihuishuCookie>.unmodifiable(map.values);
  }

  static List<ZhihuishuCookie> normalize(Iterable<ZhihuishuCookie> raw) {
    final deduped = <String, ZhihuishuCookie>{};
    for (final cookie in raw) {
      final name = cookie.name.trim();
      if (name.isEmpty || cookie.value.isEmpty) continue;
      final normalizedDomain =
          cookie.domain.trim().replaceFirst(RegExp(r'^\.'), '').toLowerCase();
      if (!_isAllowedDomain(normalizedDomain)) continue;
      final isSharedRoot = sharedRootCookieNames.contains(name);
      final normalized = ZhihuishuCookie(
        name: name,
        value: cookie.value,
        domain: isSharedRoot ? 'zhihuishu.com' : normalizedDomain,
        hostOnly: isSharedRoot ? false : cookie.hostOnly,
        path:
            isSharedRoot
                ? '/'
                : (cookie.path.trim().isEmpty ? '/' : cookie.path.trim()),
        expires: cookie.expires?.toUtc(),
        secure: cookie.secure,
        httpOnly: cookie.httpOnly,
      );
      deduped[_cookieKey(normalized)] = normalized;
    }
    return List<ZhihuishuCookie>.unmodifiable(deduped.values);
  }

  static String headerFor(
    Iterable<ZhihuishuCookie> cookies,
    Uri uri,
    DateTime now,
  ) {
    final matching =
        cookies.where((c) => c.matches(uri, now)).toList()
          ..sort((a, b) {
            final pathCmp = b.path.length.compareTo(a.path.length);
            if (pathCmp != 0) return pathCmp;
            return (b.hostOnly ? 1 : 0).compareTo(a.hostOnly ? 1 : 0);
          });
    final seenNames = <String>{};
    final parts = <String>[];
    for (final cookie in matching) {
      if (!seenNames.add(cookie.name)) continue;
      parts.add('${cookie.name}=${cookie.value}');
    }
    return parts.join('; ');
  }

  static String? cookieValue(
    Iterable<ZhihuishuCookie> cookies,
    String name, {
    Uri? forUri,
    DateTime? now,
  }) {
    final checkNow = (now ?? DateTime.now()).toUtc();
    for (final cookie in cookies) {
      if (cookie.name != name) continue;
      if (cookie.isExpired(checkNow)) continue;
      if (forUri != null && !cookie.matches(forUri, checkNow)) continue;
      return cookie.value;
    }
    return null;
  }

  static bool _isAllowedDomain(String domain) =>
      domain == 'zhihuishu.com' ||
      domain.endsWith('.zhihuishu.com') ||
      domain == 'polymas.com' ||
      domain.endsWith('.polymas.com');

  static String _cookieKey(ZhihuishuCookie cookie) =>
      '${cookie.name}|${cookie.domain}|${cookie.hostOnly}|${cookie.path}';
}

class ZhihuishuStoredSession {
  const ZhihuishuStoredSession({
    required this.campusAccountKey,
    required this.campusIdentityEpoch,
    required this.uuid,
    required this.cookies,
    required this.savedAt,
    this.realName = '',
    this.schoolId = '',
  });

  final String campusAccountKey;
  final String campusIdentityEpoch;
  final String uuid;
  final String realName;
  final String schoolId;
  final DateTime savedAt;
  final List<ZhihuishuCookie> cookies;

  Map<String, dynamic> toJson() => {
    'schema': 1,
    'campusAccountKey': campusAccountKey,
    'campusIdentityEpoch': campusIdentityEpoch,
    'uuid': uuid,
    'realName': realName,
    'schoolId': schoolId,
    'savedAt': savedAt.toUtc().toIso8601String(),
    'cookies': cookies.map((c) => c.toJson()).toList(),
  };

  static ZhihuishuStoredSession? fromJson(Map<String, dynamic> json) {
    final accountKey = json['campusAccountKey'] as String?;
    final epoch = json['campusIdentityEpoch'] as String?;
    final uuid = json['uuid'] as String?;
    final savedAtRaw = json['savedAt'] as String?;
    final cookiesRaw = json['cookies'];
    if (accountKey == null ||
        accountKey.isEmpty ||
        epoch == null ||
        epoch.isEmpty ||
        uuid == null ||
        uuid.isEmpty ||
        savedAtRaw == null ||
        cookiesRaw is! List) {
      return null;
    }
    final savedAt = DateTime.tryParse(savedAtRaw);
    if (savedAt == null) return null;
    final cookies = <ZhihuishuCookie>[];
    for (final item in cookiesRaw) {
      if (item is! Map) return null;
      try {
        cookies.add(ZhihuishuCookie.fromJson(Map<String, dynamic>.from(item)));
      } on Object {
        return null;
      }
    }
    if (cookies.isEmpty) return null;
    return ZhihuishuStoredSession(
      campusAccountKey: accountKey,
      campusIdentityEpoch: epoch,
      uuid: uuid,
      realName: json['realName'] as String? ?? '',
      schoolId: json['schoolId'] as String? ?? '',
      savedAt: savedAt.toUtc(),
      cookies: ZhihuishuCookieNormalizer.normalize(cookies),
    );
  }
}

/// 智慧树加密会话存储，按校园 `accountKey` 与 `identityEpoch` 强隔离。
class ZhihuishuCookieStore {
  static const storageKey = 'zhihuishu.session.v1';

  ZhihuishuCookieStore({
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

  Future<ZhihuishuStoredSession?> read({
    String? expectedAccountKey,
    String? expectedIdentityEpoch,
  }) => AccountSessionStorageQueue.run(storageKey, () async {
    final raw = await _readFn(storageKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final session = ZhihuishuStoredSession.fromJson(
        Map<String, dynamic>.from(decoded),
      );
      if (session == null) return null;
      if (expectedAccountKey != null &&
          session.campusAccountKey != expectedAccountKey) {
        return null;
      }
      if (expectedIdentityEpoch != null &&
          session.campusIdentityEpoch != expectedIdentityEpoch) {
        return null;
      }
      return session;
    } on Object {
      return null;
    }
  });

  Future<void> save(ZhihuishuStoredSession session) =>
      AccountSessionStorageQueue.run(
        storageKey,
        () => _writeFn(storageKey, jsonEncode(session.toJson())),
      );

  Future<void> clear() =>
      AccountSessionStorageQueue.run(storageKey, () => _deleteFn(storageKey));
}
