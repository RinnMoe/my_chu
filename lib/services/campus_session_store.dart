import 'dart:math';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'persistent_campus_cookie_jar.dart';
import 'session_artifact_store.dart';
import 'session_runtime_fence.dart';
import 'session_storage_support.dart';
import 'service_endpoints.dart';
import 'session_materialization.dart';

/// Account-owned persistent identity and derived session state.
class CampusSessionStore {
  CampusSessionStore._({
    required this.accountKey,
    required FlutterSecureStorage storage,
    required this.identityEpoch,
  }) : _storage = storage;

  final String accountKey;
  final FlutterSecureStorage _storage;
  String identityEpoch;

  final Map<String, PersistentCampusCookieJar> _cookieJars = {};
  SessionArtifactStore? _artifacts;

  static const _defaultStorage = FlutterSecureStorage();
  static final Map<String, String> _cachedEpochs = {};
  static final Map<String, Future<String>> _pendingEpochs = {};
  static int _cacheGeneration = 0;

  static bool isDefaultStorage(FlutterSecureStorage storage) =>
      identical(storage, _defaultStorage);

  static String? peekCachedEpoch(String accountKey) =>
      _cachedEpochs[accountKey];

  static void invalidateCache([String? accountKey]) {
    _cacheGeneration++;
    if (accountKey == null) {
      _cachedEpochs.clear();
      _pendingEpochs.clear();
    } else {
      _cachedEpochs.remove(accountKey);
      _pendingEpochs.remove(accountKey);
    }
  }

  static Future<CampusSessionStore> open({
    required String accountKey,
    FlutterSecureStorage? storage,
  }) async {
    final secureStorage = storage ?? _defaultStorage;
    final useCache = identical(secureStorage, _defaultStorage);
    if (useCache) {
      final cachedEpoch = _cachedEpochs[accountKey];
      if (cachedEpoch != null) {
        return CampusSessionStore._(
          accountKey: accountKey,
          storage: secureStorage,
          identityEpoch: cachedEpoch,
        );
      }
      final pending = _pendingEpochs[accountKey];
      if (pending != null) {
        final epoch = await pending;
        return CampusSessionStore._(
          accountKey: accountKey,
          storage: secureStorage,
          identityEpoch: epoch,
        );
      }
    }
    Future<String> loadEpoch() => AccountSessionStorageQueue.run(
      accountKey,
      () async {
        final key = SessionStorageKeys.identityEpochKey(accountKey);
        final existing = await secureStorage.read(key: key);
        if (existing != null && existing.isNotEmpty) return existing;
        final nextEpoch = _newIdentityEpoch();
        await secureStorage.write(key: key, value: nextEpoch);
        return nextEpoch;
      },
    );
    final String epoch;
    if (useCache) {
      final generation = _cacheGeneration;
      final future = loadEpoch().then((value) {
        if (generation == _cacheGeneration) {
          _cachedEpochs[accountKey] = value;
        }
        return value;
      });
      _pendingEpochs[accountKey] = future;
      try {
        epoch = await future;
      } finally {
        if (identical(_pendingEpochs[accountKey], future)) {
          _pendingEpochs.remove(accountKey);
        }
      }
    } else {
      epoch = await loadEpoch();
    }
    return CampusSessionStore._(
      accountKey: accountKey,
      storage: secureStorage,
      identityEpoch: epoch,
    );
  }

  PersistentCampusCookieJar cookieJar(
    CampusServiceId serviceId, {
    SessionScope scope = const ServiceSessionScope(),
  }) => _cookieJars.putIfAbsent(
    '${serviceId.value}|${scope.key}',
    () => PersistentCampusCookieJar(
      accountKey: accountKey,
      serviceId: serviceId,
      sessionScope: scope.key,
      identityEpoch: identityEpoch,
      storage: _storage,
      materializationKey:
          serviceId == CampusServices.unifiedIdentity
              ? SessionMaterializationRegistry.rootKey(accountKey)
              : SessionMaterializationRegistry.serviceKey(
                accountKey,
                serviceId,
              ),
    ),
  );

  PersistentCampusCookieJar get rootCookieJar =>
      cookieJar(CampusServices.unifiedIdentity);

  /// Seeds the two CHD identity hosts without exposing the cookie header to
  /// callers outside the identity/session layer.
  Future<void> seedRootIdentityCookies(String cookieHeader) =>
      _seedRootIdentityCookies(cookieHeader);

  Future<String> rootCookieHeader({Uri? uri}) =>
      rootCookieJar.headerFor(uri ?? CampusServiceEndpoints.idsAuthUri);

  /// Replaces the root identity cookies for the current account.
  ///
  /// Unlike [replaceRootIdentity] this keeps the identity epoch and every
  /// derived service session. Re-authenticating the same student through the
  /// unified identity does not invalidate the independent sessions that each
  /// campus service issued, so the next cold start can reuse them the way a
  /// browser reuses per-site cookies.
  Future<void> replaceRootCookies(String cookieHeader) =>
      _seedRootIdentityCookies(cookieHeader, clearFirst: true);

  /// Writes the same header to both identity hosts as one materialization
  /// mutation, optionally discarding the cookies already stored for them.
  Future<void> _seedRootIdentityCookies(
    String cookieHeader, {
    bool clearFirst = false,
  }) async {
    if (cookieHeader.isEmpty) return;
    final mutation = await beginRootMaterializationMutation();
    var ended = false;
    try {
      if (clearFirst) await rootCookieJar.clear(mutation: mutation);
      await rootCookieJar.seedCookieHeader(
        CampusServiceEndpoints.idsAuthUri,
        cookieHeader,
        mutation: mutation,
      );
      await rootCookieJar.seedCookieHeader(
        CampusServiceEndpoints.identityRealmUri,
        cookieHeader,
        mutation: mutation,
      );
      await mutation.end(commit: true);
      ended = true;
    } finally {
      if (!ended) await mutation.end(commit: false);
    }
  }

  SessionRuntimeFence captureFence({
    required CampusServiceId serviceId,
    required String scopeKey,
    required int sessionRevision,
    Iterable<String> additionalScopeKeys = const [],
  }) {
    final scopeKeys = <String>{scopeKey, ...additionalScopeKeys};
    final serviceGenerations = <String, int>{
      for (final key in scopeKeys)
        key: ServiceGenerationRegistry.current(
          accountKey: accountKey,
          serviceId: serviceId,
          scopeKey: key,
        ),
    };
    return SessionRuntimeFence(
      accountKey: accountKey,
      serviceId: serviceId,
      scopeKey: scopeKey,
      sessionRevision: sessionRevision,
      serviceGenerations: serviceGenerations,
    );
  }

  Future<WebViewMaterializationFence> captureWebViewFence({
    required CampusServiceId serviceId,
    required int sessionRevision,
  }) => SessionMaterializationRegistry.captureStableFence(
    accountKey: accountKey,
    serviceId: serviceId,
    sessionRevision: sessionRevision,
    identityEpoch: identityEpoch,
  );

  Future<SessionMaterializationMutation> beginRootMaterializationMutation() =>
      SessionMaterializationRegistry.beginRootMutation(accountKey);

  Future<SessionMaterializationMutation> beginServiceMaterializationMutation(
    CampusServiceId serviceId,
  ) => SessionMaterializationRegistry.beginServiceMutation(
    accountKey,
    serviceId,
  );

  /// Confirms that this store instance still belongs to the persisted root
  /// identity. A false result also drops this instance's local projections so
  /// callers cannot accidentally export stale material after an epoch change.
  Future<bool> isCurrentIdentityEpoch() async {
    return AccountSessionStorageQueue.run(accountKey, () async {
      final current = await _storage.read(
        key: SessionStorageKeys.identityEpochKey(accountKey),
      );
      if (current == identityEpoch) return true;
      if (identical(_storage, _defaultStorage)) {
        if (current != null && current.isNotEmpty) {
          _cachedEpochs[accountKey] = current;
        } else {
          _cachedEpochs.remove(accountKey);
        }
      }
      _cookieJars.clear();
      _artifacts = null;
      return false;
    });
  }

  /// Invalidates only one service scope and its derived artifacts.
  Future<void> invalidateService({
    required CampusServiceId serviceId,
    SessionScope scope = const ServiceSessionScope(),
  }) async {
    final mutation = await beginServiceMaterializationMutation(serviceId);
    var ended = false;
    try {
      await cookieJar(serviceId, scope: scope).clear(mutation: mutation);
      await artifacts.delete(serviceId, mutation: mutation);
      await mutation.end(commit: true);
      ended = true;
    } finally {
      if (!ended) await mutation.end(commit: false);
    }
  }

  SessionArtifactStore get artifacts =>
      _artifacts ??= SessionArtifactStore(
        accountKey: accountKey,
        identityEpoch: identityEpoch,
        storage: _storage,
      );

  /// Replaces the root identity fence before clearing any old derived state.
  /// If the process stops during cleanup, the old records remain unusable
  /// because their stored epoch no longer matches [identityEpoch].
  Future<String> replaceRootIdentity() async {
    final nextEpoch = _newIdentityEpoch();
    final mutation = await beginRootMaterializationMutation();
    var ended = false;
    try {
      await AccountSessionStorageQueue.run(accountKey, () async {
        identityEpoch = nextEpoch;
        await _storage.write(
          key: SessionStorageKeys.identityEpochKey(accountKey),
          value: nextEpoch,
        );
        if (identical(_storage, _defaultStorage)) {
          _cachedEpochs[accountKey] = nextEpoch;
          _pendingEpochs.remove(accountKey);
        } else {
          invalidateCache(accountKey);
        }
        await _clearDerivedKeys();
      });
      _cookieJars.clear();
      _artifacts = null;
      await mutation.end(commit: true);
      ended = true;
      return nextEpoch;
    } finally {
      if (!ended) await mutation.end(commit: false);
    }
  }

  Future<void> clear() async {
    final mutation = await beginRootMaterializationMutation();
    var ended = false;
    try {
      invalidateCache(accountKey);
      await AccountSessionStorageQueue.clearAccountKeys(
        storage: _storage,
        accountKey: accountKey,
      );
      invalidateCache(accountKey);
      _cookieJars.clear();
      _artifacts = null;
      ServiceGenerationRegistry.clearAccount(accountKey);
      await mutation.end(commit: true);
      ended = true;
    } finally {
      if (!ended) await mutation.end(commit: false);
    }
  }

  Future<void> _clearDerivedKeys() async {
    final all = await _storage.readAll();
    final encoded = SessionStorageKeys.accountSegment(accountKey);
    final prefixes = [
      '${SessionStorageKeys.cookiePrefix}$encoded.',
      '${SessionStorageKeys.artifactPrefix}$encoded',
    ];
    for (final key in all.keys.toList()) {
      if (prefixes.any(key.startsWith)) await _storage.delete(key: key);
    }
  }

  static String _newIdentityEpoch() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }
}
