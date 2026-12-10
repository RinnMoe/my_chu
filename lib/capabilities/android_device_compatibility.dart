import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../services/logging/logger.dart';
import 'typed/bridge_mode.dart';
import 'typed/device_profile_bridge.dart';
import 'typed/typed_bridge.g.dart';
import 'typed/typed_bridge_contract.dart';

/// Named Android system/vendor signals available to built-in host features.
///
/// This is intentionally an allowlist rather than a free-form system property
/// or command API. Add a new enum value and an explicit native mapping when a
/// future compatibility feature needs another stable signal.
enum AndroidDeviceCompatibilityFeature {
  hyperOs('hyper_os'),
  hyperOsByChina('hyper_os_by_china'),
  hyperOsByGlobal('hyper_os_by_global'),
  hyperOsOptimization('hyper_os_optimization'),
  miui('miui'),
  miuiByChina('miui_by_china'),
  miuiByGlobal('miui_by_global'),
  miuiOptimization('miui_optimization'),
  realmeUi('realme_ui'),
  colorOs('color_os'),
  originOs('origin_os'),
  funtouchOs('funtouch_os'),
  magicOs('magic_os'),
  emui('emui'),
  oneUi('one_ui'),
  oxygenOs('oxygen_os'),
  h2Os('h2_os'),
  flyme('flyme'),
  redMagicOs('red_magic_os'),
  nebulaAiOs('nebula_ai_os'),
  myOs('my_os'),
  mifavorUi('mifavor_ui'),
  smartisanOs('smartisan_os'),
  eui('eui'),
  zuxOs('zux_os'),
  zui('zui'),
  nubiaUi('nubia_ui'),
  obricUi('obric_ui'),
  rogUi('rog_ui'),
  ui360('ui_360');

  const AndroidDeviceCompatibilityFeature(this.id);

  final String id;
}

@immutable
class AndroidDeviceProfile {
  const AndroidDeviceProfile({
    required this.brandName,
    required this.marketName,
    required this.osName,
    required this.osVersionName,
    required this.osMajorVersion,
    required this.androidSdkInt,
  });

  static const unknown = 'unknown';

  final String brandName;
  final String marketName;
  final String osName;
  final String osVersionName;
  final int? osMajorVersion;
  final int androidSdkInt;
}

typedef AndroidDeviceCompatibilityInvoker =
    Future<Object?> Function(String method, Object? arguments);

/// Host-owned, read-only Android device compatibility capability.
///
/// It has no permission, network, persistence, or account dependency. The
/// profile is loaded lazily and cached for the lifetime of this capability.
///
/// Two transports carry the same six fields and apply the same cleansing rules:
/// the typed Pigeon bridge (`DeviceCompatibilityHostApi`) and the legacy
/// `mychu/android_device_compatibility` method channel. [deviceProfileBridgeMode]
/// decides which one a build uses; Profile and Release are pinned to legacy.
class AndroidDeviceCompatibilityCapability {
  AndroidDeviceCompatibilityCapability({MethodChannel? channel})
    : _channel =
          channel ?? const MethodChannel('mychu/android_device_compatibility');

  static final shared = AndroidDeviceCompatibilityCapability();

  @visibleForTesting
  static AndroidDeviceCompatibilityInvoker? debugInvoke;

  /// Overrides the typed transport in tests.
  @visibleForTesting
  static DeviceProfileTypedBridge? debugTypedBridge;

  static DeviceProfileTypedBridge? _sharedTypedBridge;

  final MethodChannel _channel;
  Future<AndroidDeviceProfile?>? _profileFuture;
  final Map<AndroidDeviceCompatibilityFeature, Future<bool>> _featureFutures =
      <AndroidDeviceCompatibilityFeature, Future<bool>>{};

  bool get isAndroid {
    if (debugInvoke != null) return true;
    return !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  }

  Future<AndroidDeviceProfile?> getProfile() {
    if (!isAndroid) return Future<AndroidDeviceProfile?>.value(null);
    return _profileFuture ??= _loadProfile();
  }

  Future<bool> supports(AndroidDeviceCompatibilityFeature feature) async {
    if (!isAndroid) return false;
    return _featureFutures[feature] ??= _loadFeatureSupport(feature);
  }

  /// The typed bridge, or `null` when this build must use the legacy channel.
  ///
  /// An explicitly injected [debugTypedBridge] wins, so a test can exercise the
  /// typed transport and the legacy fallback in the same scenario. Otherwise the
  /// debug-only `debugInvoke` seam keeps existing tests on the legacy transport
  /// instead of silently routing them through Pigeon.
  DeviceProfileTypedBridge? _typedBridge() {
    if (deviceProfileBridgeMode != TypedBridgeMode.typed) return null;
    final injected = debugTypedBridge;
    if (injected != null) return injected;
    if (debugInvoke != null) return null;
    return _sharedTypedBridge ??= DeviceProfileTypedBridge();
  }

  Future<bool> _loadFeatureSupport(
    AndroidDeviceCompatibilityFeature feature,
  ) async {
    try {
      final raw = await _invoke('supportsFeature', {'feature': feature.id});
      return raw == true;
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      return false;
    }
  }

  Future<AndroidDeviceProfile?> _loadProfile() async {
    final typed = _typedBridge();
    if (typed != null) {
      final outcome = await _loadTypedProfile(typed);
      if (outcome.profileReadableByTransport) return outcome.profile;
      // Only a demonstrably missing or version-mismatched typed transport
      // reaches here; everything else keeps the legacy outcome semantics.
    }
    try {
      return _parseProfile(await _invoke('getProfile', null));
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      return null;
    }
  }

  /// Reads the profile over the typed bridge.
  ///
  /// Returns a transport-unavailable outcome only for Pigeon's `channel-error`
  /// or an explicit `TYPED_PROTOCOL_MISMATCH` from the host. Timeouts,
  /// cancellations and native read failures are business outcomes: they yield
  /// "no profile" and never a transport switch, which is what keeps the typed
  /// and legacy paths from disagreeing about a broken device.
  Future<_TypedProfileOutcome> _loadTypedProfile(
    DeviceProfileTypedBridge bridge,
  ) async {
    try {
      return _TypedProfileOutcome.available(
        _parseProfileDto(await bridge.query()),
      );
    } on TimeoutException catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      return const _TypedProfileOutcome.answeredWithNoProfile();
    } on MissingPluginException {
      return const _TypedProfileOutcome.transportUnavailable();
    } on PlatformException catch (diagnosticError, diagnosticStack) {
      if (TypedBridgeContract.isTransportUnavailable(diagnosticError.code)) {
        return const _TypedProfileOutcome.transportUnavailable();
      }
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      return const _TypedProfileOutcome.answeredWithNoProfile();
    } catch (diagnosticError, diagnosticStack) {
      // Any other failure keeps the capability's original contract: log once
      // and report no profile. It is not evidence that the transport is absent,
      // so it never triggers a fallback.
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      return const _TypedProfileOutcome.answeredWithNoProfile();
    }
  }

  Future<Object?> _invoke(String method, Object? arguments) {
    final override = debugInvoke;
    if (override != null) return override(method, arguments);
    return _channel.invokeMethod<Object?>(method, arguments);
  }

  @visibleForTesting
  void reset() {
    _profileFuture = null;
    _featureFutures.clear();
  }
}

/// Result of one typed profile attempt.
///
/// [profileReadableByTransport] distinguishes "the transport answered" from "the
/// transport is not usable here". Only the latter may fall back to the legacy
/// channel.
@immutable
class _TypedProfileOutcome {
  const _TypedProfileOutcome._(this.profile, this.profileReadableByTransport);

  const _TypedProfileOutcome.available(AndroidDeviceProfile? profile)
    : this._(profile, true);

  const _TypedProfileOutcome.answeredWithNoProfile() : this._(null, true);

  const _TypedProfileOutcome.transportUnavailable() : this._(null, false);

  final AndroidDeviceProfile? profile;
  final bool profileReadableByTransport;
}

AndroidDeviceProfile? _parseProfile(Object? raw) {
  if (raw is! Map) return null;
  return _assembleProfile(
    brandName: raw['brandName'],
    marketName: raw['marketName'],
    osName: raw['osName'],
    osVersionName: raw['osVersionName'],
    osMajorVersion: raw['osMajorVersion'],
    androidSdkInt: raw['androidSdkInt'],
  );
}

AndroidDeviceProfile? _parseProfileDto(DeviceProfileDto? dto) {
  if (dto == null) return null;
  return _assembleProfile(
    brandName: dto.brandName,
    marketName: dto.marketName,
    osName: dto.osName,
    osVersionName: dto.osVersionName,
    osMajorVersion: dto.osMajorVersion,
    androidSdkInt: dto.androidSdkInt,
  );
}

/// Single normalization path for both transports.
AndroidDeviceProfile _assembleProfile({
  required Object? brandName,
  required Object? marketName,
  required Object? osName,
  required Object? osVersionName,
  required Object? osMajorVersion,
  required Object? androidSdkInt,
}) => AndroidDeviceProfile(
  brandName: _safeDeviceText(brandName),
  marketName: _safeDeviceText(marketName),
  osName: _safeDeviceText(osName),
  osVersionName: _safeDeviceText(osVersionName),
  osMajorVersion: _readNonNegativeInt(osMajorVersion),
  androidSdkInt: _readNonNegativeInt(androidSdkInt) ?? 0,
);

String _safeDeviceText(Object? raw) {
  if (raw is! String) return AndroidDeviceProfile.unknown;
  final normalized = raw.trim().replaceAll(
    RegExp(r'[\u0000-\u001f\u007f\r\n\t]'),
    ' ',
  );
  if (normalized.isEmpty ||
      RegExp(
        r'https?://|(?:cookie|token|ticket|password|authorization)\s*[:=]',
        caseSensitive: false,
      ).hasMatch(normalized)) {
    return AndroidDeviceProfile.unknown;
  }
  if (normalized.length <= 128) return normalized;
  return '${normalized.substring(0, 127)}…';
}

int? _readNonNegativeInt(Object? raw) {
  if (raw is int) return raw >= 0 ? raw : null;
  if (raw is num && raw.isFinite) {
    final value = raw.toInt();
    if (raw == value && value >= 0) return value;
  }
  return null;
}

final androidDeviceCompatibilityCapability =
    AndroidDeviceCompatibilityCapability.shared;
