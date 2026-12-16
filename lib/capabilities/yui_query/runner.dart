import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../services/read_cancellation.dart';
import '../../services/host_auth_state.dart';
import '../../services/logging/logger.dart';
import '../../services/privacy_agreement_service.dart';
import '../east8_time.dart';
import 'permissions.dart';
import 'registry.dart';

/// One runner per trusted WebView. All read tools share the same authorization
/// and lifecycle checks. The registry never dispatches native write actions.
class YuiQueryRunner {
  YuiQueryRunner({
    required this.registry,
    required this.confirm,
    required this.isActive,
    required this.identityRevision,
    this.identityChanges,
    this.requestTimeout = const Duration(seconds: 115),
    this.executionTimeout = const Duration(seconds: 45),
    this.now = east8Now,
    this.accepted = PrivacyAgreementService.isAccepted,
  });

  final YuiQueryRegistry registry;
  final Future<YuiAccess?> Function(YuiQuery, String?, ReadCancellation)
  confirm;
  final bool Function() isActive;

  /// Read on each check so re-login under the same account invalidates a query.
  final int Function() identityRevision;
  final DateTime Function() now;
  final Future<bool> Function() accepted;
  final Listenable? identityChanges;
  final Duration requestTimeout;
  final Duration executionTimeout;
  ReadCancellation? _current;
  String? _requestId;
  bool _disposed = false;

  void cancel(String requestId) {
    if (requestId == _requestId) cancelCurrent();
  }

  void cancelCurrent() => _current?.cancel();

  void dispose() {
    _disposed = true;
    cancelCurrent();
  }

  Future<YuiResult> dispatch(
    Object? request, {
    String? requestId,
    int? deadline,
  }) async {
    if (_disposed || _current != null || !isActive()) {
      return const {'error': 'inactive'};
    }
    if (request is! Map ||
        request.length != 2 ||
        request['name'] is! String ||
        request['input'] is! Map) {
      return const {'error': 'invalid_params'};
    }
    final data = registry[request['name'] as String];
    if (data == null) return const {'error': 'unsupported_query'};
    final input = request['input'] as Map;
    final today = now();
    final args = <String, String>{};
    if (input.length != data.parameters.length) {
      return const {'error': 'invalid_params'};
    }
    for (final entry in data.parameters.entries) {
      final field = entry.value;
      final raw = input[entry.key];
      if (raw is! String ||
          raw.trim().isEmpty ||
          raw.length > field.maxLength ||
          RegExp(r'[\x00-\x1f\x7f]').hasMatch(raw)) {
        return {'error': field.error};
      }
      final normalize = field.normalize;
      final value =
          normalize == null ? raw.trim() : normalize(raw.trim(), today);
      if (value == null) return {'error': field.error};
      args[entry.key] = value;
    }
    final owner = HostAuthState.snapshot.value;
    final key = owner.accountKey;
    if (key == null || key.isEmpty || owner.blocksRequests) {
      return const {'error': 'login_required'};
    }
    final revision = identityRevision();
    final permissions = YuiPermissions(key);
    final changes = permissions.changes(data.permissionKey);
    final privacy = PrivacyAgreementService.authorizationRevision;
    final remaining =
        deadline == null
            ? requestTimeout
            : Duration(
              milliseconds: deadline - DateTime.now().millisecondsSinceEpoch,
            );
    final limit = remaining < requestTimeout ? remaining : requestTimeout;
    if (limit <= Duration.zero) return const {'error': 'timeout'};
    final elapsed = Stopwatch()..start();
    var prompting = false;
    bool sameOwner() {
      final current = HostAuthState.snapshot.value;
      return !current.blocksRequests &&
          current.accountKey == key &&
          current.contentRevision == owner.contentRevision &&
          revision == identityRevision();
    }

    var timedOut = false;
    Duration? executionDeadline;
    bool expired() =>
        elapsed.elapsed >= limit ||
        (executionDeadline != null && elapsed.elapsed >= executionDeadline!);
    final token = ReadCancellation(
      () =>
          !_disposed && !expired() && sameOwner() && (prompting || isActive()),
    );
    _current = token;
    _requestId = requestId;
    void checkOwner() {
      if (!sameOwner()) token.cancel();
    }

    void timeout() {
      timedOut = true;
      token.cancel();
    }

    HostAuthState.snapshot.addListener(checkOwner);
    identityChanges?.addListener(checkOwner);
    changes.addListener(token.cancel);
    privacy.addListener(token.cancel);
    final timer = Timer(limit, timeout);
    Timer? execution;
    YuiResult stopped() => {
      'error': timedOut || expired() ? 'timeout' : 'inactive',
    };

    Future<bool> canContinue() async {
      if (token.isCancelled || !await accepted()) return false;
      return !token.isCancelled;
    }

    Future<YuiResult> run() async {
      if (!await canContinue()) return stopped();
      final access = await permissions.read(data.permissionKey);
      if (!await canContinue()) return stopped();
      var remember = false;
      if (access == YuiAccess.ask) {
        prompting = true;
        YuiAccess? answer;
        try {
          answer = await confirm(
            data,
            args.isEmpty ? null : args.values.join('、'),
            token,
          );
        } finally {
          prompting = false;
        }
        if (!await canContinue()) return stopped();
        if (answer == null || answer == YuiAccess.ask) {
          return const {'cancelled': true};
        }
        if (answer == YuiAccess.deny) {
          return const {'cancelled': true, 'denied': true};
        }
        remember = answer == YuiAccess.allow;
      }
      token.check();
      executionDeadline = elapsed.elapsed + executionTimeout;
      execution = Timer(executionTimeout, timeout);
      final result = await data.execute(
        YuiQueryContext(key, today, token, canContinue),
        Map.unmodifiable(args),
      );
      execution?.cancel();
      token.check();
      executionDeadline = null;
      if (!await canContinue()) return stopped();
      if (remember &&
          !result.containsKey('error') &&
          result['cancelled'] != true) {
        if (!await permissions.grant(
          data.permissionKey,
          () => !token.isCancelled,
        )) {
          return stopped();
        }
      }
      return token.isCancelled ? stopped() : result;
    }

    try {
      return await Future.any([
        run(),
        token.whenCancelled.then((_) => stopped()),
      ]);
    } catch (error, stack) {
      if (token.isCancelled) return stopped();
      AppLogger.error(
        error,
        stackTrace: stack,
        context: '问 Yui 读取${data.label}失败',
      );
      return const {'error': 'unavailable'};
    } finally {
      timer.cancel();
      execution?.cancel();
      HostAuthState.snapshot.removeListener(checkOwner);
      identityChanges?.removeListener(checkOwner);
      changes.removeListener(token.cancel);
      privacy.removeListener(token.cancel);
      token.cancel();
      _current = null;
      _requestId = null;
    }
  }
}
