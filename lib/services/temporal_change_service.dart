import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../capabilities/east8_time.dart';
import '../capabilities/typed/bridge_mode.dart';
import '../capabilities/typed/temporal_bridge.dart';
import '../capabilities/typed/typed_bridge.g.dart';

/// Publishes a local revision whenever the wall clock, date or timezone changes.
///
/// Two native transports can deliver that signal, and this class keeps both
/// listeners installed for the lifetime of the Dart isolate:
///
/// - the legacy `mychu/temporal_changes` method channel, installed first, and
/// - the typed `TemporalChangeFlutterApi` callback, installed by
///   [TemporalTypedBridge.start] immediately before the subscribe request.
///
/// The host dispatches each native broadcast over exactly one transport, so
/// keeping both handlers live can never duplicate a revision, and it is what
/// guarantees no gap while the host is still deciding. [temporalBridgeMode]
/// only decides whether the typed subscription is attempted at all; Profile and
/// Release builds never attempt it.
class TemporalChangeService with WidgetsBindingObserver {
  static const _channel = MethodChannel('mychu/temporal_changes');
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);
  static DateTime _lastDay = _day(east8Now());
  static Duration _lastOffset = DateTime.now().timeZoneOffset;
  static bool _initialized = false;
  static Timer? _midnightTimer;

  /// Overrides the typed transport in tests.
  @visibleForTesting
  static TemporalTypedBridge? debugTypedBridge;

  static TemporalTypedBridge? _typedBridge;

  static void initialize() {
    if (_initialized) return;
    _initialized = true;
    WidgetsBinding.instance.addObserver(TemporalChangeService());
    _scheduleMidnightTimer();
    // Legacy handler first and for good: before the host acknowledges a typed
    // subscription this is the only transport delivering events.
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'changed') _applyNativeChange();
    });
    unawaited(_startTypedBridge());
  }

  /// Attempts the typed handshake once per isolate.
  ///
  /// A `false` result simply means the host kept the legacy transport; nothing
  /// is detached, because a host that already chose typed must still find a live
  /// listener here.
  static Future<void> _startTypedBridge() async {
    if (temporalBridgeMode != TypedBridgeMode.typed) return;
    final bridge = debugTypedBridge ?? (_typedBridge ??= TemporalTypedBridge());
    _typedBridge = bridge;
    await bridge.start(_applyNativeChange);
  }

  /// One native broadcast, whichever transport carried it.
  ///
  /// The typed kind is not used: the revision is derived from the observed wall
  /// clock and offset, exactly as before RIN-26, so both transports stay
  /// behaviourally identical.
  static void _applyNativeChange([TemporalChangeKind? _]) {
    _publishIfChanged(force: true);
    _scheduleMidnightTimer();
  }

  @visibleForTesting
  static Future<TemporalSubscription> debugStartTypedBridge(
    TemporalTypedBridge bridge,
  ) {
    _typedBridge = bridge;
    return bridge.start(_applyNativeChange);
  }

  @visibleForTesting
  static void debugApplyNativeChange() => _applyNativeChange();

  @visibleForTesting
  static void resetForTest() {
    _initialized = false;
    _typedBridge = null;
    debugTypedBridge = null;
    _midnightTimer?.cancel();
    _midnightTimer = null;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _publishIfChanged();
      _scheduleMidnightTimer();
    }
  }

  static void _publishIfChanged({bool force = false}) {
    final day = _day(east8Now());
    final offset = DateTime.now().timeZoneOffset;
    if (!force && day == _lastDay && offset == _lastOffset) return;
    _lastDay = day;
    _lastOffset = offset;
    revision.value++;
  }

  /// Publishes a date revision even when the process remains alive overnight.
  ///
  /// The native temporal-change receiver covers device date/time changes, but
  /// a foreground Flutter process may not receive a platform broadcast at the
  /// normal midnight boundary.  This short-lived one-shot timer is only a
  /// local UI invalidation; it does not refresh network credentials or data.
  static void _scheduleMidnightTimer() {
    _midnightTimer?.cancel();
    final now = east8Now();
    final next = DateTime(now.year, now.month, now.day + 1);
    // `east8Now` is a wall-clock value, so convert both endpoints to UTC
    // instants before computing the delay. This keeps the timer correct on a
    // device whose local timezone crosses a DST transition overnight.
    final delay = east8WallClockToUtcInstant(next).difference(
      DateTime.now().toUtc(),
    );
    _midnightTimer = Timer(
      delay.isNegative || delay == Duration.zero
          ? const Duration(milliseconds: 1)
          : delay,
      () {
        _publishIfChanged(force: true);
        _scheduleMidnightTimer();
      },
    );
  }

  static DateTime _day(DateTime value) =>
      DateTime(value.year, value.month, value.day);
}
