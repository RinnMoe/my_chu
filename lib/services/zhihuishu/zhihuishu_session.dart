import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../capabilities/persistent_summary_cache.dart';
import '../account_network_session_service.dart';
import '../auth_service.dart';
import '../campus_session.dart';
import '../campus_session_store.dart';
import '../host_auth_state.dart';
import '../identity_silent_login_service.dart';
import '../logging/logger.dart';
import '../privacy_agreement_service.dart';
import '../service_endpoints.dart';
import 'zhihuishu_cookie_store.dart';
import 'zhihuishu_crypto.dart';
import 'zhihuishu_endpoints.dart';
import 'zhihuishu_models.dart';
import 'zhihuishu_parser.dart';

@immutable
class ZhihuishuHttpResponse {
  const ZhihuishuHttpResponse({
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

abstract interface class ZhihuishuHttpTransport {
  Future<ZhihuishuHttpResponse> send(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    String? body,
    ContentType? contentType,
  });
}

class DefaultZhihuishuHttpTransport implements ZhihuishuHttpTransport {
  const DefaultZhihuishuHttpTransport({
    Future<String?> Function()? accountKeyReader,
  }) : _accountKeyReader = accountKeyReader ?? _defaultAccountKeyReader;

  static const _timeout = Duration(seconds: 15);

  final Future<String?> Function() _accountKeyReader;

  static Future<String?> _defaultAccountKeyReader() async {
    try {
      return (await AuthService.getCurrentAccount())?.accountKey;
    } on Object {
      return null;
    }
  }

  @override
  Future<ZhihuishuHttpResponse> send(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    String? body,
    ContentType? contentType,
  }) async {
    try {
      final accountKey = await _accountKeyReader();
      if (accountKey == null || accountKey.isEmpty) {
        throw const ZhihuishuException(ZhihuishuFailure.notSignedIn);
      }
      final response = await AccountNetworkSessionService.forAccountKey(
        accountKey,
      ).sendStateless(
        method,
        uri,
        headers: headers,
        body: body,
        contentType: contentType,
        requestTimeout: _timeout,
        responseTimeout: _timeout,
        followRedirects: false,
      );
      return ZhihuishuHttpResponse(
        statusCode: response.statusCode,
        body: response.body,
        location: response.location,
        setCookieHeaders: response.setCookieHeaders,
      );
    } on ZhihuishuException {
      rethrow;
    } on Object {
      throw const ZhihuishuException(ZhihuishuFailure.unavailable);
    }
  }
}

typedef CampusIdentityReader =
    Future<({String accountKey, String identityEpoch})?> Function();

/// 智慧树宿主会话：通过校园统一身份 CAS 无感换票，隔离按账号持有的 Cookie、密钥与缓存。
class ZhihuishuSession {
  ZhihuishuSession({
    ZhihuishuHttpTransport? transport,
    ZhihuishuCookieStore? cookieStore,
    PersistentSummaryCache<ZhihuishuSectionPageData>? summaryCache,
    Future<Directory> Function()? cacheDirectoryProvider,
    Future<bool> Function()? isPrivacyAccepted,
    CampusIdentityReader? campusIdentityReader,
    Future<String?> Function(Uri)? identityRedirect,
    Future<bool> Function(String accountKey)? silentLoginRecoverer,
    bool Function()? allowCampusRequests,
    DateTime Function()? clock,
  }) : _transport = transport ?? const DefaultZhihuishuHttpTransport(),
       _cookieStore = cookieStore ?? ZhihuishuCookieStore(),
       _summaryCache = summaryCache,
       _cacheDirectoryProvider = cacheDirectoryProvider,
       _isPrivacyAccepted =
           isPrivacyAccepted ?? PrivacyAgreementService.isAccepted,
       _identityRedirect = identityRedirect ?? _requestIdentityRedirect,
       _campusIdentityReader =
           campusIdentityReader ?? _defaultCampusIdentityReader,
       _silentLoginRecoverer =
           silentLoginRecoverer ?? _defaultSilentLoginRecoverer,
       _allowCampusRequests =
           allowCampusRequests ?? _defaultAllowCampusRequests,
       _clock = clock ?? DateTime.now {
    _summaryCache?.revision.addListener(_bumpRevision);
  }

  static final ZhihuishuSession instance = ZhihuishuSession();

  static const String _browserUserAgent =
      'Mozilla/5.0 (Linux; Android 14; Mobile) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36';

  static Future<({String accountKey, String identityEpoch})?>
  _defaultCampusIdentityReader() async {
    final account = await AuthService.getCurrentAccount();
    if (account == null) return null;
    final store = await CampusSessionStore.open(accountKey: account.accountKey);
    return (accountKey: account.accountKey, identityEpoch: store.identityEpoch);
  }

  static Future<bool> _defaultSilentLoginRecoverer(String accountKey) async {
    final result = await IdentitySilentLoginService.tryRecover(
      accountKey: accountKey,
    );
    return result.isSuccess;
  }

  static bool _defaultAllowCampusRequests() {
    HostAuthState.requireRequestsAllowed();
    return true;
  }

  /// 任何会话或缓存状态变化均递增，驱动首页焦点联动刷新。
  final ValueNotifier<int> revision = ValueNotifier(0);

  final ZhihuishuHttpTransport _transport;
  final ZhihuishuCookieStore _cookieStore;
  PersistentSummaryCache<ZhihuishuSectionPageData>? _summaryCache;
  final Future<Directory> Function()? _cacheDirectoryProvider;
  final Future<bool> Function() _isPrivacyAccepted;

  PersistentSummaryCache<ZhihuishuSectionPageData> _ensureSummaryCache() {
    final existing = _summaryCache;
    if (existing != null) return existing;
    final created = PersistentSummaryCache<ZhihuishuSectionPageData>(
      storageKey: 'zhihuishu.sections.v1',
      ttl: const Duration(minutes: 2),
      persistTtl: const Duration(days: 7),
      maxEntries: 12,
      allowStale: true,
      fromJson: ZhihuishuSectionPageData.fromJson,
      toJson: (value) => value.toJson(),
      directoryProvider: _cacheDirectoryProvider,
    );
    created.revision.addListener(_bumpRevision);
    _summaryCache = created;
    return created;
  }

  final Future<String?> Function(Uri) _identityRedirect;
  final CampusIdentityReader _campusIdentityReader;
  final Future<bool> Function(String accountKey) _silentLoginRecoverer;
  final bool Function() _allowCampusRequests;
  final DateTime Function() _clock;

  final Map<ZhihuishuCryptoModule, String> _activeKeys = {
    for (final m in ZhihuishuCryptoModule.values) m: m.defaultKey,
  };
  final Map<String, Future<void>> _examHostFlights = {};
  Future<ZhihuishuStoredSession>? _sessionFlight;
  ZhihuishuStoredSession? _stored;
  int _epoch = 0;

  static const _maxRedirects = 10;

  void _bumpRevision() {
    revision.value = revision.value + 1;
  }

  bool _isEpochCurrent(int epoch, String accountKey, String identityEpoch) =>
      _epoch == epoch &&
      _stored?.campusAccountKey == accountKey &&
      _stored?.campusIdentityEpoch == identityEpoch;

  Future<void> _requireAllowed() async {
    if (!await _isPrivacyAccepted()) {
      throw const ZhihuishuException(ZhihuishuFailure.privacyNotAccepted);
    }
    try {
      if (!_allowCampusRequests()) {
        throw const ZhihuishuException(ZhihuishuFailure.notSignedIn);
      }
    } on CampusAuthenticationRequired {
      throw const ZhihuishuException(ZhihuishuFailure.notSignedIn);
    }
  }

  Future<({String accountKey, String identityEpoch})>
  _requireCampusIdentity() async {
    final identity = await _campusIdentityReader();
    if (identity == null || identity.accountKey.isEmpty) {
      throw const ZhihuishuException(ZhihuishuFailure.notSignedIn);
    }
    return identity;
  }

  /// 确保当前校园账号拥有可用智慧树会话（优先读取加密持久化，必要时无感 CAS 换票）。
  Future<ZhihuishuStoredSession> _ensureSession({
    bool forceRefresh = false,
  }) async {
    await _requireAllowed();
    final identity = await _requireCampusIdentity();

    if (_stored != null &&
        (_stored!.campusAccountKey != identity.accountKey ||
            _stored!.campusIdentityEpoch != identity.identityEpoch)) {
      _epoch++;
      _stored = null;
      _examHostFlights.clear();
    }

    if (!forceRefresh) {
      if (_stored != null) return _stored!;
      final persisted = await _cookieStore.read(
        expectedAccountKey: identity.accountKey,
        expectedIdentityEpoch: identity.identityEpoch,
      );
      if (persisted != null) {
        _stored = persisted;
        return persisted;
      }
    }

    final pending = _sessionFlight;
    if (pending != null && !forceRefresh) return pending;

    final epoch = ++_epoch;
    final future = _exchangeFromCampusIdentity(
      expectedAccountKey: identity.accountKey,
      expectedIdentityEpoch: identity.identityEpoch,
      epoch: epoch,
    );
    _sessionFlight = future;
    try {
      return await future;
    } finally {
      if (identical(_sessionFlight, future)) {
        _sessionFlight = null;
      }
    }
  }

  Future<ZhihuishuStoredSession> _exchangeFromCampusIdentity({
    required String expectedAccountKey,
    required String expectedIdentityEpoch,
    required int epoch,
  }) async {
    final identityRevision = AuthService.identityRevision;
    void checkIdentity() {
      if (epoch != _epoch || identityRevision != AuthService.identityRevision) {
        throw const ZhihuishuException(ZhihuishuFailure.authentication);
      }
    }

    // 1. 请求智慧树校内统一身份入口拿到 ids.chd.edu.cn 授权 URL。
    final authResp = await _transport.send(
      'GET',
      ZhihuishuEndpoints.casAuthorizeUri,
      headers: const {'User-Agent': _browserUserAgent},
    );
    final idsLocation = _resolveLocation(
      ZhihuishuEndpoints.casAuthorizeUri,
      authResp.location,
    );
    if (idsLocation == null || !_isIdentityUri(idsLocation)) {
      throw const ZhihuishuException(ZhihuishuFailure.unavailable);
    }

    // 2. 校园客户端管理根会话，只读取跳转地址。登录失效时最多恢复一次。
    checkIdentity();
    var callbackUri = await _followIdsForTicket(idsLocation, checkIdentity);
    if (callbackUri == null) {
      if (!await _silentLoginRecoverer(expectedAccountKey)) {
        throw const ZhihuishuException(ZhihuishuFailure.campusAuthExpired);
      }
      final updated = await _requireCampusIdentity();
      checkIdentity();
      if (updated.accountKey != expectedAccountKey ||
          updated.identityEpoch != expectedIdentityEpoch) {
        throw const ZhihuishuException(ZhihuishuFailure.authentication);
      }
      callbackUri = await _followIdsForTicket(idsLocation, checkIdentity);
      if (callbackUri == null) {
        throw const ZhihuishuException(ZhihuishuFailure.campusAuthExpired);
      }
    }

    // 3. 将 http://zhsoc.zhihuishu.com 升级为 HTTPS 并跟随回调。
    final secureCallback =
        callbackUri.scheme == 'http'
            ? callbackUri.replace(scheme: 'https')
            : callbackUri;

    var cookies = <ZhihuishuCookie>[];
    final now = _clock().toUtc();

    final zhsocResp = await _transport.send(
      'GET',
      secureCallback,
      headers: const {'User-Agent': _browserUserAgent},
    );
    cookies = ZhihuishuCookieNormalizer.mergeSetCookies(
      cookies,
      secureCallback,
      zhsocResp.setCookieHeaders,
      now: now,
    );
    final ssoCallbackUri = _resolveLocation(secureCallback, zhsocResp.location);
    if (ssoCallbackUri == null) {
      throw const ZhihuishuException(ZhihuishuFailure.authentication);
    }

    final ssoResp = await _transport.send(
      'GET',
      ssoCallbackUri,
      headers: {
        'User-Agent': _browserUserAgent,
        if (ZhihuishuCookieNormalizer.headerFor(
          cookies,
          ssoCallbackUri,
          now,
        ).isNotEmpty)
          HttpHeaders.cookieHeader: ZhihuishuCookieNormalizer.headerFor(
            cookies,
            ssoCallbackUri,
            now,
          ),
      },
    );
    cookies = ZhihuishuCookieNormalizer.mergeSetCookies(
      cookies,
      ssoCallbackUri,
      ssoResp.setCookieHeaders,
      now: now,
    );
    final transitUri = _resolveLocation(ssoCallbackUri, ssoResp.location);
    final cacheId = transitUri?.queryParameters['cacheId'] ?? '';
    final serviceStr = transitUri?.queryParameters['service'] ?? '';
    if (cacheId.isEmpty || serviceStr.isEmpty) {
      throw const ZhihuishuException(ZhihuishuFailure.authentication);
    }

    // 4. user/cache -> skipSet -> selectSchool
    final cacheUri = ZhihuishuEndpoints.userCacheUri(cacheId);
    final cacheResp = await _transport.send(
      'GET',
      cacheUri,
      headers: {
        'User-Agent': _browserUserAgent,
        'Accept': 'application/json, text/plain, */*',
        'Origin': 'https://login.zhihuishu.com',
        'Referer': 'https://login.zhihuishu.com/',
        if (ZhihuishuCookieNormalizer.headerFor(
          cookies,
          cacheUri,
          now,
        ).isNotEmpty)
          HttpHeaders.cookieHeader: ZhihuishuCookieNormalizer.headerFor(
            cookies,
            cacheUri,
            now,
          ),
      },
    );
    cookies = ZhihuishuCookieNormalizer.mergeSetCookies(
      cookies,
      cacheUri,
      cacheResp.setCookieHeaders,
      now: now,
    );
    final userCache = ZhihuishuParser.parseUserCache(cacheResp.body);

    final skipUri = ZhihuishuEndpoints.skipSetUri(cacheId);
    final skipResp = await _transport.send(
      'POST',
      skipUri,
      contentType: ContentType.json,
      body: 'null',
      headers: {
        'User-Agent': _browserUserAgent,
        'Accept': 'application/json, text/plain, */*',
        'Origin': 'https://login.zhihuishu.com',
        'Referer': 'https://login.zhihuishu.com/',
        if (ZhihuishuCookieNormalizer.headerFor(
          cookies,
          skipUri,
          now,
        ).isNotEmpty)
          HttpHeaders.cookieHeader: ZhihuishuCookieNormalizer.headerFor(
            cookies,
            skipUri,
            now,
          ),
      },
    );
    cookies = ZhihuishuCookieNormalizer.mergeSetCookies(
      cookies,
      skipUri,
      skipResp.setCookieHeaders,
      now: now,
    );
    final pwd = ZhihuishuParser.parseSkipSetPwd(skipResp.body);

    final selectUri = ZhihuishuEndpoints.selectSchoolUri(
      cacheId,
      userCache.schoolId,
    );
    final selectResp = await _transport.send(
      'GET',
      selectUri,
      headers: {
        'User-Agent': _browserUserAgent,
        'Accept': 'application/json, text/plain, */*',
        'Origin': 'https://login.zhihuishu.com',
        'Referer': 'https://login.zhihuishu.com/',
        if (ZhihuishuCookieNormalizer.headerFor(
          cookies,
          selectUri,
          now,
        ).isNotEmpty)
          HttpHeaders.cookieHeader: ZhihuishuCookieNormalizer.headerFor(
            cookies,
            selectUri,
            now,
          ),
      },
    );
    cookies = ZhihuishuCookieNormalizer.mergeSetCookies(
      cookies,
      selectUri,
      selectResp.setCookieHeaders,
      now: now,
    );
    ZhihuishuParser.checkApiResponse(selectResp.statusCode, selectResp.body);

    // 5. passport.zhihuishu.com/login 种下 CASTGC / CASLOGC / jt-cas
    final serviceUri = Uri.parse(serviceStr);
    final passportUri = ZhihuishuEndpoints.passportLoginUri(pwd, serviceUri);
    cookies = await _followZhihuishuRedirects(
      passportUri,
      cookies,
      now: now,
      stopBeforeHost: 'onlineweb.zhihuishu.com',
    );

    // 6. 物化 onlineservice-api 专属 SESSION
    cookies = await _followZhihuishuRedirects(
      ZhihuishuEndpoints.onlineServiceGoLoginUri,
      cookies,
      now: now,
      stopBeforeHost: 'onlineweb.zhihuishu.com',
    );

    // 7. getLoginUserInfo 验证会话
    final infoUri = ZhihuishuEndpoints.loginUserInfoUri(
      now.millisecondsSinceEpoch,
    );
    final infoResp = await _transport.send(
      'GET',
      infoUri,
      headers: {
        'User-Agent': _browserUserAgent,
        'Accept': 'application/json, text/plain, */*',
        'Origin': 'https://onlineweb.zhihuishu.com',
        'Referer': ZhihuishuEndpoints.onlineWebReferer,
        HttpHeaders.cookieHeader: ZhihuishuCookieNormalizer.headerFor(
          cookies,
          infoUri,
          now,
        ),
      },
    );
    cookies = ZhihuishuCookieNormalizer.mergeSetCookies(
      cookies,
      infoUri,
      infoResp.setCookieHeaders,
      now: now,
    );
    final userInfo = ZhihuishuParser.parseLoginUserInfo(infoResp.body);

    final casLogRaw = ZhihuishuCookieNormalizer.cookieValue(
      cookies,
      'CASLOGC',
      now: now,
    );
    final casLog =
        casLogRaw == null ? null : ZhihuishuParser.parseCasLogCookie(casLogRaw);
    final effectiveUuid =
        userInfo.uuid.isNotEmpty ? userInfo.uuid : (casLog?.uuid ?? '');
    if (effectiveUuid.isEmpty) {
      throw const ZhihuishuException(ZhihuishuFailure.authentication);
    }
    final realName =
        userInfo.realName.isNotEmpty
            ? userInfo.realName
            : (userCache.realName.isNotEmpty
                ? userCache.realName
                : (casLog?.realName ?? ''));

    final latestIdentity = await _requireCampusIdentity();
    checkIdentity();
    if (latestIdentity.accountKey != expectedAccountKey ||
        latestIdentity.identityEpoch != expectedIdentityEpoch) {
      throw const ZhihuishuException(ZhihuishuFailure.authentication);
    }

    final stored = ZhihuishuStoredSession(
      campusAccountKey: expectedAccountKey,
      campusIdentityEpoch: expectedIdentityEpoch,
      uuid: effectiveUuid,
      realName: realName,
      schoolId: userCache.schoolId,
      savedAt: now,
      cookies: cookies,
    );
    await _cookieStore.save(stored);
    checkIdentity();
    _stored = stored;
    _bumpRevision();
    return stored;
  }

  static bool _isIdentityUri(Uri uri) =>
      uri.scheme == 'https' &&
      uri.port == 443 &&
      uri.userInfo.isEmpty &&
      CampusServiceEndpoints.definitionFor(
        CampusServices.unifiedIdentity,
      )!.allowsUri(uri);

  static Future<String?> _requestIdentityRedirect(Uri uri) async {
    final response = await CampusSession.client(
      CampusServices.unifiedIdentity,
    ).request(
      'GET',
      uri.toString(),
      extraHeaders: const {'User-Agent': _browserUserAgent},
      followRedirects: false,
      throwOnHttpError: false,
      autoExchangeService: false,
    );
    return response.location;
  }

  Future<Uri?> _followIdsForTicket(
    Uri startUri,
    VoidCallback checkIdentity,
  ) async {
    var uri = startUri;
    for (var step = 0; step < _maxRedirects; step++) {
      final loc = _resolveLocation(uri, await _identityRedirect(uri));
      checkIdentity();
      if (loc == null) return null;
      if ((loc.scheme == 'https' || loc.scheme == 'http') &&
          loc.userInfo.isEmpty &&
          loc.host.toLowerCase() == 'zhsoc.zhihuishu.com' &&
          (loc.queryParameters['ticket']?.isNotEmpty ?? false)) {
        return loc;
      }
      if (!_isIdentityUri(loc)) {
        return null;
      }
      uri = loc;
    }
    return null;
  }

  Future<List<ZhihuishuCookie>> _followZhihuishuRedirects(
    Uri startUri,
    List<ZhihuishuCookie> initialCookies, {
    required DateTime now,
    String? stopBeforeHost,
  }) async {
    var cookies = initialCookies;
    var uri = startUri;
    for (var step = 0; step < _maxRedirects; step++) {
      final cookieHeader = ZhihuishuCookieNormalizer.headerFor(
        cookies,
        uri,
        now,
      );
      final resp = await _transport.send(
        'GET',
        uri,
        headers: {
          'User-Agent': _browserUserAgent,
          if (cookieHeader.isNotEmpty) HttpHeaders.cookieHeader: cookieHeader,
        },
      );
      cookies = ZhihuishuCookieNormalizer.mergeSetCookies(
        cookies,
        uri,
        resp.setCookieHeaders,
        now: now,
      );
      final loc = _resolveLocation(uri, resp.location);
      if (loc == null) break;
      if (stopBeforeHost != null &&
          loc.host.toLowerCase() == stopBeforeHost.toLowerCase()) {
        break;
      }
      uri = loc;
    }
    return cookies;
  }

  /// 为 `studentexam-api` / `taurusexam-api` 换取主机隔离 `SESSION`（必须 POST 验证 ticket）。
  Future<void> _ensureExamHostSession(
    Uri targetPostUri, {
    bool force = false,
  }) async {
    final host = targetPostUri.host.toLowerCase();
    final session = _stored ?? await _ensureSession();
    final now = _clock().toUtc();
    if (!force) {
      final existingSession =
          ZhihuishuCookieNormalizer.cookieValue(
            session.cookies,
            'SESSION',
            forUri: targetPostUri,
            now: now,
          ) ??
          ZhihuishuCookieNormalizer.cookieValue(
            session.cookies,
            'JSESSIONID',
            forUri: targetPostUri,
            now: now,
          );
      if (existingSession != null && existingSession.isNotEmpty) {
        return;
      }
    }

    final key = '$_epoch:$host';
    final inflight = _examHostFlights[key];
    if (inflight != null && !force) return inflight;

    final future = () async {
      final active = _stored ?? await _ensureSession();
      final activeEpoch = _epoch;
      final casUri = ZhihuishuEndpoints.passportCasLoginUri(targetPostUri);
      final casHeader = ZhihuishuCookieNormalizer.headerFor(
        active.cookies,
        casUri,
        now,
      );
      final casResp = await _transport.send(
        'GET',
        casUri,
        headers: {
          'User-Agent': _browserUserAgent,
          'Referer': 'https://www.zhihuishu.com/',
          if (casHeader.isNotEmpty) HttpHeaders.cookieHeader: casHeader,
        },
      );
      var updatedCookies = ZhihuishuCookieNormalizer.mergeSetCookies(
        active.cookies,
        casUri,
        casResp.setCookieHeaders,
        now: now,
      );
      final ticketUri = _resolveLocation(casUri, casResp.location);
      if (ticketUri == null ||
          !(ticketUri.queryParameters['ticket']?.isNotEmpty ?? false)) {
        throw const ZhihuishuException(ZhihuishuFailure.authentication);
      }

      final postHeader = ZhihuishuCookieNormalizer.headerFor(
        updatedCookies,
        ticketUri,
        now,
      );
      final verifyResp = await _transport.send(
        'POST',
        ticketUri,
        contentType: ContentType(
          'application',
          'x-www-form-urlencoded',
          charset: 'utf-8',
        ),
        body: '',
        headers: {
          'User-Agent': _browserUserAgent,
          'Referer': ZhihuishuEndpoints.examWebReferer,
          if (postHeader.isNotEmpty) HttpHeaders.cookieHeader: postHeader,
        },
      );
      updatedCookies = ZhihuishuCookieNormalizer.mergeSetCookies(
        updatedCookies,
        ticketUri,
        verifyResp.setCookieHeaders,
        now: now,
      );
      if (_isEpochCurrent(
        activeEpoch,
        active.campusAccountKey,
        active.campusIdentityEpoch,
      )) {
        final nextSession = ZhihuishuStoredSession(
          campusAccountKey: active.campusAccountKey,
          campusIdentityEpoch: active.campusIdentityEpoch,
          uuid: active.uuid,
          realName: active.realName,
          schoolId: active.schoolId,
          savedAt: active.savedAt,
          cookies: updatedCookies,
        );
        _stored = nextSession;
        await _cookieStore.save(nextSession);
      }
    }();

    _examHostFlights[key] = future;
    try {
      await future;
    } finally {
      if (identical(_examHostFlights[key], future)) {
        _examHostFlights.remove(key);
      }
    }
  }

  Future<String> _refreshCryptoKey(ZhihuishuCryptoModule module) async {
    final session = _stored ?? await _ensureSession();
    final now = _clock().toUtc();
    final uidParam = ZhihuishuCrypto.handshakeParameter(module.moduleId);
    final uri = ZhihuishuEndpoints.keyHandshakeUri(uidParam);
    final cookieHeader = ZhihuishuCookieNormalizer.headerFor(
      session.cookies,
      uri,
      now,
    );
    final resp = await _transport.send(
      'GET',
      uri,
      headers: {
        'User-Agent': _browserUserAgent,
        'Accept': 'application/json, text/plain, */*',
        'Referer': ZhihuishuEndpoints.onlineWebReferer,
        if (cookieHeader.isNotEmpty) HttpHeaders.cookieHeader: cookieHeader,
      },
    );
    final sl = ZhihuishuParser.parseHandshakeKeyResponse(
      resp.body,
      module.moduleId,
    );
    final recovered = ZhihuishuCrypto.recoverKey(sl, module.moduleId);
    _activeKeys[module] = recovered;
    return recovered;
  }

  Future<String> _sendAuthorized({
    required String method,
    required Uri uri,
    ZhihuishuCryptoModule? module,
    String Function(String key)? bodyBuilder,
    Uri Function(String key)? uriBuilder,
    ContentType? contentType,
    Map<String, String> extraHeaders = const {},
    bool requiresExamHostCas = false,
    bool includeJtCasAuthorization = false,
  }) async {
    var authRetried = false;
    var keyRetried = false;
    var examCasRetried = false;

    while (true) {
      final session = await _ensureSession();
      final activeEpoch = _epoch;
      final now = _clock().toUtc();
      if (requiresExamHostCas) {
        await _ensureExamHostSession(uri, force: examCasRetried);
      }
      final currentSession = _stored ?? session;
      final activeKey = module == null ? '' : _activeKeys[module]!;
      final effectiveUri = uriBuilder != null ? uriBuilder(activeKey) : uri;
      final body = bodyBuilder != null ? bodyBuilder(activeKey) : null;
      final cookieHeader = ZhihuishuCookieNormalizer.headerFor(
        currentSession.cookies,
        effectiveUri,
        now,
      );
      final jtCas =
          includeJtCasAuthorization
              ? ZhihuishuCookieNormalizer.cookieValue(
                currentSession.cookies,
                'jt-cas',
                now: now,
              )
              : null;

      final headers = <String, String>{
        'User-Agent': _browserUserAgent,
        'Accept': 'application/json, text/plain, */*',
        ...extraHeaders,
        if (module == ZhihuishuCryptoModule.smart)
          'XQJZXHIZ': ZhihuishuCrypto.encryptEmptySmartHeader(activeKey),
        if (jtCas != null && jtCas.isNotEmpty) 'Authorization': jtCas,
        if (cookieHeader.isNotEmpty) HttpHeaders.cookieHeader: cookieHeader,
      };

      final resp = await _transport.send(
        method,
        effectiveUri,
        headers: headers,
        body: body,
        contentType: contentType,
      );

      if (resp.setCookieHeaders.isNotEmpty &&
          _isEpochCurrent(
            activeEpoch,
            currentSession.campusAccountKey,
            currentSession.campusIdentityEpoch,
          )) {
        final merged = ZhihuishuCookieNormalizer.mergeSetCookies(
          currentSession.cookies,
          effectiveUri,
          resp.setCookieHeaders,
          now: now,
        );
        _stored = ZhihuishuStoredSession(
          campusAccountKey: currentSession.campusAccountKey,
          campusIdentityEpoch: currentSession.campusIdentityEpoch,
          uuid: currentSession.uuid,
          realName: currentSession.realName,
          schoolId: currentSession.schoolId,
          savedAt: currentSession.savedAt,
          cookies: merged,
        );
      }

      try {
        ZhihuishuParser.checkApiResponse(
          resp.statusCode,
          resp.body,
          location: resp.location == null ? null : Uri.tryParse(resp.location!),
          allowNotFoundAsKeyRefresh: module != null,
        );
        return resp.body;
      } on ZhihuishuNeedsKeyRefreshException {
        if (module != null && !keyRetried) {
          keyRetried = true;
          await _refreshCryptoKey(module);
          continue;
        }
        throw const ZhihuishuException(ZhihuishuFailure.malformed);
      } on ZhihuishuException catch (error) {
        if (error.kind == ZhihuishuFailure.authentication) {
          if (requiresExamHostCas && !examCasRetried) {
            examCasRetried = true;
            continue;
          }
          if (!authRetried) {
            authRetried = true;
            _stored = null;
            await _cookieStore.clear();
            await _ensureSession(forceRefresh: true);
            continue;
          }
        }
        rethrow;
      }
    }
  }

  /// 读取课程、作业或考试分区；按 `PersistentSummaryCache` 2 分钟新鲜与 7 天持久化策略调度。
  Future<ZhihuishuSectionResult> loadSection(
    ZhihuishuSection section, {
    bool force = false,
  }) async {
    await _requireAllowed();
    final identity = await _requireCampusIdentity();
    final now = _clock();
    final summaryCache = _ensureSummaryCache();

    Future<ZhihuishuSectionPageData> loader() async {
      final session = await _ensureSession();
      final activeEpoch = _epoch;
      final page = switch (section) {
        ZhihuishuSection.courses => await _fetchCoursesPage(session, now),
        ZhihuishuSection.assignments => await _fetchAssignmentsPage(
          session,
          now,
          forceCourses: force,
        ),
        ZhihuishuSection.exams => await _fetchExamsPage(
          session,
          now,
          forceCourses: force,
        ),
      };
      if (!_isEpochCurrent(
        activeEpoch,
        identity.accountKey,
        identity.identityEpoch,
      )) {
        throw const ZhihuishuException(ZhihuishuFailure.authentication);
      }
      return page;
    }

    try {
      final cached = await summaryCache.loadWithSource(
        identity.accountKey,
        section.name,
        loader,
        force: force,
      );
      return ZhihuishuSectionResult(
        data: cached.value,
        fromCache: cached.fromCache,
      );
    } on Object catch (cause, stack) {
      final error =
          cause is ZhihuishuException
              ? cause
              : const ZhihuishuException(ZhihuishuFailure.unavailable);
      if (!force) {
        final fallback =
            summaryCache.peek(identity.accountKey, section.name) ??
            await summaryCache.readFromDisk(identity.accountKey, section.name);
        if (fallback != null) {
          return ZhihuishuSectionResult(
            data: fallback,
            fromCache: true,
            error: error,
          );
        }
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// Reads the last in-memory page for [section] without starting a load.
  ///
  /// Callers that already resolved the campus account and privacy gate can use
  /// this during a throttle window; no network request is scheduled.
  ZhihuishuSectionResult? peekSection(
    String accountKey,
    ZhihuishuSection section,
  ) {
    final page = _summaryCache?.peek(accountKey, section.name);
    if (page == null) return null;
    return ZhihuishuSectionResult(data: page, fromCache: true);
  }

  /// Reads the current account's in-memory page for [section] without
  /// starting a load, for cache revision listeners in the page layer.
  Future<ZhihuishuSectionResult?> peekCachedSection(
    ZhihuishuSection section,
  ) async {
    await _requireAllowed();
    final identity = await _requireCampusIdentity();
    return peekSection(identity.accountKey, section);
  }

  Future<ZhihuishuSectionPageData> _fetchCoursesPage(
    ZhihuishuStoredSession session,
    DateTime now,
  ) async {
    final warnings = <String>[];
    final allCourses = <String, ZhihuishuCourseItem>{};
    var successCount = 0;
    ZhihuishuException? firstError;

    Future<void> runSource(
      String label,
      Future<List<ZhihuishuCourseItem>> Function() loader,
    ) async {
      try {
        final items = await loader();
        successCount++;
        for (final item in items) {
          allCourses[item.id] = item;
        }
      } on ZhihuishuException catch (error) {
        if (error.kind == ZhihuishuFailure.authentication ||
            error.kind == ZhihuishuFailure.campusAuthExpired ||
            error.kind == ZhihuishuFailure.unboundAccount) {
          rethrow;
        }
        firstError ??= error;
        warnings.add('$label暂不可用');
      } on Object {
        firstError ??= const ZhihuishuException(ZhihuishuFailure.unavailable);
        warnings.add('$label暂不可用');
      }
    }

    await Future.wait([
      runSource('智慧课程', _loadSmartCourses),
      runSource('共享课', _loadShareCourses),
      runSource('翻转课', _loadFlippedCourses),
    ]);

    if (successCount == 0 && firstError != null) {
      throw firstError!;
    }

    return ZhihuishuSectionPageData(
      section: ZhihuishuSection.courses,
      fetchedAt: now.toUtc(),
      courses: allCourses.values.toList(growable: false),
      warnings: warnings,
    );
  }

  Future<List<ZhihuishuCourseItem>> _loadSmartCourses() async {
    final body = await _sendAuthorized(
      method: 'POST',
      uri: ZhihuishuEndpoints.smartCourseListUri,
      module: ZhihuishuCryptoModule.home,
      contentType: ContentType(
        'application',
        'x-www-form-urlencoded',
        charset: 'utf-8',
      ),
      extraHeaders: const {
        'Origin': 'https://onlineweb.zhihuishu.com',
        'Referer': ZhihuishuEndpoints.onlineWebReferer,
      },
      bodyBuilder:
          (key) =>
              'secretStr=${Uri.encodeQueryComponent(ZhihuishuCrypto.encryptJson({'status': 3}, key))}'
              '&date=${_clock().millisecondsSinceEpoch}',
    );
    return ZhihuishuParser.parseSmartCourses(body, statusBucket: 3);
  }

  Future<List<ZhihuishuCourseItem>> _loadShareCourses() async {
    final merged = <String, ZhihuishuCourseItem>{};
    for (final status in const [0, 1]) {
      final body = await _sendAuthorized(
        method: 'POST',
        uri: ZhihuishuEndpoints.shareCourseListUri,
        module: ZhihuishuCryptoModule.home,
        contentType: ContentType(
          'application',
          'x-www-form-urlencoded',
          charset: 'utf-8',
        ),
        extraHeaders: const {
          'Origin': 'https://onlineweb.zhihuishu.com',
          'Referer': ZhihuishuEndpoints.onlineWebReferer,
        },
        bodyBuilder:
            (key) =>
                'secretStr=${Uri.encodeQueryComponent(ZhihuishuCrypto.encryptJson({'status': status, 'pageNo': 1, 'pageSize': 50}, key))}'
                '&date=${_clock().millisecondsSinceEpoch}',
      );
      for (final course in ZhihuishuParser.parseShareCourses(
        body,
        statusBucket: status,
      )) {
        merged[course.id] = course;
      }
    }
    return merged.values.toList(growable: false);
  }

  Future<List<ZhihuishuCourseItem>> _loadFlippedCourses() async {
    final body = await _sendAuthorized(
      method: 'GET',
      uri: ZhihuishuEndpoints.flippedCourseListUri,
      module: ZhihuishuCryptoModule.home,
      extraHeaders: const {
        'Origin': 'https://onlineweb.zhihuishu.com',
        'Referer': ZhihuishuEndpoints.onlineWebReferer,
      },
      uriBuilder:
          (key) => ZhihuishuEndpoints.flippedCourseListUri.replace(
            queryParameters: {
              'secretStr': ZhihuishuCrypto.encryptJson({
                'pageNum': 1,
                'pageSize': 20,
              }, key),
              'date': '${_clock().millisecondsSinceEpoch}',
            },
          ),
    );
    return ZhihuishuParser.parseFlippedCourses(body);
  }

  Future<List<ZhihuishuCourseItem>> _coursesForTasks(
    ZhihuishuStoredSession session,
    DateTime now,
    List<String> warnings, {
    bool force = false,
  }) async {
    final summaryCache = _ensureSummaryCache();
    final page = await summaryCache.load(
      session.campusAccountKey,
      ZhihuishuSection.courses.name,
      () => _fetchCoursesPage(session, now),
      force: force,
    );
    warnings.addAll(page.warnings);
    return page.courses;
  }

  Future<ZhihuishuSectionPageData> _fetchAssignmentsPage(
    ZhihuishuStoredSession session,
    DateTime now, {
    bool forceCourses = false,
  }) async {
    final warnings = <String>[];
    final courses = await _coursesForTasks(
      session,
      now,
      warnings,
      force: forceCourses,
    );
    final collector = _TaskResultCollector(warnings);
    var truncated = false;

    final jobs = <Future<void>>[
      collector.run(
        '重要提醒作业读取失败',
        () => _loadImportantReminders(session, isExam: false),
      ),
    ];

    for (final course in courses) {
      if (course.kind == ZhihuishuCourseKind.smart &&
          course.supportsTaskLists) {
        for (final bucket in const [0, 1]) {
          jobs.add(
            collector.run(
              '智慧课程《${course.name}》作业读取失败',
              () =>
                  _loadSmartTasks(course, isExam: false, statusBucket: bucket),
            ),
          );
        }
      } else if (course.kind == ZhihuishuCourseKind.shared) {
        for (final submitted in const [false, true]) {
          jobs.add(
            collector.run('共享课《${course.name}》作业读取失败', () async {
              final page = await _loadShareHomework(
                course,
                submitted: submitted,
              );
              if (page.isTruncated) {
                truncated = true;
              }
              return page.items;
            }),
          );
        }
      } else if (course.kind == ZhihuishuCourseKind.flipped) {
        jobs.add(
          collector.run(
            '翻转课《${course.name}》作业读取失败',
            () => _loadFlippedTasks(course, isExam: false),
          ),
        );
      }
    }

    await Future.wait(jobs);
    collector.throwIfAllFailed();
    if (truncated) {
      warnings.add('部分共享课作业数量达到单页上限，可能未展示全部历史记录');
    }

    final sorted = _sortTasks(collector.tasks);
    return ZhihuishuSectionPageData(
      section: ZhihuishuSection.assignments,
      fetchedAt: now.toUtc(),
      tasks: sorted,
      warnings: warnings.toSet().toList(growable: false),
      isTruncated: truncated,
    );
  }

  Future<ZhihuishuSectionPageData> _fetchExamsPage(
    ZhihuishuStoredSession session,
    DateTime now, {
    bool forceCourses = false,
  }) async {
    final warnings = <String>[];
    final courses = await _coursesForTasks(
      session,
      now,
      warnings,
      force: forceCourses,
    );
    final collector = _TaskResultCollector(warnings);

    final jobs = <Future<void>>[
      collector.run('未提交考试读取失败', _loadNoCommitExams),
      collector.run(
        '重要提醒考试读取失败',
        () => _loadImportantReminders(session, isExam: true),
      ),
    ];

    for (final course in courses) {
      if (course.kind == ZhihuishuCourseKind.smart &&
          course.supportsTaskLists) {
        for (final bucket in const [0, 1]) {
          jobs.add(
            collector.run(
              '智慧课程《${course.name}》考试读取失败',
              () => _loadSmartTasks(course, isExam: true, statusBucket: bucket),
            ),
          );
        }
        jobs.add(
          collector.run(
            '智慧课程《${course.name}》待办考试读取失败',
            () => _loadSmartExamTodoTasks(course),
          ),
        );
      } else if (course.kind == ZhihuishuCourseKind.shared) {
        jobs.add(
          collector.run(
            '共享课《${course.name}》考试读取失败',
            () => _loadShareExamsForCourse(session, course),
          ),
        );
      } else if (course.kind == ZhihuishuCourseKind.flipped) {
        jobs.add(
          collector.run(
            '翻转课《${course.name}》考试读取失败',
            () => _loadFlippedTasks(course, isExam: true),
          ),
        );
      }
    }

    await Future.wait(jobs);
    collector.throwIfAllFailed();

    final sorted = _sortTasks(collector.tasks);
    return ZhihuishuSectionPageData(
      section: ZhihuishuSection.exams,
      fetchedAt: now.toUtc(),
      tasks: sorted,
      warnings: warnings.toSet().toList(growable: false),
    );
  }

  Future<List<ZhihuishuTaskItem>> _loadSmartTasks(
    ZhihuishuCourseItem course, {
    required bool isExam,
    required int statusBucket,
  }) async {
    final body = await _sendAuthorized(
      method: 'POST',
      uri: ZhihuishuEndpoints.smartTaskListApiUri,
      module: ZhihuishuCryptoModule.smart,
      contentType: ContentType.json,
      extraHeaders: const {
        'Origin': ZhihuishuEndpoints.aiWebOrigin,
        'Referer': ZhihuishuEndpoints.aiWebReferer,
      },
      bodyBuilder:
          (key) => jsonEncode({
            'secretStr': ZhihuishuCrypto.encryptJson({
              'courseId': course.courseId,
              'taskType': isExam ? 2 : 1,
              'taskName': '',
              'status': statusBucket,
            }, key),
            'date': _clock().millisecondsSinceEpoch,
          }),
    );
    return ZhihuishuParser.parseSmartTasks(
      body,
      course,
      isExam: isExam,
      statusBucket: statusBucket,
    );
  }

  Future<List<ZhihuishuTaskItem>> _loadSmartExamTodoTasks(
    ZhihuishuCourseItem course,
  ) async {
    final body = await _sendAuthorized(
      method: 'POST',
      uri: ZhihuishuEndpoints.smartExamTodoTasksUri,
      module: ZhihuishuCryptoModule.smart,
      contentType: ContentType.json,
      extraHeaders: const {
        'Origin': ZhihuishuEndpoints.aiWebOrigin,
        'Referer': ZhihuishuEndpoints.aiWebReferer,
      },
      bodyBuilder:
          (key) => jsonEncode({
            'secretStr': ZhihuishuCrypto.encryptJson({
              'classId': course.classId,
              'courseId': course.courseId,
            }, key),
            'date': _clock().millisecondsSinceEpoch,
          }),
    );
    return ZhihuishuParser.parseSmartExamTodoTasks(body, course);
  }

  Future<ZhihuishuShareHomeworkPage> _loadShareHomework(
    ZhihuishuCourseItem course, {
    required bool submitted,
  }) async {
    final body = await _sendAuthorized(
      method: 'POST',
      uri: ZhihuishuEndpoints.shareHomeworkUri,
      module: ZhihuishuCryptoModule.exam,
      requiresExamHostCas: true,
      contentType: ContentType(
        'application',
        'x-www-form-urlencoded',
        charset: 'utf-8',
      ),
      extraHeaders: const {'Referer': ZhihuishuEndpoints.shareStudyReferer},
      bodyBuilder:
          (key) =>
              'secretStr=${Uri.encodeQueryComponent(ZhihuishuCrypto.encryptJson({'recruitId': course.recruitId, 'courseId': course.courseId, 'flag': submitted ? 2 : 1, 'pageSize': ZhihuishuParser.shareHomeworkPageSize, 'pageNum': 0}, key))}',
    );
    return ZhihuishuParser.parseShareHomework(
      body,
      course,
      submitted: submitted,
    );
  }

  Future<List<ZhihuishuTaskItem>> _loadShareExamsForCourse(
    ZhihuishuStoredSession session,
    ZhihuishuCourseItem course,
  ) async {
    final schoolId =
        session.schoolId.isNotEmpty
            ? session.schoolId
            : ZhihuishuEndpoints.defaultSchoolId;
    final typeBody = await _sendAuthorized(
      method: 'POST',
      uri: ZhihuishuEndpoints.shareExamTypeUri,
      module: ZhihuishuCryptoModule.exam,
      requiresExamHostCas: true,
      contentType: ContentType(
        'application',
        'x-www-form-urlencoded',
        charset: 'utf-8',
      ),
      extraHeaders: const {'Referer': ZhihuishuEndpoints.examWebReferer},
      bodyBuilder:
          (key) =>
              'secretStr=${Uri.encodeQueryComponent(ZhihuishuCrypto.encryptJson({'recruitId': course.recruitId, 'schoolId': schoolId}, key))}',
    );
    final examForm = ZhihuishuParser.parseShareExamType(typeBody);
    final (Uri endpoint, ZhihuishuExamMode mode) = switch (examForm) {
      1 => (ZhihuishuEndpoints.shareFinalExamUri, ZhihuishuExamMode.online),
      2 => (ZhihuishuEndpoints.shareRoomExamUri, ZhihuishuExamMode.room),
      3 => (ZhihuishuEndpoints.shareOfflineExamUri, ZhihuishuExamMode.offline),
      _ => (ZhihuishuEndpoints.shareFinalExamUri, ZhihuishuExamMode.online),
    };
    final out = <ZhihuishuTaskItem>[];
    for (final submitted in const [false, true]) {
      final examBody = await _sendAuthorized(
        method: 'POST',
        uri: endpoint,
        module: ZhihuishuCryptoModule.exam,
        requiresExamHostCas: true,
        contentType: ContentType(
          'application',
          'x-www-form-urlencoded',
          charset: 'utf-8',
        ),
        extraHeaders: const {'Referer': ZhihuishuEndpoints.examWebReferer},
        bodyBuilder:
            (key) =>
                'secretStr=${Uri.encodeQueryComponent(ZhihuishuCrypto.encryptJson({'courseId': course.courseId, 'recruitId': course.recruitId, 'flag': submitted ? 2 : 1}, key))}',
      );
      out.addAll(
        ZhihuishuParser.parseShareExams(
          examBody,
          course,
          mode: mode,
          submitted: submitted,
        ),
      );
    }
    return out;
  }

  Future<List<ZhihuishuTaskItem>> _loadNoCommitExams() async {
    final body = await _sendAuthorized(
      method: 'GET',
      uri: ZhihuishuEndpoints.noCommitExamUri,
      module: ZhihuishuCryptoModule.home,
      extraHeaders: const {
        'Origin': 'https://onlineweb.zhihuishu.com',
        'Referer': ZhihuishuEndpoints.onlineWebReferer,
      },
      uriBuilder:
          (key) => ZhihuishuEndpoints.noCommitExamUri.replace(
            queryParameters: {
              'secretStr': ZhihuishuCrypto.encryptJson(const {}, key),
              'date': '${_clock().millisecondsSinceEpoch}',
            },
          ),
    );
    return ZhihuishuParser.parseNoCommitExams(body);
  }

  Future<List<ZhihuishuTaskItem>> _loadImportantReminders(
    ZhihuishuStoredSession session, {
    required bool isExam,
  }) async {
    final uri = ZhihuishuEndpoints.importantReminderListUri.replace(
      queryParameters: {
        'uuid': session.uuid,
        'date': _clock().toUtc().toIso8601String(),
      },
    );
    final body = await _sendAuthorized(
      method: 'GET',
      uri: uri,
      extraHeaders: const {
        'Origin': 'https://onlineweb.zhihuishu.com',
        'Referer': ZhihuishuEndpoints.onlineWebReferer,
      },
    );
    return ZhihuishuParser.parseImportantReminders(body, isExam: isExam);
  }

  Future<List<ZhihuishuTaskItem>> _loadFlippedTasks(
    ZhihuishuCourseItem course, {
    required bool isExam,
  }) async {
    final session = _stored ?? await _ensureSession();
    final baseUri =
        isExam
            ? ZhihuishuEndpoints.flippedExamListUri
            : ZhihuishuEndpoints.flippedHomeworkListUri;
    final uri = baseUri.replace(
      queryParameters: {
        'courseId': course.courseId,
        'key': '',
        'pageIndex': '1',
        'pageSize': '20',
        'completeTab': '0',
        if (isExam) 'uuid': session.uuid,
      },
    );
    final body = await _sendAuthorized(
      method: 'GET',
      uri: uri,
      includeJtCasAuthorization: true,
      extraHeaders: const {
        'Referer': ZhihuishuEndpoints.flipExamDocumentReferer,
      },
    );
    return ZhihuishuParser.parseFlippedTasks(body, course, isExam: isExam);
  }

  /// 读取原生作业详情（目录型含富文本与附件；试卷型额外读取题组概览）。
  Future<ZhihuishuHomeworkDetail> loadHomeworkDetail(
    ZhihuishuTaskItem task,
  ) async {
    final session = await _ensureSession();
    final infoUri = ZhihuishuEndpoints.homeworkDetailInfoUri.replace(
      queryParameters: {
        'homeworkId': task.taskId,
        'courseId': task.courseId,
        'uuid': session.uuid,
      },
    );
    final infoBody = await _sendAuthorized(
      method: 'GET',
      uri: infoUri,
      includeJtCasAuthorization: true,
      extraHeaders: const {
        'Referer': ZhihuishuEndpoints.flipExamDocumentReferer,
      },
    );

    String? dirBody;
    try {
      final dirUri = ZhihuishuEndpoints.homeworkDetailDirUri.replace(
        queryParameters: {'homeworkId': task.taskId, 'uuid': session.uuid},
      );
      dirBody = await _sendAuthorized(
        method: 'GET',
        uri: dirUri,
        includeJtCasAuthorization: true,
        extraHeaders: const {
          'Referer': ZhihuishuEndpoints.flipExamDocumentReferer,
        },
      );
    } on ZhihuishuException catch (error) {
      if (error.kind == ZhihuishuFailure.authentication ||
          error.kind == ZhihuishuFailure.campusAuthExpired) {
        rethrow;
      }
    }

    final preliminary = ZhihuishuParser.parseHomeworkDetail(
      infoBody,
      dirBody: dirBody,
      homeworkId: task.taskId,
      courseId: task.courseId,
      fallbackCourseName: task.courseName,
      fallbackTitle: task.title,
    );

    String? paperBody;
    if (preliminary.isPaperHomework) {
      try {
        final paperUri = ZhihuishuEndpoints.homeworkDetailPaperUri.replace(
          queryParameters: {'homeworkId': task.taskId, 'uuid': session.uuid},
        );
        paperBody = await _sendAuthorized(
          method: 'GET',
          uri: paperUri,
          includeJtCasAuthorization: true,
          extraHeaders: const {
            'Referer': ZhihuishuEndpoints.flipExamDocumentReferer,
          },
        );
      } on ZhihuishuException catch (error) {
        if (error.kind == ZhihuishuFailure.authentication ||
            error.kind == ZhihuishuFailure.campusAuthExpired) {
          rethrow;
        }
      }
    }

    return ZhihuishuParser.parseHomeworkDetail(
      infoBody,
      dirBody: dirBody,
      paperBody: paperBody,
      homeworkId: task.taskId,
      courseId: task.courseId,
      fallbackCourseName: task.courseName,
      fallbackTitle: task.title,
    );
  }

  /// 仅供宿主 `ZhihuishuWebViewCapability` 调用：确保会话可用并投影可播种 Cookie。
  Future<List<ZhihuishuCookie>> cookiesForWebView() async {
    final session = await _ensureSession();
    final now = _clock().toUtc();
    return session.cookies
        .where((cookie) => !cookie.isExpired(now))
        .toList(growable: false);
  }

  /// 校园账号退出或切换时立即递增栅栏并清除所有智慧树持久化状态。
  Future<void> clearAll() async {
    _epoch++;
    _stored = null;
    _sessionFlight = null;
    _examHostFlights.clear();
    for (final module in ZhihuishuCryptoModule.values) {
      _activeKeys[module] = module.defaultKey;
    }
    try {
      await _cookieStore.clear();
    } on Object {
      // 忽略无绑定测试或存储清理异常。
    }
    try {
      await _summaryCache?.clearAll();
    } on Object {
      // 忽略缓存清理异常。
    }
    _bumpRevision();
  }

  static List<ZhihuishuTaskItem> _sortTasks(List<ZhihuishuTaskItem> items) {
    int rank(ZhihuishuTaskStatus status) => switch (status) {
      ZhihuishuTaskStatus.returned => 0,
      ZhihuishuTaskStatus.pending => 1,
      ZhihuishuTaskStatus.needsCheck => 2,
      ZhihuishuTaskStatus.completed => 3,
    };

    items.sort((a, b) {
      final rankCmp = rank(a.status).compareTo(rank(b.status));
      if (rankCmp != 0) return rankCmp;
      final aDue = a.dueAt;
      final bDue = b.dueAt;
      if (a.status == ZhihuishuTaskStatus.completed) {
        if (aDue != null && bDue != null) return bDue.compareTo(aDue);
      } else {
        if (aDue != null && bDue != null) return aDue.compareTo(bDue);
      }
      if (aDue != null && bDue == null) return -1;
      if (aDue == null && bDue != null) return 1;
      return a.title.compareTo(b.title);
    });
    return List<ZhihuishuTaskItem>.unmodifiable(items);
  }

  static Uri? _resolveLocation(Uri base, String? location) {
    if (location == null || location.isEmpty) return null;
    return base.resolve(location);
  }
}

/// Collects independent task-list loads for one section while keeping
/// authentication failures fatal and local failures as degradation warnings.
class _TaskResultCollector {
  _TaskResultCollector(this.warnings);

  final List<String> warnings;
  final Map<String, ZhihuishuTaskItem> _tasks = {};
  int _successCount = 0;
  ZhihuishuException? _firstError;

  List<ZhihuishuTaskItem> get tasks => _tasks.values.toList(growable: false);

  Future<void> run(
    String label,
    Future<List<ZhihuishuTaskItem>> Function() loader,
  ) async {
    try {
      final items = await loader();
      _successCount++;
      for (final item in items) {
        _tasks[item.id] = item;
      }
    } on ZhihuishuException catch (error, stackTrace) {
      if (error.kind == ZhihuishuFailure.authentication ||
          error.kind == ZhihuishuFailure.campusAuthExpired) {
        rethrow;
      }
      // 单项失败只降级为告警，但原因必须进统一错误日志，否则无法定位。
      AppLogger.error(
        error,
        stackTrace: stackTrace,
        context: 'zhihuishu: $label (${error.kind.name})',
      );
      _firstError ??= error;
      warnings.add(label);
    } on Object catch (error, stackTrace) {
      AppLogger.error(
        error,
        stackTrace: stackTrace,
        context: 'zhihuishu: $label (unclassified)',
      );
      _firstError ??= const ZhihuishuException(ZhihuishuFailure.unavailable);
      warnings.add(label);
    }
  }

  void throwIfAllFailed() {
    if (_successCount == 0 && _firstError != null) {
      throw _firstError!;
    }
  }
}
