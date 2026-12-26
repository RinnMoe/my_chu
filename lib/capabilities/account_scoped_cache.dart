import 'dart:async';

import 'package:flutter/foundation.dart';

import '../services/logging/logger.dart';

/// A cached value together with whether it was served from cache for this call
/// (including immediate stale data whose refresh runs in the background).
@immutable
class CacheLoadResult<T> {
  const CacheLoadResult({required this.value, required this.fromCache});

  final T value;
  final bool fromCache;
}

/// Account-scoped layered data cache shared by feature coordinators.
///
/// Layer 1 (single-flight): concurrent callers for the same account and
/// resource join the same in-flight future instead of issuing duplicate
/// network requests.
/// Layer 2 (short TTL): a successful value is kept in memory for [ttl] so
/// repeated UI construction within the TTL does not hit the network again.
/// When [allowStale] is true and only an expired value exists, [load] returns
/// it immediately and starts a background refresh; [revision] bumps when a
/// load completes so listeners can render the fresh value.
class AccountScopedCache<T> {
  AccountScopedCache({
    required this.ttl,
    this.allowStale = true,
    this.failureCooldown = const Duration(seconds: 15),
  }) {
    AccountCacheRegistry.register(this);
  }

  final Duration ttl;
  final bool allowStale;
  final Duration failureCooldown;
  final _failures = <String, (DateTime, Object, StackTrace)>{};

  final Map<String, _AccountCacheEntry<T>> _entries = {};
  final Map<String, Future<T>> _inFlight = {};
  final Map<String, int> _generations = {};

  /// Bumped whenever a network load completes successfully.
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  /// Returns a fresh cached value, joins an active load, or starts one.
  ///
  /// When [force] is true the cache is bypassed for freshness and the loader
  /// runs again (still single-flighted while active).
  Future<T> load(
    String accountKey,
    Future<T> Function() loader, {
    bool force = false,
    bool background = false,
  }) async {
    return (await loadWithSource(
      accountKey,
      loader,
      force: force,
      background: background,
    )).value;
  }

  /// Like [load], but reports whether the returned value came from the cache
  /// instead of being produced by a foreground loader call.
  Future<CacheLoadResult<T>> loadWithSource(
    String accountKey,
    Future<T> Function() loader, {
    bool force = false,
    bool background = false,
  }) async {
    final entry = _entries[accountKey];
    if (!force && entry != null && entry.expiresAt.isAfter(DateTime.now())) {
      return CacheLoadResult(value: entry.value, fromCache: true);
    }
    final pending = _inFlight[accountKey];
    if (pending != null) {
      return CacheLoadResult(value: await pending, fromCache: false);
    }
    final failure = _failures[accountKey];
    if (!force && failure != null && failure.$1.isAfter(DateTime.now())) {
      if (allowStale && entry != null) {
        return CacheLoadResult(value: entry.value, fromCache: true);
      }
      Error.throwWithStackTrace(failure.$2, failure.$3);
    }
    if (!force && allowStale && entry != null) {
      _refreshInBackground(accountKey, loader);
      return CacheLoadResult(value: entry.value, fromCache: true);
    }
    return CacheLoadResult(
      value: await _track(accountKey, loader, recordFailure: !background),
      fromCache: false,
    );
  }

  /// Returns the last known value without starting a load.
  T? peek(String accountKey) => _entries[accountKey]?.value;

  /// Whether a value exists and is still within [ttl].
  bool isFresh(String accountKey) {
    final entry = _entries[accountKey];
    return entry != null && entry.expiresAt.isAfter(DateTime.now());
  }

  /// When the last known value was stored, if any.
  DateTime? fetchedAt(String accountKey) => _entries[accountKey]?.fetchedAt;

  void invalidate(String accountKey) {
    _advanceGeneration(accountKey);
    _entries.remove(accountKey);
    _failures.remove(accountKey);
    _inFlight.remove(accountKey);
  }

  void invalidateAll() {
    for (final key in {
      ..._entries.keys,
      ..._inFlight.keys,
      ..._failures.keys,
    }) {
      _advanceGeneration(key);
    }
    _entries.clear();
    _failures.clear();
    _inFlight.clear();
  }

  /// Drops only the failure gate while keeping cached values. A refreshed root
  /// identity must not leave the UI pinned to a failure from the previous
  /// session generation.
  void clearFailures() => _failures.clear();

  /// Stores [value] with [fetchedAt] so [load] treats it as already-stale (or
  /// fresh within [ttl]) without running the loader.
  void seed(String accountKey, T value, {DateTime? fetchedAt}) {
    final time = fetchedAt ?? DateTime.now();
    _entries[accountKey] = _AccountCacheEntry(value, time, time.add(ttl));
  }

  /// Removes every entry whose key satisfies [test].
  void invalidateWhere(bool Function(String accountKey) test) {
    final keys =
        {
          ..._entries.keys,
          ..._inFlight.keys,
          ..._failures.keys,
        }.where(test).toList();
    for (final key in keys) {
      invalidate(key);
    }
  }

  Future<T> _track(
    String accountKey,
    Future<T> Function() loader, {
    required bool recordFailure,
  }) async {
    final existing = _inFlight[accountKey];
    if (existing != null) return existing;
    final generation = _generationOf(accountKey);
    final future = _run(
      accountKey,
      generation,
      loader,
      recordFailure: recordFailure,
    );
    _inFlight[accountKey] = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlight[accountKey], future)) {
        _inFlight.remove(accountKey);
      }
    }
  }

  void _refreshInBackground(String accountKey, Future<T> Function() loader) {
    if (_inFlight.containsKey(accountKey)) return;
    final generation = _generationOf(accountKey);
    final future = _run(
      accountKey,
      generation,
      loader,
      recordFailure: false,
    );
    _inFlight[accountKey] = future;
    unawaited(
      future
          .then<void>(
            (_) {},
            onError: (Object diagnosticError, StackTrace diagnosticStack) {
              AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
            },
          )
          .whenComplete(() {
            if (identical(_inFlight[accountKey], future)) {
              _inFlight.remove(accountKey);
            }
          }),
    );
  }

  Future<T> _run(
    String accountKey,
    int generation,
    Future<T> Function() loader, {
    required bool recordFailure,
  }) async {
    late final T value;
    try {
      value = await loader();
    } catch (error, stack) {
      AppLogger.error(error, stackTrace: stack);
      if (recordFailure &&
          failureCooldown > Duration.zero &&
          _generationOf(accountKey) == generation) {
        _failures[accountKey] = (
          DateTime.now().add(failureCooldown),
          error,
          stack,
        );
      }
      rethrow;
    }
    if (_generationOf(accountKey) != generation) return value;
    _failures.remove(accountKey);
    _entries[accountKey] = _AccountCacheEntry(
      value,
      DateTime.now(),
      DateTime.now().add(ttl),
    );
    revision.value++;
    return value;
  }

  int _generationOf(String accountKey) => _generations[accountKey] ?? 0;

  void _advanceGeneration(String accountKey) {
    _generations[accountKey] = _generationOf(accountKey) + 1;
  }
}

/// Central registry so sign-out and account replacement can drop every
/// account-scoped in-memory summary without each feature knowing about it.
class AccountCacheRegistry {
  static final List<AccountScopedCache<Object?>> _caches = [];
  static final List<AccountScopedBackoff> _backoffs = [];

  static void register<T>(AccountScopedCache<T> cache) {
    _caches.add(cache);
  }

  static void registerBackoff(AccountScopedBackoff backoff) {
    _backoffs.add(backoff);
  }

  static void invalidateAll() {
    for (final cache in _caches) {
      cache.invalidateAll();
    }
    for (final backoff in _backoffs) {
      backoff.clearAll();
    }
  }

  /// Clears every account-scoped failure gate without dropping cached values.
  static void clearFailures() {
    for (final cache in _caches) {
      cache.clearFailures();
    }
  }
}

/// Short-lived per-account failure gate so optional summaries do not retry a
/// failing service on every home rebuild or credential-sync notification.
class AccountScopedBackoff {
  AccountScopedBackoff({required this.duration}) {
    AccountCacheRegistry.registerBackoff(this);
  }

  @visibleForTesting
  static DateTime Function() debugClock = DateTime.now;

  final Duration duration;
  final Map<String, DateTime> _blockedUntil = {};

  bool isBlocked(String accountKey) {
    final until = _blockedUntil[accountKey];
    if (until == null) return false;
    if (until.isAfter(debugClock())) return true;
    _blockedUntil.remove(accountKey);
    return false;
  }

  void recordFailure(String accountKey) {
    _blockedUntil[accountKey] = debugClock().add(duration);
  }

  void clear(String accountKey) {
    _blockedUntil.remove(accountKey);
  }

  /// Removes every entry whose key satisfies [test].
  void clearWhere(bool Function(String accountKey) test) {
    _blockedUntil.removeWhere((key, _) => test(key));
  }

  void clearAll() {
    _blockedUntil.clear();
  }
}

class _AccountCacheEntry<T> {
  final T value;
  final DateTime fetchedAt;
  final DateTime expiresAt;

  const _AccountCacheEntry(this.value, this.fetchedAt, this.expiresAt);
}
