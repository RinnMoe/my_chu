import 'dart:async';

import 'package:flutter/material.dart';

import '../../capabilities/east8_time.dart';
import '../../services/campus_settings_service.dart';
import '../../services/logging/logger.dart';
import '../../services/reliability_event.dart';
import '../../services/teaching_schedule_service.dart';
import '../../services/user_error_message.dart';
import '../../theme/app_palette.dart';
import '../../widgets/adaptive_feedback.dart';
import '../../widgets/app_bottom_sheet.dart';
import '../../widgets/app_pagination_footer.dart';
import '../../widgets/app_search_field.dart';
import '../../widgets/app_selection.dart';
import '../../widgets/campus_auth_boundary.dart';
import '../../widgets/campus_auth_refresh.dart';
import 'classroom_usage_detail_page.dart';
import 'classroom_usage_models.dart';
import 'classroom_usage_service.dart';

typedef ClassroomLocationsLoader =
    Future<List<RoomLocationNode>> Function({bool force});
typedef ClassroomSpacesSearchLoader =
    Future<RoomUsageSearchPage> Function({
      String? date,
      String? beginTime,
      String? endTime,
      String? buildingId,
      RoomUsageStatus? statusFilter,
      String? keyword,
      int pageSize,
      int pageIndex,
    });
typedef PreferredLocationReader = Future<String?> Function();
typedef PreferredLocationSaver = Future<void> Function(String locationId);
typedef CampusPreferenceReader = Future<({String id, String? name})> Function();

typedef _SpacesQuery =
    ({
      String date,
      String beginTime,
      String endTime,
      String buildingId,
      RoomUsageStatus? statusFilter,
      String keyword,
    });

enum _TimeSpanOption {
  hours1(1, '1 小时'),
  hours2(2, '2 小时'),
  hours3(3, '3 小时'),
  hours4(4, '4 小时'),
  hours5(5, '5 小时'),
  hours6(6, '6 小时'),
  untilEndOfDay(null, '至当日结束');

  final int? hours;
  final String label;

  const _TimeSpanOption(this.hours, this.label);
}

/// 空教室查询：按区域与时段查找空教室，或搜索教室号查看全天占用时段。
class ClassroomUsagePage extends StatefulWidget {
  final ClassroomLocationsLoader? locationsLoader;
  final ClassroomSpacesSearchLoader? spacesSearchLoader;
  final ClassroomSpaceEventsLoader? eventsLoader;
  final PreferredLocationReader? preferredLocationReader;
  final PreferredLocationSaver? preferredLocationSaver;
  final CampusPreferenceReader? campusPreferenceReader;
  final DateTime Function()? nowProvider;

  const ClassroomUsagePage({
    super.key,
    this.locationsLoader,
    this.spacesSearchLoader,
    this.eventsLoader,
    this.preferredLocationReader,
    this.preferredLocationSaver,
    this.campusPreferenceReader,
    this.nowProvider,
  });

  @override
  State<ClassroomUsagePage> createState() => _ClassroomUsagePageState();
}

class _ClassroomUsagePageState extends State<ClassroomUsagePage>
    with CampusAuthRefresh<ClassroomUsagePage> {
  static const _pageSize = 20;
  static const _periodShortcuts = [(1, 2), (3, 4), (5, 6), (7, 8), (9, 11)];
  static final List<String> _halfHourSlots = List.unmodifiable([
    for (var hour = 0; hour < 24; hour++)
      for (final minute in ['00', '30'])
        '${hour.toString().padLeft(2, '0')}:$minute',
  ]);

  final TextEditingController _keywordController = TextEditingController();
  final ScrollController _scrollController = ScrollController();

  List<RoomLocationNode> _locations = const [];
  Object? _locationsError;
  bool _locationsLoading = true;
  String? _storedLocationId;
  String _preferredCampusId = CampusSettingsService.defaultCampusId;
  String? _preferredCampusName;

  String _selectedLocationId = '0';
  late DateTime _date;
  late String _beginTime;
  late String _endTime;
  _TimeSpanOption? _timeSpan = _TimeSpanOption.hours2;
  RoomUsageStatus? _statusFilter = RoomUsageStatus.free;

  List<RoomUsageItem> _items = const [];
  Object? _itemsError;
  Object? _loadMoreError;
  bool _itemsLoading = false;
  bool _loadingMore = false;
  bool _hasMore = false;
  int _pageIndex = 0;
  _SpacesQuery? _submittedQuery;
  int _locationsGeneration = 0;
  int _spacesGeneration = 0;

  @override
  void initState() {
    super.initState();
    _applyDefaultSchedule();
    _scrollController.addListener(_onScroll);
    unawaited(_initialize());
  }

  @override
  void dispose() {
    _scrollController.dispose();
    _keywordController.dispose();
    super.dispose();
  }

  @override
  Future<void> onCampusAuthChanged() async {
    await _loadLocations(force: true);
    await _loadFirstPage(clearExisting: false);
  }

  DateTime _now() => (widget.nowProvider ?? east8Now)();

  void _applyDefaultSchedule() {
    final now = _now();
    _date = DateTime(now.year, now.month, now.day);
    final totalMinutes = now.hour * 60 + now.minute;
    final rounded = ((totalMinutes + 29) ~/ 30) * 30;
    final startMinutes = rounded.clamp(0, 23 * 60);
    _beginTime = _formatMinutes(startMinutes);
    _timeSpan = _TimeSpanOption.hours2;
    _endTime = _endForSpan(_beginTime, _TimeSpanOption.hours2);
  }

  _SpacesQuery get _currentQuery => (
    date: _formatIsoDate(_date),
    beginTime: _beginTime,
    endTime: _endTime,
    buildingId: _selectedLocationId,
    statusFilter: _statusFilter,
    keyword: _keywordController.text.trim(),
  );

  TeachingScheduleMode get _fallbackScheduleMode =>
      scheduleModeForCampusId(_preferredCampusId);

  Future<void> _initialize() async {
    await _readLocalPreferences();
    if (!mounted) return;
    if (campusAuthGuest) {
      setState(() => _locationsLoading = false);
      return;
    }
    await _loadLocations();
    if (!mounted) return;
    await _loadFirstPage(clearExisting: true);
  }

  Future<void> _readLocalPreferences() async {
    final storedLocationFuture =
        (widget.preferredLocationReader ??
            ClassroomUsageService.readPreferredLocationId)();
    final campusFuture =
        widget.campusPreferenceReader != null
            ? widget.campusPreferenceReader!()
            : _readDefaultCampusPreference();
    final storedLocation = await storedLocationFuture;
    final campus = await campusFuture;
    if (!mounted) return;
    setState(() {
      _storedLocationId = storedLocation;
      _preferredCampusId = campus.id;
      _preferredCampusName = campus.name;
      if (storedLocation != null) {
        _selectedLocationId = storedLocation;
      }
    });
  }

  Future<({String id, String? name})> _readDefaultCampusPreference() async {
    try {
      final id = await campusSettingsService.read();
      final entry = await campusSettingsService.campusFor(id);
      return (id: id, name: entry?.displayName);
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      return (id: CampusSettingsService.defaultCampusId, name: null);
    }
  }

  Future<void> _loadLocations({bool force = false}) async {
    if (campusAuthGuest) {
      setState(() => _locationsLoading = false);
      return;
    }
    if (!mounted) return;
    final generation = ++_locationsGeneration;
    setState(() {
      _locationsLoading = true;
      _locationsError = null;
    });
    try {
      final loader =
          widget.locationsLoader ?? ClassroomUsageService.fetchLocations;
      final campuses = await loader(force: force);
      if (!mounted || generation != _locationsGeneration) return;
      final resolved = ClassroomUsageService.resolveDefaultLocationId(
        campuses,
        storedLocationId: _storedLocationId,
        preferredCampusId: _preferredCampusId,
        preferredCampusName: _preferredCampusName,
      );
      setState(() {
        _locations = campuses;
        _locationsLoading = false;
        _selectedLocationId = resolved;
      });
    } catch (error, diagnosticStack) {
      if (!mounted || generation != _locationsGeneration) {
        AppLogger.error(
          error,
          stackTrace: diagnosticStack,
          context: UserOperationId.classroomUsage.key,
        );
        return;
      }
      logUserFacingError(
        UserErrorContext.network,
        error,
        stackTrace: diagnosticStack,
        operationId: UserOperationId.classroomUsage,
      );
      setState(() {
        _locationsError = error;
        _locationsLoading = false;
      });
    }
  }

  Future<void> _loadFirstPage({required bool clearExisting}) async {
    if (campusAuthGuest) return;
    if (!mounted) return;
    final generation = ++_spacesGeneration;
    final query = _currentQuery;
    final isNewQuery = _submittedQuery != query || clearExisting;
    setState(() {
      if (isNewQuery) {
        _items = const [];
        _pageIndex = 0;
        _hasMore = false;
      }
      _submittedQuery = query;
      _itemsLoading = true;
      _loadingMore = false;
      _itemsError = null;
      _loadMoreError = null;
    });
    try {
      final page = await _fetchNextNonemptyPage(query, 1, generation);
      if (page == null || !mounted || generation != _spacesGeneration) return;
      setState(() {
        _items = page.items;
        _pageIndex = page.pageIndex;
        _hasMore = page.hasMore;
        _itemsLoading = false;
      });
    } catch (error, diagnosticStack) {
      if (!mounted || generation != _spacesGeneration) {
        AppLogger.error(
          error,
          stackTrace: diagnosticStack,
          context: UserOperationId.classroomUsage.key,
        );
        return;
      }
      logUserFacingError(
        UserErrorContext.network,
        error,
        stackTrace: diagnosticStack,
        operationId: UserOperationId.classroomUsage,
      );
      if (_items.isNotEmpty) {
        setState(() => _itemsLoading = false);
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(_errorMessage(error))));
        return;
      }
      setState(() {
        _itemsError = error;
        _itemsLoading = false;
      });
    }
  }

  Future<void> _loadMore() async {
    if (campusAuthGuest || _itemsLoading || _loadingMore || !_hasMore) return;
    final query = _submittedQuery;
    if (query == null || !mounted) return;
    final generation = _spacesGeneration;
    final nextPage = _pageIndex + 1;
    setState(() {
      _loadingMore = true;
      _loadMoreError = null;
    });
    try {
      final page = await _fetchNextNonemptyPage(query, nextPage, generation);
      if (page == null || !mounted || generation != _spacesGeneration) return;
      final seenIds = {for (final item in _items) item.id};
      final appended = [
        ..._items,
        for (final item in page.items)
          if (seenIds.add(item.id)) item,
      ];
      setState(() {
        _items = appended;
        _pageIndex = page.pageIndex;
        _hasMore = page.hasMore;
        _loadingMore = false;
      });
    } catch (error, diagnosticStack) {
      if (!mounted || generation != _spacesGeneration) {
        AppLogger.error(
          error,
          stackTrace: diagnosticStack,
          context: UserOperationId.classroomUsage.key,
        );
        return;
      }
      logUserFacingError(
        UserErrorContext.network,
        error,
        stackTrace: diagnosticStack,
        operationId: UserOperationId.classroomUsage,
      );
      setState(() {
        _loadMoreError = error;
        _loadingMore = false;
      });
    }
  }

  Future<RoomUsageSearchPage?> _fetchNextNonemptyPage(
    _SpacesQuery query,
    int pageIndex,
    int generation,
  ) async {
    final loader =
        widget.spacesSearchLoader ?? ClassroomUsageService.searchSpaces;
    // 服务器分页总数包含可能被客户端状态过滤移除的教室。
    while (mounted && generation == _spacesGeneration) {
      final page = await loader(
        date: query.date,
        beginTime: query.beginTime,
        endTime: query.endTime,
        buildingId: query.buildingId,
        statusFilter: query.statusFilter,
        keyword: query.keyword,
        pageSize: _pageSize,
        pageIndex: pageIndex,
      );
      if (page.hasMore && page.pageIndex < pageIndex) {
        throw const FormatException('教室查询分页未推进');
      }
      if (page.items.isNotEmpty || !page.hasMore) return page;
      pageIndex = page.pageIndex + 1;
    }
    return null;
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final position = _scrollController.position;
    if (position.pixels >= position.maxScrollExtent - 240 &&
        _hasMore &&
        !_itemsLoading &&
        !_loadingMore &&
        _loadMoreError == null) {
      unawaited(_loadMore());
    }
  }

  Future<void> _refresh() async {
    await Future.wait([
      _loadLocations(force: true),
      _loadFirstPage(clearExisting: false),
    ]);
  }

  void _submitKeywordSearch() {
    FocusScope.of(context).unfocus();
    unawaited(_loadFirstPage(clearExisting: true));
  }

  void _clearKeywordSearch() {
    FocusScope.of(context).unfocus();
    setState(() {});
    unawaited(_loadFirstPage(clearExisting: true));
  }

  void _clearKeywordIfPresent() {
    if (_keywordController.text.isNotEmpty) {
      _keywordController.clear();
    }
  }

  Future<void> _openLocationSheet() async {
    if (_locations.isEmpty && !_locationsLoading) {
      unawaited(_loadLocations(force: true));
    }
    var activeCampusId = _resolveActiveCampusId();
    final picked = await showAppBottomSheet<String>(
      context: context,
      builder:
          (sheetContext) => StatefulBuilder(
            builder: (context, setSheetState) {
              if (_locationsLoading && _locations.isEmpty) {
                return const SafeArea(
                  top: false,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      AppSheetHeader(title: '选择位置'),
                      SizedBox(height: 160, child: AdaptiveLoadingState()),
                    ],
                  ),
                );
              }
              if (_locationsError != null && _locations.isEmpty) {
                return SafeArea(
                  top: false,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const AppSheetHeader(title: '选择位置'),
                      AdaptiveErrorState(
                        title: '位置列表加载失败',
                        onRetry: () {
                          Navigator.pop(sheetContext);
                          unawaited(_loadLocations(force: true));
                        },
                      ),
                    ],
                  ),
                );
              }

              final activeCampus = _locations
                  .where((campus) => campus.id == activeCampusId)
                  .firstOrNull ??
                  (_locations.isNotEmpty ? _locations.first : null);

              return SafeArea(
                top: false,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const AppSheetHeader(title: '选择位置'),
                    AppSelectionTile(
                      title: const Text('全部校区'),
                      selected: _selectedLocationId == '0',
                      onTap: () => Navigator.pop(sheetContext, '0'),
                    ),
                    if (_locations.isNotEmpty) ...[
                      const Divider(height: 1),
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 8,
                        ),
                        child: Row(
                          children: [
                            for (final campus in _locations)
                              Padding(
                                padding: const EdgeInsets.only(right: 8),
                                child: ChoiceChip(
                                  label: Text(campus.name),
                                  selected: activeCampus?.id == campus.id,
                                  onSelected: (_) {
                                    setSheetState(
                                      () => activeCampusId = campus.id,
                                    );
                                  },
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                    if (activeCampus != null)
                      Flexible(
                        child: ListView(
                          shrinkWrap: true,
                          padding: const EdgeInsets.only(bottom: 16),
                          children: [
                            AppSelectionTile(
                              title: Text('全部（${activeCampus.name}）'),
                              selected: _selectedLocationId == activeCampus.id,
                              onTap:
                                  () => Navigator.pop(
                                    sheetContext,
                                    activeCampus.id,
                                  ),
                            ),
                            for (final building in activeCampus.children)
                              AppSelectionTile(
                                title: Text(building.name),
                                selected: _selectedLocationId == building.id,
                                onTap:
                                    () => Navigator.pop(
                                      sheetContext,
                                      building.id,
                                    ),
                              ),
                          ],
                        ),
                      ),
                  ],
                ),
              );
            },
          ),
    );
    if (picked == null || !mounted) return;
    _clearKeywordIfPresent();
    setState(() {
      _selectedLocationId = picked;
      _storedLocationId = picked;
    });
    final saver =
        widget.preferredLocationSaver ??
        ClassroomUsageService.savePreferredLocationId;
    unawaited(saver(picked));
    unawaited(_loadFirstPage(clearExisting: true));
  }

  Future<void> _openTimeSheet() async {
    final now = _now();
    final today = DateTime(now.year, now.month, now.day);
    final scheduleMode = ClassroomUsageService.scheduleModeForLocation(
      _locations,
      _selectedLocationId,
      _fallbackScheduleMode,
    );
    final schedule = teachingScheduleFor(scheduleMode);

    var tempDate = _date;
    var tempBegin = _beginTime;
    var tempEnd = _endTime;
    var tempSpan = _timeSpan;

    final confirmed = await showAppBottomSheet<bool>(
      context: context,
      builder:
          (sheetContext) => StatefulBuilder(
            builder: (context, setSheetState) {
              final theme = Theme.of(context);
              final colors = theme.colorScheme;
              final quickDates = [
                for (var i = 0; i < 14; i++) today.add(Duration(days: i)),
              ];
              final hasCustomDate = !quickDates.any(
                (d) => _isSameDay(d, tempDate),
              );

              return SafeArea(
                top: false,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const AppSheetHeader(title: '选择日期和时段'),
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                      child: Row(
                        children: [
                          for (final pair in _periodShortcuts)
                            if (schedule.range(pair.$1, pair.$2)
                                case final range?)
                              Padding(
                                padding: const EdgeInsets.only(right: 8),
                                child: ChoiceChip(
                                  label: Text('${pair.$1}–${pair.$2}节'),
                                  selected:
                                      tempSpan == null &&
                                      tempBegin == range.startText &&
                                      tempEnd == range.endText,
                                  onSelected: (_) {
                                    setSheetState(() {
                                      tempBegin = range.startText;
                                      tempEnd = range.endText;
                                      tempSpan = null;
                                    });
                                  },
                                ),
                              ),
                        ],
                      ),
                    ),
                    const Divider(height: 1),
                    Flexible(
                      child: SizedBox(
                        height: 260,
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Expanded(
                              flex: 4,
                              child: ListView(
                                children: [
                                  if (hasCustomDate)
                                    _SheetColumnTile(
                                      label: _sheetDateLabel(tempDate, today),
                                      selected: true,
                                      onTap: () {},
                                    ),
                                  for (final d in quickDates)
                                    _SheetColumnTile(
                                      label: _sheetDateLabel(d, today),
                                      selected: _isSameDay(d, tempDate),
                                      onTap:
                                          () =>
                                              setSheetState(() => tempDate = d),
                                    ),
                                  _SheetColumnTile(
                                    label: '更多日期…',
                                    selected: false,
                                    onTap: () async {
                                      final picked = await showDatePicker(
                                        context: context,
                                        initialDate: tempDate,
                                        firstDate: today.subtract(
                                          const Duration(days: 30),
                                        ),
                                        lastDate: today.add(
                                          const Duration(days: 180),
                                        ),
                                      );
                                      if (picked != null) {
                                        setSheetState(
                                          () =>
                                              tempDate = DateTime(
                                                picked.year,
                                                picked.month,
                                                picked.day,
                                              ),
                                        );
                                      }
                                    },
                                  ),
                                ],
                              ),
                            ),
                            VerticalDivider(
                              width: 1,
                              color: colors.outlineVariant,
                            ),
                            Expanded(
                              flex: 3,
                              child: ListView(
                                children: [
                                  for (final slot in _halfHourSlots)
                                    _SheetColumnTile(
                                      label: slot,
                                      selected: tempBegin == slot,
                                      onTap: () {
                                        setSheetState(() {
                                          tempBegin = slot;
                                          tempSpan ??= _TimeSpanOption.hours2;
                                          tempEnd = _endForSpan(
                                            tempBegin,
                                            tempSpan!,
                                          );
                                        });
                                      },
                                    ),
                                ],
                              ),
                            ),
                            VerticalDivider(
                              width: 1,
                              color: colors.outlineVariant,
                            ),
                            Expanded(
                              flex: 3,
                              child: ListView(
                                children: [
                                  for (final option in _TimeSpanOption.values)
                                    _SheetColumnTile(
                                      label: option.label,
                                      selected: tempSpan == option,
                                      onTap: () {
                                        setSheetState(() {
                                          tempSpan = option;
                                          tempEnd = _endForSpan(
                                            tempBegin,
                                            option,
                                          );
                                        });
                                      },
                                    ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const Divider(height: 1),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                      child: Row(
                        children: [
                          Expanded(
                            child: OutlinedButton(
                              onPressed: () {
                                final currentNow = _now();
                                final resetDay = DateTime(
                                  currentNow.year,
                                  currentNow.month,
                                  currentNow.day,
                                );
                                final mins =
                                    currentNow.hour * 60 + currentNow.minute;
                                final startMins = (((mins + 29) ~/ 30) * 30)
                                    .clamp(0, 23 * 60);
                                setSheetState(() {
                                  tempDate = resetDay;
                                  tempBegin = _formatMinutes(startMins);
                                  tempSpan = _TimeSpanOption.hours2;
                                  tempEnd = _endForSpan(
                                    tempBegin,
                                    _TimeSpanOption.hours2,
                                  );
                                });
                              },
                              child: const Text('重置'),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: FilledButton(
                              onPressed: () => Navigator.pop(sheetContext, true),
                              child: const Text('确认'),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
    );
    if (confirmed != true || !mounted) return;
    _clearKeywordIfPresent();
    setState(() {
      _date = tempDate;
      _beginTime = tempBegin;
      _endTime = tempEnd;
      _timeSpan = tempSpan;
    });
    unawaited(_loadFirstPage(clearExisting: true));
  }

  Future<void> _openStatusSheet() async {
    const sentinels = [RoomUsageStatus.free, RoomUsageStatus.unknown, RoomUsageStatus.occupied];
    final current = _statusFilter ?? RoomUsageStatus.unknown;
    final picked = await showAppSelectionSheet<RoomUsageStatus>(
      context,
      title: '教室状态',
      value: current,
      options: [
        for (final value in sentinels)
          AppSelectionOption(
            value: value,
            label: switch (value) {
              RoomUsageStatus.free => '空闲',
              RoomUsageStatus.occupied => '占用',
              RoomUsageStatus.unknown => '全部',
            },
          ),
      ],
    );
    if (picked == null || !mounted) return;
    final nextStatus =
        picked.value == RoomUsageStatus.unknown ? null : picked.value;
    _clearKeywordIfPresent();
    setState(() => _statusFilter = nextStatus);
    unawaited(_loadFirstPage(clearExisting: true));
  }

  String _resolveActiveCampusId() {
    for (final campus in _locations) {
      if (campus.findById(_selectedLocationId) != null) return campus.id;
    }
    return _locations.isNotEmpty ? _locations.first.id : '';
  }

  String _locationDisplayLabel() {
    if (_selectedLocationId == '0') return '全部';
    for (final campus in _locations) {
      final hit = campus.findById(_selectedLocationId);
      if (hit != null) return hit.name;
    }
    return '位置';
  }

  String _statusDisplayLabel() => switch (_statusFilter) {
    RoomUsageStatus.free => '空闲',
    RoomUsageStatus.occupied => '占用',
    RoomUsageStatus.unknown || null => '全部',
  };

  void _openRoomDetail(RoomUsageItem item) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder:
            (_) => ClassroomOccupancyPage(
              room: item,
              initialDate: _date,
              eventsLoader: widget.eventsLoader,
              nowProvider: widget.nowProvider,
            ),
      ),
    );
  }

  void _showDataNotice() {
    showAdaptiveMessageDialog(
      context,
      title: '数据说明',
      message: '数据由学校教室预约平台提供，请以实际为准。',
      confirmLabel: '知道了',
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('空教室查询'),
        actions: [
          IconButton(
            tooltip: '数据说明',
            onPressed: _showDataNotice,
            icon: const Icon(Icons.help_outline),
          ),
        ],
      ),
      body: Column(
        children: [
          _buildFilterBar(context),
          const Divider(height: 1),
          Expanded(
            child: CampusProtectedContent(
              title: '空教室查询',
              icon: Icons.meeting_room_outlined,
              builder: (_) => _buildList(context),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFilterBar(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 132),
                child: _buildLocationButton(),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: AppSearchField(
                  controller: _keywordController,
                  hintText: '搜索教室编号或名称',
                  onChanged: (_) => setState(() {}),
                  onSubmitted: (_) => _submitKeywordSearch(),
                  onClear: _clearKeywordSearch,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(child: _buildTimeRangeButton()),
              const SizedBox(width: 8),
              _buildStatusButton(),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildLocationButton() {
    return OutlinedButton(
      onPressed: _openLocationSheet,
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.location_on_outlined, size: 18),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              _locationDisplayLabel(),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTimeRangeButton() {
    final now = _now();
    final today = DateTime(now.year, now.month, now.day);
    final dateLabel =
        _isSameDay(_date, today)
            ? '今天'
            : _isSameDay(_date, today.add(const Duration(days: 1)))
            ? '明天'
            : '${_date.month}月${_date.day}日';
    final label = '$dateLabel $_beginTime–$_endTime';

    return OutlinedButton(
      onPressed: _openTimeSheet,
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
        alignment: Alignment.centerLeft,
      ),
      child: Row(
        children: [
          const Icon(Icons.schedule_outlined, size: 18),
          const SizedBox(width: 6),
          Expanded(
            child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
          const Icon(Icons.arrow_drop_down, size: 18),
        ],
      ),
    );
  }

  Widget _buildStatusButton() {
    return OutlinedButton(
      onPressed: _openStatusSheet,
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(_statusDisplayLabel(), maxLines: 1),
          const SizedBox(width: 2),
          const Icon(Icons.arrow_drop_down, size: 18),
        ],
      ),
    );
  }

  Widget _buildList(BuildContext context) {
    final theme = Theme.of(context);
    final query = _submittedQuery;

    if ((_itemsLoading || query == null) && _items.isEmpty) {
      final skeletonColor = theme.colorScheme.surfaceContainerHigh;
      return ListView.builder(
        padding: const EdgeInsets.all(16),
        itemCount: 6,
        itemBuilder:
            (_, _) => Container(
              height: 84,
              margin: const EdgeInsets.only(bottom: 10),
              decoration: BoxDecoration(
                color: skeletonColor,
                borderRadius: BorderRadius.circular(16),
              ),
            ),
      );
    }

    if (_itemsError != null && _items.isEmpty) {
      return AdaptiveErrorState(
        title: _errorMessage(_itemsError!),
        onRetry: () => _loadFirstPage(clearExisting: false),
      );
    }

    if (_items.isEmpty) {
      return AdaptiveStatusState(
        icon: Icons.meeting_room_outlined,
        message:
            (query?.keyword.isNotEmpty ?? false)
                ? '未找到匹配的教室'
                : _statusFilter == RoomUsageStatus.free
                ? '该区域此时段暂无空教室'
                : '该区域暂无教室数据',
      );
    }

    final list = ListView.separated(
      controller: _scrollController,
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      itemCount: _items.length + 1,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (context, index) {
        if (index >= _items.length) {
          return AppPaginationFooter(
            loading: _loadingMore,
            hasMore: _hasMore,
            error:
                _loadMoreError == null ? null : _errorMessage(_loadMoreError!),
            onLoadMore: _loadMore,
          );
        }
        final item = _items[index];
        return _RoomUsageCard(
          item: item,
          showStatus: query?.keyword.isEmpty ?? false,
          onTap: () => _openRoomDetail(item),
        );
      },
    );

    final refreshable = RefreshIndicator(onRefresh: _refresh, child: list);
    if (!_itemsLoading) return refreshable;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const LinearProgressIndicator(minHeight: 2),
        Expanded(child: refreshable),
      ],
    );
  }

  static String _endForSpan(String beginTime, _TimeSpanOption span) {
    final hours = span.hours;
    if (hours == null) return '23:59';
    final parts = beginTime.split(':');
    final startMinutes = int.parse(parts[0]) * 60 + int.parse(parts[1]);
    final endMinutes = startMinutes + hours * 60;
    if (endMinutes >= 24 * 60) return '23:59';
    return _formatMinutes(endMinutes);
  }

  static String _formatMinutes(int totalMinutes) {
    final h = (totalMinutes ~/ 60).toString().padLeft(2, '0');
    final m = (totalMinutes % 60).toString().padLeft(2, '0');
    return '$h:$m';
  }

  static String _formatIsoDate(DateTime date) {
    final m = date.month.toString().padLeft(2, '0');
    final d = date.day.toString().padLeft(2, '0');
    return '${date.year}-$m-$d';
  }

  static bool _isSameDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;

  static String _sheetDateLabel(DateTime date, DateTime today) {
    final diff = date.difference(today).inDays;
    if (diff == 0) return '今天';
    if (diff == 1) return '明天';
    final wd = switch (date.weekday) {
      DateTime.monday => '周一',
      DateTime.tuesday => '周二',
      DateTime.wednesday => '周三',
      DateTime.thursday => '周四',
      DateTime.friday => '周五',
      DateTime.saturday => '周六',
      DateTime.sunday => '周日',
      _ => '',
    };
    return '${date.month}-${date.day} $wd';
  }
}

class _SheetColumnTile extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _SheetColumnTile({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return InkWell(
      onTap: onTap,
      child: Container(
        constraints: const BoxConstraints(minHeight: 44),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        color: selected ? colors.primaryContainer.withValues(alpha: 0.45) : null,
        alignment: Alignment.centerLeft,
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: selected ? colors.primary : colors.onSurface,
            fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
          ),
        ),
      ),
    );
  }
}

class _RoomUsageCard extends StatelessWidget {
  final RoomUsageItem item;
  final bool showStatus;
  final VoidCallback onTap;

  const _RoomUsageCard({
    required this.item,
    required this.showStatus,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    final titleStyle = theme.textTheme.titleSmall?.copyWith(
      fontWeight: FontWeight.w700,
    );
    final detailStyle = theme.textTheme.bodySmall?.copyWith(
      color: colors.onSurfaceVariant,
    );
    final capacity = item.capacity;

    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: colors.secondaryContainer,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(
                  Icons.meeting_room_outlined,
                  size: 22,
                  color: colors.onSecondaryContainer,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: titleStyle,
                    ),
                    if (capacity != null &&
                        capacity.isNotEmpty &&
                        capacity != '0') ...[
                      const SizedBox(height: 4),
                      Text(
                        '可容纳 $capacity 人',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: detailStyle,
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (showStatus) ...[
                _StatusChip(status: item.displayStatus),
                const SizedBox(width: 4),
              ],
              Icon(Icons.chevron_right, size: 18, color: colors.onSurfaceVariant),
            ],
          ),
        ),
      ),
    );
  }
}

class _StatusChip extends StatelessWidget {
  final RoomUsageStatus status;

  const _StatusChip({required this.status});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final semantic = AppSemanticColors.of(context);

    final (label, background, foreground) = switch (status) {
      RoomUsageStatus.free => (
        '空闲',
        semantic.successContainer,
        semantic.success,
      ),
      RoomUsageStatus.occupied => (
        '占用',
        semantic.warningContainer,
        semantic.warning,
      ),
      RoomUsageStatus.unknown => (
        '未知',
        colors.surfaceContainerHighest,
        colors.onSurfaceVariant,
      ),
    };
    final textStyle = Theme.of(context).textTheme.labelMedium?.copyWith(
      color: foreground,
      fontWeight: FontWeight.w700,
    );
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(label, style: textStyle),
    );
  }
}

String _errorMessage(Object error) {
  if (error is RoomUsageAuthenticationException) {
    return error.message;
  }
  return '教室信息暂时无法加载，请稍后重试。';
}
