import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/logging/logger.dart';
import '../academic_schedule/academic_schedule_appearance.dart';

String normalizeDesktopWidgetPalette(String? value) {
  final normalized = value?.trim();
  if (normalized != null) {
    for (final palette in AcademicSchedulePalette.values) {
      if (palette.id == normalized) return palette.id;
    }
  }
  return AcademicSchedulePalette.classic.id;
}

double normalizeDesktopWidgetOpacity(Object? raw) =>
    raw is num && raw.isFinite ? raw.toDouble().clamp(0.0, 1.0) : 1.0;

/// Device-wide desktop widget appearance & behavior preferences.
@immutable
class DesktopWidgetPreferences {
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  /// Show Saturday and Sunday columns in the week schedule widget.
  final bool showWeekend;

  /// Show tomorrow's classes on the today widget once all classes today end.
  final bool showTomorrowWhenDone;

  /// Shared background surface opacity (`0.0` transparent .. `1.0` opaque).
  final double backgroundOpacity;

  /// Render desktop widgets without scrollable collections for OEM launcher compatibility.
  final bool compatibilityMode;

  const DesktopWidgetPreferences({
    this.showWeekend = true,
    this.showTomorrowWhenDone = true,
    this.backgroundOpacity = 1.0,
    this.compatibilityMode = false,
  });

  DesktopWidgetPreferences copyWith({
    bool? showWeekend,
    bool? showTomorrowWhenDone,
    double? backgroundOpacity,
    bool? compatibilityMode,
  }) => DesktopWidgetPreferences(
    showWeekend: showWeekend ?? this.showWeekend,
    showTomorrowWhenDone: showTomorrowWhenDone ?? this.showTomorrowWhenDone,
    backgroundOpacity: normalizeDesktopWidgetOpacity(
      backgroundOpacity ?? this.backgroundOpacity,
    ),
    compatibilityMode: compatibilityMode ?? this.compatibilityMode,
  );

  Map<String, Object?> toJson() => {
    'version': 2,
    'showWeekend': showWeekend,
    'showTomorrowWhenDone': showTomorrowWhenDone,
    'backgroundOpacity': backgroundOpacity,
    'compatibilityMode': compatibilityMode,
  };

  factory DesktopWidgetPreferences.fromJson(Map<String, dynamic> json) {
    final showWeekend = json['showWeekend'];
    final showTomorrowWhenDone = json['showTomorrowWhenDone'];
    final compatibilityMode = json['compatibilityMode'];
    return DesktopWidgetPreferences(
      showWeekend: showWeekend is bool ? showWeekend : true,
      showTomorrowWhenDone:
          showTomorrowWhenDone is bool ? showTomorrowWhenDone : true,
      backgroundOpacity: normalizeDesktopWidgetOpacity(
        json['backgroundOpacity'],
      ),
      compatibilityMode:
          compatibilityMode is bool ? compatibilityMode : false,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DesktopWidgetPreferences &&
          showWeekend == other.showWeekend &&
          showTomorrowWhenDone == other.showTomorrowWhenDone &&
          backgroundOpacity == other.backgroundOpacity &&
          compatibilityMode == other.compatibilityMode;

  @override
  int get hashCode => Object.hash(
    showWeekend,
    showTomorrowWhenDone,
    backgroundOpacity,
    compatibilityMode,
  );
}

class DesktopWidgetPreferencesStore {
  static const storageKey = 'preferences.v1.desktop_widgets';

  static Future<void> reloadFromHost() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
    } on Object catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
    }
  }

  static Future<DesktopWidgetPreferences> read() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(storageKey);
      if (raw == null || raw.isEmpty) {
        return const DesktopWidgetPreferences();
      }
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return DesktopWidgetPreferences.fromJson(decoded);
      }
    } on Object catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
    }
    return const DesktopWidgetPreferences();
  }

  static Future<void> save(DesktopWidgetPreferences value) async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setString(storageKey, jsonEncode(value.toJson()))) {
      throw StateError('desktop_widget_preferences_write_failed');
    }
    DesktopWidgetPreferences.revision.value++;
  }
}
