import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../services/logging/logger.dart';
import '../../services/platform_compatibility_service.dart';
import '../public_holidays/public_holiday_models.dart';
import 'desktop_widget_models.dart';
import 'desktop_widget_preferences.dart';
import 'desktop_widget_projection.dart';

const desktopWidgetSettingsTargetToday = 'settings.desktop_widgets.today';
const desktopWidgetSettingsTargetUpcoming = 'settings.desktop_widgets.upcoming';
const desktopWidgetSettingsTargetWeek = 'settings.desktop_widgets.week';

enum DesktopWidgetKind {
  today('today'),
  upcoming('upcoming'),
  week('week');

  const DesktopWidgetKind(this.id);
  final String id;
}

DesktopWidgetKind? desktopWidgetKindFromId(String? id) {
  final normalized = id?.trim();
  for (final kind in DesktopWidgetKind.values) {
    if (kind.id == normalized) return kind;
  }
  return null;
}

DesktopWidgetKind? desktopWidgetSettingsKindForTargetId(String targetId) =>
    switch (targetId) {
      desktopWidgetSettingsTargetToday => DesktopWidgetKind.today,
      desktopWidgetSettingsTargetUpcoming => DesktopWidgetKind.upcoming,
      desktopWidgetSettingsTargetWeek => DesktopWidgetKind.week,
      _ => null,
    };

class DesktopWidgetBridge {
  static const _channel = MethodChannel('mychu/desktop_widgets');
  static bool _initialized = false;

  /// 快照发布在 Android 与 iOS（WidgetKit）上可用；偏好同步等其余通道仅 Android。
  static bool get isSupported =>
      PlatformCompatibilityService.isAndroid ||
      PlatformCompatibilityService.isIos;

  static void initialize() {
    if (_initialized || !PlatformCompatibilityService.isAndroid) return;
    _initialized = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'preferencesChanged') {
        await DesktopWidgetPreferencesStore.reloadFromHost();
        DesktopWidgetPreferences.revision.value++;
      }
    });
  }

  static Future<void> publish(DesktopWidgetSnapshotV1 snapshot) async {
    if (!isSupported) return;
    await _channel.invokeMethod<void>('publishSnapshot', {
      'snapshot': snapshot.encode(),
    });
  }

  static Future<bool> openWallpaperSettings({
    DesktopWidgetKind initialKind = DesktopWidgetKind.today,
  }) async {
    if (!PlatformCompatibilityService.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('openWallpaperSettings', {
            'initialKind': initialKind.id,
          }) ==
          true;
    } on MissingPluginException {
      return false;
    } on PlatformException catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      return false;
    }
  }

  static Future<void> notifyPreferencesChanged() async {
    if (!PlatformCompatibilityService.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('notifyPreferencesChanged');
    } on Object catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
    }
  }
}

/// Keeps native home-screen widgets in step with cached host data.
///
/// This never performs a campus request. Native widgets render the resulting
/// V1 value without starting Flutter in the widget process.
class DesktopWidgetSyncService {
  static PublicHolidayReadCancellation? _activeRefresh;
  static Timer? _holidayRetry;
  static const _holidayRetryDelay = Duration(milliseconds: 500);
  static bool _refreshAgain = false;
  static int _generation = 0;
  static int _clearingSchedule = 0;

  /// [DesktopWidgetSnapshotV1.signature] of the last successfully published
  /// payload. Rebuilding on every host revision used to rewrite the native
  /// snapshot and re-render both providers even when nothing had changed.
  static String? _publishedSignature;

  @visibleForTesting
  static Future<DesktopWidgetSnapshotV1> Function(
    PublicHolidayReadCancellation cancellation,
  )?
  debugBuildSnapshot;

  @visibleForTesting
  static void debugReset() {
    invalidateProjection();
    _clearingSchedule = 0;
    _publishedSignature = null;
    debugBuildSnapshot = null;
  }

  /// Releases the previous owner immediately, including any offline read.
  static void invalidateProjection() {
    _generation++;
    _activeRefresh?.cancel();
    _activeRefresh = null;
    _refreshAgain = false;
    _holidayRetry?.cancel();
    _holidayRetry = null;
  }

  static Future<void> refresh() async {
    _holidayRetry?.cancel();
    _holidayRetry = null;
    await _refresh(mayRetry: true);
  }

  static Future<void> _refresh({required bool mayRetry}) async {
    if (!DesktopWidgetBridge.isSupported || _clearingSchedule > 0) return;
    if (_activeRefresh != null) {
      _refreshAgain = true;
      return;
    }
    final active = PublicHolidayReadCancellation();
    final generation = _generation;
    _activeRefresh = active;
    try {
      do {
        _refreshAgain = false;
        try {
          final snapshot = await active.run(
            () =>
                debugBuildSnapshot?.call(active) ??
                DesktopWidgetProjectionService.forHost(
                  holidayCancellation: active,
                ).build(),
          );
          if (!identical(_activeRefresh, active)) return;
          final signature = snapshot.signature;
          if (signature == _publishedSignature) continue;
          await DesktopWidgetBridge.publish(snapshot);
          if (!identical(_activeRefresh, active)) return;
          _publishedSignature = signature;
        } on PublicHolidayReadCancelled {
          return;
        } on PublicHolidayReadDeferred {
          if (mayRetry && identical(_activeRefresh, active)) {
            _holidayRetry = Timer(_holidayRetryDelay, () {
              _holidayRetry = null;
              if (generation == _generation) {
                unawaited(_refresh(mayRetry: false));
              }
            });
          }
          return;
        } on Object catch (error, diagnosticStack) {
          if (!identical(_activeRefresh, active)) return;
          AppLogger.error(
            error,
            stackTrace: diagnosticStack,
            context: '桌面课表小组件同步失败 (${error.runtimeType})',
          );
        }
      } while (_refreshAgain);
    } finally {
      if (identical(_activeRefresh, active)) _activeRefresh = null;
    }
  }

  /// Replaces visible course data on logout.
  static Future<void> clearSchedule() async {
    if (!DesktopWidgetBridge.isSupported) return;
    invalidateProjection();
    _clearingSchedule++;
    try {
      final cleared = DesktopWidgetSnapshotV1(
        generatedAt: DateTime.now().toUtc(),
        schedule: DesktopWidgetScheduleV1(
          status: DesktopWidgetScheduleStatus.signedOut,
        ),
      );
      // Clearing is unconditional: the caller is asserting that the previous
      // identity's courses must disappear even if the payload looks unchanged.
      await DesktopWidgetBridge.publish(cleared);
      _publishedSignature = cleared.signature;
    } on Object catch (error, diagnosticStack) {
      AppLogger.error(
        error,
        stackTrace: diagnosticStack,
        context: '退出登录时清除桌面课表小组件失败 (${error.runtimeType})',
      );
    } finally {
      _clearingSchedule--;
    }
  }
}
