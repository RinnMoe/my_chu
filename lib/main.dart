import 'widgets/adaptive_feedback.dart';
import 'services/logging/runtime_error_reporter.dart';
import 'services/host_auth_state.dart';
import 'services/auth_service.dart';
import 'services/host_auth_coordinator.dart';
import 'services/tronclass_rollcall_store.dart';
import 'widgets/campus_auth_boundary.dart';
import 'dart:async';

import 'package:dynamic_color/dynamic_color.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_native_splash/flutter_native_splash.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

import 'capabilities/accounts/account_registry.dart';
import 'capabilities/time_reminder_registry.dart';
import 'capabilities/authenticated_web_view_capability.dart';
import 'pages/apps_page.dart';
import 'pages/desktop_widget_settings_page.dart';
import 'pages/home_page.dart';
import 'pages/profile_page.dart';
import 'pages/campus_settings_page.dart';
import 'capabilities/campus_map/campus_map_capability.dart';
import 'capabilities/academic_schedule/academic_schedule_capability.dart';
import 'capabilities/academic_schedule/academic_schedule_store.dart';
import 'capabilities/academic_schedule/recent_schedule_repository.dart';
import 'capabilities/academic_schedule/academic_schedule_alerts.dart';
import 'capabilities/desktop_widgets/desktop_widget_bridge.dart';
import 'capabilities/public_holidays/public_holiday_capability.dart';
import 'capabilities/desktop_widgets/desktop_widget_models.dart';
import 'capabilities/desktop_widgets/desktop_widget_preferences.dart';
import 'apps/app_registry.dart';
import 'apps/app_route_tracker.dart';
import 'apps/map_layer_catalog.dart';
import 'apps/app_service.dart';
import 'services/login_required_notifier.dart';
import 'services/logging/logger.dart';
import 'services/navigation_layout_service.dart';
import 'services/navigation_tab_presentation.dart';
import 'services/privacy_agreement_service.dart';
import 'services/usage_analytics_service.dart';
import 'services/time_reminder_service.dart';
import 'services/course_live_activity_service.dart';
import 'services/platform_compatibility_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'apps/portal_personal/portal_personal_page.dart';
import 'services/host_permission_service.dart';
import 'services/theme_service.dart';
import 'services/app_launch_service.dart';
import 'services/temporal_change_service.dart';
import 'services/root_navigation_service.dart';
import 'services/platform_environment.dart';
import 'services/campus_settings_service.dart';
import 'services/remote_feature_policy/feature_access_guard.dart';
import 'services/remote_feature_policy/remote_feature_policy_service.dart';
import 'services/guide_preferences.dart';
import 'services/onboarding_flow_service.dart';
import 'theme/app_palette.dart';
import 'theme/system_ui_style.dart';
import 'pages/app_update_prompts.dart';
import 'services/updates/app_update_service.dart';
import 'services/secure_storage_fallback.dart';
import 'pages/privacy_agreement_dialog.dart';
import 'pages/app_sheet.dart';
import 'pages/host_permission_purpose_overlay.dart';
import 'widgets/adaptive_navigation_item.dart';
import 'widgets/adaptive_root_navigation.dart';
import 'widgets/feature_access_notice.dart';
import 'widgets/beta_feature_notice.dart';
import 'widgets/adaptive_startup_splash.dart';
import 'widgets/root_destination_active_scope.dart';

void main() {
  runZonedGuarded(_bootstrap, RuntimeErrorReporter.handleZoneError);
}

@pragma('vm:entry-point')
void desktopWidgetSettingsMain(List<String> args) {
  final initialKind =
      desktopWidgetKindFromId(args.isNotEmpty ? args.first : null) ??
      DesktopWidgetKind.today;
  runZonedGuarded(
    () => _bootstrapDesktopWidgetSettings(initialKind: initialKind),
    RuntimeErrorReporter.handleZoneError,
  );
}

Future<void> _bootstrapDesktopWidgetSettings({
  DesktopWidgetKind initialKind = DesktopWidgetKind.today,
}) async {
  WidgetsFlutterBinding.ensureInitialized();
  if (PlatformCompatibilityService.isAndroid) {
    configureSystemUiAndroidSdkInt(
      await PlatformCompatibilityService.androidSdkInt(),
    );
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
  }
  await themePreferencesNotifier.initialize();
  runApp(
    LiquidGlassWidgets.wrap(
      child: MyApp(
        initialHome: DesktopWidgetSettingsPage(
          transparentWallpaperBackdrop: true,
          initialKind: initialKind,
        ),
      ),
      brightnessResolver: Theme.maybeBrightnessOf,
    ),
  );
}

Future<void> _bootstrap() async {
  final widgetsBinding = WidgetsFlutterBinding.ensureInitialized();
  RuntimeErrorReporter.install();
  await AppLogger.startHostErrors();
  await AppLogger.restoreCrashRecording();
  // 必须早于任何安全存储读写（会话迁移、账号恢复）。
  await SecureStorageFallback.ensureInstalled();
  if (PlatformCompatibilityService.isAndroid) {
    configureSystemUiAndroidSdkInt(
      await PlatformCompatibilityService.androidSdkInt(),
    );
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
  }
  // Plugin debug callbacks serialize complete navigation requests, including
  // CAS tickets and short-lived access-token URLs. MyCHU emits its own
  // credential-free WebView lifecycle logs instead.
  PlatformInAppWebViewController.debugLoggingSettings.enabled = false;
  FlutterNativeSplash.preserve(widgetsBinding: widgetsBinding);
  // 内置地图图层在启动阶段注册一次：与业务页面生命周期解耦，地图面板因此
  // 能发现用户从未打开过的 App 提供的图层。
  registerBuiltInMapLayers();
  registerTimeReminders();
  unawaited(
    TimeReminderService.initialize().catchError((
      Object error,
      StackTrace diagnosticStack,
    ) {
      AppLogger.error(
        error,
        stackTrace: diagnosticStack,
        context: '旧提醒清理失败 (${error.runtimeType})',
      );
    }),
  );
  unawaited(themePreferencesNotifier.initialize());
  unawaited(
    CourseLiveActivityService.initialize().catchError((
      Object error,
      StackTrace diagnosticStack,
    ) {
      AppLogger.error(
        error,
        stackTrace: diagnosticStack,
        context: '课程实时动态初始化失败 (${error.runtimeType})',
      );
    }),
  );
  unawaited(AppLaunchService.initialize());
  TemporalChangeService.initialize();
  DesktopWidgetBridge.initialize();
  runApp(
    // 玻璃控件按应用主题而不是系统明暗解析亮度：主题与系统设置不一致时，玻璃的
    // 阴影和描边不会消失。材质参数仍由 AppGlassMaterial 统一提供。
    LiquidGlassWidgets.wrap(
      child: const MyApp(),
      brightnessResolver: Theme.maybeBrightnessOf,
    ),
  );
}

class MyApp extends StatelessWidget {
  final Widget? initialHome;

  const MyApp({super.key, this.initialHome});

  @override
  Widget build(BuildContext context) {
    return DynamicColorBuilder(
      builder: (lightDynamic, darkDynamic) {
        return ValueListenableBuilder<ThemePreferences>(
          valueListenable: themePreferencesNotifier,
          builder: (context, preferences, _) {
            final useDynamicColors = preferences.useDynamicColors;
            return _buildMaterialApp(
              preferences,
              lightDynamic: useDynamicColors ? lightDynamic : null,
              darkDynamic: useDynamicColors ? darkDynamic : null,
            );
          },
        );
      },
    );
  }

  Widget _buildMaterialApp(
    ThemePreferences preferences, {
    ColorScheme? lightDynamic,
    ColorScheme? darkDynamic,
  }) {
    final pageTransitionsTheme = _buildPageTransitionsTheme(
      preferences.predictiveBackEnabled,
    );

    return MaterialApp(
      title: 'MyCHU',
      debugShowCheckedModeBanner: false,
      navigatorObservers: [AppRouteTracker.instance],
      builder: (context, child) {
        final theme = Theme.of(context);
        return AnnotatedRegion<SystemUiOverlayStyle>(
          value: appSystemUiOverlayStyleForTheme(theme),
          child: ScaffoldMessenger(child: child ?? const SizedBox.shrink()),
        );
      },
      themeMode: preferences.mode.materialThemeMode,
      theme: _buildTheme(
        Brightness.light,
        dynamicScheme: lightDynamic,
      ).copyWith(pageTransitionsTheme: pageTransitionsTheme),
      darkTheme: _buildTheme(
        Brightness.dark,
        dynamicScheme: darkDynamic,
      ).copyWith(pageTransitionsTheme: pageTransitionsTheme),
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      supportedLocales: const [Locale('zh'), Locale('en')],
      locale: const Locale('zh'),
      home: initialHome ?? const AppShell(),
    );
  }

  PageTransitionsTheme _buildPageTransitionsTheme(bool predictiveBackEnabled) {
    final androidBuilder =
        predictiveBackEnabled
            ? const PredictiveBackPageTransitionsBuilder()
            : const ZoomPageTransitionsBuilder();

    return PageTransitionsTheme(
      builders: {
        TargetPlatform.android: androidBuilder,
        TargetPlatform.windows: const ZoomPageTransitionsBuilder(),
        TargetPlatform.linux: const ZoomPageTransitionsBuilder(),
        TargetPlatform.fuchsia: const ZoomPageTransitionsBuilder(),
      },
    );
  }

  ThemeData _buildTheme(Brightness brightness, {ColorScheme? dynamicScheme}) {
    final scheme = resolveAppColorScheme(
      brightness,
      dynamicScheme: dynamicScheme,
      seedColor: themePreferencesNotifier.value.seedColor,
      pureBlack: themePreferencesNotifier.value.pureBlackEnabled,
    );

    return ThemeData(
      colorScheme: scheme,
      extensions: [AppSemanticColors.forBrightness(brightness)],
      useMaterial3: true,
      brightness: brightness,
      scaffoldBackgroundColor: scheme.surface,
      appBarTheme: AppBarTheme(
        centerTitle: false,
        backgroundColor: scheme.surface,
        foregroundColor: scheme.onSurface,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
      ),
      cardTheme: CardThemeData(
        color: scheme.surfaceContainer,
        elevation: 0,
        margin: EdgeInsets.zero,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        showDragHandle: true,
        backgroundColor: scheme.surfaceContainerLow,
        modalBarrierColor: Colors.black54,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
        ),
      ),
      listTileTheme: ListTileThemeData(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        iconColor: scheme.onSurfaceVariant,
        selectedTileColor: scheme.primaryContainer,
        selectedColor: scheme.onPrimaryContainer,
      ),
      chipTheme: const ChipThemeData(showCheckmark: false),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: scheme.surfaceContainerHigh,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 10,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: scheme.outlineVariant),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: scheme.outlineVariant),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: scheme.primary, width: 2),
        ),
      ),
      searchBarTheme: SearchBarThemeData(
        backgroundColor: WidgetStatePropertyAll(scheme.surfaceContainerHigh),
        elevation: const WidgetStatePropertyAll(0),
        shadowColor: const WidgetStatePropertyAll(Colors.transparent),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        overlayColor: WidgetStateProperty.resolveWith<Color?>((states) {
          if (states.contains(WidgetState.pressed)) {
            return scheme.primary.withValues(alpha: 0.12);
          }
          if (states.contains(WidgetState.hovered) ||
              states.contains(WidgetState.focused)) {
            return scheme.primary.withValues(alpha: 0.08);
          }
          return Colors.transparent;
        }),
        side: WidgetStateProperty.resolveWith<BorderSide?>((states) {
          if (states.contains(WidgetState.focused)) {
            return BorderSide(color: scheme.primary, width: 2);
          }
          return BorderSide(color: scheme.outlineVariant);
        }),
        shape: const WidgetStatePropertyAll<OutlinedBorder>(StadiumBorder()),
        padding: const WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: 16),
        ),
        hintStyle: WidgetStatePropertyAll(
          TextStyle(color: scheme.onSurfaceVariant),
        ),
        constraints: const BoxConstraints(minHeight: 56),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: scheme.surfaceContainer,
        indicatorColor: scheme.primaryContainer,
        labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
        indicatorShape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: scheme.inverseSurface,
        contentTextStyle: TextStyle(color: scheme.onInverseSurface),
        actionTextColor: scheme.inversePrimary,
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
      dividerTheme: DividerThemeData(
        color: scheme.outlineVariant,
        thickness: 1,
        space: 1,
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: scheme.primary,
          foregroundColor: scheme.onPrimary,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: scheme.primary,
          side: BorderSide(color: scheme.outline),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
      ),
      textSelectionTheme: TextSelectionThemeData(
        cursorColor: scheme.primary,
        selectionColor: scheme.primary.withValues(alpha: 0.16),
        selectionHandleColor: scheme.primary,
      ),
    );
  }
}

class AppShell extends StatefulWidget {
  const AppShell({super.key});

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  bool _ready = false;
  int _restoreGeneration = 0;

  @override
  void initState() {
    super.initState();
    LoginRequiredNotifier.addListener(_onLoginRequired);
    unawaited(_refresh());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) FlutterNativeSplash.remove();
    });
  }

  @override
  void dispose() {
    _restoreGeneration++;
    LoginRequiredNotifier.removeListener(_onLoginRequired);
    super.dispose();
  }

  void _onLoginRequired(String reason) {
    HostAuthCoordinator.requireLogin();
    LoginRequiredNotifier.markPromptDismissed();
  }

  Future<void> _refresh() async {
    final generation = ++_restoreGeneration;
    if (!await _requireLocalPrivacyAgreement(generation)) return;
    final glassAllowed = await PrivacyAgreementService.isAccepted();
    if (!mounted || generation != _restoreGeneration) return;
    if (glassAllowed) {
      await LiquidGlassWidgets.initialize(enablePerformanceMonitor: false);
    }
    if (!mounted || generation != _restoreGeneration) return;
    await HostAuthCoordinator.initialize();
    if (!mounted || generation != _restoreGeneration) return;
    setState(() => _ready = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || generation != _restoreGeneration) return;
      unawaited(UsageAnalyticsService.initializeIfEnabled());
      unawaited(HostAuthCoordinator.check());
      unawaited(AccountRegistry.restoreAll());
    });
  }

  /// 启动只做本地协议判定：随包/缓存正文加本地同意记录，不等待网络。
  ///
  /// 协议源不可用或本地正文损坏都不再阻断启动；受保护动作仍由
  /// [PrivacyAgreementService.isAccepted] 与各会话层门禁拦截。
  Future<bool> _requireLocalPrivacyAgreement(int generation) async {
    if (!mounted || generation != _restoreGeneration) return false;
    try {
      final document = await PrivacyAgreementService.prepareStartupLocal();
      if (document == null) return true;
      if (!mounted || generation != _restoreGeneration) return false;
      final acceptedVersion = await PrivacyAgreementService.acceptedVersion();
      if (!mounted || generation != _restoreGeneration) return false;
      final decision = await presentPrivacyAgreement(
        context,
        document,
        isUpdate: acceptedVersion > 0,
      );
      if (decision != PrivacyAgreementDecision.accepted) {
        await SystemNavigator.pop();
        return false;
      }
      await PrivacyAgreementService.accept(document);
      return true;
    } catch (error, diagnosticStack) {
      AppLogger.error(
        error,
        stackTrace: diagnosticStack,
        context: '隐私协议本地判定失败 (${error.runtimeType})',
      );
      return true;
    }
  }

  @override
  Widget build(BuildContext context) =>
      _ready ? MainScreen(onSignedOut: () {}) : const AdaptiveStartupSplash();
}

class MainScreen extends StatefulWidget {
  final VoidCallback onSignedOut;
  final DeviceFamily? deviceFamilyOverride;
  final WindowClass? windowClassOverride;

  const MainScreen({
    super.key,
    required this.onSignedOut,
    this.deviceFamilyOverride,
    this.windowClassOverride,
  });

  @override
  State<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends State<MainScreen> with WidgetsBindingObserver {
  List<_NavTab> _tabs = [];
  final Map<String, Widget?> _pages = {};
  String _currentKey = NavigationLayoutService.hostHomeKey;

  /// Destination the shell opened on this launch. Used for the first-run guide
  /// gate so a user-chosen launch page still receives it.
  String _launchKey = NavigationLayoutService.hostHomeKey;
  bool _currentTabInitialized = false;
  String? _accountKey;
  int _authContentRevision = HostAuthState.snapshot.value.contentRevision;
  bool _startupReady = false;
  bool _campusPromptRunning = false;
  bool _campusPromptAttempted = false;
  bool _onboardingFlowRunning = false;
  bool _onboardingFlowAttempted = false;
  Future<void>? _resumeSessionCheck;
  bool _wasBackgrounded = false;
  Timer? _featurePolicyTimer;
  Timer? _deferredBackgroundTimer;
  Timer? _updateCheckTimer;
  Timer? _reminderRefreshTimer;
  bool _rollcallRefreshPending = false;
  final GuidePreferences _guidePreferences = GuidePreferences();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    NavigationLayoutService.revision.addListener(_reloadTabs);
    HostAuthState.snapshot.addListener(_onAuthSnapshotChanged);
    appCatalogNotifier.addListener(_reloadTabs);
    RemoteFeaturePolicyService.instance.revision.addListener(_reloadTabs);
    AppLaunchService.revision.addListener(_handleAppLaunch);
    RootNavigationService.revision.addListener(_handleRootNavigationRequest);
    TemporalChangeService.revision.addListener(_handleTemporalChange);
    AcademicScheduleStore.revision.addListener(_syncDesktopWidgetSnapshot);
    AcademicScheduleDisplayPreferences.revision.addListener(
      _syncDesktopWidgetSnapshot,
    );
    CampusSettingsService.revision.addListener(_syncDesktopWidgetSnapshot);
    DesktopWidgetPreferences.revision.addListener(_syncDesktopWidgetSnapshot);
    RecentScheduleRepository.instance.revision.addListener(
      _onRecentScheduleChanged,
    );
    PublicHolidayCapability.globalRevision.addListener(
      _syncDesktopWidgetSnapshot,
    );
    unawaited(AppLaunchService.initialize());
    _reloadTabs();
    _handleAppLaunch();
    // 普通更新进入“选项”栏目，只有强制升级弹窗；公告仍由首页 Focus 加载。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      TronclassRollcallStore.instance.start();
      _syncDesktopWidgetSnapshot();
      _deferredBackgroundTimer = Timer(
        const Duration(milliseconds: 800),
        _startDeferredBackgroundWork,
      );
      unawaited(_requestStartupPermissions());
    });
  }

  /// 首帧后错峰启动后台任务，避免与首页数据争用网络与主线程。
  void _startDeferredBackgroundWork() {
    if (!mounted) return;
    unawaited(RecentScheduleRepository.instance.refresh(force: false));
    // Published safety policies are loaded after the first frame and refreshed
    // in the background; the delayed start keeps tab discovery off the cold path.
    unawaited(RemoteFeaturePolicyService.instance.start());
    final policyInterval =
        RemoteFeaturePolicyService.instance.config.refreshInterval;
    if (RemoteFeaturePolicyService.instance.isConfigured &&
        policyInterval > Duration.zero) {
      _featurePolicyTimer = Timer.periodic(
        policyInterval,
        (_) => unawaited(RemoteFeaturePolicyService.instance.refresh()),
      );
    }
  }

  Future<void> _requestStartupPermissions() async {
    if (!mounted) return;
    await hostPermissionService.requestInitialHomePermissions(
      presentPurpose:
          (purpose) => presentHostPermissionPurpose(context, purpose),
    );
    await _requestTimeReminderPermissions();
    if (!mounted) return;
    setState(() => _startupReady = true);
    _handleAppLaunch();
    // 首页稳定后再检查协议和应用更新，并重算提醒。
    _updateCheckTimer = Timer(const Duration(seconds: 2), () {
      unawaited(_checkStartupUpdates());
    });
    _reminderRefreshTimer = Timer(const Duration(seconds: 2), () async {
      if (!mounted) return;
      await TimeReminderService.refreshAll();
      if (!mounted) return;
      await CourseLiveActivityService.refreshForCurrentAccount();
    });
  }

  Future<void> _checkStartupUpdates() async {
    if (!mounted) return;
    final document = await PrivacyAgreementService.refreshInBackground();
    if (!mounted) return;
    if (document != null) {
      final decision = await presentPrivacyAgreement(
        context,
        document,
        isUpdate: true,
      );
      if (!mounted) return;
      if (decision != PrivacyAgreementDecision.accepted) {
        await SystemNavigator.pop();
        return;
      }
      await PrivacyAgreementService.accept(document);
    }
    if (!mounted) return;
    await presentAppUpdateCheck(context, forceRefresh: false);
  }

  bool _requestingReminderPermissions = false;
  Future<void> _requestTimeReminderPermissions() async {
    if (_requestingReminderPermissions) return;
    _requestingReminderPermissions = true;
    try {
      if (mounted &&
          await AuthService.getCurrentAccount() != null &&
          TimeReminderService.isSupported &&
          await PrivacyAgreementService.isAccepted()) {
        final prefs = await SharedPreferences.getInstance();
        if (prefs.getBool('time_reminders.v2.permission_prompted') != true) {
          await prefs.setBool('time_reminders.v2.permission_prompted', true);
          await hostPermissionService.requestNotificationPermission(
            presentPurpose:
                (purpose) => presentHostPermissionPurpose(context, purpose),
          );
          if (mounted &&
              PlatformCompatibilityService.isAndroid &&
              (await TimeReminderService.status()).notifications &&
              !(await TimeReminderService.status()).exact) {
            await PlatformCompatibilityService.openExactAlarmSettings();
          }
        }
      }
    } catch (error, diagnosticStack) {
      AppLogger.error(
        error,
        stackTrace: diagnosticStack,
        context: '时间提醒权限初始化失败 (${error.runtimeType})',
      );
    } finally {
      _requestingReminderPermissions = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    academicScheduleCapability.handleAppLifecycleState(state);
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _wasBackgrounded = true;
    }
    // The foreground-only boundary coordination must stop off-screen.
    if (state == AppLifecycleState.resumed) {
      CourseLiveActivityService.setForeground(true);
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.detached ||
        state == AppLifecycleState.hidden) {
      CourseLiveActivityService.setForeground(false);
    }
    if (state == AppLifecycleState.resumed && mounted) {
      if (_wasBackgrounded) _rollcallRefreshPending = true;
      _wasBackgrounded = false;
      _syncDesktopWidgetSnapshot();
      _restoreCampusSessionAfterResume();
      // Re-evaluate published safety policies; the service applies its own
      // foreground throttle and merges concurrent requests.
      unawaited(RemoteFeaturePolicyService.instance.refreshOnForeground());
      // Refresh local reminder candidates on a foreground opportunity.
      unawaited(TimeReminderService.refreshAll());
      // Course live activity shares the same local data contract; it only
      // re-coordinates a persisted plan or re-projects cached courses.
      unawaited(CourseLiveActivityService.refreshForCurrentAccount());
    }
  }

  void _restoreCampusSessionAfterResume() {
    if (_resumeSessionCheck != null) return;
    final check = _runCampusSessionRestoreAfterResume();
    _resumeSessionCheck = check;
    unawaited(
      check.whenComplete(() {
        if (identical(_resumeSessionCheck, check)) {
          _resumeSessionCheck = null;
        }
      }),
    );
  }

  Future<void> _runCampusSessionRestoreAfterResume() async {
    await HostAuthCoordinator.check();
    if (mounted && _rollcallRefreshPending) {
      _rollcallRefreshPending = false;
      unawaited(TronclassRollcallStore.instance.refresh());
    }
    if (mounted) AuthenticatedWebViewCapability.notifyAppResumed();
    if (mounted && !HostAuthState.snapshot.value.blocksRequests) {
      await RecentScheduleRepository.instance.refresh(force: false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    NavigationLayoutService.revision.removeListener(_reloadTabs);
    HostAuthState.snapshot.removeListener(_onAuthSnapshotChanged);
    appCatalogNotifier.removeListener(_reloadTabs);
    _featurePolicyTimer?.cancel();
    _deferredBackgroundTimer?.cancel();
    _updateCheckTimer?.cancel();
    _reminderRefreshTimer?.cancel();
    RemoteFeaturePolicyService.instance.revision.removeListener(_reloadTabs);
    AppLaunchService.revision.removeListener(_handleAppLaunch);
    RootNavigationService.revision.removeListener(_handleRootNavigationRequest);
    TemporalChangeService.revision.removeListener(_handleTemporalChange);
    AcademicScheduleStore.revision.removeListener(_syncDesktopWidgetSnapshot);
    AcademicScheduleDisplayPreferences.revision.removeListener(
      _syncDesktopWidgetSnapshot,
    );
    CampusSettingsService.revision.removeListener(_syncDesktopWidgetSnapshot);
    DesktopWidgetPreferences.revision.removeListener(
      _syncDesktopWidgetSnapshot,
    );
    RecentScheduleRepository.instance.revision.removeListener(
      _onRecentScheduleChanged,
    );
    PublicHolidayCapability.globalRevision.removeListener(
      _syncDesktopWidgetSnapshot,
    );
    DesktopWidgetSyncService.invalidateProjection();
    super.dispose();
  }

  void _handleTemporalChange() {
    if (mounted) setState(() {});
  }

  void _onRecentScheduleChanged() {
    if (!mounted) return;
    _syncDesktopWidgetSnapshot();
    unawaited(_refreshRecentAlerts());
  }

  Future<void> _refreshRecentAlerts() async {
    if (!await PrivacyAgreementService.isAccepted()) return;
    final key = (await AuthService.getCurrentAccount())?.accountKey;
    if (key == null || !mounted) return;
    if (!PlatformCompatibilityService.isAndroid) {
      await refreshRecentCourseAlerts(key);
    }
    // The same repository revision drives the course live activity, so no
    // second fetch flow is introduced. A course-data revision must bypass the
    // refresh coalescing window, otherwise a mid-window room change or a
    // cancellation would be dropped and the device would keep the old plan.
    await CourseLiveActivityService.refresh(key, force: true);
  }

  void _syncDesktopWidgetSnapshot() {
    unawaited(DesktopWidgetSyncService.refresh());
  }

  void _handleRootNavigationRequest() {
    if (_tabs.isEmpty) return;
    final pendingId = RootNavigationService.pendingTabId;
    final pendingTarget =
        pendingId == null
            ? null
            : _tabs.where((tab) => tab.key == pendingId).firstOrNull;
    if (pendingTarget == null) return;
    final targetId = RootNavigationService.takePendingTab();
    if (targetId == null || !mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final target = _tabs.where((tab) => tab.key == targetId).firstOrNull;
      if (target == null) return;
      setState(() {
        _pages[target.key] ??= target.builder(context);
        _recordTabEntry(target.key);
        _currentKey = target.key;
      });
    });
  }

  void _handleAppLaunch() {
    // Keep a cold-start request pending until the root protocol/auth shell is ready.
    if (!_startupReady ||
        HostAuthState.snapshot.value.status == HostAuthStatus.checking) {
      return;
    }
    final reminder = AppLaunchService.takePendingReminder();
    if (reminder != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_openTimeReminder(reminder));
      });
      return;
    }
    final courseLive = AppLaunchService.takePendingCourseLiveActivity();
    if (courseLive != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_openCourseLiveActivity(courseLive));
      });
      return;
    }
    final widgetRequest = AppLaunchService.takePendingWidgetLaunchRequest();
    if (widgetRequest != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_openDesktopWidgetTarget(widgetRequest));
      });
      return;
    }
    final targetId = AppLaunchService.takePendingTarget();
    if (targetId == null || !mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(openTargetId(context, targetId));
    });
  }

  Future<void> _openTimeReminder(Map payload) async {
    try {
      if (!await TimeReminderService.acceptsLaunch(payload) || !mounted) return;
      await openTargetId(
        context,
        payload['targetAppId'] as String,
        appPageBuilder:
            payload['category'] == 'deadline'
                ? (_) => const PortalPersonalPage(initialTabIndex: 1)
                : null,
      );
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      /* Invalid/stale notification must never navigate. */
    }
  }

  Future<void> _openDesktopWidgetTarget(String request) async {
    final launch = DesktopWidgetLaunchRequestV1.tryDecode(request);
    if (!mounted || launch == null) return;
    if (launch.targetId == AcademicScheduleCapability.targetId) {
      await openTargetId(context, launch.targetId);
      return;
    }
    // Older launcher RemoteViews can still hold a settings intent for MainActivity.
    final settingsKind = desktopWidgetSettingsKindForTargetId(launch.targetId);
    if (settingsKind == null) return;
    final opened = await DesktopWidgetBridge.openWallpaperSettings(
      initialKind: settingsKind,
    );
    if (!opened && mounted) {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => DesktopWidgetSettingsPage(initialKind: settingsKind),
        ),
      );
    }
  }

  /// A course activity tap waits for the protocol and authentication checks,
  /// then re-validates ownership, generation, the switch and the occurrence
  /// before opening the root 课表 tab.
  Future<void> _openCourseLiveActivity(Map payload) async {
    try {
      if (!await CourseLiveActivityService.acceptsLaunch(payload)) return;
      if (!mounted) return;
      await openTargetId(context, CourseLiveActivityService.targetAppId);
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      /* Invalid/stale notification must never navigate. */
    }
  }

  void _onAuthSnapshotChanged() {
    if (!mounted) return;
    _handleAppLaunch();
    final owner = HostAuthState.snapshot.value.accountKey;
    final ownerChanged = _accountKey != owner;
    final revision = HostAuthState.snapshot.value.contentRevision;
    final contentChanged = revision != _authContentRevision;
    _authContentRevision = revision;
    setState(() {
      if (_accountKey != owner) {
        for (final key in [
          NavigationLayoutService.hostHomeKey,
          NavigationLayoutService.hostProfileKey,
        ]) {
          _pages.remove(key);
          if (_currentKey == key) _pages[key] = _tabFor(key)?.builder(context);
        }
      }
      _accountKey = owner;
    });
    if (ownerChanged || contentChanged) {
      DesktopWidgetSyncService.invalidateProjection();
    }
    if ((ownerChanged || contentChanged) && owner != null) {
      _syncDesktopWidgetSnapshot();
      unawaited(RecentScheduleRepository.instance.refresh());
      unawaited(_requestTimeReminderPermissions());
      unawaited(TimeReminderService.refreshAll());
      unawaited(
        CourseLiveActivityService.refreshForCurrentAccount(force: true),
      );
    }
  }

  Future<void> _reloadTabs() async {
    final layout = await NavigationLayoutService.read();
    final tabs = <_NavTab>[];
    for (final key in NavigationLayoutService.resolveTabKeys(layout)) {
      final tab = _tabFor(key);
      if (tab != null) tabs.add(tab);
    }
    if (tabs.isEmpty) {
      tabs.addAll(_defaultTabs());
    }
    final availableKeys = tabs.map((tab) => tab.key);
    final launchKey = NavigationLayoutService.resolveStartKey(
      layout,
      availableKeys: availableKeys,
    );
    if (!mounted) return;
    setState(() {
      _accountKey = HostAuthState.snapshot.value.accountKey;
      _tabs = tabs;
      _launchKey = launchKey;
      if (!_currentTabInitialized) {
        // Cold start lands on the configured launch page; later layout,
        // catalog or policy changes must not move the user away.
        _recordTabEntry(launchKey);
        _currentKey = launchKey;
        _currentTabInitialized = true;
      } else if (!tabs.any((tab) => tab.key == _currentKey)) {
        _recordTabEntry(launchKey);
        _currentKey = launchKey;
      }
      // 启动时立即构建当前 Tab，避免底栏已出现但页面空白。
      final current = tabs.where((tab) => tab.key == _currentKey).firstOrNull;
      if (current != null) {
        _pages[_currentKey] ??= current.builder(context);
      }
    });
    _syncDesktopWidgetSnapshot();
    _handleRootNavigationRequest();
  }

  _NavTab? _tabFor(String key) {
    final presentation = NavigationTabPresentations.forKey(key);
    if (presentation == null) return null;
    final builder = _pageBuilderFor(key);
    if (builder == null) return null;
    return _NavTab(
      key: key,
      role: _navigationRoleFor(key),
      label: presentation.label,
      icon: presentation.icon,
      selectedIcon: presentation.selectedIcon,
      builder: builder,
    );
  }

  AdaptiveNavigationRole _navigationRoleFor(String key) {
    switch (key) {
      case NavigationLayoutService.hostHomeKey:
        return AdaptiveNavigationRole.home;
      case NavigationLayoutService.hostAppsKey:
        return AdaptiveNavigationRole.apps;
      case NavigationLayoutService.hostMapKey:
        return AdaptiveNavigationRole.map;
      case NavigationLayoutService.hostProfileKey:
        return AdaptiveNavigationRole.profile;
    }
    return AdaptiveNavigationRole.custom;
  }

  WidgetBuilder? _pageBuilderFor(String key) {
    switch (key) {
      case NavigationLayoutService.hostHomeKey:
        return (_) => HomePage(
          deviceFamilyOverride: widget.deviceFamilyOverride,
          windowClassOverride: widget.windowClassOverride,
        );
      case NavigationLayoutService.hostAppsKey:
        return (_) => const AppsPage();
      case NavigationLayoutService.hostMapKey:
        return (_) => campusMapCapability.createPage(asRootTab: true);
      case NavigationLayoutService.academicScheduleKey:
        return (_) => academicScheduleCapability.createPage();
      case NavigationLayoutService.hostProfileKey:
        return (_) => ProfilePage(onSignedOut: widget.onSignedOut);
    }
    final plugin = AppRegistry.publishedById(key);
    if (plugin != null &&
        plugin.metadata.showInNavigation &&
        !plugin.metadata.core &&
        plugin.pageBuilder != null &&
        AppService.isVisibleInCurrentMode(plugin) &&
        // Remote hiding only removes the runtime tab; the persisted navigation
        // layout keeps the user's choice so it returns when the policy does.
        FeatureEntryVisibility.isVisible(plugin)) {
      return (context) {
        final child =
            plugin.requiresCampusAccount
                ? CampusAuthBoundary(
                  title: plugin.metadata.name,
                  retainGuestShell: plugin.retainsGuestShell,
                  builder: plugin.pageBuilder!,
                )
                : plugin.pageBuilder!(context);
        return FeatureAccessHost(
          featureId: plugin.metadata.id,
          child:
              plugin.metadata.isBeta
                  ? BetaFeatureTab(metadata: plugin.metadata, child: child)
                  : child,
        );
      };
    }
    return null;
  }

  List<_NavTab> _defaultTabs() {
    return [
      for (final key in [
        NavigationLayoutService.hostHomeKey,
        NavigationLayoutService.hostAppsKey,
        NavigationLayoutService.academicScheduleKey,
        NavigationLayoutService.hostMapKey,
        NavigationLayoutService.hostProfileKey,
      ])
        if (_tabFor(key) case final tab?) tab,
    ];
  }

  void _recordTabEntry(String key) {
    if (key != _currentKey) UsageAnalyticsService.recordFeatureOpened(key);
  }

  void _selectTab(int index) {
    final tab = _tabs[index];
    setState(() {
      _pages[tab.key] ??= tab.builder(context);
      _recordTabEntry(tab.key);
      _currentKey = tab.key;
    });
  }

  int get _selectedIndex {
    if (_tabs.isEmpty) return 0;
    final index = _tabs.indexWhere((tab) => tab.key == _currentKey);
    return index < 0 ? 0 : index;
  }

  Widget _buildIndexedPages() {
    final selectedIndex = _selectedIndex;
    return IndexedStack(
      index: selectedIndex,
      children: [
        for (var index = 0; index < _tabs.length; index++)
          // Only the visible root destination may contribute navigation-bar
          // heroes. Inactive IndexedStack pages remain alive, but cannot be
          // mistaken for the source/destination when tabs change.
          HeroMode(
            enabled: index == selectedIndex,
            child: RootDestinationActiveScope(
              active: index == selectedIndex,
              child: KeyedSubtree(
                // Evict private root-page state immediately on owner changes.
                key: ValueKey(
                  _tabs[index].key == NavigationLayoutService.hostHomeKey ||
                          _tabs[index].key ==
                              NavigationLayoutService.hostProfileKey
                      ? '${_tabs[index].key}:${_accountKey ?? 'guest'}'
                      : _tabs[index].key,
                ),
                child: _pages[_tabs[index].key] ?? const SizedBox.shrink(),
              ),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_tabs.isEmpty) {
      return const AdaptiveLoadingState();
    }
    if (_startupReady && _currentKey == _launchKey) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_maybeStartOnboardingFlow());
      });
    }
    return ListenableBuilder(
      listenable: AppUpdateService.shared,
      child: _buildIndexedPages(),
      builder: (context, child) {
        final updateAvailable = AppUpdateService.shared.offer != null;
        // 选项页图标跟随宿主状态变化；其余页面使用各自的固定图标。
        final profileIcon = NavigationTabPresentations.profileIconFor(
          updateAvailable: updateAvailable,
          signedIn: _accountKey != null,
        );
        return AdaptiveRootNavigation(
          items: [
            for (final tab in _tabs)
              AdaptiveNavigationItem(
                role: tab.role,
                label: tab.label,
                icon:
                    tab.role == AdaptiveNavigationRole.profile
                        ? profileIcon
                        : tab.icon,
                selectedIcon:
                    tab.role == AdaptiveNavigationRole.profile
                        ? profileIcon
                        : tab.selectedIcon,
                badgeLabel:
                    tab.role == AdaptiveNavigationRole.profile &&
                            updateAvailable
                        ? '有可用更新'
                        : null,
              ),
          ],
          selectedIndex: _selectedIndex,
          onSelected: _selectTab,
          deviceFamilyOverride: widget.deviceFamilyOverride,
          windowClassOverride: widget.windowClassOverride,
          child: child!,
        );
      },
    );
  }

  bool get _canShowCampusPrompt =>
      mounted &&
      _startupReady &&
      _accountKey != null &&
      _currentKey == _launchKey &&
      (ModalRoute.of(context)?.isCurrent ?? true);

  Future<void> _maybeStartOnboardingFlow() async {
    if (_onboardingFlowAttempted ||
        _onboardingFlowRunning ||
        !_canShowCampusPrompt) {
      return;
    }
    _onboardingFlowAttempted = true;
    _onboardingFlowRunning = true;
    try {
      await _maybeShowCampusPrompt();
      if (!mounted || !_canShowCampusPrompt) return;
      final shouldShow = await _guidePreferences.shouldShowOnboardingFlow();
      if (!mounted || !shouldShow || !_canShowCampusPrompt) return;
      await OnboardingFlowService.start(
        includeSchedule: _tabs.any(
          (tab) => tab.key == NavigationLayoutService.academicScheduleKey,
        ),
      );
    } finally {
      _onboardingFlowRunning = false;
    }
  }

  Future<void> _maybeShowCampusPrompt() async {
    if (_campusPromptAttempted ||
        _campusPromptRunning ||
        !_canShowCampusPrompt) {
      return;
    }
    _campusPromptAttempted = true;
    _campusPromptRunning = true;
    try {
      final shouldShow = await _guidePreferences.shouldShowCampusPrompt();
      if (!mounted || !shouldShow || !_canShowCampusPrompt) return;
      final accountKey = _accountKey;
      if (accountKey == null) return;
      try {
        final storedCampus = await campusSettingsService.readStored();
        if (!mounted || !_canShowCampusPrompt) return;
        if (storedCampus == null) {
          await _showCampusSelection(accountKey);
        }
      } catch (diagnosticError, diagnosticStack) {
        AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
        // An unavailable campus store should not block the home screen.
      }
      await _guidePreferences.markCampusPromptSeen();
    } finally {
      _campusPromptRunning = false;
    }
  }

  Future<void> _showCampusSelection(String accountKey) async {
    Widget buildPanel(BuildContext dialogContext) {
      return CampusSelectionPanel(
        title: '选择常用校区',
        message: '焦点信息、课表上课时间和地图默认校区会根据校区设置变化。',
        note: '之后也可以在“选项 → 校区设置”中修改。',
        saveLabel: '保存并继续',
        skipLabel: '暂不设置',
        onSaved: (_) => Navigator.of(dialogContext).pop(),
        onSkipped: () => Navigator.of(dialogContext).pop(),
        onClosed: () => Navigator.of(dialogContext).maybePop(),
      );
    }

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder:
          (dialogContext) => Dialog(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minWidth: 280,
                maxWidth: 560,
                maxHeight: MediaQuery.sizeOf(dialogContext).height * 0.85,
              ),
              child: buildPanel(dialogContext),
            ),
          ),
    );
  }
}

class _NavTab {
  final String key;
  final AdaptiveNavigationRole role;
  final String label;
  final IconData icon;
  final IconData selectedIcon;
  final WidgetBuilder builder;

  const _NavTab({
    required this.key,
    required this.role,
    required this.label,
    required this.icon,
    required this.selectedIcon,
    required this.builder,
  });
}
