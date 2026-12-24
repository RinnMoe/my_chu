import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;

import '../apps/second_classroom/second_classroom_adapter.dart';
import '../apps/second_classroom/second_classroom_api.dart';
import '../services/logging/logger.dart';
import '../services/privacy_agreement_service.dart';
import '../services/session_storage_support.dart';
import 'saved_login_credential.dart';

/// 宿主传输层响应投影；不包含请求头、凭据或原始 Cookie。
class SecondClassroomRawResponse {
  const SecondClassroomRawResponse({
    required this.statusCode,
    required this.body,
  });

  final int statusCode;
  final String body;
}

typedef SecondClassroomTransport =
    Future<SecondClassroomRawResponse> Function(
      SecondClassroomRequestSpec spec, {
      String? authorization,
    });

enum SecondClassroomAuthStatus { signedOut, authenticated }

class SecondClassroomAuthState {
  const SecondClassroomAuthState({
    required this.status,
    this.savedUsername,
    this.hasSessionToken = false,
  });

  const SecondClassroomAuthState.signedOut({String? savedUsername})
    : this(
        status: SecondClassroomAuthStatus.signedOut,
        savedUsername: savedUsername,
        hasSessionToken: false,
      );

  final SecondClassroomAuthStatus status;
  final String? savedUsername;
  final bool hasSessionToken;

  bool get isAuthenticated => status == SecondClassroomAuthStatus.authenticated;
}

/// 面向 UI 的受限错误分类；不携带 token、密码或服务端原始响应体。
enum SecondClassroomErrorType {
  notAuthenticated,
  invalidCredentials,
  authExpired,
  privacyBlocked,
  network,
  server,
  malformed,
  stale,
}

class SecondClassroomException implements Exception {
  const SecondClassroomException(this.type, {this.message});

  final SecondClassroomErrorType type;
  final String? message;

  String get userMessage {
    switch (type) {
      case SecondClassroomErrorType.notAuthenticated:
        return '请先登录第二课堂。';
      case SecondClassroomErrorType.invalidCredentials:
        return '账号或密码不正确。';
      case SecondClassroomErrorType.authExpired:
        return '登录已过期，请重新登录。';
      case SecondClassroomErrorType.privacyBlocked:
        return '请先同意用户协议。';
      case SecondClassroomErrorType.network:
        return '网络连接失败，请稍后重试。';
      case SecondClassroomErrorType.server:
        return (message != null && message!.trim().isNotEmpty)
            ? message!.trim()
            : '服务暂时不可用，请稍后重试。';
      case SecondClassroomErrorType.malformed:
        return '数据加载异常，请稍后重试。';
      case SecondClassroomErrorType.stale:
        return '登录状态已变化，请重试。';
    }
  }

  @override
  String toString() => 'SecondClassroomException(${type.name})';
}

/// 分页列表读取结果。
class SecondClassroomActivityPage {
  const SecondClassroomActivityPage({
    required this.rows,
    required this.total,
    required this.verdict,
    required this.pageNum,
  });

  final List<Map<String, dynamic>> rows;
  final int? total;
  final SecondClassroomPageVerdict verdict;
  final int pageNum;

  bool get hasMore => !verdict.terminates;

  bool get isTruncated =>
      verdict.reason == SecondClassroomPageStopReason.pageCap;
}

class _SecondClassroomTokenSnapshot {
  const _SecondClassroomTokenSnapshot({
    required this.token,
    required this.revision,
  });

  final String? token;
  final int revision;
}

class _SecondClassroomReloginFlight {
  const _SecondClassroomReloginFlight({
    required this.epoch,
    required this.privacyRevision,
    required this.future,
  });

  final int epoch;
  final int privacyRevision;
  final Future<_SecondClassroomTokenSnapshot> future;
}

/// Host-owned credential, token, and read-only API session capability for the
/// independent second-classroom platform (`win.9xueqi.com`).
///
/// - Credentials live in `SavedLoginCredentialCapability(scope: 'second_classroom')`.
/// - Access token lives under an isolated secure-storage key. The host only embeds
///   it in an origin-scoped WebView seed script; feature pages never receive it
///   as a standalone value or write it to logs, URLs, or ordinary preferences.
/// - Does not mix with `CampusSession` and is not cleared on campus logout.
/// - Enforces `PrivacyAgreementService` before and after network requests.
/// - On `code == 10001`, clears the stale token and retries once via
///   single-flight re-authentication when credentials are saved.
class SecondClassroomAccountCapability {
  SecondClassroomAccountCapability({
    SavedLoginCredentialCapability? credentialStore,
    FlutterSecureStorage? storage,
    Future<String?> Function(String key)? secureRead,
    Future<void> Function(String key, String value)? secureWrite,
    Future<void> Function(String key)? secureDelete,
    SecondClassroomTransport? transport,
    http.Client? httpClient,
    Future<bool> Function()? privacyAccepted,
    int Function()? privacyRevision,
    Future<void> Function()? clearSiteSession,
  }) : _credentialStore =
           credentialStore ??
           SavedLoginCredentialCapability(scope: credentialScope),
       _storage = storage ?? const FlutterSecureStorage(),
       _secureRead = secureRead,
       _secureWrite = secureWrite,
       _secureDelete = secureDelete,
       _transportOverride = transport,
       _httpClientOverride = httpClient,
       _privacyAcceptedOverride = privacyAccepted,
       _privacyRevisionOverride = privacyRevision,
       _clearSiteSessionOverride = clearSiteSession;

  static const String credentialScope = 'second_classroom';
  static const String siteOrigin = 'https://win.9xueqi.com';
  static const String _tokenStorageKey = 'second_classroom_access_token.v1';
  static const String _storageQueueKey = 'host.second_classroom.session';
  static const Duration _requestTimeout = Duration(seconds: 15);

  static final SecondClassroomAccountCapability current =
      SecondClassroomAccountCapability();

  final SavedLoginCredentialCapability _credentialStore;
  final FlutterSecureStorage _storage;
  final Future<String?> Function(String key)? _secureRead;
  final Future<void> Function(String key, String value)? _secureWrite;
  final Future<void> Function(String key)? _secureDelete;
  final SecondClassroomTransport? _transportOverride;
  final http.Client? _httpClientOverride;
  final Future<bool> Function()? _privacyAcceptedOverride;
  final int Function()? _privacyRevisionOverride;
  final Future<void> Function()? _clearSiteSessionOverride;

  final ValueNotifier<int> _revision = ValueNotifier<int>(0);
  int _sessionEpoch = 0;
  int _tokenRevision = 0;
  String? _cachedToken;
  bool _tokenLoaded = false;
  Map<String, String>? _cachedDepartments;
  int _departmentsEpoch = -1;
  Map<String, dynamic>? _cachedMyInfo;
  int _myInfoEpoch = -1;
  _SecondClassroomReloginFlight? _inFlightRelogin;

  Listenable get changes => _revision;
  int get sessionGeneration => _sessionEpoch;

  Future<String?> readSavedUsername() async =>
      (await _credentialStore.read())?.username;

  Future<SecondClassroomAuthState> readStatus() async {
    final username = await readSavedUsername();
    final token = await _readToken();
    if (token != null && token.isNotEmpty) {
      return SecondClassroomAuthState(
        status: SecondClassroomAuthStatus.authenticated,
        savedUsername: username,
        hasSessionToken: true,
      );
    }
    if (username != null && username.isNotEmpty) {
      return SecondClassroomAuthState(
        status: SecondClassroomAuthStatus.authenticated,
        savedUsername: username,
        hasSessionToken: false,
      );
    }
    return const SecondClassroomAuthState.signedOut();
  }

  Future<bool> hasSession() async => (await readStatus()).isAuthenticated;

  /// Explicitly authenticates via `POST /api/app/client/v1/token`.
  ///
  /// Throws [SecondClassroomException] on invalid credentials (`20002`),
  /// privacy rejection, network failure, or malformed payload. Existing
  /// saved credentials are only updated after authentication succeeds.
  Future<void> signIn({
    required String username,
    required String password,
    bool rememberCredentials = true,
  }) async {
    final trimmed = username.trim();
    if (trimmed.isEmpty || password.isEmpty) {
      throw ArgumentError('账号和密码不能为空');
    }
    await _ensurePrivacyAccepted();
    final startPrivacyRevision = _privacyRevision();
    final startEpoch = _sessionEpoch;

    final token = await _exchangeToken(
      username: trimmed,
      password: password,
      startPrivacyRevision: startPrivacyRevision,
    );

    await AccountSessionStorageQueue.run(_storageQueueKey, () async {
      if (_sessionEpoch != startEpoch) {
        throw const SecondClassroomException(SecondClassroomErrorType.stale);
      }
      if (startPrivacyRevision != _privacyRevision() ||
          !await _isPrivacyAccepted()) {
        throw const SecondClassroomException(
          SecondClassroomErrorType.privacyBlocked,
        );
      }
      await _writeSecure(_tokenStorageKey, token);
      _cachedToken = token;
      _tokenLoaded = true;
      _tokenRevision++;
      _cachedDepartments = null;
      _departmentsEpoch = -1;
      _cachedMyInfo = null;
      _myInfoEpoch = -1;
      if (rememberCredentials) {
        await _credentialStore.save(trimmed, password);
      } else {
        await _credentialStore.clear();
      }
      _sessionEpoch++;
    });
    _revision.value++;
  }

  /// Clears saved credentials, access token, in-memory caches, and best-effort
  /// browser storage/cookies for `win.9xueqi.com`.
  Future<void> signOut() async {
    final targetEpoch = ++_sessionEpoch;
    _cachedToken = null;
    _tokenLoaded = true;
    _tokenRevision++;
    _cachedDepartments = null;
    _departmentsEpoch = -1;
    _cachedMyInfo = null;
    _myInfoEpoch = -1;
    _inFlightRelogin = null;

    try {
      await AccountSessionStorageQueue.run(_storageQueueKey, () async {
        if (_sessionEpoch != targetEpoch) return;
        try {
          await _credentialStore.clear();
        } finally {
          await _deleteSecure(_tokenStorageKey);
        }
      });
    } finally {
      await _clearSiteSessionBestEffort();
      _revision.value++;
    }
  }

  Future<void> clearCredential() => signOut();

  Future<void> clearSiteSession() async {
    final override = _clearSiteSessionOverride;
    if (override != null) {
      await override();
      return;
    }
    try {
      await WebStorageManager.instance().deleteOrigin(origin: siteOrigin);
    } catch (diagnosticError) {
      AppLogger.warn('第二课堂本地网页存储清理失败 (${diagnosticError.runtimeType})');
    }
    try {
      await CookieManager.instance().deleteCookies(url: WebUri(siteOrigin));
    } catch (diagnosticError) {
      AppLogger.warn('第二课堂网页 Cookie 清理失败 (${diagnosticError.runtimeType})');
    }
  }

  Future<void> _clearSiteSessionBestEffort() async {
    try {
      await clearSiteSession();
    } catch (diagnosticError) {
      AppLogger.warn('第二课堂网页会话清理失败 (${diagnosticError.runtimeType})');
    }
  }

  /// Reads the current user's profile from `student/user/my-info`.
  Future<Map<String, dynamic>> fetchMyInfo() async {
    final epoch = _sessionEpoch;
    final envelope = await _sendAuthenticatedRead(SecondClassroomApi.myInfo());
    final map = envelope.dataMap;
    if (map == null) {
      throw const SecondClassroomException(SecondClassroomErrorType.malformed);
    }
    final frozen = Map<String, dynamic>.unmodifiable(map);
    if (_sessionEpoch == epoch) {
      _cachedMyInfo = frozen;
      _myInfoEpoch = epoch;
    }
    return frozen;
  }

  /// 构建仅用于 `https://win.9xueqi.com` 主 frame 的 `AT_DOCUMENT_START`
  /// `localStorage` 会话播种脚本。
  ///
  /// - 仅在隐私协议已同意且当前会话有效时返回含登录态的脚本；未登录、撤回协议
  ///   或状态变化时返回 `null`（调用方降级为纯手动官网登录）。
  /// - `access_token` 仅封装在宿主生成的脚本内，不单独暴露给业务页面、日志或 URL。
  Future<UserScript?> buildWebSessionSeedScript() async {
    if (!await _isPrivacyAccepted()) return null;
    final startPrivacyRevision = _privacyRevision();
    final startEpoch = _sessionEpoch;
    final auth = await readStatus();
    if (!auth.isAuthenticated) return null;

    Map<String, dynamic> myInfo;
    final cached = _cachedMyInfo;
    if (cached != null && _myInfoEpoch == startEpoch) {
      myInfo = cached;
    } else {
      try {
        myInfo = await fetchMyInfo();
      } on SecondClassroomException catch (error) {
        AppLogger.warn('第二课堂网页会话用户信息读取失败 (${error.type.name})');
        return null;
      } on Object catch (error) {
        AppLogger.warn('第二课堂网页会话用户信息异常 (${error.runtimeType})');
        return null;
      }
    }

    final tokenSnapshot = await _readTokenSnapshot();
    final token = tokenSnapshot.token;
    if (token == null || token.isEmpty) return null;
    if (_sessionEpoch != startEpoch) return null;
    if (startPrivacyRevision != _privacyRevision() ||
        !await _isPrivacyAccepted()) {
      return null;
    }
    if (_sessionEpoch != startEpoch ||
        tokenSnapshot.revision != _tokenRevision) {
      return null;
    }

    final entries = <String, String>{
      'schoolId': secondClassroomSchoolCode,
      'schoolName': '长安大学',
      'schoolShortName': '长安大学',
      'schoologo':
          'https://gytx-2ketang.oss-cn-hangzhou.aliyuncs.com/logo/changandx_logo.jpg',
      'fromSchool': '{}',
      'Token': token,
      'resv': jsonEncode(myInfo),
      if (myInfo['id'] != null) 'userId': '${myInfo['id']}',
      if (myInfo['identity'] != null) 'identity': '${myInfo['identity']}',
      if (myInfo['code'] != null) 'stuCode': '${myInfo['code']}',
      if (myInfo['name'] != null) 'name': '${myInfo['name']}',
      if (myInfo['collegeName'] != null)
        'collegeName': '${myInfo['collegeName']}',
      if (myInfo['majorName'] != null) 'majorName': '${myInfo['majorName']}',
      if (myInfo['grade'] != null) 'grade': '${myInfo['grade']}',
      'organizationName': '${myInfo['organizationName'] ?? ''}',
      if (myInfo['avatar'] != null) 'avatar': '${myInfo['avatar']}',
      if (myInfo['hourUnit'] != null) 'schoolHourunit': '${myInfo['hourUnit']}',
      if (myInfo['scoreUnit'] != null) 'scoreUnit': '${myInfo['scoreUnit']}',
      if (myInfo['advisor'] != null) 'advisor': '${myInfo['advisor']}',
    };
    return UserScript(
      source: '''
(() => {
  if (location.origin !== ${jsonEncode(siteOrigin)}) return;
  try {
    const entries = ${jsonEncode(entries)};
    for (const [key, value] of Object.entries(entries)) {
      localStorage.setItem(key, String(value));
    }
  } catch (_) {}
})();
''',
      injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
      forMainFrameOnly: true,
      allowedOriginRules: const {siteOrigin},
    );
  }

  /// Reads one page of either public or personal activities.
  Future<SecondClassroomActivityPage> fetchActivitiesPage({
    required bool myOnly,
    int pageNum = 1,
    int pageSize = secondClassroomPageSize,
    String search = '',
  }) async {
    final spec =
        myOnly
            ? SecondClassroomApi.myActivities(
              pageNum: pageNum,
              pageSize: pageSize,
              search: search,
            )
            : SecondClassroomApi.publicActivities(
              pageNum: pageNum,
              pageSize: pageSize,
              search: search,
            );
    final envelope = await _sendAuthenticatedRead(spec);
    if (!envelope.listIsArray) {
      throw const SecondClassroomException(SecondClassroomErrorType.malformed);
    }
    final rows = envelope.rows ?? const [];
    final normalized = [
      for (final row in rows)
        Map<String, dynamic>.unmodifiable({
          ...row,
          if (myOnly) 'registered': true else 'registered': false,
        }),
    ];
    final verdict = secondClassroomPageVerdict(
      listLength: normalized.length,
      pageNum: pageNum,
      pageSize: pageSize,
      total: envelope.total,
    );
    return SecondClassroomActivityPage(
      rows: List.unmodifiable(normalized),
      total: envelope.total,
      verdict: verdict,
      pageNum: pageNum,
    );
  }

  /// 按受控页数上限顺序读取完整列表，供已报名状态、提醒和全局筛选聚合使用。
  Future<SecondClassroomActivityPage> fetchAllActivities({
    required bool myOnly,
    String search = '',
    int pageSize = secondClassroomPageSize,
    int maxPages = secondClassroomMaxListPages,
  }) async {
    if (maxPages <= 0) {
      throw ArgumentError.value(maxPages, 'maxPages', 'must be positive');
    }
    final rows = <Map<String, dynamic>>[];
    final seenIds = <String>{};
    int? total;
    late SecondClassroomActivityPage last;
    for (var pageNum = 1; pageNum <= maxPages; pageNum++) {
      last = await fetchActivitiesPage(
        myOnly: myOnly,
        pageNum: pageNum,
        pageSize: pageSize,
        search: search,
      );
      for (final row in last.rows) {
        final id = '${row['id'] ?? ''}'.trim();
        if (id.isEmpty || seenIds.add(id)) {
          rows.add(row);
        }
      }
      total = last.total;
      if (last.verdict.terminates) break;
    }
    final verdict =
        last.verdict.terminates
            ? last.verdict
            : const SecondClassroomPageVerdict(
              terminates: true,
              reason: SecondClassroomPageStopReason.pageCap,
            );
    return SecondClassroomActivityPage(
      rows: List.unmodifiable(rows),
      total: total,
      verdict: verdict,
      pageNum: last.pageNum,
    );
  }

  /// Reads activity detail (`activity/detail/participant`).
  Future<Map<String, dynamic>> fetchActivityDetail(Object id) async {
    final envelope = await _sendAuthenticatedRead(
      SecondClassroomApi.activityDetail(id),
    );
    final map = envelope.dataMap;
    if (map == null) {
      throw const SecondClassroomException(SecondClassroomErrorType.malformed);
    }
    return Map<String, dynamic>.unmodifiable(map);
  }

  /// Reads and filters activity notices (`activity/noticeList`).
  Future<List<SecondClassroomNotice>> fetchNotices({
    required Object activityId,
    int pageNum = 1,
    int pageSize = 20,
  }) async {
    final envelope = await _sendAuthenticatedRead(
      SecondClassroomApi.notices(
        activityId: activityId,
        pageNum: pageNum,
        pageSize: pageSize,
      ),
    );
    if (!envelope.listIsArray) {
      throw const SecondClassroomException(SecondClassroomErrorType.malformed);
    }
    return secondClassroomNotices(envelope.rows ?? const []);
  }

  /// Reads organization departments and caches them for the current session.
  Future<Map<String, String>> fetchDepartments() async {
    final epoch = _sessionEpoch;
    final cached = _cachedDepartments;
    if (cached != null && _departmentsEpoch == epoch) {
      return cached;
    }
    final envelope = await _sendAuthenticatedRead(
      SecondClassroomApi.departments(),
    );
    final raw = envelope.data;
    if (raw is! List) {
      throw const SecondClassroomException(SecondClassroomErrorType.malformed);
    }
    final rows = [
      for (final item in raw)
        if (item is Map) Map<String, dynamic>.from(item),
    ];
    final mapping = secondClassroomDepartmentNamesById(rows);
    if (_sessionEpoch == epoch) {
      _cachedDepartments = mapping;
      _departmentsEpoch = epoch;
    }
    return mapping;
  }

  /// Executes an authenticated read-only GET request with single-flight
  /// re-login retry on `code == 10001`.
  Future<SecondClassroomEnvelope> _sendAuthenticatedRead(
    SecondClassroomRequestSpec spec,
  ) async {
    if (spec.method != 'GET') {
      throw ArgumentError('Only read-only GET requests are allowed');
    }
    _assertAllowedUri(spec.uri);
    await _ensurePrivacyAccepted();
    final startEpoch = _sessionEpoch;
    final startPrivacyRevision = _privacyRevision();

    var token = await _readTokenSnapshot();
    if (token.token == null || token.token!.isEmpty) {
      token = await _reloginWithSavedCredentials(
        expectedEpoch: startEpoch,
        startPrivacyRevision: startPrivacyRevision,
      );
    }

    final first = await _sendEnvelope(
      spec,
      authorization: token.token,
      startPrivacyRevision: startPrivacyRevision,
    );
    if (_sessionEpoch != startEpoch) {
      throw const SecondClassroomException(SecondClassroomErrorType.stale);
    }
    if (first.kind != SecondClassroomEnvelopeKind.authExpired) {
      return _requireSuccess(first);
    }

    final refreshed = await _refreshTokenAfterAuthExpired(
      expectedEpoch: startEpoch,
      failed: token,
      startPrivacyRevision: startPrivacyRevision,
    );
    final retried = await _sendEnvelope(
      spec,
      authorization: refreshed.token,
      startPrivacyRevision: startPrivacyRevision,
    );
    if (_sessionEpoch != startEpoch) {
      throw const SecondClassroomException(SecondClassroomErrorType.stale);
    }
    if (retried.kind == SecondClassroomEnvelopeKind.authExpired) {
      await _clearTokenIfRevision(
        expectedEpoch: startEpoch,
        expectedRevision: refreshed.revision,
      );
      throw SecondClassroomException(
        SecondClassroomErrorType.authExpired,
        message: retried.message,
      );
    }
    return _requireSuccess(retried);
  }

  Future<_SecondClassroomTokenSnapshot> _refreshTokenAfterAuthExpired({
    required int expectedEpoch,
    required _SecondClassroomTokenSnapshot failed,
    required int startPrivacyRevision,
  }) async {
    if (_sessionEpoch != expectedEpoch) {
      throw const SecondClassroomException(SecondClassroomErrorType.stale);
    }
    final current = await _readTokenSnapshot();
    if (current.token != null &&
        current.token!.isNotEmpty &&
        current.revision != failed.revision) {
      return current;
    }
    if (current.revision == failed.revision) {
      await _clearTokenIfRevision(
        expectedEpoch: expectedEpoch,
        expectedRevision: failed.revision,
      );
    }
    return _reloginWithSavedCredentials(
      expectedEpoch: expectedEpoch,
      startPrivacyRevision: startPrivacyRevision,
    );
  }

  Future<_SecondClassroomTokenSnapshot> _reloginWithSavedCredentials({
    required int expectedEpoch,
    required int startPrivacyRevision,
  }) {
    final existing = _inFlightRelogin;
    if (existing != null &&
        existing.epoch == expectedEpoch &&
        existing.privacyRevision == startPrivacyRevision) {
      return existing.future;
    }
    final completer = Completer<_SecondClassroomTokenSnapshot>();
    final flight = _SecondClassroomReloginFlight(
      epoch: expectedEpoch,
      privacyRevision: startPrivacyRevision,
      future: completer.future,
    );
    _inFlightRelogin = flight;

    Future<void> run() async {
      try {
        if (_sessionEpoch != expectedEpoch) {
          throw const SecondClassroomException(SecondClassroomErrorType.stale);
        }
        if (startPrivacyRevision != _privacyRevision() ||
            !await _isPrivacyAccepted()) {
          throw const SecondClassroomException(
            SecondClassroomErrorType.privacyBlocked,
          );
        }
        final credential = await _credentialStore.read();
        if (credential == null) {
          throw const SecondClassroomException(
            SecondClassroomErrorType.notAuthenticated,
          );
        }
        if (_sessionEpoch != expectedEpoch) {
          throw const SecondClassroomException(SecondClassroomErrorType.stale);
        }
        final newToken = await _exchangeToken(
          username: credential.username,
          password: credential.password,
          startPrivacyRevision: startPrivacyRevision,
        );
        if (_sessionEpoch != expectedEpoch) {
          throw const SecondClassroomException(SecondClassroomErrorType.stale);
        }
        if (startPrivacyRevision != _privacyRevision() ||
            !await _isPrivacyAccepted()) {
          throw const SecondClassroomException(
            SecondClassroomErrorType.privacyBlocked,
          );
        }
        await AccountSessionStorageQueue.run(_storageQueueKey, () async {
          if (_sessionEpoch != expectedEpoch) {
            throw const SecondClassroomException(
              SecondClassroomErrorType.stale,
            );
          }
          if (startPrivacyRevision != _privacyRevision() ||
              !await _isPrivacyAccepted()) {
            throw const SecondClassroomException(
              SecondClassroomErrorType.privacyBlocked,
            );
          }
          await _writeSecure(_tokenStorageKey, newToken);
          _cachedToken = newToken;
          _tokenLoaded = true;
          _tokenRevision++;
        });
        if (_sessionEpoch != expectedEpoch) {
          throw const SecondClassroomException(SecondClassroomErrorType.stale);
        }
        final snapshot = _SecondClassroomTokenSnapshot(
          token: newToken,
          revision: _tokenRevision,
        );
        if (!completer.isCompleted) completer.complete(snapshot);
        _revision.value++;
      } on Object catch (error, stackTrace) {
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
      } finally {
        if (identical(_inFlightRelogin, flight)) {
          _inFlightRelogin = null;
        }
      }
    }

    unawaited(run());
    return completer.future;
  }

  Future<String> _exchangeToken({
    required String username,
    required String password,
    required int startPrivacyRevision,
  }) async {
    final spec = SecondClassroomApi.token(code: username, password: password);
    final envelope = await _sendEnvelope(
      spec,
      startPrivacyRevision: startPrivacyRevision,
    );
    if (envelope.kind == SecondClassroomEnvelopeKind.invalidCredentials) {
      throw SecondClassroomException(
        SecondClassroomErrorType.invalidCredentials,
        message: envelope.message,
      );
    }
    if (!envelope.isSuccess) {
      throw _errorFromEnvelope(envelope);
    }
    final token = envelope.dataMap?['access_token'];
    if (token is! String || token.trim().isEmpty) {
      throw const SecondClassroomException(SecondClassroomErrorType.malformed);
    }
    return token.trim();
  }

  Future<SecondClassroomEnvelope> _sendEnvelope(
    SecondClassroomRequestSpec spec, {
    String? authorization,
    required int startPrivacyRevision,
  }) async {
    _assertAllowedUri(spec.uri);
    final raw = await _performTransport(spec, authorization: authorization);
    if (startPrivacyRevision != _privacyRevision() ||
        !await _isPrivacyAccepted()) {
      throw const SecondClassroomException(
        SecondClassroomErrorType.privacyBlocked,
      );
    }
    if (raw.statusCode < 200 || raw.statusCode >= 300) {
      throw const SecondClassroomException(SecondClassroomErrorType.server);
    }
    final envelope = decodeSecondClassroomEnvelope(raw.body);
    if (envelope.kind == SecondClassroomEnvelopeKind.malformed) {
      throw const SecondClassroomException(SecondClassroomErrorType.malformed);
    }
    return envelope;
  }

  SecondClassroomEnvelope _requireSuccess(SecondClassroomEnvelope envelope) {
    if (envelope.isSuccess) return envelope;
    throw _errorFromEnvelope(envelope);
  }

  SecondClassroomException _errorFromEnvelope(
    SecondClassroomEnvelope envelope,
  ) => switch (envelope.kind) {
    SecondClassroomEnvelopeKind.authExpired => SecondClassroomException(
      SecondClassroomErrorType.authExpired,
      message: envelope.message,
    ),
    SecondClassroomEnvelopeKind.invalidCredentials => SecondClassroomException(
      SecondClassroomErrorType.invalidCredentials,
      message: envelope.message,
    ),
    SecondClassroomEnvelopeKind.malformed => const SecondClassroomException(
      SecondClassroomErrorType.malformed,
    ),
    SecondClassroomEnvelopeKind.serverError => SecondClassroomException(
      SecondClassroomErrorType.server,
      message: envelope.message,
    ),
    SecondClassroomEnvelopeKind.success => const SecondClassroomException(
      SecondClassroomErrorType.server,
    ),
  };

  Future<SecondClassroomRawResponse> _performTransport(
    SecondClassroomRequestSpec spec, {
    String? authorization,
  }) async {
    final override = _transportOverride;
    if (override != null) {
      try {
        return await override(spec, authorization: authorization);
      } on SecondClassroomException {
        rethrow;
      } on Object catch (diagnosticError) {
        AppLogger.warn('第二课堂请求失败 (${diagnosticError.runtimeType})');
        throw const SecondClassroomException(SecondClassroomErrorType.network);
      }
    }

    final ownsClient = _httpClientOverride == null;
    final client = _httpClientOverride ?? http.Client();
    try {
      final headers = <String, String>{
        ...spec.headers,
        if (authorization != null && authorization.isNotEmpty)
          'Authorization': authorization,
      };
      final response =
          spec.method == 'POST'
              ? await client
                  .post(spec.uri, headers: headers, body: spec.body)
                  .timeout(_requestTimeout)
              : await client
                  .get(spec.uri, headers: headers)
                  .timeout(_requestTimeout);
      return SecondClassroomRawResponse(
        statusCode: response.statusCode,
        body: response.body,
      );
    } on TimeoutException catch (diagnosticError) {
      AppLogger.warn('第二课堂请求超时 (${diagnosticError.runtimeType})');
      throw const SecondClassroomException(SecondClassroomErrorType.network);
    } on Object catch (diagnosticError) {
      // Never log the exception message, URL, headers, or body: requests may
      // sit on credential or token paths.
      AppLogger.warn('第二课堂网络请求异常 (${diagnosticError.runtimeType})');
      throw const SecondClassroomException(SecondClassroomErrorType.network);
    } finally {
      if (ownsClient) client.close();
    }
  }

  void _assertAllowedUri(Uri uri) {
    final apiBase = Uri.parse(secondClassroomApiBase);
    if (uri.scheme != 'https' ||
        uri.host != apiBase.host ||
        !uri.path.startsWith(apiBase.path)) {
      throw ArgumentError('Disallowed second-classroom URI');
    }
  }

  Future<void> _ensurePrivacyAccepted() async {
    if (!await _isPrivacyAccepted()) {
      throw const SecondClassroomException(
        SecondClassroomErrorType.privacyBlocked,
      );
    }
  }

  Future<bool> _isPrivacyAccepted() {
    final hook = _privacyAcceptedOverride;
    if (hook != null) return hook();
    return PrivacyAgreementService.isAccepted();
  }

  int _privacyRevision() {
    final hook = _privacyRevisionOverride;
    if (hook != null) return hook();
    return PrivacyAgreementService.revision.value;
  }

  Future<String?> _readToken() async => (await _readTokenSnapshot()).token;

  Future<_SecondClassroomTokenSnapshot> _readTokenSnapshot() async {
    if (_tokenLoaded) {
      return _SecondClassroomTokenSnapshot(
        token: _cachedToken,
        revision: _tokenRevision,
      );
    }
    final epoch = _sessionEpoch;
    final stored = await _readSecure(_tokenStorageKey);
    if (_sessionEpoch != epoch || _tokenLoaded) {
      return _SecondClassroomTokenSnapshot(
        token: _cachedToken,
        revision: _tokenRevision,
      );
    }
    final token = (stored == null || stored.isEmpty) ? null : stored;
    _cachedToken = token;
    _tokenLoaded = true;
    if (token != null) _tokenRevision++;
    return _SecondClassroomTokenSnapshot(
      token: _cachedToken,
      revision: _tokenRevision,
    );
  }

  Future<bool> _clearTokenIfRevision({
    required int expectedEpoch,
    required int expectedRevision,
  }) async {
    if (_sessionEpoch != expectedEpoch || _tokenRevision != expectedRevision) {
      return false;
    }
    var cleared = false;
    try {
      await AccountSessionStorageQueue.run(_storageQueueKey, () async {
        if (_sessionEpoch != expectedEpoch ||
            _tokenRevision != expectedRevision) {
          return;
        }
        _cachedToken = null;
        _tokenLoaded = true;
        _tokenRevision++;
        _cachedMyInfo = null;
        _myInfoEpoch = -1;
        cleared = true;
        await _deleteSecure(_tokenStorageKey);
      });
    } finally {
      if (cleared) _revision.value++;
    }
    return cleared;
  }

  Future<String?> _readSecure(String key) {
    final hook = _secureRead;
    if (hook != null) return hook(key);
    return _storage.read(key: key);
  }

  Future<void> _writeSecure(String key, String value) {
    final hook = _secureWrite;
    if (hook != null) return hook(key, value);
    return _storage.write(key: key, value: value);
  }

  Future<void> _deleteSecure(String key) {
    final hook = _secureDelete;
    if (hook != null) return hook(key);
    return _storage.delete(key: key);
  }

  static String maskUsername(String username) {
    if (username.length <= 4) return username;
    return '${username.substring(0, 2)}****${username.substring(username.length - 2)}';
  }
}
