import 'package:flutter/material.dart';

import '../capabilities/accounts/account_provider.dart';
import '../services/development_mode_service.dart';

export '../services/development_mode_service.dart' show DevelopmentFlag;

/// User-facing catalog categories. Values are host-defined;
/// Labels belong to the host so applications use consistent names.
enum AppCategory {
  learning,
  academic,
  campus,
  life,
  development,
  other,
  workshop,
}

extension AppCategoryLabel on AppCategory {
  String get label {
    switch (this) {
      case AppCategory.learning:
        return '学习';
      case AppCategory.academic:
        return '教务';
      case AppCategory.campus:
        return '校园';
      case AppCategory.life:
        return '生活';
      case AppCategory.development:
        return 'DEV';
      case AppCategory.other:
        return '其他';
      case AppCategory.workshop:
        return '创意工坊';
    }
  }
}

bool isCoreAppId(String id) => id.trim().toLowerCase().startsWith('core');

class AppMetadata {
  final String id;
  final String name;
  final String description;
  final int iconCodePoint;
  final AppCategory category;
  final bool removable;
  final bool defaultPinned;
  final bool showInNavigation;
  final String? navigationLabel;
  final DevelopmentFlag developmentFlag;
  // ignore: non_constant_identifier_names
  final String? BETA_DES;

  const AppMetadata({
    required this.id,
    required this.name,
    required this.description,
    required this.iconCodePoint,
    this.category = AppCategory.other,
    this.removable = true,
    this.defaultPinned = false,
    this.showInNavigation = false,
    this.navigationLabel,
    this.developmentFlag = DevelopmentFlag.dev,
    // ignore: non_constant_identifier_names
    this.BETA_DES,
  });

  IconData get icon {
    if (iconCodePoint == Icons.dashboard_customize_outlined.codePoint) {
      return Icons.dashboard_customize_outlined;
    }
    if (iconCodePoint == Icons.storefront_outlined.codePoint) {
      return Icons.storefront_outlined;
    }
    if (iconCodePoint == Icons.bug_report_outlined.codePoint) {
      return Icons.bug_report_outlined;
    }
    if (iconCodePoint == Icons.bluetooth_outlined.codePoint) {
      return Icons.bluetooth_outlined;
    }
    if (iconCodePoint == Icons.school_outlined.codePoint) {
      return Icons.school_outlined;
    }
    if (iconCodePoint == Icons.dashboard_outlined.codePoint) {
      return Icons.dashboard_outlined;
    }
    if (iconCodePoint == Icons.space_dashboard_outlined.codePoint) {
      return Icons.space_dashboard_outlined;
    }
    if (iconCodePoint == Icons.map_outlined.codePoint) {
      return Icons.map_outlined;
    }
    if (iconCodePoint == Icons.campaign_outlined.codePoint) {
      return Icons.campaign_outlined;
    }
    if (iconCodePoint == Icons.account_balance_wallet_outlined.codePoint) {
      return Icons.account_balance_wallet_outlined;
    }
    if (iconCodePoint == Icons.fitness_center_outlined.codePoint) {
      return Icons.fitness_center_outlined;
    }
    if (iconCodePoint == Icons.local_library_outlined.codePoint) {
      return Icons.local_library_outlined;
    }
    if (iconCodePoint == Icons.payment_outlined.codePoint) {
      return Icons.payment_outlined;
    }
    if (iconCodePoint == Icons.verified_outlined.codePoint) {
      return Icons.verified_outlined;
    }
    if (iconCodePoint == Icons.event_available_outlined.codePoint) {
      return Icons.event_available_outlined;
    }
    if (iconCodePoint == Icons.event_seat_outlined.codePoint) {
      return Icons.event_seat_outlined;
    }
    if (iconCodePoint == Icons.grade_outlined.codePoint) {
      return Icons.grade_outlined;
    }
    if (iconCodePoint == Icons.volunteer_activism_outlined.codePoint) {
      return Icons.volunteer_activism_outlined;
    }
    if (iconCodePoint == Icons.wifi_outlined.codePoint) {
      return Icons.wifi_outlined;
    }
    if (iconCodePoint == Icons.calendar_view_week_outlined.codePoint) {
      return Icons.calendar_view_week_outlined;
    }
    if (iconCodePoint == Icons.calendar_month_outlined.codePoint) {
      return Icons.calendar_month_outlined;
    }
    if (iconCodePoint == Icons.date_range_outlined.codePoint) {
      return Icons.date_range_outlined;
    }
    if (iconCodePoint == Icons.meeting_room_outlined.codePoint) {
      return Icons.meeting_room_outlined;
    }
    if (iconCodePoint == Icons.directions_bus_outlined.codePoint) {
      return Icons.directions_bus_outlined;
    }
    if (iconCodePoint == Icons.fact_check_outlined.codePoint) {
      return Icons.fact_check_outlined;
    }
    if (iconCodePoint == Icons.folder_open_outlined.codePoint) {
      return Icons.folder_open_outlined;
    }
    if (iconCodePoint == Icons.play_circle_outline.codePoint) {
      return Icons.play_circle_outline;
    }
    if (iconCodePoint == Icons.video_library_outlined.codePoint) {
      return Icons.video_library_outlined;
    }
    if (iconCodePoint == Icons.qr_code_2_outlined.codePoint) {
      return Icons.qr_code_2_outlined;
    }
    if (iconCodePoint == Icons.power_outlined.codePoint) {
      return Icons.power_outlined;
    }
    if (iconCodePoint == Icons.bolt_outlined.codePoint) {
      return Icons.bolt_outlined;
    }
    if (iconCodePoint == Icons.ev_station_outlined.codePoint) {
      return Icons.ev_station_outlined;
    }
    if (iconCodePoint == Icons.assignment_late_outlined.codePoint) {
      return Icons.assignment_late_outlined;
    }
    if (iconCodePoint == Icons.camera_alt_outlined.codePoint) {
      return Icons.camera_alt_outlined;
    }
    if (iconCodePoint == Icons.monitor_weight_outlined.codePoint) {
      return Icons.monitor_weight_outlined;
    }
    if (iconCodePoint == Icons.computer_outlined.codePoint) {
      return Icons.computer_outlined;
    }
    if (iconCodePoint == Icons.auto_awesome_outlined.codePoint) {
      return Icons.auto_awesome_outlined;
    }
    if (iconCodePoint == Icons.mail_outline.codePoint) {
      return Icons.mail_outline;
    }
    if (iconCodePoint == Icons.auto_stories_outlined.codePoint) {
      return Icons.auto_stories_outlined;
    }
    if (iconCodePoint == Icons.music_note_outlined.codePoint) {
      return Icons.music_note_outlined;
    }
    if (iconCodePoint == Icons.park_outlined.codePoint) {
      return Icons.park_outlined;
    }
    return Icons.extension_outlined;
  }

  bool get core => isCoreAppId(id);

  bool get requiresDev => developmentFlag == DevelopmentFlag.dev;

  bool get isBeta => developmentFlag == DevelopmentFlag.beta;

  /// Effective catalog category derived by the host.
  ///
  /// The DEV section is controlled only by the host-managed development flag.
  AppCategory get catalogCategory {
    if (requiresDev) return AppCategory.development;
    if (category == AppCategory.development) return AppCategory.other;
    return category;
  }
}

typedef AppOpenAction = Future<bool> Function(BuildContext context);

/// One selectable child entry inside an [AppDefinition.group].
class AppGroupEntry {
  final AppDefinition app;
  final String? label;

  const AppGroupEntry({required this.app, this.label});

  String get displayLabel =>
      (label != null && label!.trim().isNotEmpty) ? label! : app.metadata.name;
}

class AppDefinition {
  final AppMetadata metadata;
  final bool requiresCampusAccount;
  final bool retainsGuestShell;
  final WidgetBuilder? pageBuilder;
  final AppOpenAction? openAction;
  final List<AppGroupEntry> groupEntries;
  final AccountProvider? account;

  WidgetBuilder? get builder => pageBuilder;

  bool get isGroup => groupEntries.isNotEmpty;

  List<AppDefinition> get childApps => [
    for (final entry in groupEntries) entry.app,
  ];

  const AppDefinition({
    required this.metadata,
    this.requiresCampusAccount = true,
    this.retainsGuestShell = false,
    required WidgetBuilder builder,
    this.account,
  }) : pageBuilder = builder,
       openAction = null,
       groupEntries = const [];

  AppDefinition.action({
    required this.metadata,
    this.requiresCampusAccount = true,
    this.retainsGuestShell = false,
    required AppOpenAction action,
    this.account,
  }) : pageBuilder = null,
       openAction = action,
       groupEntries = const [] {
    if (metadata.showInNavigation) {
      throw ArgumentError.value(
        metadata.showInNavigation,
        'metadata.showInNavigation',
      );
    }
  }

  AppDefinition.group({
    required this.metadata,
    required List<AppGroupEntry> entries,
    this.account,
  }) : requiresCampusAccount = false,
       retainsGuestShell = false,
       pageBuilder = null,
       openAction = null,
       groupEntries = List<AppGroupEntry>.unmodifiable(entries) {
    if (metadata.showInNavigation) {
      throw ArgumentError.value(
        metadata.showInNavigation,
        'metadata.showInNavigation',
      );
    }
    if (entries.isEmpty) {
      throw ArgumentError.value(entries, 'entries', 'must not be empty');
    }
    if (entries.any((entry) => entry.app.isGroup)) {
      throw ArgumentError.value(
        entries,
        'entries',
        'nested groups are not supported',
      );
    }
  }
}
