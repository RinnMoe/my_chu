import 'dart:async';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kDebugMode, kIsWeb;

import '../capabilities/typed/typed_bridge.g.dart';
import 'privacy_agreement_service.dart';

/// Compile-time opt-in for the Debug-only weather pilot. Profile and Release
/// always keep the existing Dart PublicHttpClient path.
class WeatherKmpConfig {
  WeatherKmpConfig._();

  static const bool compiledOptIn = bool.fromEnvironment(
    'MYCHU_WEATHER_KMP_PILOT',
  );

  static bool get enabled =>
      compiledOptIn &&
      kDebugMode &&
      !kIsWeb &&
      defaultTargetPlatform == TargetPlatform.android;
}

enum WeatherKmpFailure {
  timeout,
  connection,
  tls,
  httpAuthentication,
  httpNotFound,
  httpRateLimited,
  httpClient,
  httpServer,
  malformedResponse,
  cancelled,
  invalidRequest,
  authorizationRequired,
  unavailable,
}

/// Finite failure crossing the weather KMP pilot boundary. Messages never
/// include URLs, coordinates, response text, native exceptions or stacks.
class WeatherKmpException implements Exception {
  const WeatherKmpException(this.reason, {this.httpStatus});

  final WeatherKmpFailure reason;
  final int? httpStatus;

  bool get isCancellation => reason == WeatherKmpFailure.cancelled;

  @override
  String toString() =>
      'WeatherKmpException(${reason.name}${httpStatus == null ? '' : ', HTTP $httpStatus'})';
}

/// Caller-owned cancellation token for one UI weather read.
class WeatherReadCancellation {
  bool _cancelled = false;
  final Set<void Function()> _listeners = {};

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final listeners = _listeners.toList(growable: false);
    _listeners.clear();
    for (final listener in listeners) {
      listener();
    }
  }

  void _add(void Function() listener) {
    if (_cancelled) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  void _remove(void Function() listener) {
    _listeners.remove(listener);
  }
}

/// Enabled campus center resolved by the existing trusted Dart registry for
/// one weather read. No arbitrary URL, header or device location is carried.
class WeatherCampusAuthorization {
  const WeatherCampusAuthorization({
    required this.campusId,
    required this.registryReleaseId,
    required this.latitude,
    required this.longitude,
  });

  final String campusId;
  final String registryReleaseId;
  final double latitude;
  final double longitude;
}

class WeatherObservation {
  const WeatherObservation({
    required this.temperatureC,
    required this.weatherCode,
  });

  final double temperatureC;
  final int weatherCode;
}

class _PendingWeatherRequest {
  _PendingWeatherRequest(this.requestId, this.completer);

  final int requestId;
  final Completer<WeatherObservation> completer;
  void Function()? cancelLocal;
}

/// Typed Dart expiry for the KMP weather pilot. Native owns the actual
/// network/cache/single-flight state; Dart owns only this isolate's waiters.
class WeatherKmpClient {
  WeatherKmpClient({WeatherHostApi? host}) : _host = host ?? WeatherHostApi() {
    PrivacyAgreementService.authorizationRevision.addListener(
      _onAuthorizationChanged,
    );
  }

  static final WeatherKmpClient shared = WeatherKmpClient();

  static const int _protocolVersion = 1;
  static const int _maxPending = 8;

  final WeatherHostApi _host;
  final Map<int, _PendingWeatherRequest> _pending = {};
  Future<void> _authorizationTail = Future<void>.value();
  int _authorizationSequence = 0;
  int _authorizationEpoch = 0;
  int _requestSequence = 0;
  WeatherCampusAuthorizationDto? _authorizedAuthorization;
  int? _authorizedEpoch;
  Future<bool>? _authorizationFlight;
  WeatherCampusAuthorizationDto? _authorizationFlightAuthorization;
  int? _authorizationFlightEpoch;
  bool _disposed = false;

  Future<WeatherObservation> fetchWeather({
    required WeatherCampusAuthorization authorization,
    bool force = false,
    WeatherReadCancellation? cancellation,
  }) async {
    if (_disposed) {
      throw const WeatherKmpException(WeatherKmpFailure.unavailable);
    }
    _throwIfCancelled(cancellation);
    final revision = PrivacyAgreementService.authorizationRevision.value;
    final epoch = _authorizationEpoch;
    final accepted = await PrivacyAgreementService.isAccepted();
    if (_disposed ||
        epoch != _authorizationEpoch ||
        revision != PrivacyAgreementService.authorizationRevision.value) {
      throw const WeatherKmpException(WeatherKmpFailure.cancelled);
    }
    _throwIfCancelled(cancellation);
    if (!accepted) {
      unawaited(_enqueueAuthorization(null));
      throw const WeatherKmpException(WeatherKmpFailure.authorizationRequired);
    }
    final dto = WeatherCampusAuthorizationDto(
      campusId: authorization.campusId,
      registryReleaseId: authorization.registryReleaseId,
      latitude: authorization.latitude,
      longitude: authorization.longitude,
    );
    final granted = await _ensureAuthorization(dto, epoch);
    if (_disposed ||
        epoch != _authorizationEpoch ||
        revision != PrivacyAgreementService.authorizationRevision.value) {
      throw const WeatherKmpException(WeatherKmpFailure.cancelled);
    }
    _throwIfCancelled(cancellation);
    if (!granted) {
      throw const WeatherKmpException(WeatherKmpFailure.unavailable);
    }
    if (_pending.length >= _maxPending) {
      throw const WeatherKmpException(WeatherKmpFailure.unavailable);
    }

    final requestId = _nextRequestId();
    final completer = Completer<WeatherObservation>();
    final pending = _PendingWeatherRequest(requestId, completer);
    void cancelLocal() {
      if (!identical(_pending[requestId], pending)) return;
      _pending.remove(requestId);
      _bestEffortCancel(requestId);
      if (!completer.isCompleted) {
        completer.completeError(
          const WeatherKmpException(WeatherKmpFailure.cancelled),
        );
      }
    }

    pending.cancelLocal = cancelLocal;
    _pending[requestId] = pending;
    cancellation?._add(cancelLocal);
    if (completer.isCompleted) return completer.future;

    try {
      final response = _host.loadWeather(
        requestId,
        _protocolVersion,
        authorization.campusId,
        force,
      );
      unawaited(
        response.then(
          (dto) {
            if (!identical(_pending[requestId], pending)) return;
            _pending.remove(requestId);
            cancellation?._remove(cancelLocal);
            if (completer.isCompleted) return;
            try {
              completer.complete(_observationFrom(dto));
            } on WeatherKmpException catch (error) {
              completer.completeError(error);
            }
          },
          onError: (Object _, StackTrace __) {
            if (!identical(_pending[requestId], pending)) return;
            _pending.remove(requestId);
            cancellation?._remove(cancelLocal);
            if (!completer.isCompleted) {
              completer.completeError(
                const WeatherKmpException(WeatherKmpFailure.unavailable),
              );
            }
          },
        ),
      );
      return await completer.future;
    } finally {
      cancellation?._remove(cancelLocal);
      if (identical(_pending[requestId], pending)) {
        _pending.remove(requestId);
      }
    }
  }

  Future<bool> _enqueueAuthorization(
    WeatherCampusAuthorizationDto? authorization,
  ) {
    final sequence = ++_authorizationSequence;
    final result = Completer<bool>();
    final previous = _authorizationTail;
    _authorizationTail = previous.then((_) async {
      try {
        if (_disposed) {
          if (!result.isCompleted) result.complete(false);
          return;
        }
        final accepted = await _host.updateAuthorization(
          sequence,
          _protocolVersion,
          authorization,
        );
        if (!result.isCompleted) result.complete(accepted);
      } catch (_) {
        if (!result.isCompleted) result.complete(false);
      }
    });
    return result.future;
  }

  Future<bool> _ensureAuthorization(
    WeatherCampusAuthorizationDto authorization,
    int epoch,
  ) {
    if (_authorizedAuthorization == authorization &&
        _authorizedEpoch == epoch) {
      return Future<bool>.value(true);
    }
    final existing = _authorizationFlight;
    if (existing != null &&
        _authorizationFlightAuthorization == authorization &&
        _authorizationFlightEpoch == epoch) {
      return existing;
    }
    late final Future<bool> flight;
    flight = _enqueueAuthorization(authorization).then((accepted) {
      if (accepted && _authorizationEpoch == epoch) {
        _authorizedAuthorization = authorization;
        _authorizedEpoch = epoch;
        return true;
      }
      return false;
    });
    _authorizationFlight = flight;
    _authorizationFlightAuthorization = authorization;
    _authorizationFlightEpoch = epoch;
    unawaited(
      flight.whenComplete(() {
        if (identical(_authorizationFlight, flight)) {
          _authorizationFlight = null;
          _authorizationFlightAuthorization = null;
          _authorizationFlightEpoch = null;
        }
      }),
    );
    return flight;
  }

  void _onAuthorizationChanged() {
    if (_disposed) return;
    _authorizationEpoch++;
    _authorizedAuthorization = null;
    _authorizedEpoch = null;
    _authorizationFlight = null;
    _authorizationFlightAuthorization = null;
    _authorizationFlightEpoch = null;
    final pending = _pending.values.toList(growable: false);
    for (final request in pending) {
      request.cancelLocal?.call();
    }
    unawaited(_enqueueAuthorization(null));
  }

  void _throwIfCancelled(WeatherReadCancellation? cancellation) {
    if (cancellation?.isCancelled == true) {
      throw const WeatherKmpException(WeatherKmpFailure.cancelled);
    }
  }

  int _nextRequestId() {
    int next;
    do {
      _requestSequence =
          _requestSequence >= 0x7fffffff ? 1 : _requestSequence + 1;
      next = _requestSequence;
    } while (_pending.containsKey(next));
    return next;
  }

  void _bestEffortCancel(int requestId) {
    try {
      unawaited(_host.cancelWeather(requestId).catchError((Object _) {}));
    } catch (_) {
      // The caller already stopped waiting; a detached channel has no result.
    }
  }

  WeatherObservation _observationFrom(WeatherReadingDto dto) {
    final code = dto.code;
    if (code != WeatherResultCodeDto.ok) {
      if (code == WeatherResultCodeDto.authorizationRequired) {
        _authorizedAuthorization = null;
        _authorizedEpoch = null;
      }
      throw WeatherKmpException(_failureFrom(code), httpStatus: dto.httpStatus);
    }
    final temperature = dto.temperatureC;
    final weatherCode = dto.weatherCode;
    if (temperature == null || !temperature.isFinite || weatherCode == null) {
      throw const WeatherKmpException(WeatherKmpFailure.malformedResponse);
    }
    return WeatherObservation(
      temperatureC: temperature,
      weatherCode: weatherCode,
    );
  }

  WeatherKmpFailure _failureFrom(WeatherResultCodeDto code) => switch (code) {
    WeatherResultCodeDto.ok => WeatherKmpFailure.malformedResponse,
    WeatherResultCodeDto.timeout => WeatherKmpFailure.timeout,
    WeatherResultCodeDto.connection => WeatherKmpFailure.connection,
    WeatherResultCodeDto.tls => WeatherKmpFailure.tls,
    WeatherResultCodeDto.httpAuthentication =>
      WeatherKmpFailure.httpAuthentication,
    WeatherResultCodeDto.httpNotFound => WeatherKmpFailure.httpNotFound,
    WeatherResultCodeDto.httpRateLimited => WeatherKmpFailure.httpRateLimited,
    WeatherResultCodeDto.httpClient => WeatherKmpFailure.httpClient,
    WeatherResultCodeDto.httpServer => WeatherKmpFailure.httpServer,
    WeatherResultCodeDto.malformedResponse =>
      WeatherKmpFailure.malformedResponse,
    WeatherResultCodeDto.cancelled => WeatherKmpFailure.cancelled,
    WeatherResultCodeDto.invalidRequest => WeatherKmpFailure.invalidRequest,
    WeatherResultCodeDto.authorizationRequired =>
      WeatherKmpFailure.authorizationRequired,
    WeatherResultCodeDto.unavailable => WeatherKmpFailure.unavailable,
  };

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _authorizedAuthorization = null;
    _authorizedEpoch = null;
    _authorizationFlight = null;
    _authorizationFlightAuthorization = null;
    _authorizationFlightEpoch = null;
    PrivacyAgreementService.authorizationRevision.removeListener(
      _onAuthorizationChanged,
    );
    final pending = _pending.values.toList(growable: false);
    _pending.clear();
    for (final request in pending) {
      _bestEffortCancel(request.requestId);
      if (!request.completer.isCompleted) {
        request.completer.completeError(
          const WeatherKmpException(WeatherKmpFailure.cancelled),
        );
      }
    }
    final sequence = ++_authorizationSequence;
    unawaited(
      _host
          .updateAuthorization(sequence, _protocolVersion, null)
          .then<void>((_) {}, onError: (Object _, StackTrace __) {}),
    );
  }
}
