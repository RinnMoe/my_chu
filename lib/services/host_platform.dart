import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb;

/// A normalized platform identity for shared host logic.
enum HostPlatform {
  android,
  ios,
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
        return HostPlatform.ios;
      default:
        return HostPlatform.other;
    }
  }
}
