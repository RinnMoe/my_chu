import 'failure_details.dart';
import 'host_auth_state.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../models/account.dart';
import 'account_network_session_service.dart';
import 'read_cancellation.dart';
import 'auth_service.dart';
import 'campus_session_store.dart';
import 'campus_service_session_service.dart';
import 'logging/logger.dart';
import 'service_endpoints.dart';
import 'session_runtime_fence.dart';

/// Keeps HTTP status through the shared request boundary without parsing text.
class CampusHttpException extends HttpException implements ClassifiedFailure {
  CampusHttpException(int statusCode, {Uri? uri})
    : failureReason =
          classifyHttpFailure(statusCode) ?? FailureReason.httpTransport,
      super('Request failed: $statusCode', uri: uri);
  @override
  final FailureReason failureReason;
}

/// Raised when a response belongs to a replaced account/session fence.
class StaleSessionResultException implements Exception, ClassifiedFailure {
  @override
  FailureReason get failureReason => FailureReason.sessionStale;
  const StaleSessionResultException(this.serviceId);

  final CampusServiceId serviceId;

  @override
  String toString() =>
      'StaleSessionResultException(service: ${serviceId.value})';
}

class _RecoveryFlight {
  _RecoveryFlight({required void Function() onCancel})
    : cancellation = FlightCancellation(onCancel: onCancel);

  final FlightCancellation cancellation;
  late final Future<CampusServiceSession?> future;
}

/// Request-facing session facade and the only authenticated campus request
/// entry point. It owns the account/session fence, service credential
/// preparation, transport policy, retry and response-cookie coordination.
class CampusSession {
  CampusSession._(this._store, this._account);

  static final Map<String, Future<AccountNetworkResponse>> _inFlight = {};

  /// Creates a session bound to the current account.
  static Future<CampusSession> open({
    String? accountKey,
    FlutterSecureStorage? storage,
    ReadCancellation? cancellation,
  }) async {
    cancellation?.check();
    HostAuthState.requireRequestsAllowed();
    final account = await AuthService.getCurrentAccount();
    cancellation?.check();
    HostAuthState.requireRequestsAllowed();
    if (account == null) {
      throw const CampusAuthenticationRequired(HostAuthStatus.guest);
    }
    if (accountKey != null && account.accountKey != accountKey) {
      throw StateError('校园会话账号已切换');
    }
    final store = await CampusSessionStore.open(
      accountKey: account.accountKey,
      storage: storage,
    );
    cancellation?.check();
    return CampusSession._(store, account);
  }

  /// Test/core seam for a store that has already been opened by the host.
  factory CampusSession.fromStore(CampusSessionStore store) =>
      CampusSession._(store, null);

  final CampusSessionStore _store;

  /// Account captured when this session was opened. Request preparation reuses
  /// it instead of paying another secure-storage read; every fence check still
  /// reads the live account so an account switch cannot slip through.
  final Account? _account;

  String get accountKey => _store.accountKey;
  String get identityEpoch => _store.identityEpoch;

  /// Canonical stateless entry point used by feature code. The account-bound
  /// store is opened on the first request, so creating a client is cheap and
  /// does not start network work.
  static CampusSessionClient client(CampusServiceId serviceId) {
    _requireDefinition(serviceId);
    return CampusSessionClient._(serviceId);
  }

  SessionRuntimeFence captureFence(CampusServiceId serviceId, Uri uri) {
    final definition = _requireDefinition(serviceId);
    _validateUri(definition, uri);
    return _store.captureFence(
      serviceId: serviceId,
      scopeKey: definition.scopeFor(uri).keyFor(uri),
      sessionRevision: AuthService.sessionRevision,
    );
  }

  Future<AccountNetworkResponse> request(
    CampusServiceId serviceId,
    String method,
    String url, {
    ReadCancellation? cancellation,
    Object? body,
    Map<String, String>? extraHeaders,
    ContentType? contentType,
    Duration? requestTimeout,
    Duration? responseTimeout,
    bool followRedirects = false,
    bool throwOnHttpError = true,
    bool autoExchangeService = true,
  }) => _request(
    serviceId,
    method,
    url,
    cancellation: cancellation,
    body: body,
    extraHeaders: extraHeaders,
    contentType: contentType,
    requestTimeout: requestTimeout,
    responseTimeout: responseTimeout,
    followRedirects: followRedirects,
    throwOnHttpError: throwOnHttpError,
    autoExchangeService: autoExchangeService,
  );

  /// Streams a campus response into [destination] through the same request
  /// pipeline used by ordinary requests.
  Future<AccountNetworkResponse> downloadToFile(
    CampusServiceId serviceId,
    String url, {
    required File destination,
    Map<String, String>? extraHeaders,
    Duration? requestTimeout,
    Duration? responseTimeout,
    bool followRedirects = false,
    bool autoExchangeService = true,
    void Function(int receivedBytes, int? totalBytes, int attempt)? onProgress,
  }) => _request(
    serviceId,
    'GET',
    url,
    extraHeaders: extraHeaders,
    requestTimeout: requestTimeout,
    responseTimeout: responseTimeout,
    followRedirects: followRedirects,
    throwOnHttpError: false,
    autoExchangeService: autoExchangeService,
    responseFile: destination,
    onDownloadProgress: onProgress,
  );

  Future<AccountNetworkResponse> _request(
    CampusServiceId serviceId,
    String method,
    String url, {
    Object? body,
    Map<String, String>? extraHeaders,
    ContentType? contentType,
    Duration? requestTimeout,
    Duration? responseTimeout,
    bool followRedirects = false,
    bool throwOnHttpError = true,
    bool autoExchangeService = true,
    ReadCancellation? cancellation,
    File? responseFile,
    void Function(int receivedBytes, int? totalBytes, int attempt)?
    onDownloadProgress,
  }) async {
    cancellation?.check();
    HostAuthState.requireRequestsAllowed();
    final definition = _requireDefinition(serviceId);
    final uri = Uri.parse(url);
    _validateUri(definition, uri);
    var fence = captureFence(serviceId, uri);
    final identityRevision = AuthService.identityRevision;
    CampusServiceSession? serviceSession;
    try {
      serviceSession = await CampusSessionService.get(
        serviceId,
        forAccount: _account,
        cancellation: cancellation,
      );
    } on ReadCancelled {
      rethrow;
    } catch (error, diagnosticStack) {
      AppLogger.error(
        error,
        stackTrace: diagnosticStack,
        context: '网络请求准备失败 ${_serviceLabel(serviceId)} (${error.runtimeType})',
      );
      rethrow;
    }
    cancellation?.check();
    final account = _account ?? await AuthService.getCurrentAccount();
    if (account == null) {
      throw const CampusAuthenticationRequired(HostAuthStatus.guest);
    }

    cancellation?.check();
    Future<AccountNetworkResponse> perform() async {
      final stopwatch = Stopwatch()..start();
      var attempt = 0;
      var transientRetries = 0;
      try {
        final postExchangeSettle =
            definition.transportPolicy.postExchangeSettle;
        if (postExchangeSettle > Duration.zero) {
          final exchangedAt = CampusSessionService.lastSuccessfulExchangeAt(
            account.accountKey,
            serviceId,
          );
          if (exchangedAt != null) {
            final remaining =
                postExchangeSettle - DateTime.now().difference(exchangedAt);
            if (remaining > Duration.zero) {
              AppLogger.info('教务换票后等待 ${remaining.inMilliseconds}ms 再发数据请求');
              await (cancellation?.delay(remaining) ??
                  Future<void>.delayed(remaining));
            }
          }
        }

        final transport = AccountNetworkSessionService.forAccount(account);
        final effectiveHeaders = <String, String>{};
        void rebuildHeaders() {
          effectiveHeaders
            ..clear()
            ..addAll(extraHeaders ?? const {});
          final serviceHeaders = serviceSession?.headers;
          if (serviceHeaders != null) {
            for (final entry in serviceHeaders.entries) {
              effectiveHeaders[entry.key] = entry.value;
            }
          }
          for (final entry in definition.transportPolicy.headers.entries) {
            effectiveHeaders.putIfAbsent(entry.key, () => entry.value);
          }
          if (definition.transportPolicy.closeConnection) {
            effectiveHeaders.putIfAbsent('Connection', () => 'close');
          }
        }

        void seedServiceSession() {
          final cookieHeader = serviceSession?.cookieHeader;
          if (cookieHeader == null || cookieHeader.isEmpty) return;
          if (definition.sessionMaterializer.tokenMaterializer is TokenFromJson) {
            // These cookies retain their server-declared paths in the store.
            // AccountNetworkSession loads that store before sending requests.
            return;
          }
          final scope = definition.scopeFor(uri);
          if (scope is PathPrefixSessionScope) {
            transport.seedScoped(uri, scope.prefix, cookieHeader);
          } else {
            transport.seed(definition.seedUri, cookieHeader);
          }
        }

        rebuildHeaders();
        final isJsonBody =
            body != null && body is! String && body is! List<int>;

        var staleFenceRefreshed = false;
        Future<AccountNetworkResponse> send() async {
          cancellation?.check();
          try {
            await _assertCurrent(fence);
          } on StaleSessionResultException catch (
            diagnosticError,
            diagnosticStack
          ) {
            AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
            // A same-account root refresh advances only the runtime revision.
            // Re-fence once before anything is sent, but never across a hard
            // identity reset or an explicit service invalidation: those must
            // discard the already resolved credential.
            if (staleFenceRefreshed) rethrow;
            final latest = await AuthService.getCurrentAccount();
            if (latest == null ||
                latest.accountKey != fence.accountKey ||
                AuthService.identityRevision != identityRevision ||
                !fence.identityIsCurrent(
                  currentAccountKey: latest.accountKey,
                )) {
              rethrow;
            }
            staleFenceRefreshed = true;
            fence = captureFence(serviceId, uri);
            await _assertCurrent(fence);
            if (AuthService.identityRevision != identityRevision) {
              throw StaleSessionResultException(serviceId);
            }
          }
          cancellation?.check();
          attempt++;
          seedServiceSession();
          final progress =
              responseFile == null
                  ? null
                  : (int receivedBytes, int? totalBytes) {
                    onDownloadProgress?.call(
                      receivedBytes,
                      totalBytes,
                      attempt,
                    );
                  };
          final response =
              responseFile == null
                  ? await transport.send(
                    method,
                    uri,
                    cancellation: cancellation,
                    headers: effectiveHeaders,
                    body:
                        body is String
                            ? body
                            : isJsonBody
                            ? jsonEncode(body)
                            : null,
                    bodyBytes: body is List<int> ? body : null,
                    contentType:
                        contentType ?? (isJsonBody ? ContentType.json : null),
                    requestTimeout: requestTimeout,
                    responseTimeout: responseTimeout,
                    followRedirects: followRedirects,
                    serializationKey:
                        definition.transportPolicy.serializationKey,
                  )
                  : await transport.sendToFile(
                    method,
                    uri,
                    destination: responseFile,
                    headers: effectiveHeaders,
                    body:
                        body is String
                            ? body
                            : isJsonBody
                            ? jsonEncode(body)
                            : null,
                    bodyBytes: body is List<int> ? body : null,
                    contentType:
                        contentType ?? (isJsonBody ? ContentType.json : null),
                    requestTimeout: requestTimeout,
                    responseTimeout: responseTimeout,
                    followRedirects: followRedirects,
                    serializationKey:
                        definition.transportPolicy.serializationKey,
                    onProgress: progress,
                  );
          cancellation?.check();
          await _commitResponseCookies(fence, definition, uri, response);
          return response;
        }

        Future<AccountNetworkResponse> sendWithTransientRetry() async {
          while (true) {
            try {
              final response = await send();
              if (transientRetries >= 1 ||
                  !_canRetryTransientFailure(method, response.statusCode)) {
                return response;
              }
            } on SocketException catch (diagnosticError, diagnosticStack) {
              AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
              if (transientRetries >= 1 ||
                  !_canRetryTransientFailure(method, null)) {
                rethrow;
              }
            } on HandshakeException catch (diagnosticError, diagnosticStack) {
              AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
              // 移动网络冷启动偶尔出现一次 TLS 握手失败；它与连接失败同属瞬时
              // 网络事件，只对可重放方法补一次重试。
              if (transientRetries >= 1 ||
                  !_canRetryTransientFailure(method, null)) {
                rethrow;
              }
            } on TimeoutException catch (diagnosticError, diagnosticStack) {
              AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
              if (transientRetries >= 1 ||
                  !_canRetryTransientFailure(method, null)) {
                rethrow;
              }
            } on HttpException catch (diagnosticError, diagnosticStack) {
              AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
              if (transientRetries >= 1 ||
                  !_canRetryTransientFailure(method, null)) {
                rethrow;
              }
            }
            transientRetries++;
            AppLogger.warn('网络请求暂时失败 ${_serviceLabel(serviceId)}，准备重试');
            final retryDelay = Duration(
              milliseconds: 200 + Random().nextInt(201),
            );
            await (cancellation?.delay(retryDelay) ??
                Future<void>.delayed(retryDelay));
          }
        }

        var response = await sendWithTransientRetry();
        if (autoExchangeService &&
            _canReplayAfterAuthFailure(method, uri, definition) &&
            _isChdService(uri) &&
            _requiresSessionRefresh(response, serviceId, uri)) {
          if (!_runtimeFenceIsCurrent(fence)) {
            throw StaleSessionResultException(serviceId);
          }
          cancellation?.check();
          final credential = await _recoverServiceSession(
            uri,
            serviceId: serviceId,
            cancellation: cancellation,
            observedFence: fence,
          );
          cancellation?.check();
          if (credential != null) {
            serviceSession = credential;
            rebuildHeaders();
            fence = captureFence(serviceId, uri);
            response = await sendWithTransientRetry();
          }
        }
        if (!throwOnHttpError &&
            response.statusCode == HttpStatus.unauthorized) {
          // 调用方自行处理状态码时，401 不会抛异常，此前只留一条 INFO 行，
          // 无法区分“已尝试恢复仍失败”和“策略未覆盖、从未尝试恢复”。
          AppLogger.warn(
            <Object?>[
              'service.request.unauthorized',
              '${_serviceLabel(serviceId)} 返回 401，本次请求未取得会话恢复',
              {
                'service': serviceId.value,
                'phase': 'request',
                'result': 'unauthorized',
              },
            ].join(' | '),
          );
        }
        AppLogger.info(
          '网络请求 ${_serviceLabel(serviceId)} '
          '→ ${response.statusCode} (${stopwatch.elapsedMilliseconds}ms, 尝试 $attempt 次)',
        );
        if (throwOnHttpError && response.statusCode != HttpStatus.ok) {
          AppLogger.warn(
            '$method ${_serviceLabel(serviceId)} 失败: ${response.statusCode}',
          );
          throw CampusHttpException(response.statusCode, uri: uri);
        }
        return response;
      } catch (error, diagnosticStack) {
        AppLogger.error(
          error,
          stackTrace: diagnosticStack,
          context:
              '网络请求失败 ${_serviceLabel(serviceId)} '
              '(${stopwatch.elapsedMilliseconds}ms, 尝试 $attempt 次, ${error.runtimeType})',
        );
        rethrow;
      }
    }

    // A cancellable caller must never own another consumer’s in-flight GET.
    if (cancellation == null && responseFile == null && _canSingleFlight(method)) {
      final key = _inFlightKey(
        account.accountKey,
        method,
        uri,
        extraHeaders,
        followRedirects,
        autoExchangeService,
        throwOnHttpError,
        requestTimeout,
        responseTimeout,
        fence.fingerprint,
      );
      final pending = _inFlight[key];
      if (pending != null) {
        AppLogger.info('网络请求单飞复用 ${_serviceLabel(serviceId)}');
        final response = await pending;
        await _assertResponseCurrent(fence, identityRevision);
        return response;
      }
      final future = perform();
      _inFlight[key] = future;
      try {
        final response = await future;
        await _assertResponseCurrent(fence, identityRevision);
        return response;
      } finally {
        if (identical(_inFlight[key], future)) _inFlight.remove(key);
      }
    }
    final response = await perform();
    await _assertResponseCurrent(fence, identityRevision);
    return response;
  }

  Future<Map<String, dynamic>> get(
    CampusServiceId serviceId,
    String url, {
    Map<String, String>? extraHeaders,
  }) async {
    final response = await request(
      serviceId,
      'GET',
      url,
      extraHeaders: extraHeaders,
    );
    return _decodeJsonMap(response);
  }

  Future<Map<String, dynamic>> post(
    CampusServiceId serviceId,
    String url, {
    Map<String, dynamic>? body,
    Map<String, String>? extraHeaders,
  }) async {
    final response = await request(
      serviceId,
      'POST',
      url,
      body: body,
      extraHeaders: extraHeaders,
    );
    return _decodeJsonMap(response);
  }

  Future<void> invalidateService(CampusServiceId serviceId, {Uri? uri}) async {
    final definition = _requireDefinition(serviceId);
    if (uri != null) _validateUri(definition, uri);
    await CampusSessionService.invalidate(
      serviceId,
      accountKey: accountKey,
      serviceUri: uri,
      reason: SessionInvalidationReason.explicitRefresh,
    );
  }

  static bool _canSingleFlight(String method) => method.toUpperCase() == 'GET';

  static String _inFlightKey(
    String accountKey,
    String method,
    Uri uri,
    Map<String, String>? extraHeaders,
    bool followRedirects,
    bool autoExchangeService,
    bool throwOnHttpError,
    Duration? requestTimeout,
    Duration? responseTimeout,
    String requestScopeKey,
  ) {
    final headerEntries =
        (extraHeaders ?? const {}).entries.toList()
          ..sort((a, b) => a.key.compareTo(b.key));
    final headerFingerprint = headerEntries
        .map((entry) => '${entry.key}=${entry.value}')
        .join('&');
    return [
      accountKey,
      method,
      uri.toString(),
      headerFingerprint,
      followRedirects,
      autoExchangeService,
      throwOnHttpError,
      requestTimeout,
      responseTimeout,
      requestScopeKey,
    ].join('|');
  }

  @visibleForTesting
  static Future<CampusServiceSession?> recoverServiceSessionForTesting(
    Uri uri, {
    required CampusServiceId serviceId,
    required SessionRuntimeFence observedFence,
    ReadCancellation? cancellation,
  }) => _recoverServiceSession(
    uri,
    serviceId: serviceId,
    observedFence: observedFence,
    cancellation: cancellation,
  );

  static Future<CampusServiceSession?> _recoverServiceSession(
    Uri uri, {
    required CampusServiceId serviceId,
    required SessionRuntimeFence observedFence,
    ReadCancellation? cancellation,
  }) async {
    cancellation?.check();
    final account = await AuthService.getCurrentAccount();
    cancellation?.check();
    if (account == null) return null;
    if (account.accountKey != observedFence.accountKey ||
        AuthService.sessionRevision != observedFence.sessionRevision) {
      return null;
    }
    final definition = CampusServiceEndpoints.definitionFor(serviceId);
    final scope =
        (definition?.usesExactExchangeFor(uri) ?? false) ? uri.path : '';
    final key = '${observedFence.fingerprint}:$scope';
    final pending = _recoveries[key];
    if (pending != null && !pending.cancellation.isCancelled) {
      return pending.cancellation.join(cancellation, pending.future);
    }
    if (!observedFence.isCurrent(
      currentAccountKey: account.accountKey,
      currentSessionRevision: AuthService.sessionRevision,
    )) {
      return CampusSessionService.get(
        serviceId,
        cancellation: cancellation,
      );
    }
    late final _RecoveryFlight flight;
    flight = _RecoveryFlight(
      onCancel: () {
        if (identical(_recoveries[key], flight)) _recoveries.remove(key);
      },
    );
    final attachment = flight.cancellation.attach(cancellation);
    flight.future = _recoverInvalidatedService(
      uri,
      serviceId,
      account.accountKey,
      cancellation: flight.cancellation.token,
    );
    flight.future.ignore();
    _recoveries[key] = flight;
    flight.future.whenComplete(() {
      flight.cancellation.complete();
      if (identical(_recoveries[key], flight)) _recoveries.remove(key);
    }).ignore();
    return attachment.awaitResult(flight.future);
  }

  static final _recoveries = <String, _RecoveryFlight>{};

  static Future<CampusServiceSession?> _recoverInvalidatedService(
    Uri uri,
    CampusServiceId serviceId,
    String accountKey, {
    ReadCancellation? cancellation,
  }) async {
    cancellation?.check();
    final definition = CampusServiceEndpoints.definitionFor(serviceId);
    if (!(definition?.rootIdentity ?? false)) {
      await CampusSessionService.invalidate(
        serviceId,
        accountKey: accountKey,
        serviceUri: uri,
        reason: SessionInvalidationReason.authFailure,
      );
      cancellation?.check();
    }
    if (definition?.usesExactExchangeFor(uri) ?? false) {
      final serviceSession = await CampusSessionService.exchangeServiceSession(
        uri,
        label: _serviceLabel(serviceId),
        cancellation: cancellation,
      );
      cancellation?.check();
      if (serviceSession != null) return serviceSession;
    }
    return CampusSessionService.get(
      serviceId,
      forceRefresh: true,
      cancellation: cancellation,
    );
  }

  static bool _canRetryTransientFailure(String method, int? statusCode) {
    if (!_canReplayAfterAuthFailure(method)) return false;
    return statusCode == null || statusCode >= HttpStatus.internalServerError;
  }

  static bool _canReplayAfterAuthFailure(
    String method, [
    Uri? uri,
    CampusServiceDefinition? definition,
  ]) {
    final normalized = method.toUpperCase();
    if (normalized == 'GET' || normalized == 'HEAD') return true;
    if (normalized != 'POST' || uri == null || definition == null) {
      return false;
    }
    return definition.transportPolicy.replaySafePostPaths.contains(uri.path);
  }

  static bool _requiresSessionRefresh(
    AccountNetworkResponse response,
    CampusServiceId serviceId,
    Uri requestUri,
  ) {
    final location = response.location;
    final resolvedLocation =
        location == null || location.isEmpty
            ? null
            : requestUri.resolve(location);
    return AuthFailureClassifier.matches(
      policy: CampusServiceEndpoints.authFailurePolicyFor(serviceId),
      statusCode: response.statusCode,
      location: resolvedLocation,
      body: response.body,
    );
  }

  static bool _isChdService(Uri uri) =>
      CampusServiceEndpoints.isChdHost(uri.host);

  static String _serviceLabel(CampusServiceId serviceId) =>
      CampusServiceEndpoints.labelFor(serviceId);

  Future<void> _assertCurrent(SessionRuntimeFence fence) async {
    final account = await AuthService.getCurrentAccount();
    if (account == null) throw StaleSessionResultException(fence.serviceId);
    if (!fence.isCurrent(
      currentAccountKey: account.accountKey,
      currentSessionRevision: AuthService.sessionRevision,
    )) {
      throw StaleSessionResultException(fence.serviceId);
    }
  }

  /// Post-response guard: the response must still belong to the same account,
  /// identity generation and service session, but may have crossed a plain
  /// same-account root refresh (which only advances [sessionRevision]).
  Future<void> _assertResponseCurrent(
    SessionRuntimeFence fence,
    int identityRevision,
  ) async {
    final account = await AuthService.getCurrentAccount();
    if (account == null ||
        account.accountKey != fence.accountKey ||
        AuthService.identityRevision != identityRevision ||
        !fence.identityIsCurrent(currentAccountKey: account.accountKey)) {
      throw StaleSessionResultException(fence.serviceId);
    }
  }

  Future<void> _commitResponseCookies(
    SessionRuntimeFence fence,
    CampusServiceDefinition definition,
    Uri uri,
    AccountNetworkResponse response,
  ) async {
    final values = response.setCookieHeaders;
    if (values.isEmpty ||
        definition.sessionMaterializer.containsWebViewSessionMaterializer) {
      return;
    }

    final jar =
        definition.rootIdentity
            ? _store.rootCookieJar
            : _store.cookieJar(definition.id, scope: definition.scopeFor(uri));
    final committed = await jar.collectSetCookieHeadersIfCurrent(
      uri,
      values,
      isCurrent: () => _runtimeFenceIsCurrent(fence),
      verifyIdentityEpoch: true,
    );
    if (!committed) throw StaleSessionResultException(fence.serviceId);
  }

  bool _runtimeFenceIsCurrent(SessionRuntimeFence fence) => fence.isCurrent(
    currentAccountKey: accountKey,
    currentSessionRevision: AuthService.sessionRevision,
  );

  static CampusServiceDefinition _requireDefinition(CampusServiceId id) {
    final definition = CampusServiceEndpoints.definitionForId(id);
    if (definition == null) {
      throw ArgumentError.value(id, 'serviceId', '未注册校园服务');
    }
    return definition;
  }

  static void _validateUri(CampusServiceDefinition definition, Uri uri) {
    if (!definition.allowsUri(uri)) {
      throw ArgumentError.value(
        uri,
        'url',
        '不属于 ${definition.id.value} 声明的 host/path',
      );
    }
    final scopeKey = definition.sessionScope.keyFor(uri);
    if (scopeKey.startsWith('path-mismatch:') ||
        scopeKey.startsWith('uri-mismatch:')) {
      throw ArgumentError.value(uri, 'url', '不属于声明的 SessionScope');
    }
  }

  static Map<String, dynamic> _decodeJsonMap(AccountNetworkResponse response) {
    final decoded = jsonDecode(response.body);
    if (decoded is! Map) {
      throw const FormatException('接口未返回 JSON 对象');
    }
    return Map<String, dynamic>.from(decoded);
  }
}

/// Typed client bound to one declared service. It never exposes cookies,
/// tokens, or the legacy credential model to callers.
class CampusSessionClient {
  CampusSessionClient._(this.serviceId, [this._cancellation]);
  final ReadCancellation? _cancellation;

  CampusSessionClient forRead(ReadCancellation? cancellation) =>
      cancellation == null ? this : CampusSessionClient._(serviceId, cancellation);

  final CampusServiceId serviceId;

  Future<AccountNetworkResponse> request(
    String method,
    String url, {
    Object? body,
    Map<String, String>? extraHeaders,
    ContentType? contentType,
    Duration? requestTimeout,
    Duration? responseTimeout,
    bool followRedirects = false,
    bool throwOnHttpError = true,
    bool autoExchangeService = true,
  }) async {
    try {
      _cancellation?.check();
      final session = await CampusSession.open(cancellation: _cancellation);
      return await session.request(
        serviceId,
        method,
        url,
        cancellation: _cancellation,
        body: body,
        extraHeaders: extraHeaders,
        contentType: contentType,
        requestTimeout: requestTimeout,
        responseTimeout: responseTimeout,
        followRedirects: followRedirects,
        throwOnHttpError: throwOnHttpError,
        autoExchangeService: autoExchangeService,
      );
    } on ReadCancelled {
      rethrow;
    } catch (error, stack) {
      AppLogger.error(error, stackTrace: stack);
      rethrow;
    }
  }

  /// Rebuilds this declared service session without exposing its projection.
  Future<bool> refresh() async =>
      await CampusSessionService.get(
        serviceId,
        forceRefresh: true,
        cancellation: _cancellation,
      ) !=
      null;

  Future<Map<String, dynamic>> get(
    String url, {
    Map<String, String>? extraHeaders,
  }) async {
    final response = await request('GET', url, extraHeaders: extraHeaders);
    return CampusSession._decodeJsonMap(response);
  }

  Future<Map<String, dynamic>> post(
    String url, {
    Map<String, dynamic>? body,
    Map<String, String>? extraHeaders,
  }) async {
    final response = await request(
      'POST',
      url,
      body: body,
      extraHeaders: extraHeaders,
    );
    return CampusSession._decodeJsonMap(response);
  }

  Future<AccountNetworkResponse> downloadToFile(
    String url, {
    required File destination,
    Map<String, String>? extraHeaders,
    Duration? requestTimeout,
    Duration? responseTimeout,
    bool followRedirects = false,
    bool autoExchangeService = true,
    void Function(int receivedBytes, int? totalBytes, int attempt)? onProgress,
  }) async {
    try {
      final session = await CampusSession.open();
      return await session.downloadToFile(
        serviceId,
        url,
        destination: destination,
        extraHeaders: extraHeaders,
        requestTimeout: requestTimeout,
        responseTimeout: responseTimeout,
        followRedirects: followRedirects,
        autoExchangeService: autoExchangeService,
        onProgress: onProgress,
      );
    } catch (error, stack) {
      AppLogger.error(error, stackTrace: stack);
      rethrow;
    }
  }
}
