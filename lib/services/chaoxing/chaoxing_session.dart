import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../capabilities/account_scoped_cache.dart';
import '../privacy_agreement_service.dart';
import '../session_storage_support.dart';
import 'chaoxing_cache.dart';
import 'chaoxing_cookie_store.dart';
import 'chaoxing_endpoints.dart';
import 'chaoxing_models.dart';
import 'chaoxing_parser.dart';

@immutable
class ChaoxingHttpResponse {
  const ChaoxingHttpResponse({
    required this.statusCode,
    required this.body,
    this.location,
    this.setCookieHeaders = const [],
  });

  final int statusCode;
  final String body;
  final String? location;
  final List<String> setCookieHeaders;
}

abstract interface class ChaoxingHttpTransport {
  Future<ChaoxingHttpResponse> send(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    String? body,
    ContentType? contentType,
  });
}

class DefaultChaoxingHttpTransport implements ChaoxingHttpTransport {
  const DefaultChaoxingHttpTransport();

  static const _timeout = Duration(seconds: 15);

  @override
  Future<ChaoxingHttpResponse> send(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    String? body,
    ContentType? contentType,
  }) async {
    final client = HttpClient()..connectionTimeout = _timeout;
    client.autoUncompress = true;
    try {
      final request = await client.openUrl(method, uri).timeout(_timeout);
      request.followRedirects = false;
      if (contentType != null) {
        request.headers.contentType = contentType;
      }
      headers.forEach(request.headers.set);
      if (body != null) {
        request.write(body);
      }
      final response = await request.close().timeout(_timeout);
      final bytes = await response
          .fold<List<int>>(<int>[], (buffer, chunk) => buffer..addAll(chunk))
          .timeout(_timeout);
      final setCookieHeaders =
          response.headers[HttpHeaders.setCookieHeader] ?? const <String>[];
      return ChaoxingHttpResponse(
        statusCode: response.statusCode,
        body: utf8.decode(bytes, allowMalformed: true),
        location: response.headers.value(HttpHeaders.locationHeader),
        setCookieHeaders: List<String>.unmodifiable(setCookieHeaders),
      );
    } on ChaoxingException {
      rethrow;
    } on Object {
      throw const ChaoxingException(ChaoxingFailure.unavailable);
    } finally {
      client.close(force: true);
    }
  }
}

/// 学习通宿主会话：持有独立 HTTP 传输、Cookie 存储、缓存与 epoch 栅栏。
class ChaoxingSession {
  ChaoxingSession({
    ChaoxingHttpTransport? transport,
    ChaoxingCookieStore? cookieStore,
    ChaoxingCache? cache,
    Future<bool> Function()? isPrivacyAccepted,
    DateTime Function()? clock,
  }) : _transport = transport ?? const DefaultChaoxingHttpTransport(),
       _cookieStore = cookieStore ?? ChaoxingCookieStore(),
       _cache = cache ?? ChaoxingCache(),
       _isPrivacyAccepted =
           isPrivacyAccepted ?? PrivacyAgreementService.isAccepted,
       _clock = clock ?? DateTime.now;

  static final ChaoxingSession instance = ChaoxingSession();

  static const _mobileHeaders = <String, String>{
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 12) AppleWebKit/537.36 Chrome/120.0 Mobile Safari/537.36',
    'X-Requested-With': 'XMLHttpRequest',
  };
  static const _librarySeatHeaders = <String, String>{
    ..._mobileHeaders,
    'Accept': 'application/json, text/javascript, */*; q=0.01',
  };

  final ValueNotifier<ChaoxingSessionState> state = ValueNotifier(
    ChaoxingSessionState.initial,
  );

  /// 任何会影响首页焦点、账号摘要或页面状态的变更都会递增。
  final ValueNotifier<int> revision = ValueNotifier(0);

  final ChaoxingHttpTransport _transport;
  final ChaoxingCookieStore _cookieStore;
  final ChaoxingCache _cache;
  final Future<bool> Function() _isPrivacyAccepted;
  final DateTime Function() _clock;

  ChaoxingStoredSession? _stored;
  Future<void>? _initialization;
  int _epoch = 0;
  int get identityEpoch => _epoch;

  // Disk freshness uses the session clock. Only coalesce in-flight first pages
  // and throttle failures here. Explicit refresh bypasses the failure gate.
  final _requests = AccountScopedCache<ChaoxingSectionResult>(
    ttl: Duration.zero,
    allowStale: false,
  );

  // The cookie store queues individual I/O on its own key. Serialize the
  // whole read-modify-write transaction separately to avoid re-entering it.
  Future<void> _serializeWrite(Future<void> Function() operation) =>
      AccountSessionStorageQueue.run('chaoxing.session.transaction', operation);

  bool _isCurrentOwner(int epoch, String uid) =>
      _epoch == epoch && _stored?.uid == uid;

  Future<void> initialize() => _initialization ??= _runInitialize();

  Future<void> _runInitialize() async {
    try {
      final stored = await _cookieStore.read();
      _stored = stored;
      state.value =
          stored == null
              ? ChaoxingSessionState.initial
              : ChaoxingSessionState(
                status: ChaoxingSessionStatus.available,
                uid: stored.uid,
                displayName: stored.displayName,
              );
    } catch (_) {
      _initialization = null;
      rethrow;
    }
  }

  Future<void> _requirePrivacyAccepted() async {
    if (!await _isPrivacyAccepted()) {
      throw const ChaoxingException(ChaoxingFailure.rejected);
    }
  }

  /// 验证候选 Cookie 有效后再原子发布新身份，失败时保留原会话不变。
  Future<void> verifyAndSignIn(List<ChaoxingCookie> rawCookies) async {
    await initialize();
    await _requirePrivacyAccepted();

    final startEpoch = _epoch;
    final previousUid = _stored?.uid;
    final normalized = ChaoxingCookieNormalizer.normalize(rawCookies);
    final uid = ChaoxingCookieNormalizer.extractUid(normalized);
    if (uid == null) {
      throw const ChaoxingException(ChaoxingFailure.authentication);
    }

    final verifyUri = _uriForSection(ChaoxingSection.courses, uid);
    final now = _clock();
    final response = await _send(
      'GET',
      verifyUri,
      normalized,
      now: now,
      extraHeaders: _mobileHeaders,
    );
    ChaoxingParser.checkResponse(
      response.statusCode,
      response.body,
      location: response.location,
    );
    final courses = ChaoxingParser.courses(response.body);

    final updatedCookies = _mergeResponseCookies(
      normalized,
      verifyUri,
      response.setCookieHeaders,
    );
    final displayName = await _fetchProfileName(updatedCookies, now: now);

    await _serializeWrite(() async {
      if (_epoch != startEpoch) {
        throw const ChaoxingException(ChaoxingFailure.notSignedIn);
      }
      final stored = ChaoxingStoredSession(
        uid: uid,
        displayName: displayName,
        savedAt: now.toUtc(),
        cookies: updatedCookies,
      );
      await _cookieStore.save(stored);
      if (previousUid != null && previousUid != uid) {
        try {
          await _cache.clear(previousUid);
        } on Object {
          // 缓存层已记录失败；旧账号缓存清理不阻塞新会话发布。
        }
      }
      await _cache.writeSection(
        uid,
        ChaoxingSection.courses,
        ChaoxingPageData(items: courses, fetchedAt: now.toUtc()),
      );
      ++_epoch;
      _requests.invalidateAll();
      _stored = stored;
      state.value = ChaoxingSessionState(
        status: ChaoxingSessionStatus.available,
        uid: uid,
        displayName: displayName,
      );
      _bumpRevision();
    });
  }

  Future<String?> _fetchProfileName(
    List<ChaoxingCookie> cookies, {
    required DateTime now,
  }) async {
    try {
      final response = await _send(
        'GET',
        ChaoxingEndpoints.profile,
        cookies,
        now: now,
        extraHeaders: _mobileHeaders,
      );
      if (response.statusCode != 200) return null;
      return ChaoxingParser.profileName(response.body);
    } on Object {
      return null;
    }
  }

  Future<ChaoxingSectionResult> loadSection(
    ChaoxingSection section, {
    bool force = false,
    bool cacheOnly = false,
    String? cursor,
  }) async {
    await initialize();
    await _requirePrivacyAccepted();

    final stored = _stored;
    if (stored == null) {
      throw const ChaoxingException(ChaoxingFailure.notSignedIn);
    }
    final uid = stored.uid;
    final epoch = _epoch;
    final now = _clock();

    if (cacheOnly || (!force && cursor == null)) {
      final cached = await _cache.readSection(uid, section, now: now);
      if (!_isCurrentOwner(epoch, uid)) {
        throw const ChaoxingException(ChaoxingFailure.notSignedIn);
      }
      if (cacheOnly || (cached != null && _cache.isFresh(cached, now: now))) {
        return ChaoxingSectionResult(data: cached, fromCache: true);
      }
    }

    Future<ChaoxingSectionResult> fetch() async {
      final wasUnavailable = !state.value.isAuthenticated;
      final uri = _uriForSection(section, uid);
      final isNotices = section == ChaoxingSection.notices;
      final response = await _send(
        isNotices ? 'POST' : 'GET',
        uri,
        stored.cookies,
        now: now,
        extraHeaders: _mobileHeaders,
        contentType:
            isNotices
                ? ContentType(
                  'application',
                  'x-www-form-urlencoded',
                  charset: 'utf-8',
                )
                : null,
        body: isNotices ? _noticeRequestBody(cursor, now) : null,
      );
      if (!_isCurrentOwner(epoch, uid)) {
        throw const ChaoxingException(ChaoxingFailure.notSignedIn);
      }
      ChaoxingParser.checkResponse(
        response.statusCode,
        response.body,
        location: response.location,
      );
      final fetchedAt = _clock().toUtc();
      final page =
          isNotices
              ? ChaoxingParser.notices(
                response.body,
                fetchedAt,
                previousCursor: cursor,
              )
              : ChaoxingPageData(
                items:
                    section == ChaoxingSection.courses
                        ? ChaoxingParser.courses(response.body)
                        : ChaoxingParser.tasks(
                          response.body,
                          exams: section == ChaoxingSection.exams,
                          now: fetchedAt,
                        ),
                fetchedAt: fetchedAt,
              );

      await _commitResponseCookies(
        epoch: epoch,
        uid: uid,
        requestUri: uri,
        headers: response.setCookieHeaders,
      );
      if (!_isCurrentOwner(epoch, uid)) {
        throw const ChaoxingException(ChaoxingFailure.notSignedIn);
      }
      if (cursor == null) {
        await _serializeWrite(() async {
          if (_isCurrentOwner(epoch, uid)) {
            await _cache.writeSection(uid, section, page);
          }
        });
        if (!_isCurrentOwner(epoch, uid)) {
          throw const ChaoxingException(ChaoxingFailure.notSignedIn);
        }
      }
      if (wasUnavailable &&
          state.value.status == ChaoxingSessionStatus.unavailable) {
        state.value = state.value.copyWith(
          status: ChaoxingSessionStatus.available,
        );
        _bumpRevision();
      }
      return ChaoxingSectionResult(data: page);
    }

    try {
      if (cursor != null) return await fetch();
      return await _requests.load(section.name, fetch, force: force);
    } on ChaoxingException catch (error) {
      if (!_isCurrentOwner(epoch, uid)) {
        throw const ChaoxingException(ChaoxingFailure.notSignedIn);
      }
      if (error.kind == ChaoxingFailure.authentication &&
          state.value.isAuthenticated) {
        state.value = state.value.copyWith(
          status: ChaoxingSessionStatus.unavailable,
        );
        _bumpRevision();
      }
      if (cursor == null && error.kind != ChaoxingFailure.rejected) {
        final fallback = await _cache.readSection(uid, section, now: _clock());
        if (fallback != null && _isCurrentOwner(epoch, uid)) {
          return ChaoxingSectionResult(
            data: fallback,
            fromCache: true,
            error: error,
          );
        }
      }
      return ChaoxingSectionResult(error: error);
    }
  }

  Future<ChaoxingNoticeDetail> loadNoticeDetail(String id) async {
    if (!RegExp(r'^[A-Za-z0-9_$-]+$').hasMatch(id)) {
      throw ChaoxingParser.invalid;
    }
    await initialize();
    await _requirePrivacyAccepted();

    final stored = _stored;
    if (stored == null) {
      throw const ChaoxingException(ChaoxingFailure.notSignedIn);
    }
    final uid = stored.uid;
    final epoch = _epoch;
    final uri = ChaoxingEndpoints.noticeDetail(id);
    final response = await _send(
      'GET',
      uri,
      stored.cookies,
      now: _clock(),
      extraHeaders: _mobileHeaders,
    );
    if (!_isCurrentOwner(epoch, uid)) {
      throw const ChaoxingException(ChaoxingFailure.notSignedIn);
    }
    ChaoxingParser.checkResponse(
      response.statusCode,
      response.body,
      location: response.location,
    );
    await _commitResponseCookies(
      epoch: epoch,
      uid: uid,
      requestUri: uri,
      headers: response.setCookieHeaders,
    );
    if (!_isCurrentOwner(epoch, uid)) {
      throw const ChaoxingException(ChaoxingFailure.notSignedIn);
    }
    return ChaoxingParser.noticeDetail(response.body);
  }

  /// 读取短约/长约首页的当前预约；预约域 Cookie 只在本会话内维护。
  Future<List<ChaoxingLibrarySeatReservation>> loadLibrarySeatReservations(
    ChaoxingLibrarySeatKind kind,
  ) async {
    await initialize();
    await _requirePrivacyAccepted();
    final stored = _stored;
    if (stored == null) {
      throw const ChaoxingException(ChaoxingFailure.notSignedIn);
    }
    final uid = stored.uid;
    final epoch = _epoch;
    final targetUri = ChaoxingEndpoints.librarySeatIndex(kind.seatId);
    if (!_hasLibrarySeatSession(
      stored.cookies,
      targetUri: targetUri,
      uid: uid,
    )) {
      await _bootstrapLibrarySeat(kind: kind, epoch: epoch, uid: uid);
    }
    try {
      return await _fetchLibrarySeatReservations(kind, epoch: epoch, uid: uid);
    } on ChaoxingException catch (error) {
      if (error.kind != ChaoxingFailure.authentication) rethrow;
      await _bootstrapLibrarySeat(kind: kind, epoch: epoch, uid: uid);
      return _fetchLibrarySeatReservations(kind, epoch: epoch, uid: uid);
    }
  }

  bool _hasLibrarySeatSession(
    List<ChaoxingCookie> cookies, {
    required Uri targetUri,
    required String uid,
  }) {
    final now = _clock().toUtc();
    bool has(String name, {String? value}) => cookies.any(
      (cookie) =>
          cookie.name == name &&
          (value == null || cookie.value == value) &&
          cookie.matches(targetUri, now),
    );
    return has('JSESSIONID') && has('oa_uid', value: uid) && has('oa_enc');
  }

  Future<void> _bootstrapLibrarySeat({
    required ChaoxingLibrarySeatKind kind,
    required int epoch,
    required String uid,
  }) async {
    final targetUri = ChaoxingEndpoints.librarySeatIndex(kind.seatId);
    var uri =
        kind == ChaoxingLibrarySeatKind.short
            ? ChaoxingEndpoints.libraryShortReservation
            : ChaoxingEndpoints.libraryLongReservation;
    for (var hop = 0; hop < 3; hop++) {
      final cookies = _stored?.cookies;
      if (cookies == null || !_isCurrentOwner(epoch, uid)) {
        throw const ChaoxingException(ChaoxingFailure.notSignedIn);
      }
      final response = await _send(
        'GET',
        uri,
        cookies,
        now: _clock(),
        extraHeaders: _librarySeatHeaders,
      );
      if (!_isCurrentOwner(epoch, uid)) {
        throw const ChaoxingException(ChaoxingFailure.notSignedIn);
      }
      await _commitResponseCookies(
        epoch: epoch,
        uid: uid,
        requestUri: uri,
        headers: response.setCookieHeaders,
      );
      if (!_isCurrentOwner(epoch, uid)) {
        throw const ChaoxingException(ChaoxingFailure.notSignedIn);
      }
      if (_hasLibrarySeatSession(
        _stored?.cookies ?? const [],
        targetUri: targetUri,
        uid: uid,
      )) {
        return;
      }
      final location = response.location;
      if (response.statusCode >= 300 &&
          response.statusCode < 400 &&
          location != null &&
          location.isNotEmpty) {
        final next = uri.resolve(location);
        final lowerPath = next.path.toLowerCase();
        if (next.host.toLowerCase().contains('passport2') ||
            lowerPath.contains('/login')) {
          throw const ChaoxingException(ChaoxingFailure.authentication);
        }
        if (!ChaoxingEndpoints.allowsApiUri(next)) {
          throw const ChaoxingException(ChaoxingFailure.invalidResponse);
        }
        uri = next;
        continue;
      }
      ChaoxingParser.checkResponse(
        response.statusCode,
        response.body,
        location: response.location,
      );
      if (_hasLibrarySeatSession(
        _stored?.cookies ?? const [],
        targetUri: targetUri,
        uid: uid,
      )) {
        return;
      }
      throw const ChaoxingException(ChaoxingFailure.authentication);
    }
    if (!_hasLibrarySeatSession(
      _stored?.cookies ?? const [],
      targetUri: targetUri,
      uid: uid,
    )) {
      throw const ChaoxingException(ChaoxingFailure.authentication);
    }
  }

  Future<List<ChaoxingLibrarySeatReservation>> _fetchLibrarySeatReservations(
    ChaoxingLibrarySeatKind kind, {
    required int epoch,
    required String uid,
  }) async {
    final cookies = _stored?.cookies;
    if (cookies == null || !_isCurrentOwner(epoch, uid)) {
      throw const ChaoxingException(ChaoxingFailure.notSignedIn);
    }
    final uri = ChaoxingEndpoints.librarySeatIndex(kind.seatId);
    final response = await _send(
      'GET',
      uri,
      cookies,
      now: _clock(),
      extraHeaders: _librarySeatHeaders,
    );
    if (!_isCurrentOwner(epoch, uid)) {
      throw const ChaoxingException(ChaoxingFailure.notSignedIn);
    }
    ChaoxingParser.checkResponse(
      response.statusCode,
      response.body,
      location: response.location,
    );
    final reservations = ChaoxingParser.librarySeatReservations(
      response.body,
      kind: kind,
    );
    await _commitResponseCookies(
      epoch: epoch,
      uid: uid,
      requestUri: uri,
      headers: response.setCookieHeaders,
    );
    if (!_isCurrentOwner(epoch, uid)) {
      throw const ChaoxingException(ChaoxingFailure.notSignedIn);
    }
    return reservations;
  }

  /// 仅由宿主 WebView 能力在播种受限详情页时读取当前会话 Cookie。
  Future<List<ChaoxingCookie>> cookiesForWebView() async {
    await initialize();
    await _requirePrivacyAccepted();
    final stored = _stored;
    if (stored == null) {
      throw const ChaoxingException(ChaoxingFailure.notSignedIn);
    }
    return stored.cookies;
  }

  Future<ChaoxingCacheStats> cacheStats() async {
    await initialize();
    final uid = _stored?.uid;
    if (uid == null) return ChaoxingCacheStats.empty;
    return _cache.stats(uid);
  }

  Future<void> clearCache() async {
    await initialize();
    final uid = _stored?.uid;
    if (uid == null) return;
    await _serializeWrite(() async {
      if (_stored?.uid != uid) return;
      _requests.invalidateAll();
      try {
        await _cache.clear(uid);
      } finally {
        _bumpRevision();
      }
    });
  }

  Future<void> signOut() async {
    final init = _initialization;
    if (init != null) {
      try {
        await init;
      } catch (_) {}
    }
    await _serializeWrite(() async {
      ++_epoch;
      _requests.invalidateAll();
      final previous = _stored;
      // Block restoration of the old identity while secure storage is clearing.
      _initialization = Future<void>.value();
      _stored = null;
      state.value = ChaoxingSessionState.initial;
      _bumpRevision();
      final uid = previous?.uid ?? (await _cookieStore.read())?.uid;
      await _cookieStore.clear();
      if (uid != null) {
        try {
          await _cache.clear(uid);
        } on Object {
          // 缓存层已记录失败；退出登录仍须完成。
        }
      }
    });
  }

  Uri _uriForSection(ChaoxingSection section, String uid) => switch (section) {
    ChaoxingSection.courses => ChaoxingEndpoints.courses.replace(
      queryParameters: {
        ...ChaoxingEndpoints.courses.queryParameters,
        'mcode': uid,
      },
    ),
    ChaoxingSection.assignments => ChaoxingEndpoints.assignments,
    ChaoxingSection.exams => ChaoxingEndpoints.exams,
    ChaoxingSection.notices => ChaoxingEndpoints.notices,
  };

  String _noticeRequestBody(String? cursor, DateTime now) {
    final east8Year = now.toUtc().add(const Duration(hours: 8)).year;
    return Uri(
      queryParameters: {
        'type': '2',
        'notice_type': '',
        'lastValue': cursor ?? '',
        'sort': '',
        'folderUUID': '',
        'kw': '',
        'startTime': '',
        'endTime': '',
        'gKw': '',
        'gName': '',
        'year': '$east8Year',
        'tag': '',
        'fidsCode': '',
        'queryFolderNoticePrevYear': '0',
        'filterSenderPuids': '',
        'filterTags': '',
      },
    ).query;
  }

  Future<ChaoxingHttpResponse> _send(
    String method,
    Uri uri,
    List<ChaoxingCookie> cookies, {
    required DateTime now,
    Map<String, String> extraHeaders = const {},
    String? body,
    ContentType? contentType,
  }) async {
    if (!ChaoxingEndpoints.allowsApiUri(uri)) {
      throw ArgumentError('Disallowed Chaoxing API URI: $uri');
    }
    final cookieHeader = ChaoxingCookieNormalizer.headerFor(cookies, uri, now);
    final headers = <String, String>{
      ...extraHeaders,
      if (cookieHeader.isNotEmpty) HttpHeaders.cookieHeader: cookieHeader,
    };
    return _transport.send(
      method,
      uri,
      headers: headers,
      body: body,
      contentType: contentType,
    );
  }

  List<ChaoxingCookie> _mergeResponseCookies(
    List<ChaoxingCookie> current,
    Uri requestUri,
    List<String> rawHeaders,
  ) {
    if (rawHeaders.isEmpty) return current;
    final parsed = <ChaoxingCookie>[];
    for (final raw in rawHeaders) {
      try {
        final cookie = Cookie.fromSetCookieValue(raw);
        if (cookie.name.isEmpty) continue;
        parsed.add(
          ChaoxingCookie(
            name: cookie.name,
            value: cookie.value,
            domain: (cookie.domain ?? requestUri.host).toLowerCase(),
            hostOnly: cookie.domain == null,
            path: cookie.path ?? '/',
            expires: cookie.expires?.toUtc(),
            secure: cookie.secure,
            httpOnly: cookie.httpOnly,
          ),
        );
      } on Object {
        // 忽略格式异常的 Set-Cookie 头。
      }
    }
    if (parsed.isEmpty) return current;
    return ChaoxingCookieNormalizer.normalize([...current, ...parsed]);
  }

  Future<void> _commitResponseCookies({
    required int epoch,
    required String uid,
    required Uri requestUri,
    required List<String> headers,
  }) async {
    if (headers.isEmpty) return;
    await _serializeWrite(() async {
      if (!_isCurrentOwner(epoch, uid)) return;
      final stored = _stored;
      if (stored == null) return;
      final merged = _mergeResponseCookies(stored.cookies, requestUri, headers);
      if (identical(merged, stored.cookies)) return;
      final next = ChaoxingStoredSession(
        uid: stored.uid,
        displayName: stored.displayName,
        savedAt: stored.savedAt,
        cookies: merged,
      );
      await _cookieStore.save(next);
      _stored = next;
    });
  }

  void _bumpRevision() => revision.value++;
}
