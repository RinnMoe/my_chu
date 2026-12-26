import '../widgets/app_bottom_sheet.dart';
import '../capabilities/academic_schedule/recent_schedule_repository.dart';
import '../services/host_auth_state.dart';
import 'package:mychu/widgets/campus_auth_refresh.dart';
import 'dart:async';

import 'package:flutter/material.dart';

import '../models/account.dart';
import '../apps/academic_calendar/academic_calendar_models.dart';
import '../apps/academic_calendar/academic_calendar_service.dart';
import '../apps/app.dart';
import '../apps/app_service.dart';
import '../apps/information_portal/information_portal_service.dart';
import '../apps/portal_notices/mobile_campus_notice_service.dart';
import '../services/portal_identity_service.dart';
import '../services/auth_service.dart';
import '../services/chaoxing/chaoxing_session.dart';
import '../services/chaoxing/library_seat_focus_source.dart';
import '../services/second_classroom/second_classroom_focus_source.dart';
import '../services/credential_sync_service.dart';
import '../services/home_layout_service.dart';
import '../services/home_focus_service.dart';
import '../services/mail/mail_session.dart';
import '../services/zhihuishu/zhihuishu_session.dart';
import '../services/tronclass_rollcall_store.dart';
import '../services/logging/logger.dart';
import '../services/weather_service.dart';
import '../services/campus_settings_service.dart';
import '../services/demo_data_service.dart';
import '../services/temporal_change_service.dart';
import '../services/platform_environment.dart';
import '../services/remote_feature_policy/feature_access_guard.dart';
import '../services/remote_feature_policy/remote_feature_policy_service.dart';
import '../capabilities/east8_time.dart';
import '../capabilities/dev_visibility.dart';
import '../capabilities/academic_schedule/academic_schedule_capability.dart';
import '../capabilities/academic_schedule/academic_schedule_store.dart';
import '../capabilities/desktop_widgets/desktop_widget_bridge.dart';
import '../capabilities/public_holidays/public_holidays.dart';
import '../capabilities/skeleton_block.dart';
import '../services/focus_sources.dart';
import 'focus_page.dart';
import 'home_focus_section.dart';
import 'app_sheet.dart';
import 'quick_apps_editor_sheet.dart';
import '../widgets/feature_icon_tile.dart';
import '../widgets/seasonal_home.dart';

const _quickAppsColumns = 4;
const _quickAppsSpacing = 12.0;
const _quickAppsRunSpacing = 16.0;

String _academicTeachingWeekLabel(String term, int week) => '$term · 第$week周';

double _quickAppItemWidth(double maxWidth, {int columns = _quickAppsColumns}) {
  return (maxWidth - _quickAppsSpacing * (columns - 1)) / columns;
}

class HomePage extends StatefulWidget {
  final DeviceFamily? deviceFamilyOverride;
  final WindowClass? windowClassOverride;
  final PublicHolidayProvider? publicHolidayProvider;

  const HomePage({
    super.key,

    this.deviceFamilyOverride,
    this.windowClassOverride,
    this.publicHolidayProvider,
  });

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with CampusAuthRefresh<HomePage> {
  @override
  Future<void> onCampusAuthChanged() => _load();

  Account? _account;
  List<AppDefinition> _quickAppCandidates = [];
  List<String> _recentIds = [];
  QuickAppsConfig _quickAppsConfig = const QuickAppsConfig();
  HomeFocusSnapshot? _homeFocus;
  bool _homeFocusLoading = true;
  int _bootstrapGeneration = 0;
  int _homeFocusGeneration = 0;
  int _weatherGeneration = 0;
  int _teachingWeekGeneration = 0;
  int _quickAppsGeneration = 0;
  bool _loading = true;
  bool _teachingWeekLoading = true;
  bool _weatherLoading = true;
  AcademicCalendarState? _academicCalendarState;
  CurrentTeachingWeek? get _teachingWeek =>
      _academicCalendarState?.teachingWeek;
  String? get _teachingWeekTerm {
    final state = _academicCalendarState;
    return state == null ? null : state.teachingWeek?.term ?? state.term;
  }

  int? get _teachingCalendarWeek =>
      _academicCalendarState?.teachingWeek?.week ??
      _academicCalendarState?.calendarWeek;
  bool get _isAcademicHoliday => _academicCalendarState?.isHoliday ?? false;
  WeatherInfo? _weather;
  WeatherReadCancellation? _weatherRead;
  Timer? _focusRefreshTimer;
  late final PublicHolidayProvider _publicHolidayProvider;
  PublicHolidayRevisionSource? _publicHolidayRevisionSource;

  @override
  void initState() {
    super.initState();
    unawaited(focusInbox.refresh());
    _publicHolidayProvider =
        widget.publicHolidayProvider ?? PublicHolidayCapability();
    final revisionSource = _publicHolidayProvider;
    if (revisionSource is PublicHolidayRevisionSource) {
      final source = revisionSource as PublicHolidayRevisionSource;
      _publicHolidayRevisionSource = source;
      source.revision.addListener(_onPublicHolidayRevision);
    }
    appCatalogNotifier.addListener(_onQuickAppsSourceChanged);
    RemoteFeaturePolicyService.instance.revision.addListener(
      _onQuickAppsSourceChanged,
    );
    HomeLayoutService.revision.addListener(_onQuickAppsSourceChanged);
    CredentialSyncService.statusNotifier.addListener(_onCredentialSyncChanged);
    MobileCampusNoticeService.noticesRevision.addListener(_onHomeFocusRevision);
    MailSession.instance.revision.addListener(_onHomeFocusRevision);
    ZhihuishuSession.instance.revision.addListener(_onHomeFocusRevision);
    ChaoxingSession.instance.revision.addListener(_onHomeFocusRevision);
    LibrarySeatFocusSource.instance.revision.addListener(_onHomeFocusRevision);
    SecondClassroomFocusSource.instance.revision.addListener(
      _onHomeFocusRevision,
    );
    CampusSettingsService.revision.addListener(_onCampusSettingsChanged);
    TemporalChangeService.revision.addListener(_onTemporalChange);
    RecentScheduleRepository.instance.revision.addListener(
      _onHomeFocusRevision,
    );
    TronclassRollcallStore.instance.addListener(_onRollcallChanged);
    DemoDataService.revision.addListener(_load);
    _load();
  }

  @override
  void dispose() {
    TronclassRollcallStore.instance.removeListener(_onRollcallChanged);
    _bootstrapGeneration++;
    _homeFocusGeneration++;
    _cancelWeatherRead();
    _weatherGeneration++;
    _teachingWeekGeneration++;
    _quickAppsGeneration++;
    _publicHolidayRevisionSource?.revision.removeListener(
      _onPublicHolidayRevision,
    );
    appCatalogNotifier.removeListener(_onQuickAppsSourceChanged);
    RemoteFeaturePolicyService.instance.revision.removeListener(
      _onQuickAppsSourceChanged,
    );
    HomeLayoutService.revision.removeListener(_onQuickAppsSourceChanged);
    CredentialSyncService.statusNotifier.removeListener(
      _onCredentialSyncChanged,
    );
    MobileCampusNoticeService.noticesRevision.removeListener(
      _onHomeFocusRevision,
    );
    MailSession.instance.revision.removeListener(_onHomeFocusRevision);
    ZhihuishuSession.instance.revision.removeListener(_onHomeFocusRevision);
    ChaoxingSession.instance.revision.removeListener(_onHomeFocusRevision);
    LibrarySeatFocusSource.instance.revision.removeListener(
      _onHomeFocusRevision,
    );
    SecondClassroomFocusSource.instance.revision.removeListener(
      _onHomeFocusRevision,
    );
    CampusSettingsService.revision.removeListener(_onCampusSettingsChanged);
    TemporalChangeService.revision.removeListener(_onTemporalChange);
    RecentScheduleRepository.instance.revision.removeListener(
      _onHomeFocusRevision,
    );
    DemoDataService.revision.removeListener(_load);
    _focusRefreshTimer?.cancel();
    if (widget.publicHolidayProvider == null) {
      final provider = _publicHolidayProvider;
      if (provider is PublicHolidayCapability) provider.close();
    }
    super.dispose();
  }

  void _onPublicHolidayRevision() {
    if (!mounted) return;
    unawaited(_loadHomeFocus(evaluateAlerts: false));
  }

  void _onHomeFocusRevision() {
    unawaited(_loadHomeFocus(evaluateAlerts: false));
  }

  void _onRollcallChanged() {
    if (mounted) setState(() {});
  }

  HomeFocusSnapshot? get _visibleHomeFocus {
    final rollcalls = TronclassRollcallStore.instance;
    if (_homeFocus == null &&
        rollcalls.items.isEmpty &&
        rollcalls.error == null) {
      return null;
    }
    return HomeFocusService.withRollcalls(
      _homeFocus ?? HomeFocusSnapshot(items: const [], fetchedAt: east8Now()),
      rollcalls.items,
      failed: rollcalls.error != null,
    );
  }

  void _onCampusSettingsChanged() {
    unawaited(_loadWeather());
  }

  void _onTemporalChange() {
    // The home page stays alive in the root IndexedStack, so a date change
    // must explicitly invalidate both the teaching-week header and Focus.
    unawaited(_refreshHomeForTemporalChange());
  }

  Future<void> _refreshHomeForTemporalChange() async {
    // Refresh the shared calendar first so the header and schedule module
    // render the same day and teaching week.
    await _refreshTeachingWeek(force: true);
    if (!mounted) return;
    await _loadHomeFocus(force: true, evaluateAlerts: false);
  }

  void _onCredentialSyncChanged() {
    // Credentials becoming ready changes the status projection, not the
    // freshness of weather, calendar or campus business data.
    if (mounted) setState(() {});
  }

  CredentialSyncState? _visibleCredentialSyncState(CredentialSyncState state) {
    if (_account == null ||
        state.accountKey != _account!.accountKey ||
        state.sessionRevision != AuthService.sessionRevision ||
        (!state.isSyncing && !state.hasError)) {
      return null;
    }
    return state;
  }

  bool _isCurrentRequest(int generation, int currentGeneration) {
    return mounted && generation == currentGeneration;
  }

  Future<void> _load() async {
    final generation = ++_bootstrapGeneration;
    late final int quickAppsGeneration;
    var accountChanged = false;
    try {
      final account =
          HostAuthState.snapshot.value.status == HostAuthStatus.storageError
              ? null
              : await AuthService.getCurrentAccount();
      if (!_isCurrentRequest(generation, _bootstrapGeneration)) {
        return;
      }
      final accountKey = account?.accountKey ?? 'anonymous';
      accountChanged = _account?.accountKey != account?.accountKey;
      if (accountChanged) {
        _focusRefreshTimer?.cancel();
        _focusRefreshTimer = null;
        _homeFocusGeneration++;
        _cancelWeatherRead();
        _weatherGeneration++;
        _teachingWeekGeneration++;
        setState(() {
          _account = account;
          _quickAppCandidates = [];
          _recentIds = [];
          _quickAppsConfig = const QuickAppsConfig();
          _homeFocus = null;
          _homeFocusLoading = true;
          _weather = null;
          _weatherLoading = true;
          _academicCalendarState = null;
          _teachingWeekLoading = true;
          _loading = true;
        });
      }
      quickAppsGeneration = ++_quickAppsGeneration;
      final projection = await AppService.loadQuickAppsProjection();
      if (!_isCurrentRequest(generation, _bootstrapGeneration) ||
          accountKey != (_account?.accountKey ?? 'anonymous')) {
        return;
      }
      setState(() {
        _account = account;
        if (quickAppsGeneration == _quickAppsGeneration) {
          _quickAppCandidates = projection.candidates;
          _quickAppsConfig = projection.config;
          _recentIds = projection.recentIds;
        }
        _loading = false;
      });
      // This bootstrap warm-up also evaluates account-scoped Portal Personal
      // alerts. Demo mode must not read a real account's personal data.
      if (!DemoDataService.instance.enabled) {
        unawaited(_preloadPortalPersonalData());
      }
      // 焦点、天气与教学周互不依赖：并行启动，避免教学周网络串行阻塞首屏内容。
      unawaited(_loadHomeFocus());
      unawaited(_loadWeather());
      if (account != null &&
          !PortalIdentityService.hasDisplayName(account.name)) {
        unawaited(_refreshAccountName());
      }
      await _refreshTeachingWeek();
      if (!_isCurrentRequest(generation, _bootstrapGeneration) ||
          accountKey != (_account?.accountKey ?? 'anonymous')) {
        return;
      }
    } catch (error, diagnosticStack) {
      AppLogger.error(error, stackTrace: diagnosticStack);
      if (!_isCurrentRequest(generation, _bootstrapGeneration)) {
        return;
      }
      AppLogger.error(error, stackTrace: StackTrace.current);
      setState(() {
        _loading = false;
        if (accountChanged) {
          _homeFocusLoading = false;
          _weatherLoading = false;
          _teachingWeekLoading = false;
        }
      });
    }
  }

  Future<void> _preloadPortalPersonalData() async {
    try {
      await PortalApiService().fetchPersonalData(background: true);
    } catch (error, diagnosticStack) {
      AppLogger.error(error, stackTrace: diagnosticStack);
      // 后台预热失败不阻塞首页；打开“个人数据”页时会自行重试。
      if (!mounted) return;
      AppLogger.error(error, stackTrace: StackTrace.current);
    }
  }

  Future<void> _loadHomeFocus({
    bool force = false,
    bool evaluateAlerts = true,
  }) async {
    final generation = ++_homeFocusGeneration;
    String? accountKey;
    if (mounted) setState(() => _homeFocusLoading = true);
    try {
      final account = await AuthService.getCurrentAccount();
      if (!_isCurrentRequest(generation, _homeFocusGeneration)) {
        return;
      }
      accountKey = account?.accountKey;
      if (accountKey == null) {
        setState(() {
          _homeFocus = HomeFocusSnapshot(items: [], fetchedAt: east8Now());
          _homeFocusLoading = false;
        });
        _focusRefreshTimer?.cancel();
        _focusRefreshTimer = null;
        return;
      }
      if (accountKey != (_account?.accountKey ?? 'anonymous')) return;
      final snapshot = await HomeFocusService(
        publicHolidayProvider: _publicHolidayProvider,
      ).load(accountKey, force: force, evaluateAlerts: evaluateAlerts);
      if (!_isCurrentRequest(generation, _homeFocusGeneration) ||
          accountKey != (_account?.accountKey ?? 'anonymous')) {
        return;
      }
      setState(() {
        _homeFocus = snapshot;
        _homeFocusLoading = false;
      });
      _scheduleFocusRefresh(snapshot.nextRefreshAt);
    } catch (error, diagnosticStack) {
      AppLogger.error(error, stackTrace: diagnosticStack);
      if (!_isCurrentRequest(generation, _homeFocusGeneration) ||
          (accountKey != null &&
              accountKey != (_account?.accountKey ?? 'anonymous'))) {
        return;
      }
      AppLogger.error(error, stackTrace: StackTrace.current);
      final previous = _homeFocus;
      setState(() {
        _homeFocus = HomeFocusSnapshot(
          items: previous?.items ?? const [],
          fetchedAt: previous?.fetchedAt ?? east8Now(),
          hasError: true,
          nextRefreshAt: previous?.nextRefreshAt,
        );
        _homeFocusLoading = false;
      });
    }
  }

  void _scheduleFocusRefresh(DateTime? nextRefreshAt) {
    _focusRefreshTimer?.cancel();
    _focusRefreshTimer = null;
    if (nextRefreshAt == null) return;
    final delay = nextRefreshAt.difference(east8Now());
    if (delay <= Duration.zero) {
      Timer.run(() {
        if (!mounted) return;
        unawaited(_loadHomeFocus(force: true, evaluateAlerts: false));
      });
      return;
    }
    _focusRefreshTimer = Timer(delay, () {
      _focusRefreshTimer = null;
      if (!mounted) return;
      unawaited(_loadHomeFocus(force: true, evaluateAlerts: false));
    });
  }

  Future<void> _refreshAll() async {
    await RecentScheduleRepository.instance.refresh();
    await Future.wait<void>([
      focusInbox.refresh(force: true),
      TronclassRollcallStore.instance.refresh(),
      _loadHomeFocus(force: true),
      _refreshTeachingWeek(),
      _loadWeather(),
      _reloadQuickAppsProjection(),
    ]);
  }

  void _onQuickAppsSourceChanged() {
    unawaited(_reloadQuickAppsProjection());
  }

  Future<void> _reloadQuickAppsProjection() async {
    final generation = ++_quickAppsGeneration;
    String? accountKey;
    try {
      final account = await AuthService.getCurrentAccount();
      if (!_isCurrentRequest(generation, _quickAppsGeneration)) {
        return;
      }
      accountKey = account?.accountKey ?? 'anonymous';
      if (accountKey != (_account?.accountKey ?? 'anonymous')) return;
      final projection = await AppService.loadQuickAppsProjection();
      if (!_isCurrentRequest(generation, _quickAppsGeneration) ||
          accountKey != (_account?.accountKey ?? 'anonymous')) {
        return;
      }
      setState(() {
        _quickAppCandidates = projection.candidates;
        _quickAppsConfig = projection.config;
        _recentIds = projection.recentIds;
      });
    } catch (error, diagnosticStack) {
      AppLogger.error(error, stackTrace: diagnosticStack);
      if (!_isCurrentRequest(generation, _quickAppsGeneration) ||
          (accountKey != null &&
              accountKey != (_account?.accountKey ?? 'anonymous'))) {
        return;
      }
      AppLogger.error(error, stackTrace: StackTrace.current);
    }
  }

  Future<void> _loadWeather() async {
    final generation = ++_weatherGeneration;
    _cancelWeatherRead();
    final read = WeatherReadCancellation();
    _weatherRead = read;
    String? accountKey;
    try {
      final account = await AuthService.getCurrentAccount();
      if (!_isCurrentRequest(generation, _weatherGeneration)) {
        return;
      }
      accountKey = account?.accountKey ?? 'anonymous';
      if (accountKey != (_account?.accountKey ?? 'anonymous')) return;
      if (mounted) setState(() => _weatherLoading = true);
      final campus = await campusSettingsService.selectedCampus();
      if (!_isCurrentRequest(generation, _weatherGeneration) ||
          accountKey != (_account?.accountKey ?? 'anonymous')) {
        return;
      }
      final center = campus?.initialCenter;
      if (campus == null || center == null) {
        setState(() {
          _weather = null;
          _weatherLoading = false;
        });
        return;
      }
      final weather = await WeatherService().fetchWeather(
        campusId: campus.campusId,
        city: campus.displayName,
        latitude: center.latitude,
        longitude: center.longitude,
        cancellation: read,
      );
      if (!_isCurrentRequest(generation, _weatherGeneration) ||
          !identical(_weatherRead, read) ||
          accountKey != (_account?.accountKey ?? 'anonymous')) {
        return;
      }
      _weatherRead = null;
      setState(() {
        _weatherLoading = false;
        _weather = weather;
      });
    } catch (error, diagnosticStack) {
      if (error is WeatherKmpException) {
        // The KMP pilot carries only finite codes. Never route its exception,
        // stack, URL or coordinates into the raw local diagnostic buffer.
        if (error.isCancellation ||
            !_isCurrentRequest(generation, _weatherGeneration) ||
            !identical(_weatherRead, read)) {
          return;
        }
        _weatherRead = null;
        if (mounted) setState(() => _weatherLoading = false);
        AppLogger.warn(
          '天气读取未完成（${error.reason.name}'
          '${error.httpStatus == null ? '' : '/HTTP ${error.httpStatus}'}）',
        );
        return;
      }
      AppLogger.error(error, stackTrace: diagnosticStack);
      if (!_isCurrentRequest(generation, _weatherGeneration) ||
          (accountKey != null &&
              accountKey != (_account?.accountKey ?? 'anonymous'))) {
        return;
      }
      setState(() => _weatherLoading = false);
      // 天气为非关键信息：获取失败时静默隐藏，下拉刷新会重试。
      AppLogger.error(error, stackTrace: StackTrace.current);
    }
  }

  void _cancelWeatherRead() {
    _weatherRead?.cancel();
    _weatherRead = null;
  }

  Future<void> _refreshTeachingWeek({bool force = false}) async {
    final generation = ++_teachingWeekGeneration;
    if (mounted) {
      setState(() {
        _teachingWeekLoading = true;
        _academicCalendarState = null;
      });
    }
    String? accountKey;
    try {
      final account = await AuthService.getCurrentAccount();
      if (!_isCurrentRequest(generation, _teachingWeekGeneration)) return;
      accountKey = account?.accountKey ?? 'anonymous';
      if (account == null) {
        setState(() => _teachingWeekLoading = false);
        return;
      }
      if (accountKey != (_account?.accountKey ?? 'anonymous')) {
        if (mounted && _isCurrentRequest(generation, _teachingWeekGeneration)) {
          setState(() => _teachingWeekLoading = false);
        }
        return;
      }
      final calendarService = AcademicCalendarService();
      final snapshot = await calendarService.fetchCurrentCalendarState(
        force: force,
      );
      if (!_isCurrentRequest(generation, _teachingWeekGeneration) ||
          accountKey != (_account?.accountKey ?? 'anonymous')) {
        return;
      }
      final schedule = await AcademicScheduleStore().readCachedCurrentSchedule(
        accountKey,
      );
      if (schedule != null && schedule.semesterLabel.trim().isNotEmpty) {
        try {
          await calendarService.ensureTermStartDateForSemester(
            schedule.semesterLabel,
          );
        } catch (error, diagnosticStack) {
          AppLogger.error(error, stackTrace: diagnosticStack);
        }
      }
      if (!_isCurrentRequest(generation, _teachingWeekGeneration) ||
          accountKey != (_account?.accountKey ?? 'anonymous')) {
        return;
      }
      setState(() {
        _teachingWeekLoading = false;
        _academicCalendarState = snapshot;
      });
      // The initial widget sync may run before the calendar and term directory
      // have finished loading. Publish again now that the schedule's date map
      // is available in the account-scoped cache.
      unawaited(DesktopWidgetSyncService.refresh());
    } catch (error, diagnosticStack) {
      AppLogger.error(error, stackTrace: diagnosticStack);
      if (!_isCurrentRequest(generation, _teachingWeekGeneration) ||
          (accountKey != null &&
              accountKey != (_account?.accountKey ?? 'anonymous'))) {
        return;
      }
      AppLogger.error(error, stackTrace: StackTrace.current);
      setState(() => _teachingWeekLoading = false);
    }
  }

  Future<void> _refreshAccountName() async {
    try {
      await PortalIdentityService.refreshAccountName();
    } catch (error, diagnosticStack) {
      AppLogger.error(error, stackTrace: diagnosticStack);
    }
  }

  String _dateLine() {
    final now = _academicCalendarState?.fetchedAt ?? east8Now();
    return '${now.month}月${now.day}日';
  }

  String _weekdayLine() {
    const weekdays = ['一', '二', '三', '四', '五', '六', '日'];
    final now = _academicCalendarState?.fetchedAt ?? east8Now();
    return '星期${weekdays[now.weekday - 1]}';
  }

  List<AppDefinition> _orderedQuickApps() {
    return FeatureEntryVisibility.filter(
      AppService.orderQuickApps(
        _quickAppCandidates,
        _recentIds,
        _quickAppsConfig,
      ),
    );
  }

  void _openApp(AppDefinition plugin) {
    openAppDefinition(context, plugin);
  }

  Future<void> _showQuickAppMenu(AppDefinition plugin) async {
    final metadata = plugin.metadata;
    if (!mounted) return;

    final action = await showAppBottomSheet<_QuickAppAction>(
      context: context,
      scrollBody: true,
      builder:
          (context) => SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ListTile(
                  leading: Icon(metadata.icon),
                  title: Row(
                    children: [
                      Expanded(child: Text(metadata.name)),
                      if (metadata.requiresDev) ...[
                        const SizedBox(width: 8),
                        const DevBadge(),
                      ],
                    ],
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.space_dashboard_outlined),
                  title: const Text('从焦点页移除'),
                  onTap:
                      () => Navigator.pop(
                        context,
                        _QuickAppAction.removeFromHome,
                      ),
                ),
                ListTile(
                  leading: const Icon(Icons.info_outline),
                  title: const Text('查看功能详情'),
                  onTap: () => Navigator.pop(context, _QuickAppAction.details),
                ),
              ],
            ),
          ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case _QuickAppAction.removeFromHome:
        await HomeLayoutService.removeQuickApp(metadata.id);
      case _QuickAppAction.details:
        await showAppDetailSheet(context, plugin);
    }
  }

  Future<void> _showQuickAppsEditor() async {
    await showQuickAppsEditorSheet(context);
  }

  /// 首页固定设计间距：Header → Focus 24~36、Focus → Quick Apps 32~48、
  /// Focus 为空时 Header → Quick Apps 36~56。页面不再把弹性间距塞进模块
  /// 之间，剩余空白自然留在内容之后。
  static const _headerToFocusGap = 28.0;
  static const _focusToAppsGap = 40.0;
  static const _emptyFocusToAppsGap = 44.0;

  Widget _buildHomeFocus() {
    return ValueListenableBuilder<CredentialSyncState>(
      valueListenable: CredentialSyncService.statusNotifier,
      builder: (_, syncState, __) {
        return KeyedSubtree(
          key: const ValueKey('home-focus'),
          child: HomeFocusSection(
            snapshot: _visibleHomeFocus,
            loading: _homeFocusLoading,
            credentialSyncState: _visibleCredentialSyncState(syncState),
            onRetry: () {
              unawaited(TronclassRollcallStore.instance.refresh());
              unawaited(_loadHomeFocus(force: true));
            },
          ),
        );
      },
    );
  }

  Widget _buildHomeBlocks({required List<AppDefinition> quickApps}) {
    if (_loading) return const _HomeActionsSkeleton();
    return KeyedSubtree(
      key: const ValueKey('home-blocks'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          academicScheduleCapability.createHomeModule(
            publicHolidayProvider: _publicHolidayProvider,
            calendarState: _academicCalendarState,
            calendarStateLoading: _teachingWeekLoading,
            onRetryCalendarState: () => _refreshTeachingWeek(force: true),
          ),
          if (_quickAppsConfig.enabled) ...[
            const SizedBox(height: 24),
            _QuickAppsSection(
              plugins: quickApps,
              onEdit: _showQuickAppsEditor,
              onTap: _openApp,
              onLongPress: _showQuickAppMenu,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildExpandedTabletHome({
    required List<AppDefinition> quickApps,

    required Widget header,
    required bool focusVisible,
  }) {
    final content = LayoutBuilder(
      builder: (context, constraints) {
        final schedule = academicScheduleCapability.createHomeModule(
          publicHolidayProvider: _publicHolidayProvider,
          calendarState: _academicCalendarState,
          calendarStateLoading: _teachingWeekLoading,
          onRetryCalendarState: () => _refreshTeachingWeek(force: true),
        );
        final actions = _QuickAppsSection(
          plugins: quickApps,
          onEdit: _showQuickAppsEditor,
          onTap: _openApp,
          onLongPress: _showQuickAppMenu,
        );
        final twoColumns =
            constraints.maxWidth - 40 >= 600 && _quickAppsConfig.enabled;
        final primary = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            header,
            const SizedBox(height: 20),
            if (focusVisible) ...[
              _buildHomeFocus(),
              const SizedBox(height: 20),
            ],
            if (_loading)
              const _HomeActionsSkeleton()
            else if (twoColumns)
              actions
            else
              schedule,
          ],
        );
        return Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
          child:
              twoColumns
                  ? Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(flex: 3, child: primary),
                      const SizedBox(width: 20),
                      Expanded(flex: 2, child: schedule),
                    ],
                  )
                  : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      primary,
                      if (_quickAppsConfig.enabled && !_loading) ...[
                        const SizedBox(height: 20),
                        actions,
                      ],
                    ],
                  ),
        );
      },
    );
    final scrollView = CustomScrollView(
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [SliverToBoxAdapter(child: content)],
    );
    final safeContent = SafeArea(bottom: false, child: scrollView);

    return Scaffold(
      body: RefreshIndicator(onRefresh: _refreshAll, child: safeContent),
    );
  }

  @override
  Widget build(BuildContext context) => SeasonalHome(builder: _buildHome);

  Widget _buildHome(BuildContext context, String greeting) {
    final quickApps = _orderedQuickApps();
    final credentialSyncVisible =
        _visibleCredentialSyncState(
          CredentialSyncService.statusNotifier.value,
        ) !=
        null;
    final focusVisible =
        _homeFocusLoading ||
        (_visibleHomeFocus?.items.isNotEmpty ?? false) ||
        TronclassRollcallStore.instance.error != null ||
        credentialSyncVisible;
    // 玻璃底栏浮在内容上，滚动留白跟随底栏高度，避免最后一项被遮住。
    final bottomInset = MediaQuery.paddingOf(context).bottom;

    final slivers = <Widget>[
      SliverPadding(
        padding: EdgeInsets.fromLTRB(16, 16, 16, 64 + bottomInset),
        sliver: SliverList.list(
          children: [
            _GreetingHeader(
              title: greeting,
              subtitle: _dateLine(),
              weekday: _weekdayLine(),
              teachingWeek: _teachingWeek,
              teachingWeekTerm: _teachingWeekTerm,
              teachingCalendarWeek: _teachingCalendarWeek,
              isAcademicHoliday: _isAcademicHoliday,
              weather: _weather,
              teachingWeekLoading: _teachingWeekLoading,
              weatherLoading: _weatherLoading,
            ),
            SizedBox(
              height: focusVisible ? _headerToFocusGap : _emptyFocusToAppsGap,
            ),
            _buildHomeFocus(),
            if (focusVisible) const SizedBox(height: _focusToAppsGap),
            _buildHomeBlocks(quickApps: quickApps),
          ],
        ),
      ),
    ];
    final scrollView = CustomScrollView(
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [...slivers],
    );
    final content = SafeArea(
      bottom: false,
      child: RefreshIndicator(onRefresh: _refreshAll, child: scrollView),
    );
    final environment = PlatformEnvironment.fromContext(
      context,

      deviceFamilyOverride: widget.deviceFamilyOverride,
      windowClassOverride: widget.windowClassOverride,
    );
    if (environment.deviceFamily == DeviceFamily.tablet &&
        environment.windowClass.isAtLeastMedium) {
      return _buildExpandedTabletHome(
        quickApps: quickApps,

        header: _GreetingHeader(
          title: greeting,
          subtitle: _dateLine(),
          weekday: _weekdayLine(),
          teachingWeek: _teachingWeek,
          teachingWeekTerm: _teachingWeekTerm,
          teachingCalendarWeek: _teachingCalendarWeek,
          isAcademicHoliday: _isAcademicHoliday,
          weather: _weather,
          teachingWeekLoading: _teachingWeekLoading,
          weatherLoading: _weatherLoading,
        ),
        focusVisible: focusVisible,
      );
    }

    return Scaffold(body: content);
  }
}

enum _QuickAppAction { removeFromHome, details }

class _GreetingHeader extends StatelessWidget {
  final String title;
  final String subtitle;
  final String weekday;
  final CurrentTeachingWeek? teachingWeek;
  final String? teachingWeekTerm;
  final int? teachingCalendarWeek;
  final bool isAcademicHoliday;
  final WeatherInfo? weather;
  final bool teachingWeekLoading;
  final bool weatherLoading;

  const _GreetingHeader({
    required this.title,
    required this.subtitle,
    required this.weekday,
    this.teachingWeek,
    this.teachingWeekTerm,
    this.teachingCalendarWeek,
    this.isAcademicHoliday = false,
    this.weather,
    this.teachingWeekLoading = false,
    this.weatherLoading = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final currentWeek = teachingWeek;
    // 板块一不渲染卡片容器：问候区与页面背景一体，只靠字号与间距表达层级。
    final row = Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.w800,
                  height: 1.15,
                ),
              ),
              const SizedBox(height: 10),
              if (currentWeek == null && teachingWeekLoading)
                _TeachingWeekLoadingLines(
                  dateLine: subtitle,
                  weekday: weekday,
                  weather: weather,
                  weatherLoading: weatherLoading,
                )
              else if (currentWeek == null && isAcademicHoliday)
                _AcademicHolidayLines(
                  dateLine: subtitle,
                  weekday: weekday,
                  term: teachingWeekTerm,
                  week: teachingCalendarWeek,
                  weather: weather,
                  weatherLoading: weatherLoading,
                )
              else if (currentWeek == null)
                _SubtitleRow(
                  text: subtitle,
                  weekday: weekday,
                  weather: weather,
                  weatherLoading: weatherLoading,
                )
              else
                CurrentTeachingWeekLines(
                  dateLine: subtitle,
                  weekday: weekday,
                  teachingWeek: currentWeek,
                  weather: weather,
                  weatherLoading: weatherLoading,
                ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        FocusBell(inbox: focusInbox),
      ],
    );

    return Padding(padding: const EdgeInsets.fromLTRB(4, 6, 4, 0), child: row);
  }
}

/// Renders the date and the current teaching week on separate lines.
class CurrentTeachingWeekLines extends StatelessWidget {
  final String dateLine;
  final String weekday;
  final CurrentTeachingWeek teachingWeek;
  final WeatherInfo? weather;
  final bool weatherLoading;

  const CurrentTeachingWeekLines({
    super.key,
    required this.dateLine,
    required this.weekday,
    required this.teachingWeek,
    this.weather,
    this.weatherLoading = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    final style = theme.textTheme.bodyMedium?.copyWith(color: muted);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 2,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text('$dateLine $weekday', style: style),
            if (weather != null) _WeatherText(weather: weather!),
            if (weather == null && weatherLoading)
              const SkeletonBlock(width: 72, height: 14),
          ],
        ),
        const SizedBox(height: 2),
        Text(
          _academicTeachingWeekLabel(teachingWeek.term, teachingWeek.week),
          style: style,
        ),
      ],
    );
  }
}

class _AcademicHolidayLines extends StatelessWidget {
  final String dateLine;
  final String weekday;
  final String? term;
  final int? week;
  final WeatherInfo? weather;
  final bool weatherLoading;

  const _AcademicHolidayLines({
    required this.dateLine,
    required this.weekday,
    this.term,
    this.week,
    this.weather,
    this.weatherLoading = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    final style = theme.textTheme.bodyMedium?.copyWith(color: muted);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 2,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text('$dateLine $weekday', style: style),
            if (weather != null) _WeatherText(weather: weather!),
            if (weather == null && weatherLoading)
              const SkeletonBlock(width: 72, height: 14),
          ],
        ),
        if (term != null && week != null) ...[
          const SizedBox(height: 2),
          Text(_academicTeachingWeekLabel(term!, week!), style: style),
        ],
      ],
    );
  }
}

class _SubtitleRow extends StatelessWidget {
  final String text;
  final String weekday;
  final WeatherInfo? weather;
  final bool weatherLoading;

  const _SubtitleRow({
    required this.text,
    required this.weekday,
    this.weather,
    this.weatherLoading = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    return Wrap(
      spacing: 8,
      runSpacing: 2,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          '$text $weekday',
          style: theme.textTheme.bodyMedium?.copyWith(color: muted),
        ),
        if (weather != null) _WeatherText(weather: weather!),
        if (weather == null && weatherLoading)
          const SkeletonBlock(width: 72, height: 14),
      ],
    );
  }
}

class _TeachingWeekLoadingLines extends StatelessWidget {
  final String dateLine;
  final String weekday;
  final WeatherInfo? weather;
  final bool weatherLoading;

  const _TeachingWeekLoadingLines({
    required this.dateLine,
    required this.weekday,
    this.weather,
    this.weatherLoading = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    final style = theme.textTheme.bodyMedium?.copyWith(color: muted);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 2,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text('$dateLine $weekday', style: style),
            if (weather != null) _WeatherText(weather: weather!),
            if (weather == null && weatherLoading)
              const SkeletonBlock(width: 72, height: 14),
          ],
        ),
        const SizedBox(height: 2),
        const SkeletonBlock(width: 140, height: 14),
      ],
    );
  }
}

class _WeatherText extends StatelessWidget {
  final WeatherInfo weather;

  const _WeatherText({required this.weather});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '${_weatherCampusLabel(weather.city)} · '
          '${weather.temperatureLabel} · ${weather.label}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: colors.onSurfaceVariant,
          ),
        ),
        const SizedBox(width: 5),
        Icon(
          _weatherIcon(weather.weatherCode),
          size: 16,
          color: colors.onSurfaceVariant,
        ),
      ],
    );
  }
}

String _weatherCampusLabel(String displayName) {
  switch (displayName) {
    case '渭水校区':
      return '渭水';
    case '校本部':
      return '本部';
    case '雁塔校区':
      return '雁塔';
    case '小寨校区':
      return '小寨';
    default:
      return displayName;
  }
}

IconData _weatherIcon(int code) {
  if (code == 0 || code == 1) return Icons.wb_sunny_outlined;
  if (code == 2 || code == 3) return Icons.wb_cloudy_outlined;
  if (code == 45 || code == 48) return Icons.cloud_outlined;
  if (code >= 95) return Icons.thunderstorm_outlined;
  if ((code >= 51 && code <= 57) ||
      (code >= 61 && code <= 67) ||
      (code >= 80 && code <= 82)) {
    return Icons.umbrella_outlined;
  }
  if ((code >= 71 && code <= 77) || code == 85 || code == 86) {
    return Icons.ac_unit;
  }
  return Icons.thermostat;
}

class _QuickAppsSection extends StatelessWidget {
  final List<AppDefinition> plugins;
  final VoidCallback onEdit;
  final ValueChanged<AppDefinition> onTap;
  final ValueChanged<AppDefinition> onLongPress;

  const _QuickAppsSection({
    required this.plugins,
    required this.onEdit,
    required this.onTap,
    required this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '常用功能',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              TextButton(
                onPressed: onEdit,
                style: TextButton.styleFrom(
                  foregroundColor: theme.colorScheme.onSurfaceVariant,
                  textStyle: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w500,
                  ),
                  minimumSize: const Size(44, 44),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                child: const Text('编辑'),
              ),
            ],
          ),
        ),
        const SizedBox(height: 4),
        _QuickAppsGrid(
          plugins: plugins,
          onTap: onTap,
          onLongPress: onLongPress,
        ),
      ],
    );
  }
}

class _QuickAppsGrid extends StatelessWidget {
  final List<AppDefinition> plugins;
  final ValueChanged<AppDefinition> onTap;
  final ValueChanged<AppDefinition> onLongPress;

  const _QuickAppsGrid({
    required this.plugins,
    required this.onTap,
    required this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    if (plugins.isEmpty) return const _EmptyQuickApps();
    // 左对齐 + 4 列等分 item 宽度；常规手机宽度下每行 4 项，不足 4 项不拉满。
    return LayoutBuilder(
      builder: (context, constraints) {
        final tablet =
            PlatformEnvironment.fromContext(context).deviceFamily ==
            DeviceFamily.tablet;
        final columns =
            tablet
                ? ((constraints.maxWidth + _quickAppsSpacing) / 84)
                    .floor()
                    .clamp(2, _quickAppsColumns)
                : _quickAppsColumns;
        final itemWidth = _quickAppItemWidth(
          constraints.maxWidth,
          columns: columns,
        );
        return Wrap(
          spacing: _quickAppsSpacing,
          runSpacing: _quickAppsRunSpacing,
          children: [
            for (final plugin in plugins)
              SizedBox(
                width: itemWidth,
                child: _QuickAppTile(
                  plugin: plugin,
                  onTap: () => onTap(plugin),
                  onLongPress: () => onLongPress(plugin),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _QuickAppTile extends StatelessWidget {
  final AppDefinition plugin;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  const _QuickAppTile({
    required this.plugin,
    required this.onTap,
    required this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    return FeatureIconTile(
      metadata: plugin.metadata,

      onTap: onTap,
      onLongPress: onLongPress,
      maxLines: MediaQuery.textScalerOf(context).scale(1) >= 1.5 ? 3 : 2,
    );
  }
}

class _EmptyQuickApps extends StatelessWidget {
  const _EmptyQuickApps();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 14),
      child: Row(
        children: [
          Icon(Icons.apps_outlined, color: theme.colorScheme.onSurfaceVariant),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              '暂无常用功能',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _HomeActionsSkeleton extends StatelessWidget {
  const _HomeActionsSkeleton();

  @override
  Widget build(BuildContext context) {
    return const Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SkeletonBlock(width: 120, height: 18),
        SizedBox(height: 10),
        SkeletonBlock(height: 216, radius: 12),
      ],
    );
  }
}
