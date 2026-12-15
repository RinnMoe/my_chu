import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_remote_services_service.dart';
import 'build_info.dart';
import 'failure_classifier.dart';
import 'failure_details.dart';
import 'logging/logger.dart';
import 'public_http_client.dart';
import 'reliability_event.dart';
import 'supabase/anonymous_identity.dart';
import 'supabase/supabase_privacy_gate.dart';
import 'supabase/supabase_project_config.dart';

class UsageAnalyticsService {
  UsageAnalyticsService._();

  static const queueKey = 'mychu.analytics.events.v1';
  static const _purgeKey = 'mychu.analytics.clear_pending.v1';
  static const _legacyPrefix = 'mychu.analytics.aptabase.event.';
  static const _legacyPurgeKey = 'mychu.analytics.aptabase.revocation_pending';
  static const _maxAge = Duration(hours: 72);
  static const _batchSize = 25;
  static const _queueLimit = 200;
  static final _http = PublicHttpClient();
  static final _recentFaults = <String, DateTime>{};
  static final _retryJitter = Random();
  static Future<void>? _storage;
  static Future<void>? _initializing;
  static int? _initializingGeneration;
  static Timer? _timer;
  static bool _running = false;
  static bool _flushRequested = false;
  static bool _identityReady = false;
  static bool _enabled = false;
  static bool _startupRecorded = false;
  static bool _retryDisabledForTest = false;
  static int _generation = 0;
  static int _pending = 0;
  static int _failures = 0;
  static ({String version, String build, bool debug})? _metadata;

  @visibleForTesting
  static void Function(ReliabilityEvent)? debugObserver;

  static Future<bool> _allowed() async =>
      await SupabasePrivacyGate.isAccepted() &&
      await AppRemoteServicesService.isEnabled();

  static Future<void> initializeIfEnabled() => _initialize(BuildInfo.current);

  static Future<void> _initialize(BuildInfo build) {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return Future.value();
    }
    if (_initializingGeneration == _generation && _initializing != null) {
      return _initializing!;
    }
    final generation = _generation;
    _initializingGeneration = generation;
    final initialization = _initializeWith(build);
    _initializing = initialization;
    return initialization.whenComplete(() {
      if (identical(_initializing, initialization)) _initializing = null;
    });
  }

  static Future<void> _initializeWith(BuildInfo build) async {
    final generation = _generation;
    try {
      if (!await _allowed()) {
        if (generation == _generation) await disableAndClear();
        return;
      }
      if (generation != _generation ||
          SupabaseEndpointConfig.fromEnvironment() == null) {
        return;
      }
      if (build.allowAnalytics && !_enabled) {
        final metadata = await _packageInfo();
        await _withPreferences((prefs) async {
          if (prefs.getBool(_purgeKey) == true) {
            await _clear(prefs);
          } else {
            await _clearLegacy(prefs);
          }
          if (generation != _generation ||
              !await _allowed() ||
              generation != _generation) {
            return;
          }
          _metadata = (
            version: metadata.version,
            build: metadata.buildNumber,
            debug: build.mode == BuildMode.debug,
          );
          _enabled = true;
          if (!_startupRecorded) {
            await _append(prefs, _event('app_started', const {}));
            _startupRecorded = true;
          }
        });
      }
      _schedule(Duration.zero);
    } catch (error, stack) {
      AppLogger.error(error, stackTrace: stack, context: '初始化使用统计');
    }
  }

  static Future<void> disableAndClear() async {
    _generation++;
    _enabled = false;
    _identityReady = false;
    _flushRequested = false;
    _timer?.cancel();
    _timer = null;
    _failures = 0;
    _recentFaults.clear();
    await _withPreferences((prefs) async {
      await _requireWrite(prefs.setBool(_purgeKey, true));
      await _clear(prefs);
    });
  }

  static Future<void> _clear(SharedPreferences prefs) async {
    await _requireWrite(prefs.remove(queueKey));
    await _clearLegacy(prefs);
    await _requireWrite(prefs.remove(_purgeKey));
  }

  static Future<void> _clearLegacy(SharedPreferences prefs) async {
    for (final key in prefs.getKeys()) {
      if (key.startsWith(_legacyPrefix) || key == _legacyPurgeKey) {
        await _requireWrite(prefs.remove(key));
      }
    }
  }

  static Future<void> _withPreferences(
    Future<void> Function(SharedPreferences) work,
  ) {
    final task = (_storage ?? Future<void>.value()).then(
      (_) async => work(await SharedPreferences.getInstance()),
    );
    _storage = task.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return task;
  }

  static Future<void> _requireWrite(Future<bool> result) async {
    if (!await result) throw StateError('无法保存使用统计队列');
  }

  static List<String> _load(SharedPreferences prefs) {
    final cutoff = DateTime.now().toUtc().subtract(_maxAge);
    return (prefs.getStringList(queueKey) ?? []).where((item) {
      try {
        final event = jsonDecode(item) as Map<String, dynamic>;
        final time = DateTime.parse(event['occurred_at'] as String);
        return time.isAfter(cutoff);
      } catch (_) {
        return false;
      }
    }).toList();
  }

  static String _event(String name, Map<String, String> properties) {
    final metadata = _metadata!;
    return jsonEncode({
      'id': SupabaseAnonymousIdentity.requestId(),
      'occurred_at': DateTime.now().toUtc().toIso8601String(),
      'name': name,
      'version': metadata.version,
      'build': metadata.build,
      'debug': metadata.debug,
      'properties': properties,
    });
  }

  static Future<void> _append(SharedPreferences prefs, String event) async {
    final events = _load(prefs)..add(event);
    await _requireWrite(
      prefs.setStringList(
        queueKey,
        events.skip(max(0, events.length - _queueLimit)).toList(),
      ),
    );
  }

  static void _enqueue(String name, Map<String, String> properties) {
    if (_pending >= 200) return;
    final generation = _generation;
    _pending++;
    unawaited(() async {
      try {
        if (!_enabled) await initializeIfEnabled();
        if (!_enabled || generation != _generation) return;
        await _withPreferences((prefs) async {
          if (!_enabled || generation != _generation) return;
          await _append(prefs, _event(name, properties));
        });
        if (_enabled && generation == _generation) {
          _schedule(const Duration(seconds: 5));
        }
      } catch (error, stack) {
        AppLogger.error(error, stackTrace: stack, context: '记录使用统计');
      } finally {
        _pending--;
      }
    }());
  }

  static void recordFeatureOpened(String feature) {
    if ((!feature.startsWith('feature.') && feature != 'map') ||
        !BuildInfo.current.allowAnalytics) {
      return;
    }
    _enqueue('feature_opened', {'feature': feature});
  }

  static void _schedule(Duration delay) {
    if (_retryDisabledForTest || _timer != null) return;
    if (_running) {
      _flushRequested = true;
      return;
    }
    _timer = Timer(delay, () {
      _timer = null;
      unawaited(_flush());
    });
  }

  static Future<void> _flush() async {
    if (_running) return;
    _running = true;
    _flushRequested = false;
    final generation = _generation;
    try {
      if (!await _allowed() || generation != _generation) return;
      final config = SupabaseEndpointConfig.fromEnvironment();
      if (config == null) return;
      final batch = <String>[];
      if (_enabled) {
        await _withPreferences((prefs) async {
          if (generation != _generation) return;
          final available = _load(prefs);
          batch.addAll(available.take(_batchSize));
          if (available.length !=
              (prefs.getStringList(queueKey)?.length ?? 0)) {
            await _requireWrite(prefs.setStringList(queueKey, available));
          }
        });
      }
      if (!await _allowed() || generation != _generation) return;
      if (batch.isEmpty && _identityReady) {
        _failures = 0;
        return;
      }
      final token = await _token(null);
      if (token == null) throw StateError('使用统计身份不可用');
      if (generation != _generation) return;
      _identityReady = true;
      if (batch.isEmpty) {
        _failures = 0;
        return;
      }
      if (!await _allowed() || generation != _generation) return;
      final body = batch.map(jsonDecode).toList();
      final uri = config.baseUrl.replace(path: '/analytics/v1/events');
      var status = await _send(uri, token, body);
      if (status == 401 && generation == _generation) {
        final fresh = await _token(token);
        if (fresh == null || !await _allowed() || generation != _generation) {
          return;
        }
        status = await _send(uri, fresh, body);
      }
      if (status != 204) throw StateError('使用统计接收状态 $status');
      _failures = 0;
      await _withPreferences((prefs) async {
        if (generation != _generation) return;
        final sent = batch.toSet();
        final remaining = _load(prefs)..removeWhere(sent.contains);
        if (remaining.isNotEmpty) _flushRequested = true;
        await _requireWrite(prefs.setStringList(queueKey, remaining));
      });
    } catch (error, stack) {
      if (generation == _generation) {
        _failures = min(_failures + 1, 7);
        AppLogger.error(error, stackTrace: stack, context: '发送使用统计');
      }
    } finally {
      _running = false;
      if (generation == _generation && _failures > 0) {
        final seconds = min(300, 5 * (1 << _failures));
        _schedule(Duration(seconds: seconds + _retryJitter.nextInt(5)));
      } else if (_flushRequested) {
        _schedule(const Duration(seconds: 5));
      }
    }
  }

  static Future<String?> _getToken(String? rejected) =>
      SupabaseAnonymousIdentity.shared.accessToken(
        create: true,
        rejectedToken: rejected,
      );

  static Future<int> _post(Uri uri, String token, Object body) async =>
      (await _http.postJsonBounded(
        uri,
        body: body,
        maxResponseBytes: 4096,
        headers: {'Authorization': 'Bearer $token'},
      )).statusCode;

  static Future<PackageInfo> Function() _packageInfo = PackageInfo.fromPlatform;
  static Future<String?> Function(String?) _token = _getToken;
  static Future<int> Function(Uri, String, Object) _send = _post;

  @visibleForTesting
  static void resetForTest({
    bool suppressTimer = false,
    Future<PackageInfo> Function()? packageInfo,
    Future<String?> Function(String?)? token,
    Future<int> Function(Uri, String, Object)? send,
  }) {
    // Create the next queue inside the next widget test's FakeAsync zone.
    _storage = null;
    _generation++;
    _timer?.cancel();
    _timer = null;
    _enabled = false;
    _metadata = null;
    _identityReady = false;
    _flushRequested = false;
    _startupRecorded = false;
    _retryDisabledForTest = suppressTimer;
    _failures = 0;
    _recentFaults.clear();
    debugObserver = null;
    _packageInfo = packageInfo ?? PackageInfo.fromPlatform;
    _token = token ?? _getToken;
    _send = send ?? _post;
  }

  @visibleForTesting
  static Future<void> initializeForTest(BuildInfo build) => _initialize(build);

  @visibleForTesting
  static Future<void> flushForTest() => _flush();

  @visibleForTesting
  static Future<void> drainStorageForTest() => _storage ?? Future<void>.value();

  static AnalyticsOperation beginOperation(UserOperationId operation) =>
      AnalyticsOperation(operation);

  static void recordOperation(
    UserOperationId operation, {
    required String result,
    FailureReason? reason,
    FailureStage stage = FailureStage.operation,
    Duration? duration,
    bool complete = false,
  }) => recordReliability(
    ReliabilityEvent.operation(
      operation,
      result: result,
      reason: reason,
      stage: stage,
      duration: duration,
      complete: complete,
    ),
  );

  static void recordReliability(ReliabilityEvent? event) {
    if (event == null) return;
    debugObserver?.call(event);
    if (!_enabled) return;
    if (event.shouldThrottle) {
      final now = DateTime.now();
      _recentFaults.removeWhere(
        (_, time) => now.difference(time) >= const Duration(minutes: 1),
      );
      if (_recentFaults.containsKey(event.signature) ||
          _recentFaults.length >= 128) {
        return;
      }
      _recentFaults[event.signature] = now;
    }
    _enqueue(event.name, event.properties);
  }
}

/// Records one terminal analytics outcome per business operation.
class AnalyticsOperation {
  AnalyticsOperation(this.operation);
  final UserOperationId operation;
  final Stopwatch _watch = Stopwatch()..start();
  bool _finished = false;
  bool get isFinished => _finished;
  void succeed() => _finish('success');
  void cancel() => _finish('cancelled', reason: FailureReason.cancelled);
  void fail(
    Object error, {
    int? statusCode,
    bool? renderProcessCrashed,
    FailureStage stage = FailureStage.operation,
  }) {
    final reason = classifyFailure(
      error,
      statusCode: statusCode,
      renderProcessCrashed: renderProcessCrashed,
    );
    _finish(
      reason == FailureReason.cancelled || reason == FailureReason.sessionStale
          ? 'cancelled'
          : 'failed',
      reason: reason,
      stage: stage,
    );
  }

  void _finish(
    String result, {
    FailureReason? reason,
    FailureStage stage = FailureStage.operation,
  }) {
    if (_finished) return;
    _finished = true;
    _watch.stop();
    UsageAnalyticsService.recordOperation(
      operation,
      result: result,
      reason: reason,
      stage: stage,
      duration: _watch.elapsed,
      complete: true,
    );
  }
}
