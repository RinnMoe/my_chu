import 'package:flutter/foundation.dart';

import '../../models/account.dart';
import '../auth_service.dart';
import '../host_auth_state.dart';
import '../logging/logger.dart';
import '../privacy_agreement_service.dart';
import 'zhihuishu_models.dart';
import 'zhihuishu_session.dart';

@immutable
class ZhihuishuFocusSnapshot {
  const ZhihuishuFocusSnapshot({
    required this.items,
    this.checkedAt,
    this.accountKey,
  });

  final List<ZhihuishuFocusCandidate> items;
  final DateTime? checkedAt;
  final String? accountKey;
}

@immutable
class ZhihuishuFocusCandidate {
  const ZhihuishuFocusCandidate({
    required this.id,
    required this.title,
    required this.courseName,
    required this.isExam,
    required this.dueAt,
  });

  final String id;
  final String title;
  final String courseName;
  final bool isExam;
  final DateTime dueAt;
}

/// 首页焦点的智慧树来源：15 分钟节流刷新，未登录或失败不阻塞其他首页来源。
class ZhihuishuFocusSource {
  ZhihuishuFocusSource({
    ZhihuishuSession? session,
    DateTime Function()? clock,
    Future<bool> Function()? isPrivacyAccepted,
    Future<Account?> Function()? accountReader,
    bool Function()? canIssueCampusRequests,
    Duration checkInterval = defaultCheckInterval,
    Duration horizon = defaultHorizon,
  }) : _session = session ?? ZhihuishuSession.instance,
       _clock = clock ?? DateTime.now,
       _isPrivacyAccepted =
           isPrivacyAccepted ?? PrivacyAgreementService.isAccepted,
       _accountReader = accountReader ?? AuthService.getCurrentAccount,
       _canIssueCampusRequests =
           canIssueCampusRequests ?? _defaultCanIssueCampusRequests,
       _checkInterval = checkInterval,
       _horizon = horizon;

  static const defaultCheckInterval = Duration(minutes: 15);
  static const defaultHorizon = Duration(days: 7);

  static final ZhihuishuFocusSource instance = ZhihuishuFocusSource();

  static bool _defaultCanIssueCampusRequests() {
    if (!HostAuthState.initialized) return true;
    return !HostAuthState.snapshot.value.blocksRequests;
  }

  final ZhihuishuSession _session;
  final DateTime Function() _clock;
  final Future<bool> Function() _isPrivacyAccepted;
  final Future<Account?> Function() _accountReader;
  final bool Function() _canIssueCampusRequests;
  final Duration _checkInterval;
  final Duration _horizon;

  DateTime? _lastCheckAt;
  String? _lastCheckedAccountKey;
  Future<ZhihuishuFocusSnapshot?>? _inFlight;
  String? _inFlightAccountKey;
  bool _inFlightForced = false;

  @visibleForTesting
  void resetThrottle() {
    _lastCheckAt = null;
    _lastCheckedAccountKey = null;
  }

  Future<ZhihuishuFocusSnapshot?> load({bool force = false}) async {
    if (!await _isPrivacyAccepted()) {
      resetThrottle();
      return null;
    }
    if (!_canIssueCampusRequests()) {
      resetThrottle();
      return null;
    }
    final account = await _accountReader();
    if (account == null) {
      resetThrottle();
      return null;
    }

    final accountKey = account.accountKey;
    final pending = _inFlight;
    if (pending != null &&
        _inFlightAccountKey == accountKey &&
        (_inFlightForced || !force)) {
      return pending;
    }
    final future = _loadForAccount(accountKey, force: force);
    _inFlight = future;
    _inFlightAccountKey = accountKey;
    _inFlightForced = force;
    try {
      return await future;
    } finally {
      if (identical(_inFlight, future)) {
        _inFlight = null;
        _inFlightAccountKey = null;
        _inFlightForced = false;
      }
    }
  }

  Future<ZhihuishuFocusSnapshot?> _loadForAccount(
    String accountKey, {
    required bool force,
  }) async {
    final now = _clock().toUtc();
    final shouldForceRefresh =
        force ||
        _lastCheckedAccountKey != accountKey ||
        _lastCheckAt == null ||
        now.difference(_lastCheckAt!) >= _checkInterval;
    if (shouldForceRefresh) {
      _lastCheckAt = now;
      _lastCheckedAccountKey = accountKey;
    }

    Future<ZhihuishuSectionResult?> loadSection(
      ZhihuishuSection section,
    ) async {
      try {
        if (shouldForceRefresh) {
          return await _session.loadSection(section, force: true);
        }
        return _session.peekSection(accountKey, section);
      } on Object catch (error, stack) {
        AppLogger.error(error, stackTrace: stack);
        return null;
      }
    }

    final results = await Future.wait([
      loadSection(ZhihuishuSection.assignments),
      loadSection(ZhihuishuSection.exams),
    ]);
    if (results.every((result) => result == null)) {
      throw const ZhihuishuException(ZhihuishuFailure.unavailable);
    }
    final candidates = <ZhihuishuFocusCandidate>[
      ..._collect(results[0]?.data, now),
      ..._collect(results[1]?.data, now),
    ]..sort((a, b) => a.dueAt.compareTo(b.dueAt));

    DateTime? checkedAt;
    for (final result in results) {
      final fetchedAt = result?.data?.fetchedAt;
      if (fetchedAt != null &&
          (checkedAt == null || fetchedAt.isAfter(checkedAt))) {
        checkedAt = fetchedAt;
      }
    }
    if (candidates.isEmpty) return null;
    return ZhihuishuFocusSnapshot(
      items: candidates,
      checkedAt: checkedAt,
      accountKey: accountKey,
    );
  }

  List<ZhihuishuFocusCandidate> _collect(
    ZhihuishuSectionPageData? page,
    DateTime now,
  ) {
    if (page == null) return const [];
    final cutoff = now.add(_horizon);
    final items = <ZhihuishuFocusCandidate>[];
    for (final task in page.tasks) {
      if (!task.needsAction) continue;
      final due = task.dueAt?.toUtc();
      if (due == null) continue;
      if (due.isBefore(now) || due.isAfter(cutoff)) continue;
      items.add(
        ZhihuishuFocusCandidate(
          id: task.id,
          title: task.title,
          courseName: task.courseName,
          isExam: task.isExam,
          dueAt: due,
        ),
      );
    }
    return items;
  }
}
