import 'dart:async';

import 'package:flutter/services.dart';

import 'typed_bridge.g.dart';
import 'typed_bridge_contract.dart';

/// Dart side of the typed device-profile query.
///
/// Each query allocates a request id and a bounded wait. When the wait expires
/// this bridge sends a targeted [DeviceCompatibilityHostApi.cancelProfile], so
/// the host abandons exactly that read instead of a whole engine generation; a
/// result that still arrives afterwards is discarded by the host and ignored by
/// the already-completed [Future].
///
/// The host treats its own processing budget as anchored to the instant the
/// request was received, not to when its wait started, and a full admission gate
/// answers [TypedBridgeContract.codeProfileBusy] instead of queueing. That code is
/// a business outcome: the typed transport answered, so it never triggers the
/// legacy fallback.
///
/// Request ids are allocated from a single per-isolate counter on purpose. The
/// host tracks in-flight reads per engine and request id, while
/// `AndroidDeviceCompatibilityCapability` can be constructed more than once; two
/// instances with instance-local counters would both start at 1, collide on the
/// host map, and let one instance's timeout cancel the other's read.
class DeviceProfileTypedBridge {
  DeviceProfileTypedBridge({
    DeviceCompatibilityHostApi? api,
    this.timeout = defaultTimeout,
  }) : _api = api ?? DeviceCompatibilityHostApi();

  /// Client-side bound, deliberately shorter than the host's processing budget
  /// so a normal cancellation wins the race and the host budget stays a backstop.
  static const Duration defaultTimeout = Duration(seconds: 3);

  /// Shared by every bridge instance in this isolate.
  static int _requestIdSeed = 0;

  /// Allocates the next request id. Monotonic and unique across instances.
  static int allocateRequestId() => ++_requestIdSeed;

  final DeviceCompatibilityHostApi _api;
  final Duration timeout;

  /// Last id handed to the host. Diagnostics and tests only.
  int get lastRequestIdForTest => _requestIdSeed;

  /// Reads the sanitized profile once.
  ///
  /// Throws [TimeoutException] when the host does not answer within [timeout],
  /// after asking the host to cancel that exact request. Throws
  /// [MissingPluginException] or [PlatformException] when the typed transport
  /// itself is unavailable, which the caller may treat as a fallback signal.
  Future<DeviceProfileDto?> query() async {
    final requestId = allocateRequestId();
    try {
      return await _api
          .getProfile(requestId, TypedBridgeContract.protocolVersion)
          .timeout(timeout);
    } on TimeoutException {
      unawaited(_cancelQuietly(requestId));
      rethrow;
    }
  }

  Future<void> _cancelQuietly(int requestId) async {
    try {
      await _api.cancelProfile(requestId);
    } catch (_) {
      // A failed cancel is not actionable: the wait is already over and the
      // host budget will discard the late result.
    }
  }
}
