import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../services/logging/logger.dart';
import 'typed_bridge.g.dart';
import 'typed_bridge_contract.dart';

/// Outcome of the one-shot typed subscription handshake.
///
/// Callers must keep [unconfirmed] and [legacy] apart: only [legacy] means the
/// host is known to be sending over the legacy channel. [unconfirmed] means the
/// question was never answered, so the host may already have switched to typed —
/// both listeners stay installed and the host's own choice remains authoritative.
enum TemporalSubscription {
  /// The host acknowledged the typed transport for this isolate.
  typed,

  /// The host answered `false`, or this build has no typed adapter at all.
  legacy,

  /// No answer was obtained; the host's transport is unknown.
  unconfirmed,
}

/// Dart side of the typed temporal-change subscription.
///
/// The handshake is deliberately one-shot and single-flight: this service starts
/// exactly once per Dart isolate, and a Dart isolate lives exactly as long as one
/// FlutterEngine, so there is nothing to re-arm or tear down mid-life.
///
/// Safety rules that make the switch point unambiguous:
///
/// - the typed listener is installed **before** the subscribe request is sent
///   ([start] does both), so no event can arrive in the gap between the
///   acknowledgement and handler installation;
/// - the legacy method channel handler stays installed for the whole isolate, so
///   both handlers can receive while the host decides. The host picks exactly one
///   transport per event, so keeping both installed can never duplicate an event
///   and never drops one while the decision is pending;
/// - there is no blind timeout. The host answers `subscribe` synchronously, and
///   a timeout would only guess at a transport the host may already have chosen;
///   a late `false` is not a failure to re-try, it is the answer;
/// - only a missing typed channel (Pigeon's `channel-error` /
///   [MissingPluginException]) or an explicit protocol rejection (`false`) reports
///   "not on the typed transport". Anything else leaves the host's choice alone.
class TemporalTypedBridge {
  TemporalTypedBridge({TemporalBridgeHostApi? host})
    : _host = host ?? TemporalBridgeHostApi();

  final TemporalBridgeHostApi _host;

  Future<TemporalSubscription>? _attempt;
  TemporalSubscription _subscription = TemporalSubscription.unconfirmed;
  void Function(TemporalChangeKind kind)? _onChange;
  _TemporalChangeHandler? _handler;

  /// True once the host acknowledged the typed transport for this isolate.
  ///
  /// Derived from [subscription] so there is exactly one source of truth.
  bool get isSubscribed => _subscription == TemporalSubscription.typed;

  /// Tri-state view of the handshake.
  ///
  /// Distinguishes "the host answered that it keeps the legacy channel" from
  /// "the host never answered", which a boolean cannot express.
  TemporalSubscription get subscription => _subscription;

  /// Installs the listener and asks the host to bind it.
  ///
  /// Idempotent and single-flight: repeated calls return the same attempt and
  /// never send a second `subscribe`.
  Future<TemporalSubscription> start(void Function(TemporalChangeKind kind) onKind) {
    _attach(onKind);
    return _attempt ??= _subscribeOnce();
  }

  void _attach(void Function(TemporalChangeKind kind) onKind) {
    _onChange = onKind;
    if (_handler != null) return;
    final handler = _TemporalChangeHandler(this);
    _handler = handler;
    TemporalChangeFlutterApi.setUp(handler);
  }

  Future<TemporalSubscription> _subscribeOnce() async {
    try {
      final acknowledged = await _host.subscribe(
        TypedBridgeContract.protocolVersion,
      );
      _subscription = acknowledged
          ? TemporalSubscription.typed
          : TemporalSubscription.legacy;
      return _subscription;
    } on MissingPluginException {
      // No typed adapter in this build: the legacy channel is the transport.
      _subscription = TemporalSubscription.legacy;
      return _subscription;
    } on PlatformException {
      // The host may already have bound the typed callback before the call
      // failed, and nothing forces it back. Report "unknown", never "legacy".
      _subscription = TemporalSubscription.unconfirmed;
      return _subscription;
    }
  }

  /// Routes one notification through the real handler boundary.
  ///
  /// Tests use this to prove that a listener failure stays local instead of
  /// escaping back to Kotlin as `PlatformException(message: e.toString())`.
  @visibleForTesting
  Future<void> debugDeliver(TemporalChangeKind kind) {
    return _handler?.onTemporalChange(kind) ?? Future<void>.value();
  }
}

/// Forwards one typed notification without ever throwing.
///
/// Pigeon's generated Dart handler converts an escaping exception into
/// `PlatformException(code: 'error', message: e.toString())` and sends it back to
/// Kotlin, so the listener boundary must contain every failure locally.
class _TemporalChangeHandler extends TemporalChangeFlutterApi {
  _TemporalChangeHandler(this._bridge);

  final TemporalTypedBridge _bridge;

  @override
  Future<void> onTemporalChange(TemporalChangeKind kind) async {
    try {
      _bridge._onChange?.call(kind);
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
    }
  }
}
