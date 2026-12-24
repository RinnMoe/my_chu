import 'package:flutter/foundation.dart';

import '../../apps/second_classroom/second_classroom_adapter.dart';
import '../../apps/second_classroom/second_classroom_models.dart';
import '../../capabilities/second_classroom_account_capability.dart';
import '../logging/logger.dart';
import '../privacy_agreement_service.dart';

/// 面向首页 Focus 与焦点页提醒频道的第二课堂活动候选投影。
@immutable
class SecondClassroomFocusCandidate {
  const SecondClassroomFocusCandidate({
    required this.id,
    required this.title,
    required this.startTime,
    this.endTime,
    this.address = '',
    this.isOngoing = false,
  });

  final String id;
  final String title;
  final DateTime startTime;
  final DateTime? endTime;
  final String address;
  final bool isOngoing;
}

@immutable
class SecondClassroomFocusSnapshot {
  const SecondClassroomFocusSnapshot({
    required this.items,
    required this.checkedAt,
    this.accountHint,
  });

  final List<SecondClassroomFocusCandidate> items;
  final DateTime checkedAt;
  final String? accountHint;
}

/// 首页 Focus 与焦点铃铛共用的第二课堂已报名活动来源。
///
/// - 独立于 `CampusSession`：只读 [SecondClassroomAccountCapability] 自身的
///   登录态，并按受控页数上限分页聚合 `activity/my-list`；
/// - 遵守隐私协议门禁：未同意或撤回协议时清空内存快照并返回 null；
/// - 15 分钟节流 + single-flight 去重 + generation 防晚到结果覆盖；
/// - 失败或未登录不阻塞首页其他来源。
class SecondClassroomFocusSource {
  SecondClassroomFocusSource({
    SecondClassroomAccountCapability? capability,
    DateTime Function()? clock,
    Future<bool> Function()? isPrivacyAccepted,
    Duration checkInterval = defaultCheckInterval,
    Duration horizon = defaultHorizon,
  }) : _capability = capability ?? SecondClassroomAccountCapability.current,
       _clock = clock ?? DateTime.now,
       _isPrivacyAccepted =
           isPrivacyAccepted ?? PrivacyAgreementService.isAccepted,
       _checkInterval = checkInterval,
       _horizon = horizon {
    _capability.changes.addListener(_onSourceChanged);
    PrivacyAgreementService.revision.addListener(_onSourceChanged);
  }

  static const String featureId = 'feature.second.classroom';
  static const defaultCheckInterval = Duration(minutes: 15);
  static const defaultHorizon = Duration(days: 7);

  static final SecondClassroomFocusSource instance =
      SecondClassroomFocusSource();

  final SecondClassroomAccountCapability _capability;
  final DateTime Function() _clock;
  final Future<bool> Function() _isPrivacyAccepted;
  final Duration _checkInterval;
  final Duration _horizon;

  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  DateTime? _lastCheckAt;
  SecondClassroomFocusSnapshot? _snapshot;
  Future<SecondClassroomFocusSnapshot?>? _pending;
  int _generation = 0;

  void _onSourceChanged() {
    invalidate();
  }

  void invalidate() {
    _generation++;
    _lastCheckAt = null;
    _snapshot = null;
    _pending = null;
    revision.value++;
  }

  @visibleForTesting
  void resetThrottle() {
    _dropState();
  }

  void _dropState() {
    _generation++;
    _lastCheckAt = null;
    _snapshot = null;
    _pending = null;
  }

  void dispose() {
    _capability.changes.removeListener(_onSourceChanged);
    PrivacyAgreementService.revision.removeListener(_onSourceChanged);
  }

  Future<SecondClassroomFocusSnapshot?> load({bool force = false}) async {
    if (!await _isPrivacyAccepted()) {
      _dropState();
      return null;
    }
    final status = await _capability.readStatus();
    if (!status.isAuthenticated) {
      _dropState();
      return null;
    }

    final pending = _pending;
    if (pending != null) return pending;

    final now = _clock().toUtc();
    final lastCheckAt = _lastCheckAt;
    if (!force &&
        lastCheckAt != null &&
        now.difference(lastCheckAt) < _checkInterval) {
      return _snapshot;
    }

    final generation = _generation;
    final future = _fetch(now, generation, status.savedUsername);
    _pending = future;
    try {
      return await future;
    } finally {
      if (identical(_pending, future)) _pending = null;
    }
  }

  Future<SecondClassroomFocusSnapshot?> _fetch(
    DateTime nowUtc,
    int generation,
    String? savedUsername,
  ) async {
    try {
      final page = await _capability.fetchAllActivities(myOnly: true);
      if (generation != _generation) return null;
      if (!await _isPrivacyAccepted()) {
        if (generation == _generation) _dropState();
        return null;
      }
      final horizonEnd = nowUtc.add(_horizon);
      final candidates = <SecondClassroomFocusCandidate>[];
      for (final row in page.rows) {
        final summary = SecondClassroomActivitySummary.fromRow(row);
        if (summary.id.isEmpty) continue;
        if (summary.lifecycle == SecondClassroomLifecycle.ended) continue;
        final start = summary.startTime?.toUtc();
        if (start == null) continue;
        final end = summary.endTime?.toUtc();
        if (end != null && !end.isAfter(nowUtc)) continue;

        final isOngoing =
            summary.lifecycle == SecondClassroomLifecycle.ongoing ||
            (end != null && !start.isAfter(nowUtc) && end.isAfter(nowUtc));
        if (!isOngoing &&
            (start.isBefore(nowUtc) || start.isAfter(horizonEnd))) {
          continue;
        }
        candidates.add(
          SecondClassroomFocusCandidate(
            id: summary.id,
            title: summary.name,
            startTime: start,
            endTime: end,
            address: summary.address,
            isOngoing: isOngoing,
          ),
        );
      }
      candidates.sort((a, b) {
        if (a.isOngoing != b.isOngoing) return a.isOngoing ? -1 : 1;
        return a.startTime.compareTo(b.startTime);
      });
      final snapshot = SecondClassroomFocusSnapshot(
        items: List.unmodifiable(candidates),
        checkedAt: nowUtc,
        accountHint:
            savedUsername == null
                ? null
                : SecondClassroomAccountCapability.maskUsername(savedUsername),
      );
      _snapshot = snapshot;
      _lastCheckAt = nowUtc;
      return snapshot;
    } on SecondClassroomException catch (error) {
      if (error.type == SecondClassroomErrorType.notAuthenticated ||
          error.type == SecondClassroomErrorType.authExpired ||
          error.type == SecondClassroomErrorType.invalidCredentials ||
          error.type == SecondClassroomErrorType.privacyBlocked) {
        if (generation == _generation) _dropState();
        return null;
      }
      AppLogger.warn('第二课堂焦点读取失败 (${error.type.name})');
      if (generation == _generation) _lastCheckAt = nowUtc;
      return generation == _generation ? _snapshot : null;
    } on Object catch (error) {
      AppLogger.warn('第二课堂焦点读取异常 (${error.runtimeType})');
      if (generation == _generation) _lastCheckAt = nowUtc;
      return generation == _generation ? _snapshot : null;
    }
  }
}
