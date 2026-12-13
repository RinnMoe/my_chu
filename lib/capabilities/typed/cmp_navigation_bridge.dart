import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../pages/open_source_page.dart';
import '../../services/logging/logger.dart';
import '../../services/privacy_agreement_service.dart';
import '../../services/theme_service.dart';
import 'bridge_mode.dart';
import 'typed_bridge.g.dart';
import 'typed_bridge_contract.dart';

/// Builds a [CmpThemeSnapshotDto] from the Flutter host's currently effective
/// [ThemeData] so custom seed colors, dynamic colors, light/dark mode, and
/// OLED pure-black remain identical across the bridge.
CmpThemeSnapshotDto buildCmpThemeSnapshotFromTheme(
  ThemeData theme, {
  required bool pureBlackDark,
}) {
  final scheme = theme.colorScheme;
  final isDark = theme.brightness == Brightness.dark;
  return CmpThemeSnapshotDto(
    isDark: isDark,
    pureBlackDark: isDark && pureBlackDark,
    primary: scheme.primary.toARGB32(),
    onPrimary: scheme.onPrimary.toARGB32(),
    primaryContainer: scheme.primaryContainer.toARGB32(),
    onPrimaryContainer: scheme.onPrimaryContainer.toARGB32(),
    secondary: scheme.secondary.toARGB32(),
    onSecondary: scheme.onSecondary.toARGB32(),
    secondaryContainer: scheme.secondaryContainer.toARGB32(),
    onSecondaryContainer: scheme.onSecondaryContainer.toARGB32(),
    tertiary: scheme.tertiary.toARGB32(),
    onTertiary: scheme.onTertiary.toARGB32(),
    tertiaryContainer: scheme.tertiaryContainer.toARGB32(),
    onTertiaryContainer: scheme.onTertiaryContainer.toARGB32(),
    error: scheme.error.toARGB32(),
    onError: scheme.onError.toARGB32(),
    errorContainer: scheme.errorContainer.toARGB32(),
    onErrorContainer: scheme.onErrorContainer.toARGB32(),
    surface: scheme.surface.toARGB32(),
    onSurface: scheme.onSurface.toARGB32(),
    surfaceVariant: scheme.surfaceContainerHighest.toARGB32(),
    onSurfaceVariant: scheme.onSurfaceVariant.toARGB32(),
    surfaceDim: scheme.surfaceDim.toARGB32(),
    surfaceBright: scheme.surfaceBright.toARGB32(),
    surfaceContainerLowest: scheme.surfaceContainerLowest.toARGB32(),
    surfaceContainerLow: scheme.surfaceContainerLow.toARGB32(),
    surfaceContainer: scheme.surfaceContainer.toARGB32(),
    surfaceContainerHigh: scheme.surfaceContainerHigh.toARGB32(),
    surfaceContainerHighest: scheme.surfaceContainerHighest.toARGB32(),
    outline: scheme.outline.toARGB32(),
    outlineVariant: scheme.outlineVariant.toARGB32(),
    inverseSurface: scheme.inverseSurface.toARGB32(),
    inverseOnSurface: scheme.onInverseSurface.toARGB32(),
    inversePrimary: scheme.inversePrimary.toARGB32(),
    scrim: scheme.scrim.toARGB32(),
  );
}

enum CmpOpenStatus {
  completed,
  fallbackToFlutter,
  blockedByPrivacy,
  busy,
  failed,
}

class _ActiveFlight {
  _ActiveFlight({
    required this.requestId,
    required this.owner,
    required this.startAuthRevision,
    required this.onRelease,
  });

  final int requestId;
  final Object? owner;
  final int startAuthRevision;
  final VoidCallback onRelease;
  final Completer<void> cancelSignal = Completer<void>();
  bool nativeRequested = false;
  bool cancelled = false;

  void cancelLocally() {
    cancelled = true;
    if (!cancelSignal.isCompleted) {
      cancelSignal.complete();
    }
    onRelease();
  }
}

sealed class _OpenRouteRaceOutcome {
  const _OpenRouteRaceOutcome();
}

final class _OpenRouteSucceeded extends _OpenRouteRaceOutcome {
  const _OpenRouteSucceeded(this.result);
  final CmpRouteResultDto result;
}

final class _OpenRouteFailed extends _OpenRouteRaceOutcome {
  const _OpenRouteFailed(this.error, this.stackTrace);
  final Object error;
  final StackTrace stackTrace;
}

final class _OpenRouteLocallyCancelled extends _OpenRouteRaceOutcome {
  const _OpenRouteLocallyCancelled();
}

/// Flutter-side coordinator for opening `:shared-ui` routes via Pigeon
/// [CmpNavigationHostApi] with single-flight re-entrancy protection, owner/route
/// lifecycle fencing, independent local cancellation race, privacy gating, and
/// transport-only fallback.
class CmpHybridNavigation {
  CmpHybridNavigation({
    CmpNavigationHostApi? api,
    bool? enabled,
    bool? isAndroidPlatform,
    Future<bool> Function()? privacyAccepted,
    ValueListenable<int>? authorizationRevision,
    bool Function()? pureBlackDark,
    Future<void> Function(String url)? onExternalUrl,
    void Function(BuildContext context)? onShowLicenses,
    bool Function(BuildContext context)? isRouteCurrent,
  }) : _api = api ?? CmpNavigationHostApi(),
       _enabled = enabled ?? useCmpHybridNavigation,
       _isAndroidPlatform =
           isAndroidPlatform ??
           (!kIsWeb && defaultTargetPlatform == TargetPlatform.android),
       _privacyAccepted =
           privacyAccepted ?? PrivacyAgreementService.isAccepted,
       _authorizationRevision =
           authorizationRevision ?? PrivacyAgreementService.authorizationRevision,
       _pureBlackDark =
           pureBlackDark ?? (() => themePreferencesNotifier.value.pureBlackEnabled),
       _onExternalUrl = onExternalUrl ?? openOpenSourceExternalUrl,
       _onShowLicenses = onShowLicenses ?? showOpenSourceDependencyLicenses,
       _isRouteCurrent = isRouteCurrent ?? _defaultIsRouteCurrent;

  static final CmpHybridNavigation instance = CmpHybridNavigation();

  static int _requestIdSeed = 0;

  static int allocateRequestId() => ++_requestIdSeed;

  static bool _defaultIsRouteCurrent(BuildContext context) {
    final route = ModalRoute.of(context);
    return route?.isCurrent ?? true;
  }

  final CmpNavigationHostApi _api;
  final bool _enabled;
  final bool _isAndroidPlatform;
  final Future<bool> Function() _privacyAccepted;
  final ValueListenable<int> _authorizationRevision;
  final bool Function() _pureBlackDark;
  final Future<void> Function(String url) _onExternalUrl;
  final void Function(BuildContext context) _onShowLicenses;
  final bool Function(BuildContext context) _isRouteCurrent;

  _ActiveFlight? _activeFlight;

  bool get isInFlight => _activeFlight != null;

  /// Marks any active request owned by [owner] as cancelled, immediately
  /// releases the Dart wait/listener, and sends best-effort native cancellation
  /// if the platform call has already been dispatched.
  void cancelForOwner(Object owner) {
    final flight = _activeFlight;
    if (flight == null || !identical(flight.owner, owner)) {
      return;
    }
    final shouldCancelNative = flight.nativeRequested && !flight.cancelled;
    flight.cancelLocally();
    if (shouldCancelNative) {
      unawaited(_cancelNativeRoute(flight.requestId));
    }
  }

  Future<void> _cancelNativeRoute(int requestId) async {
    try {
      await _api.cancelRoute(requestId);
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
    }
  }

  Future<bool> _awaitPrivacyWithCancel(_ActiveFlight flight) {
    final completer = Completer<bool>();
    Future<bool>.sync(_privacyAccepted).then(
      (allowed) {
        if (!completer.isCompleted) {
          completer.complete(allowed);
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        } else {
          AppLogger.error(error, stackTrace: stackTrace);
        }
      },
    );
    flight.cancelSignal.future.then((_) {
      if (!completer.isCompleted) {
        completer.complete(false);
      }
    });
    return completer.future;
  }

  Future<_OpenRouteRaceOutcome> _awaitOpenRouteWithCancel(
    CmpOpenRouteRequestDto request,
    _ActiveFlight flight,
  ) {
    final completer = Completer<_OpenRouteRaceOutcome>();
    flight.nativeRequested = true;
    Future<CmpRouteResultDto>.sync(() => _api.openRoute(request)).then(
      (result) {
        if (!completer.isCompleted) {
          completer.complete(_OpenRouteSucceeded(result));
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!completer.isCompleted) {
          completer.complete(_OpenRouteFailed(error, stackTrace));
        } else {
          AppLogger.error(error, stackTrace: stackTrace);
        }
      },
    );
    flight.cancelSignal.future.then((_) {
      if (!completer.isCompleted) {
        completer.complete(const _OpenRouteLocallyCancelled());
      }
    });
    return completer.future;
  }

  Future<CmpOpenStatus> openOpenSource(
    BuildContext context, {
    Object? owner,
    required VoidCallback openFlutterFallback,
  }) async {
    if (!_enabled || !_isAndroidPlatform) {
      openFlutterFallback();
      return CmpOpenStatus.fallbackToFlutter;
    }
    if (_activeFlight != null) {
      return CmpOpenStatus.busy;
    }

    final requestId = allocateRequestId();
    late final _ActiveFlight flight;
    var released = false;
    late final VoidCallback onAuthRevisionChanged;

    void releaseFlight() {
      if (released) return;
      released = true;
      _authorizationRevision.removeListener(onAuthRevisionChanged);
      if (identical(_activeFlight, flight)) {
        _activeFlight = null;
      }
    }

    onAuthRevisionChanged = () {
      if (_authorizationRevision.value != flight.startAuthRevision) {
        final shouldCancelNative = flight.nativeRequested && !flight.cancelled;
        flight.cancelLocally();
        if (shouldCancelNative) {
          unawaited(_cancelNativeRoute(flight.requestId));
        }
      }
    };

    flight = _ActiveFlight(
      requestId: requestId,
      owner: owner,
      startAuthRevision: _authorizationRevision.value,
      onRelease: releaseFlight,
    );
    _activeFlight = flight;
    _authorizationRevision.addListener(onAuthRevisionChanged);

    try {
      final allowed = await _awaitPrivacyWithCancel(flight);
      if (flight.cancelled ||
          _authorizationRevision.value != flight.startAuthRevision) {
        return CmpOpenStatus.blockedByPrivacy;
      }
      if (!context.mounted) {
        return CmpOpenStatus.failed;
      }
      if (!allowed) {
        return CmpOpenStatus.blockedByPrivacy;
      }
      if (!_isRouteCurrent(context)) {
        return CmpOpenStatus.failed;
      }

      final request = CmpOpenRouteRequestDto(
        requestId: requestId,
        protocolVersion: TypedBridgeContract.protocolVersion,
        route: CmpRouteId.openSource,
        theme: buildCmpThemeSnapshotFromTheme(
          Theme.of(context),
          pureBlackDark: _pureBlackDark(),
        ),
      );

      final outcome = await _awaitOpenRouteWithCancel(request, flight);
      CmpRouteResultDto? result;
      var transportUnavailable = false;

      switch (outcome) {
        case _OpenRouteLocallyCancelled():
          return CmpOpenStatus.completed;
        case _OpenRouteSucceeded(result: final res):
          result = res;
        case _OpenRouteFailed(:final error, :final stackTrace):
          AppLogger.error(error, stackTrace: stackTrace);
          if (error is MissingPluginException) {
            transportUnavailable = true;
          } else if (error is PlatformException) {
            if (TypedBridgeContract.isTransportUnavailable(error.code)) {
              transportUnavailable = true;
            } else if (error.code == TypedBridgeContract.codeCmpNavBusy ||
                error.code == TypedBridgeContract.codeCmpNavDuplicate) {
              return CmpOpenStatus.busy;
            } else {
              return CmpOpenStatus.failed;
            }
          } else {
            return CmpOpenStatus.failed;
          }
      }

      if (transportUnavailable) {
        if (!context.mounted) {
          return CmpOpenStatus.failed;
        }
        if (flight.cancelled ||
            _authorizationRevision.value != flight.startAuthRevision ||
            !_isRouteCurrent(context)) {
          return CmpOpenStatus.failed;
        }
        final stillAllowed = await _awaitPrivacyWithCancel(flight);
        if (!context.mounted) {
          return CmpOpenStatus.failed;
        }
        if (!stillAllowed ||
            flight.cancelled ||
            _authorizationRevision.value != flight.startAuthRevision ||
            !_isRouteCurrent(context)) {
          return CmpOpenStatus.failed;
        }
        openFlutterFallback();
        return CmpOpenStatus.fallbackToFlutter;
      }

      if (result == null || result.requestId != request.requestId) {
        return CmpOpenStatus.failed;
      }
      if (flight.cancelled ||
          _authorizationRevision.value != flight.startAuthRevision) {
        return CmpOpenStatus.completed;
      }

      switch (result.outcome) {
        case CmpRouteOutcome.dismissed:
        case CmpRouteOutcome.cancelled:
          return CmpOpenStatus.completed;
        case CmpRouteOutcome.openExternalUrl:
          final url = result.url;
          if (url == null || !url.startsWith('https://')) {
            return CmpOpenStatus.completed;
          }
          if (!context.mounted) {
            return CmpOpenStatus.completed;
          }
          if (!_isRouteCurrent(context)) {
            return CmpOpenStatus.completed;
          }
          final stillAllowed = await _awaitPrivacyWithCancel(flight);
          if (!context.mounted) {
            return CmpOpenStatus.completed;
          }
          if (!stillAllowed ||
              flight.cancelled ||
              _authorizationRevision.value != flight.startAuthRevision ||
              !_isRouteCurrent(context)) {
            return CmpOpenStatus.completed;
          }
          try {
            await _onExternalUrl(url);
          } on Object catch (error, stackTrace) {
            AppLogger.error(error, stackTrace: stackTrace);
            return CmpOpenStatus.failed;
          }
          return CmpOpenStatus.completed;
        case CmpRouteOutcome.openThirdPartyLicenses:
          if (!context.mounted) {
            return CmpOpenStatus.completed;
          }
          if (!_isRouteCurrent(context)) {
            return CmpOpenStatus.completed;
          }
          final stillAllowed = await _awaitPrivacyWithCancel(flight);
          if (!context.mounted) {
            return CmpOpenStatus.completed;
          }
          if (!stillAllowed ||
              flight.cancelled ||
              _authorizationRevision.value != flight.startAuthRevision ||
              !_isRouteCurrent(context)) {
            return CmpOpenStatus.completed;
          }
          try {
            _onShowLicenses(context);
          } on Object catch (error, stackTrace) {
            AppLogger.error(error, stackTrace: stackTrace);
            return CmpOpenStatus.failed;
          }
          return CmpOpenStatus.completed;
      }
    } finally {
      releaseFlight();
    }
  }
}
