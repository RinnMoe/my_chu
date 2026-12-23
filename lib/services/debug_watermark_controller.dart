import 'package:flutter/foundation.dart';

import 'build_info.dart';

/// Controls runtime visibility of the non-release diagonal debug watermark.
///
/// The state is intentionally in-memory only so every cold start defaults to
/// showing the watermark.
class DebugWatermarkController {
  DebugWatermarkController({bool initialEnabled = true})
    : enabled = ValueNotifier<bool>(initialEnabled);

  /// Global controller shared by the root overlay and developer settings.
  static final DebugWatermarkController instance = DebugWatermarkController();

  /// Whether the current compilation mode supports the debug watermark.
  static bool get isSupported => !kReleaseMode;

  /// Reactive enabled state; defaults to `true` on every cold start.
  final ValueNotifier<bool> enabled;

  bool get isEnabled => enabled.value;

  void setEnabled(bool value) {
    if (enabled.value == value) return;
    enabled.value = value;
  }

  void reset() {
    enabled.value = true;
  }
}

/// Formats a compact, sanitized build identifier for the watermark subtitle.
String debugWatermarkSubtitleForBuildInfo(BuildInfo info) {
  final rawSha = info.gitSha.trim().replaceAll(
    RegExp(r'[^A-Za-z0-9._+:-]'),
    '_',
  );
  final sha = rawSha.isEmpty
      ? 'unknown'
      : (rawSha.length <= 12 ? rawSha : rawSha.substring(0, 12));
  return '${info.mode.name}/${info.channel.name} · $sha';
}
