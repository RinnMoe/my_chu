import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import '../models/account.dart';
import 'read_cancellation.dart';
import 'campus_session_store.dart';
import 'persistent_campus_cookie_jar.dart';
import 'scoped_cookie_jar.dart';
import 'service_endpoints.dart';

import 'logging/logger.dart';

/// A long-lived HTTP session for one MyCHU account.
///
/// Apps share this session instead of creating a new [HttpClient] for each
/// request. Cookies remain isolated by account, domain and path while response
/// cookies are available to the next request immediately.
class AccountNetworkSessionService {
  static final Map<String, AccountNetworkSession> _sessions = {};

  static AccountNetworkSession forAccount(Account account) =>
      forAccountKey(account.accountKey);

  static AccountNetworkSession forAccountKey(String accountKey) {
    final existing = _sessions[accountKey];
    if (existing != null) return existing;
    final session = AccountNetworkSession(accountKey);
    _sessions[accountKey] = session;
    return session;
  }

  /// Removes the persisted/session scope for one declared service without
  /// disturbing unrelated services in the same account session.
  static void clearServiceSession(String accountId, CampusServiceId serviceId) {
    final session = _sessions[accountId];
    if (session == null) return;
    if (serviceId == CampusServices.unifiedIdentity) {
      session.clearAt(CampusServiceEndpoints.idsAuthUri, '/');
      session.clearAt(CampusServiceEndpoints.identityRealmUri, '/');
      return;
    }
    final definition = CampusServiceEndpoints.definitionFor(serviceId);
    if (definition == null ||
        !definition.sessionMaterializer.containsCookieMaterializer) {
      return;
    }
    session.clearAt(definition.seedUri, definition.cookiePath);
  }

  /// Clears the in-memory root identity hosts only. Used after a plain root
  /// cookie replacement so stale root names cannot survive the merge-based
  /// seed while derived service sessions remain untouched.
  static void clearRootIdentity(String accountId) {
    final session = _sessions[accountId];
    if (session == null) return;
    session.clearHost(CampusServiceEndpoints.idsAuthUri);
    session.clearHost(CampusServiceEndpoints.identityRealmUri);
    session.invalidatePersistentSession();
  }

  static void invalidatePersistentSession(String accountId) {
    _sessions[accountId]?.invalidatePersistentSession();
  }

  /// Clears one path-scoped portal sub-application session.
  static void clearScoped(String accountId, Uri uri, String path) {
    _sessions[accountId]?.clearAt(uri, path);
  }

  static void discard(String accountId) {
    _sessions.remove(accountId)?.close();
  }

  static void discardAll() {
    for (final session in _sessions.values) {
      session.close();
    }
    _sessions.clear();
  }
}

class AccountNetworkSession {
  AccountNetworkSession(this.accountId)
    : _client = HttpClient()..connectionTimeout = _connectionTimeout;

  static const _connectionTimeout = Duration(seconds: 8);
  static const _requestTimeout = Duration(seconds: 12);

  final String accountId;
  final HttpClient _client;
  final ScopedCookieJar _cookies = ScopedCookieJar();
  final Map<String, Future<void>> _serialTails = {};
  final _waitingRequests = Queue<Completer<void>>();
  int _activeRequests = 0;
  static const _maxConcurrentRequests = 4;
  final Set<String> _loadedPersistentScopes = {};
  final Map<String, Future<void>> _pendingPersistentLoads = {};
  int _persistentLoadGeneration = 0;
  CampusSessionStore? _sessionStore;
  var _closed = false;

  void invalidatePersistentSession() {
    _persistentLoadGeneration++;
    _loadedPersistentScopes.clear();
    _pendingPersistentLoads.clear();
    _sessionStore = null;
  }

  void seed(Uri uri, String cookieHeader) {
    if (cookieHeader.isNotEmpty) _cookies.seed(uri, cookieHeader);
  }

  /// Seeds cookies under an explicit path prefix (see [ScopedCookieJar.seedAt]).
  void seedScoped(Uri uri, String path, String cookieHeader) {
    if (cookieHeader.isNotEmpty) {
      _cookies.seedAt(uri.host, path, cookieHeader);
    }
  }

  void clearAt(Uri uri, String path) {
    _cookies.clearAt(uri.host, path);
  }

  void clearHost(Uri uri) {
    _cookies.clearHost(uri.host);
  }

  Future<AccountNetworkResponse> send(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    String? body,
    List<int>? bodyBytes,
    ContentType? contentType,
    Duration? requestTimeout,
    Duration? responseTimeout,
    bool followRedirects = false,
    String? cookieHeader,
    String? serializationKey,
    ReadCancellation? cancellation,
  }) => _send(
    method,
    uri,
    headers: headers,
    body: body,
    bodyBytes: bodyBytes,
    contentType: contentType,
    requestTimeout: requestTimeout,
    responseTimeout: responseTimeout,
    followRedirects: followRedirects,
    cookieHeader: cookieHeader,
    serializationKey: serializationKey,
    cancellation: cancellation,
  );

  /// Sends a request using this account's long-lived [HttpClient] and shared
  /// 4-slot physical concurrency budget without reading or mutating the campus
  /// [ScopedCookieJar]. Intended for federated third-party hosts (e.g.
  /// Zhihuishu) that maintain their own host-only cookie boundaries.
  Future<AccountNetworkResponse> sendStateless(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    String? body,
    List<int>? bodyBytes,
    ContentType? contentType,
    Duration? requestTimeout,
    Duration? responseTimeout,
    bool followRedirects = false,
    String? serializationKey,
    ReadCancellation? cancellation,
  }) => _send(
    method,
    uri,
    headers: headers,
    body: body,
    bodyBytes: bodyBytes,
    contentType: contentType,
    requestTimeout: requestTimeout,
    responseTimeout: responseTimeout,
    followRedirects: followRedirects,
    serializationKey: serializationKey,
    cancellation: cancellation,
    stateless: true,
  );

  /// Sends a request and streams the response into [destination].
  ///
  /// The destination is opened in write mode for every attempt, so a retry
  /// cannot append a second copy of a partial response. The response body is
  /// still consumed by this session, preserving the normal cookie and
  /// connection lifecycle.
  Future<AccountNetworkResponse> sendToFile(
    String method,
    Uri uri, {
    required File destination,
    Map<String, String> headers = const {},
    String? body,
    List<int>? bodyBytes,
    ContentType? contentType,
    Duration? requestTimeout,
    Duration? responseTimeout,
    bool followRedirects = false,
    String? cookieHeader,
    String? serializationKey,
    void Function(int receivedBytes, int? totalBytes)? onProgress,
  }) => _send(
    method,
    uri,
    headers: headers,
    body: body,
    bodyBytes: bodyBytes,
    contentType: contentType,
    requestTimeout: requestTimeout,
    responseTimeout: responseTimeout,
    followRedirects: followRedirects,
    cookieHeader: cookieHeader,
    serializationKey: serializationKey,
    destination: destination,
    onProgress: onProgress,
  );

  Future<AccountNetworkResponse> _send(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    String? body,
    List<int>? bodyBytes,
    ContentType? contentType,
    Duration? requestTimeout,
    Duration? responseTimeout,
    bool followRedirects = false,
    String? cookieHeader,
    String? serializationKey,
    ReadCancellation? cancellation,
    File? destination,
    void Function(int receivedBytes, int? totalBytes)? onProgress,
    bool stateless = false,
  }) {
    Future<AccountNetworkResponse> perform() async {
      if (_closed) {
        throw StateError('账号网络会话已经关闭');
      }
      cancellation?.check();
      if (!stateless) {
        final persistent = _loadPersistentSessionFor(uri);
        await (cancellation?.race(persistent) ?? persistent);
      }
      cancellation?.check();
      if (body != null && bodyBytes != null) {
        throw ArgumentError('body 与 bodyBytes 不能同时设置');
      }
      if (!stateless && cookieHeader != null && cookieHeader.isNotEmpty) {
        seed(uri, cookieHeader);
      }

      final timeout = requestTimeout ?? _requestTimeout;
      final openTask = _client.openUrl(method, uri).timeout(timeout);
      var handedOff = false;
      void abortLateRequest() {
        unawaited(
          openTask.then((req) {
            if (!handedOff) {
              req.done.ignore();
              req.abort();
            }
          }).catchError((Object _) {}),
        );
      }

      if (cancellation != null) {
        unawaited(
          openTask.then((req) {
            if (!handedOff && cancellation.isCancelled) {
              req.done.ignore();
              req.abort();
            }
          }).catchError((Object _) {}),
        );
      }
      final HttpClientRequest request;
      try {
        request = await (cancellation?.race(openTask) ?? openTask);
      } on ReadCancelled {
        abortLateRequest();
        rethrow;
      }
      handedOff = true;
      if (cancellation?.isCancelled == true) {
        request.done.ignore();
        request.abort();
        throw const ReadCancelled();
      }
      request.followRedirects = followRedirects;
      headers.forEach((name, value) {
        if (stateless || name.toLowerCase() != HttpHeaders.cookieHeader) {
          request.headers.set(name, value);
        }
      });
      if (!stateless) {
        final cookies = _cookies.headerFor(uri);
        if (cookies.isNotEmpty) {
          request.headers.set(HttpHeaders.cookieHeader, cookies);
        }
      }
      if (contentType != null) request.headers.contentType = contentType;
      if (body != null) {
        request.write(body);
      } else if (bodyBytes != null) {
        request.add(bodyBytes);
      }

      var waiting = true;
      cancellation?.whenCancelled.then((_) {
        if (waiting) request.abort(const ReadCancelled());
      }).ignore();
      final HttpClientResponse response;
      try {
        response = await request.close().timeout(timeout);
      } finally {
        waiting = false;
      }
      if (!stateless) {
        _cookies.collect(uri, response);
      }
      final bytes = <int>[];
      final previewBytes = destination == null ? bytes : <int>[];
      IOSink? sink;
      var receivedBytes = 0;
      final totalBytes =
          response.contentLength >= 0 ? response.contentLength : null;
      try {
        if (destination != null) {
          sink = destination.openWrite(mode: FileMode.write);
          onProgress?.call(0, totalBytes);
        }
        final chunks = response.timeout(responseTimeout ?? _requestTimeout);
        await for (final chunk in cancellation?.bind(chunks) ?? chunks) {
          if (sink == null) {
            bytes.addAll(chunk);
          } else {
            sink.add(chunk);
            if (previewBytes.length < _responsePreviewBytes) {
              final remaining = _responsePreviewBytes - previewBytes.length;
              previewBytes.addAll(
                chunk.length <= remaining ? chunk : chunk.take(remaining),
              );
            }
          }
          receivedBytes += chunk.length;
          onProgress?.call(receivedBytes, totalBytes);
        }
        if (sink != null) {
          await sink.flush();
          await sink.close();
          sink = null;
        }
      } catch (diagnosticError, diagnosticStack) {
        AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
        await sink?.close();
        rethrow;
      }
      return AccountNetworkResponse(
        response.statusCode,
        destination == null ? bytes : previewBytes,
        contentLength: totalBytes,
        location: response.headers.value(HttpHeaders.locationHeader),
        setCookieHeaders: List<String>.unmodifiable(
          response.headers[HttpHeaders.setCookieHeader] ?? const <String>[],
        ),
      );
    }

    if (serializationKey == null || serializationKey.isEmpty) {
      return _withRequestSlot(perform, cancellation: cancellation);
    }
    return _runSerial(
      serializationKey,
      () => _withRequestSlot(perform, cancellation: cancellation),
      cancellation: cancellation,
    );
  }

  // A slot covers one physical send/response only. Service acquisition and
  // authentication recovery happen outside it, so nested recovery cannot
  // wait for a slot held by the request it is recovering.
  Future<T> _withRequestSlot<T>(
    Future<T> Function() send, {
    ReadCancellation? cancellation,
  }) async {
    cancellation?.check();
    var acquired = false;
    if (_activeRequests >= _maxConcurrentRequests) {
      final ready = Completer<void>();
      _waitingRequests.add(ready);
      cancellation?.whenCancelled.then((_) {
        if (!ready.isCompleted && _waitingRequests.remove(ready)) {
          ready.completeError(const ReadCancelled(), StackTrace.current);
        }
      }).ignore();
      await ready.future;
      acquired = true;
    } else {
      _activeRequests++;
      acquired = true;
    }
    try {
      cancellation?.check();
      return await send();
    } finally {
      if (acquired) {
        if (_waitingRequests.isEmpty) {
          _activeRequests--;
        } else {
          _waitingRequests.removeFirst().complete();
        }
      }
    }
  }

  /// Lazily restores the durable Session Store scopes needed for [uri] once
  /// per account session instead of reading every registered service jar on
  /// cold start. [CampusSession] remains the request policy and credential
  /// boundary.
  Future<void> _loadPersistentSessionFor(Uri uri) async {
    final host = uri.host.toLowerCase();
    final isRootIdentityHost =
        host == CampusServiceEndpoints.idsAuthUri.host.toLowerCase() ||
        host == CampusServiceEndpoints.identityRealmUri.host.toLowerCase();
    if (isRootIdentityHost) {
      await _ensurePersistentScope('root', () async {
        final store =
            _sessionStore ??= await CampusSessionStore.open(
              accountKey: accountId,
            );
        final rootCookies = await store.rootCookieJar.snapshot();
        for (final identityUri in <Uri>[
          CampusServiceEndpoints.idsAuthUri,
          CampusServiceEndpoints.identityRealmUri,
        ]) {
          final header = PersistentCampusCookieJar.headerForSnapshot(
            rootCookies,
            identityUri,
          );
          if (header.isNotEmpty) seed(identityUri, header);
        }
      });
      return;
    }

    final serviceId = CampusServiceEndpoints.serviceIdForHost(uri.host);
    final definition =
        serviceId == null
            ? null
            : CampusServiceEndpoints.definitionFor(serviceId);
    if (definition == null ||
        definition.rootIdentity ||
        definition.sessionMaterializer.containsWebViewSessionMaterializer) {
      return;
    }

    final scopesByKey = <String, SessionScope>{};
    final seedScope = definition.scopeFor(definition.seedUri);
    scopesByKey[seedScope.key] = seedScope;
    final requestScope = definition.scopeFor(uri);
    scopesByKey[requestScope.key] = requestScope;

    for (final entry in scopesByKey.entries) {
      final scope = entry.value;
      await _ensurePersistentScope(
        '${definition.id.value}|${entry.key}',
        () async {
          final store =
              _sessionStore ??= await CampusSessionStore.open(
                accountKey: accountId,
              );
          if (definition.sessionMaterializer.tokenMaterializer is TokenFromJson) {
            final cookies = await store
                .cookieJar(definition.id, scope: scope)
                .snapshot();
            for (final cookie in cookies) {
              if (cookie.secure && uri.scheme.toLowerCase() != 'https') {
                continue;
              }
              if (cookie.hostOnly && cookie.domain != host) {
                continue;
              }
              _cookies.seedAt(
                cookie.domain,
                cookie.path,
                '${cookie.name}=${cookie.value}',
              );
            }
            return;
          }
          if (scope is PathPrefixSessionScope) {
            final header = await store
                .cookieJar(definition.id, scope: scope)
                .headerFor(uri);
            if (header.isNotEmpty) seedScoped(uri, scope.prefix, header);
            return;
          }
          final header = await store
              .cookieJar(definition.id, scope: scope)
              .headerFor(definition.seedUri);
          if (header.isNotEmpty) seed(definition.seedUri, header);
        },
      );
    }
  }

  Future<void> _ensurePersistentScope(
    String scopeKey,
    Future<void> Function() loader,
  ) async {
    if (_loadedPersistentScopes.contains(scopeKey)) return;
    final pending = _pendingPersistentLoads[scopeKey];
    if (pending != null) return pending;
    final generation = _persistentLoadGeneration;
    final future = () async {
      try {
        await loader();
        if (!_closed && generation == _persistentLoadGeneration) {
          _loadedPersistentScopes.add(scopeKey);
        }
      } catch (diagnosticError, diagnosticStack) {
        AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
        // Pure Dart callers (and tests) may run without a Flutter secure-storage
        // plugin. Response cookies are still retained in memory; the host Store
        // remains the durable source whenever it is available.
      }
    }();
    _pendingPersistentLoads[scopeKey] = future;
    try {
      await future;
    } finally {
      if (identical(_pendingPersistentLoads[scopeKey], future)) {
        _pendingPersistentLoads.remove(scopeKey);
      }
    }
  }

  /// Runs requests which mutate a server-side session one at a time, without
  /// blocking unrelated services in the same account session.
  Future<T> _runSerial<T>(
    String key,
    Future<T> Function() operation, {
    ReadCancellation? cancellation,
  }) async {
    cancellation?.check();
    final previous = _serialTails[key];
    final release = Completer<void>();
    _serialTails[key] = release.future;
    var previousDone = previous == null;
    void finishBarrier() {
      if (!release.isCompleted) release.complete();
      if (identical(_serialTails[key], release.future)) {
        _serialTails.remove(key);
      }
    }

    try {
      if (previous != null) {
        await (cancellation?.race(previous) ?? previous);
        previousDone = true;
      }
      cancellation?.check();
      return await operation();
    } finally {
      if (previousDone || previous == null) {
        finishBarrier();
      } else {
        previous.whenComplete(finishBarrier).ignore();
      }
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    invalidatePersistentSession();
    _serialTails.clear();
    _client.close(force: true);
  }
}

class AccountNetworkResponse {
  final int statusCode;
  final List<int> bytes;
  final int? contentLength;
  final String? location;
  final List<String> setCookieHeaders;

  const AccountNetworkResponse(
    this.statusCode,
    this.bytes, {
    this.contentLength,
    this.location,
    this.setCookieHeaders = const [],
  });

  String get body => utf8.decode(bytes, allowMalformed: true);
}

const _responsePreviewBytes = 64 * 1024;
