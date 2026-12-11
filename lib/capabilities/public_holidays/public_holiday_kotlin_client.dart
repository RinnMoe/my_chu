import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../services/logging/logger.dart';
import '../../services/privacy_agreement_service.dart';
import '../typed/typed_bridge.g.dart';
import 'public_holiday_models.dart';

/// One bridge subscription per Flutter isolate. Kotlin owns the mutable data.
class PublicHolidayKotlinClient implements PublicHolidayFlutterApi {
  PublicHolidayKotlinClient({
    BinaryMessenger? messenger,
    Duration offlineBudget = const Duration(seconds: 12),
  }) : _offlineBudget = offlineBudget,
       _messenger = messenger,
       _host = PublicHolidayHostApi(binaryMessenger: messenger);

  static final shared = PublicHolidayKotlinClient();
  static const _timeout = Duration(seconds: 36);
  static const _offlineAttempts = 3;
  static const _offlineRetryDelay = Duration(milliseconds: 250);

  final BinaryMessenger? _messenger;
  final Duration _offlineBudget;
  final PublicHolidayHostApi _host;
  final revision = ValueNotifier<int>(0);
  Future<void>? _subscription;
  int _nextRequest = 0;
  bool _watchingConsent = false;
  Future<void>? _consentSync;
  int _authorizationSequence = 0;
  final _lifetime = PublicHolidayReadCancellation();
  bool _disposed = false;

  Future<void> _subscribe() => _subscription ??= _startSubscription();

  Future<void> _startSubscription() async {
    PublicHolidayFlutterApi.setUp(this, binaryMessenger: _messenger);
    try {
      final initial = await _host.subscribe(2).timeout(_timeout);
      onPublicHolidayRevision(initial);
    } catch (_) {
      _subscription = null;
      PublicHolidayFlutterApi.setUp(null, binaryMessenger: _messenger);
      rethrow;
    }
  }

  Future<void> _syncConsent() =>
      _consentSync ??= _updateConsent().whenComplete(() => _consentSync = null);

  Future<void> _updateConsent() async {
    final consent = PrivacyAgreementService.authorizationRevision;
    while (true) {
      final version = consent.value;
      final allowed = await PrivacyAgreementService.isAccepted();
      if (version != consent.value) continue;
      await _sendAuthorization(allowed);
      if (version == consent.value) return;
    }
  }

  Future<void> _sendAuthorization(bool allowed) => _host
      .updateAuthorization(++_authorizationSequence, allowed)
      .timeout(_timeout);

  void _onConsentChange() {
    unawaited(
      _sendAuthorization(false).catchError((Object error, StackTrace stack) {
        AppLogger.error(error, stackTrace: stack);
      }),
    );
  }

  Future<PublicHolidaySnapshot> loadRange(
    DateTime start,
    DateTime end, {
    bool force = false,
    bool offline = false,
    Set<int>? pending,
    PublicHolidayReadCancellation? cancellation,
  }) async {
    final startDate = DateTime(start.year, start.month, start.day);
    final endDate = DateTime(end.year, end.month, end.day);
    if (endDate.isBefore(startDate)) {
      throw ArgumentError.value(end, 'endDate', '不能早于 startDate');
    }
    final startKey = _dateKey(startDate);
    final endKey = _dateKey(endDate);
    final range =
        offline
            ? await _readOffline(startKey, endKey, cancellation ?? _lifetime)
            : await _readOnline(startKey, endKey, force, pending);
    return PublicHolidaySnapshot(
      startDate: startDate,
      endDate: endDate,
      days: range.days.map(_day).toList(),
      years: range.years.map(_year).toList(),
      origin: PublicHolidayDataOrigin.values.byName(range.origin.name),
      latestFetchedAt: _instant(range.latestFetchedAtMicros),
    );
  }

  Future<PublicHolidayRangeDto> _readOnline(
    String start,
    String end,
    bool force,
    Set<int>? pending,
  ) async {
    final id = ++_nextRequest;
    pending?.add(id);
    try {
      await _subscribe();
      if (!_watchingConsent) {
        _watchingConsent = true;
        PrivacyAgreementService.authorizationRevision.addListener(
          _onConsentChange,
        );
      }
      await _syncConsent();
      if (_disposed || (pending != null && !pending.contains(id))) {
        throw PlatformException(code: 'HOLIDAY_CANCELLED');
      }
      return await _host
          .loadRange(
            id,
            start,
            end,
            force ? PublicHolidayQueryDto.force : PublicHolidayQueryDto.online,
          )
          .timeout(_timeout);
    } on TimeoutException {
      cancel(id);
      rethrow;
    } finally {
      pending?.remove(id);
    }
  }

  Future<PublicHolidayRangeDto> _readOffline(
    String start,
    String end,
    PublicHolidayReadCancellation cancellation,
  ) async {
    final clock = Stopwatch()..start();
    Future<T> withinBudget<T>(Future<T> Function() work) {
      final remaining = _offlineBudget - clock.elapsed;
      if (remaining <= Duration.zero) {
        throw TimeoutException('Holiday budget exhausted');
      }
      return cancellation.run(() => work().timeout(remaining));
    }

    try {
      await withinBudget(_subscribe);
      for (var attempt = 0; attempt < _offlineAttempts; attempt++) {
        if (attempt > 0) {
          await withinBudget(() => Future<void>.delayed(_offlineRetryDelay));
        }
        final id = ++_nextRequest;
        try {
          return await withinBudget(
            () =>
                _host.loadRange(id, start, end, PublicHolidayQueryDto.offline),
          );
        } on TimeoutException {
          cancel(id);
          rethrow;
        } on PublicHolidayReadCancelled {
          cancel(id);
          rethrow;
        } on PlatformException catch (error) {
          if (error.code != 'HOLIDAY_BUSY' && error.code != 'HOLIDAY_TIMEOUT') {
            rethrow;
          }
        }
      }
    } on TimeoutException {
      throw const PublicHolidayReadDeferred();
    }
    throw const PublicHolidayReadDeferred();
  }

  void cancel(int requestId) {
    unawaited(
      _host.cancelRange(requestId).timeout(_timeout).catchError((
        Object error,
        StackTrace stack,
      ) {
        AppLogger.error(error, stackTrace: stack);
      }),
    );
  }

  @visibleForTesting
  void dispose() {
    _disposed = true;
    _lifetime.cancel();
    if (_watchingConsent) {
      PrivacyAgreementService.authorizationRevision.removeListener(
        _onConsentChange,
      );
    }
    PublicHolidayFlutterApi.setUp(null, binaryMessenger: _messenger);
    revision.dispose();
  }

  @override
  Future<void> onPublicHolidayRevision(int value) async {
    if (value > revision.value) revision.value = value;
  }

  static String _dateKey(DateTime date) =>
      '${date.year.toString().padLeft(4, '0')}-'
      '${date.month.toString().padLeft(2, '0')}-'
      '${date.day.toString().padLeft(2, '0')}';

  static DateTime? _instant(int? micros) =>
      micros == null
          ? null
          : DateTime.fromMicrosecondsSinceEpoch(micros, isUtc: true);

  static PublicHolidayDay _day(PublicHolidayDayDto day) => PublicHolidayDay(
    date: DateTime.parse(day.date),
    name: day.name,
    isOffDay: day.isOffDay,
    sourceYear: day.sourceYear,
  );

  static PublicHolidayYear _year(PublicHolidayYearDto year) =>
      PublicHolidayYear(
        sourceYear: year.sourceYear,
        papers: year.papers,
        days: year.days.map(_day).toList(),
        status: PublicHolidayYearStatus.values.byName(year.status.name),
        sourceType: PublicHolidaySourceType.values.byName(year.source.name),
        sourceUrl: year.sourceUrl,
        fetchedAt: _instant(year.fetchedAtMicros),
      );
}
