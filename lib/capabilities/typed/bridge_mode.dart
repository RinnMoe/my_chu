import 'package:flutter/foundation.dart';

/// Compile-time transport choice for one bridged host service.
///
/// Profile and Release builds are pinned to [TypedBridgeMode.legacy] regardless
/// of any `--dart-define`, so a shipped binary never changes transport based on
/// build-time configuration. Only Debug builds default to the typed bridge,
/// which is where the adapter is exercised and rolled back if needed.
enum TypedBridgeMode { legacy, typed }

/// Public holidays switch ownership only in an explicitly opted-in Debug app.
const bool useKotlinPublicHolidays =
    kDebugMode && bool.fromEnvironment('MYCHU_KOTLIN_PUBLIC_HOLIDAYS');

/// Hybrid Flutter <-> CMP navigation switches on only in an explicitly opted-in
/// Debug build. Profile and Release always stay on pure Flutter navigation.
const bool useCmpHybridNavigation =
    kDebugMode && bool.fromEnvironment('MYCHU_CMP_HYBRID_NAV');

/// `--dart-define=MYCHU_BRIDGE_DEVICE_PROFILE=legacy|typed`
const String _deviceProfileSetting =
    String.fromEnvironment('MYCHU_BRIDGE_DEVICE_PROFILE');

/// `--dart-define=MYCHU_BRIDGE_TEMPORAL=legacy|typed`
const String _temporalSetting = String.fromEnvironment('MYCHU_BRIDGE_TEMPORAL');

/// Transport for the read-only device compatibility query.
///
/// Debug defaults to [TypedBridgeMode.typed]; `legacy` opts one service out
/// without touching the other.
const TypedBridgeMode deviceProfileBridgeMode = !kDebugMode
    ? TypedBridgeMode.legacy
    : _deviceProfileSetting == 'legacy'
    ? TypedBridgeMode.legacy
    : TypedBridgeMode.typed;

/// Transport for Kotlin -> Dart temporal change notifications.
const TypedBridgeMode temporalBridgeMode = !kDebugMode
    ? TypedBridgeMode.legacy
    : _temporalSetting == 'legacy'
    ? TypedBridgeMode.legacy
    : TypedBridgeMode.typed;
