import 'package:flutter/foundation.dart';

import '../privacy_agreement_service.dart';
import 'chaoxing_models.dart';
import 'chaoxing_session.dart';

@immutable
class ChaoxingFocusSnapshot {
  const ChaoxingFocusSnapshot({required this.items, this.checkedAt});

  final List<ChaoxingFocusCandidate> items;
  final DateTime? checkedAt;
}

@immutable
class ChaoxingFocusCandidate {
  const ChaoxingFocusCandidate({
    required this.id,
    required this.title,
    required this.courseName,
    required this.section,
    required this.dueAt,
    required this.isExactTime,
  });

  final String id;
  final String title;
  final String courseName;
  final ChaoxingSection section;
  final DateTime dueAt;
  final bool isExactTime;
}

/// 首页焦点的学习通来源：15 分钟节流刷新，失败或未登录不向首页抛错。
class ChaoxingFocusSource {
  ChaoxingFocusSource({
    ChaoxingSession? session,
    DateTime Function()? clock,
    Future<bool> Function()? isPrivacyAccepted,
    Duration checkInterval = defaultCheckInterval,
    Duration horizon = defaultHorizon,
  }) : _session = session ?? ChaoxingSession.instance,
       _clock = clock ?? DateTime.now,
       _isPrivacyAccepted =
           isPrivacyAccepted ?? PrivacyAgreementService.isAccepted,
       _checkInterval = checkInterval,
       _horizon = horizon;

  static const defaultCheckInterval = Duration(minutes: 15);
  static const defaultHorizon = Duration(days: 7);

  static final ChaoxingFocusSource instance = ChaoxingFocusSource();

  final ChaoxingSession _session;
  final DateTime Function() _clock;
  final Future<bool> Function() _isPrivacyAccepted;
  final Duration _checkInterval;
  final Duration _horizon;

  DateTime? _lastCheckAt;
  int? _lastEpoch;
  Future<ChaoxingFocusSnapshot?>? _pending;

  @visibleForTesting
  void resetThrottle() {
    _lastCheckAt = null;
  }

  Future<ChaoxingFocusSnapshot?> load() async {
    if (!await _isPrivacyAccepted()) return null;
    await _session.initialize();
    final state = _session.state.value;
    if (!state.hasIdentity) {
      _lastCheckAt = null;
      return null;
    }

    final now = _clock().toUtc();
    final epoch = _session.identityEpoch;
    final pending = _pending;
    if (pending != null && _lastEpoch == epoch) return pending;
    final shouldForceRefresh =
        state.isAuthenticated &&
        (_lastEpoch != epoch ||
            _lastCheckAt == null ||
            now.difference(_lastCheckAt!) >= _checkInterval);
    if (shouldForceRefresh) {
      _lastEpoch = epoch;
      _lastCheckAt = now;
      final refresh = _loadSnapshot(epoch, now, refresh: true);
      _pending = refresh;
      try {
        return await refresh;
      } finally {
        if (identical(_pending, refresh)) _pending = null;
      }
    }
    return _loadSnapshot(epoch, now, refresh: false);
  }

  Future<ChaoxingFocusSnapshot?> _loadSnapshot(
    int epoch,
    DateTime now, {
    required bool refresh,
  }) async {
    try {
      final results = await Future.wait([
        for (final section in [
          ChaoxingSection.assignments,
          ChaoxingSection.exams,
        ])
          _session.loadSection(section, force: refresh, cacheOnly: !refresh),
      ]);
      if (epoch != _session.identityEpoch) return null;
      final candidates = <ChaoxingFocusCandidate>[
        ..._collect(ChaoxingSection.assignments, results[0].data, now),
        ..._collect(ChaoxingSection.exams, results[1].data, now),
      ]..sort((a, b) => a.dueAt.compareTo(b.dueAt));

      DateTime? checkedAt;
      for (final result in results) {
        final fetchedAt = result.data?.fetchedAt;
        if (fetchedAt != null &&
            (checkedAt == null || fetchedAt.isAfter(checkedAt))) {
          checkedAt = fetchedAt;
        }
      }
      if (candidates.isEmpty) return null;
      return ChaoxingFocusSnapshot(items: candidates, checkedAt: checkedAt);
    } on Object {
      // 焦点加载失败不向上层传播。
      return null;
    }
  }

  List<ChaoxingFocusCandidate> _collect(
    ChaoxingSection section,
    ChaoxingPageData? page,
    DateTime now,
  ) {
    if (page == null) return const [];
    final cutoff = now.add(_horizon);
    final items = <ChaoxingFocusCandidate>[];
    for (final item in page.items) {
      if (!item.needsAction) continue;
      final at = item.at?.toUtc();
      if (at == null) continue;
      if (at.isBefore(now) || at.isAfter(cutoff)) continue;
      items.add(
        ChaoxingFocusCandidate(
          id: '${section.name}:${item.id}',
          title: item.title,
          courseName: item.courseName,
          section: section,
          dueAt: at,
          isExactTime: item.timeQuality == ChaoxingTimeQuality.exact,
        ),
      );
    }
    return items;
  }
}
