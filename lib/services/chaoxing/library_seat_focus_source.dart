import 'package:flutter/foundation.dart';

import '../logging/logger.dart';
import '../privacy_agreement_service.dart';
import 'chaoxing_models.dart';
import 'chaoxing_session.dart';

typedef ChaoxingLibrarySeatLoader =
    Future<List<ChaoxingLibrarySeatReservation>> Function(
      ChaoxingLibrarySeatKind kind,
    );

@immutable
class LibrarySeatFocusSnapshot {
  const LibrarySeatFocusSnapshot({required this.items, this.checkedAt});

  final List<ChaoxingLibrarySeatReservation> items;
  final DateTime? checkedAt;
}

/// 首页焦点的图书馆座位预约来源：只在内存中缓存，失败或未登录不阻塞首页。
class LibrarySeatFocusSource {
  LibrarySeatFocusSource({
    ChaoxingSession? session,
    ChaoxingLibrarySeatLoader? loader,
    DateTime Function()? clock,
    Future<bool> Function()? isPrivacyAccepted,
    Duration checkInterval = defaultCheckInterval,
  }) : _session = session ?? ChaoxingSession.instance,
       _loader = loader,
       _clock = clock ?? DateTime.now,
       _isPrivacyAccepted =
           isPrivacyAccepted ?? PrivacyAgreementService.isAccepted,
       _checkInterval = checkInterval;

  static const defaultCheckInterval = Duration(minutes: 15);

  static final LibrarySeatFocusSource instance = LibrarySeatFocusSource();

  final ChaoxingSession _session;
  final ChaoxingLibrarySeatLoader? _loader;
  final DateTime Function() _clock;
  final Future<bool> Function() _isPrivacyAccepted;
  final Duration _checkInterval;

  /// 预约页或其它入口使内存快照失效后通知首页刷新。
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  DateTime? _lastCheckAt;
  int? _lastEpoch;
  LibrarySeatFocusSnapshot? _snapshot;
  Future<LibrarySeatFocusSnapshot?>? _pending;
  int? _pendingEpoch;
  int _generation = 0;

  @visibleForTesting
  void resetThrottle() {
    _dropState(resetEpoch: true);
  }

  void invalidate() {
    _generation++;
    _lastCheckAt = null;
    _snapshot = null;
    _pending = null;
    _pendingEpoch = null;
    revision.value++;
  }

  Future<LibrarySeatFocusSnapshot?> load({bool force = false}) async {
    if (!await _isPrivacyAccepted()) {
      _dropState();
      return null;
    }
    await _session.initialize();
    final state = _session.state.value;
    if (!state.hasIdentity) {
      _dropState();
      return null;
    }

    final epoch = _session.identityEpoch;
    if (_lastEpoch != epoch) {
      _lastEpoch = epoch;
      _lastCheckAt = null;
      _snapshot = null;
    }
    final pending = _pending;
    if (pending != null && _pendingEpoch == epoch) return pending;

    final now = _clock().toUtc();
    final shouldRefresh =
        force ||
        _lastCheckAt == null ||
        now.difference(_lastCheckAt!) >= _checkInterval;
    if (!shouldRefresh) return _snapshot;

    _lastCheckAt = now;
    final generation = _generation;
    final future = _loadSnapshot(epoch, now, generation);
    _pending = future;
    _pendingEpoch = epoch;
    try {
      final snapshot = await future;
      if (epoch == _session.identityEpoch && generation == _generation) {
        _snapshot = snapshot;
      }
      return snapshot;
    } finally {
      if (identical(_pending, future)) {
        _pending = null;
        _pendingEpoch = null;
      }
    }
  }

  void _dropState({bool resetEpoch = false}) {
    _generation++;
    _lastCheckAt = null;
    if (resetEpoch) _lastEpoch = null;
    _snapshot = null;
    _pending = null;
    _pendingEpoch = null;
  }

  Future<LibrarySeatFocusSnapshot?> _loadSnapshot(
    int epoch,
    DateTime now,
    int generation,
  ) async {
    final items = <ChaoxingLibrarySeatReservation>[];
    DateTime? checkedAt;
    var succeeded = 0;
    for (final kind in ChaoxingLibrarySeatKind.values) {
      try {
        final loaded = await _loadKind(kind);
        if (epoch != _session.identityEpoch || generation != _generation) {
          return null;
        }
        if (!await _isPrivacyAccepted()) return null;
        succeeded++;
        checkedAt = _clock().toUtc();
        for (final reservation in loaded) {
          if (reservation.kind != kind) continue;
          if (reservation.status == ChaoxingLibrarySeatStatus.unknown) continue;
          if (!reservation.endAt.isAfter(now)) continue;
          items.add(reservation);
        }
      } on Object catch (error, stackTrace) {
        AppLogger.error(
          error,
          stackTrace: stackTrace,
          context: '图书馆座位预约焦点加载失败(${kind.name})',
        );
      }
    }
    if (epoch != _session.identityEpoch || generation != _generation) {
      return null;
    }
    if (succeeded == 0) return null;
    return LibrarySeatFocusSnapshot(
      items: List<ChaoxingLibrarySeatReservation>.unmodifiable(items),
      checkedAt: checkedAt,
    );
  }

  Future<List<ChaoxingLibrarySeatReservation>> _loadKind(
    ChaoxingLibrarySeatKind kind,
  ) {
    final loader = _loader;
    return loader != null
        ? loader(kind)
        : _session.loadLibrarySeatReservations(kind);
  }
}
