import '../capabilities/host_login.dart';
import '../services/auth_service.dart';
import 'dart:async';

import 'package:flutter/material.dart';

import '../capabilities/academic_schedule/academic_schedule_capability.dart';
import '../pages/app_sheet.dart';
import '../services/remote_feature_policy/feature_access_guard.dart';
import '../widgets/campus_auth_boundary.dart';
import '../widgets/beta_feature_notice.dart';
import '../widgets/feature_access_notice.dart';
import '../widgets/feature_group_dialog.dart';
import '../services/navigation_layout_service.dart';
import '../services/root_navigation_service.dart';
import '../services/usage_analytics_service.dart';
import 'app.dart';
import 'app_registry.dart';
import 'app_route_tracker.dart';
import 'app_service.dart';

import '../services/logging/logger.dart';

/// Opens either a host-owned capability or a registered app by its stable ID.
Future<bool> openTargetId(
  BuildContext context,
  String targetId, {
  WidgetBuilder? appPageBuilder,
}) async {
  if (targetId == AcademicScheduleCapability.targetId) {
    RootNavigationService.selectTab(targetId);
    if (context.mounted) {
      Navigator.of(context).popUntil((route) => route.isFirst);
    }
    return true;
  }
  final app = AppRegistry.publishedById(targetId);
  if (app == null) return false;
  await openAppDefinition(context, app, pageBuilder: appPageBuilder);
  return true;
}

/// Opens an app after recording a successful launch.
///
/// Registered app launches converge here. Custom navigation tabs use
/// FeatureAccessHost directly; host capabilities and background work remain
/// outside this entry gate.
Future<void> openAppDefinition(
  BuildContext context,
  AppDefinition plugin, {
  WidgetBuilder? pageBuilder,
}) async {
  await _openAppDefinition(context, plugin, pageBuilder: pageBuilder);
}

Future<bool> _openAppDefinition(
  BuildContext context,
  AppDefinition plugin, {
  WidgetBuilder? pageBuilder,
  bool checkParentGroup = true,
}) async {
  if (!AppService.isVisibleInCurrentMode(plugin)) return false;
  if (!context.mounted) return false;

  if (checkParentGroup && !plugin.isGroup) {
    final parentGroup = AppRegistry.parentGroupOf(plugin.metadata.id);
    if (parentGroup != null) {
      if (!AppService.isVisibleInCurrentMode(parentGroup)) return false;
      final parentDecision = await FeatureAccessGuard.instance.decideForEntry(
        parentGroup,
      );
      if (!context.mounted) return false;
      if (!parentDecision.canLaunch) {
        await showFeatureUnavailableNotice(context, parentDecision);
        return false;
      }
    }
  }

  final decision = await FeatureAccessGuard.instance.decideForEntry(plugin);
  if (!context.mounted) return false;
  if (!decision.canLaunch) {
    await showFeatureUnavailableNotice(context, decision);
    return false;
  }
  if (plugin.metadata.isBeta &&
      !await acknowledgeBetaFeature(context, plugin.metadata)) {
    return false;
  }
  if (!context.mounted) return false;

  if (plugin.isGroup) {
    final visibleEntries = FeatureEntryVisibility.visibleGroupEntries(plugin);
    if (visibleEntries.isEmpty) return false;

    AppDefinition? selected;
    if (visibleEntries.length == 1) {
      selected = visibleEntries.single.app;
    } else {
      selected = await showFeatureGroupDialog(
        context,
        groupMetadata: plugin.metadata,
        entries: visibleEntries,
        onLongPress: (dialogContext, child) {
          unawaited(showAppDetailSheet(dialogContext, child));
        },
      );
    }
    if (selected == null || !context.mounted) return false;
    final launched = await _openAppDefinition(
      context,
      selected,
      checkParentGroup: false,
    );
    if (launched) {
      _recordAppUsage(plugin);
    }
    return launched;
  }

  final action = plugin.openAction;
  if (action != null) {
    if (plugin.requiresCampusAccount &&
        await AuthService.getCurrentAccount() == null) {
      if (!context.mounted || !await HostLogin.open(context)) return false;
      if (!context.mounted) return false;
    }
    if (!context.mounted) return false;
    // Login can outlive the initial decision while a foreground refresh applies.
    final executionDecision = FeatureAccessGuard.instance.decideForDefinition(
      plugin,
    );
    if (!executionDecision.canLaunch) {
      await showFeatureUnavailableNotice(context, executionDecision);
      return false;
    }
    var opened = false;
    try {
      opened = await action(context);
    } on Object catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      return false;
    }
    if (!opened) return false;
    _recordAppUsage(plugin);
    UsageAnalyticsService.recordFeatureOpened(plugin.metadata.id);
    return true;
  }

  final builder = pageBuilder ?? plugin.pageBuilder;
  if (builder == null) return false;

  // 已作为根底栏页面存在的应用直接切换，不再 Push 第二份页面。
  if (plugin.metadata.showInNavigation) {
    final layout = await NavigationLayoutService.read();
    if (!context.mounted) return false;
    if (layout.order.contains(plugin.metadata.id)) {
      RootNavigationService.selectTab(plugin.metadata.id);
      Navigator.of(context).popUntil((route) => route.isFirst);
      _recordAppUsage(plugin);
      return true;
    }
  }

  // 已有同名 Push 页面时回到该页面，避免重复创建 WebView。
  final existingRoute = AppRouteTracker.instance.routeFor(plugin.metadata.id);
  if (existingRoute != null) {
    final alreadyVisible = existingRoute.isCurrent;
    Navigator.of(context).popUntil((route) => route == existingRoute);
    _recordAppUsage(plugin);
    if (!alreadyVisible) {
      UsageAnalyticsService.recordFeatureOpened(plugin.metadata.id);
    }
    return true;
  }

  unawaited(
    Navigator.push(
      context,
      MaterialPageRoute(
        settings: RouteSettings(
          name: AppRouteTracker.routeNameFor(plugin.metadata.id),
        ),
        builder:
            (context) => FeatureAccessHost(
              featureId: plugin.metadata.id,
              child:
                  plugin.requiresCampusAccount
                      ? CampusAuthBoundary(
                        title: plugin.metadata.name,
                        retainGuestShell: plugin.retainsGuestShell,
                        builder: builder,
                      )
                      : builder(context),
            ),
      ),
    ),
  );
  _recordAppUsage(plugin);
  UsageAnalyticsService.recordFeatureOpened(plugin.metadata.id);
  return true;
}

void _recordAppUsage(AppDefinition plugin) {
  unawaited(
    AppService.recordUsage(plugin.metadata.id).then<void>(
      (_) {},
      onError: (Object diagnosticError, StackTrace diagnosticStack) {
        AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      },
    ),
  );
}
