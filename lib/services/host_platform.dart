import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb;

/// A normalized platform identity for shared host logic.
enum HostPlatform {
  android,
  web,
  other;

  /// The current runtime platform, normalized for host capabilities.
  static HostPlatform get current =>
      resolve(platformName: defaultTargetPlatform.name, isWeb: kIsWeb);

  /// Maps Flutter's platform name to the host identity.
  static HostPlatform resolve({
    required String platformName,
    required bool isWeb,
  }) {
    if (isWeb) return HostPlatform.web;
    switch (platformName.trim().toLowerCase()) {
      case 'android':
        return HostPlatform.android;
      case 'ios':
        // iOS/iPadOS support moved to a separate repository from 1.3.5. It is
        // intentionally not a supported host branch here, so no mobile-only
        // capability treats an iOS runtime as a working platform.
        return HostPlatform.other;
      default:
        return HostPlatform.other;
    }
  }
}
