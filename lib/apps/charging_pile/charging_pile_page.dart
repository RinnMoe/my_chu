import '../../widgets/app_search_field.dart';
import '../../widgets/app_bottom_sheet.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../capabilities/campus_map/campus_map_capability.dart';
import '../../capabilities/campus_places/campus_registry.dart';
import 'charging_pile_map_link.dart';
import 'charging_pile_models.dart';
import 'charging_pile_service.dart';
import 'charging_pile_stats.dart';
import 'charging_pile_widgets.dart';
import 'charging_pile_area_picker.dart';
import 'charging_pile_credits.dart';

import '../../services/campus_settings_service.dart';

import '../../services/logging/logger.dart';

enum _PileSort {
  number('按桩号'),
  available('空闲优先'),
  favorite('收藏优先');

  const _PileSort(this.label);
  final String label;
}

class ChargingPilePage extends StatefulWidget {
  const ChargingPilePage({
    super.key,
    this.repositoryForTesting,
    this.initialDeviceId,
  });
  final ChargingPileRepository? repositoryForTesting;

  /// Opens directly on one device: the page switches to its area, reveals the
  /// card and shows the detail sheet. Used when the campus map focuses a pile.
  /// Leaving it null keeps the previous page behaviour unchanged.
  final String? initialDeviceId;

  @override
  State<ChargingPilePage> createState() => _ChargingPilePageState();
}

class _ChargingPilePageState extends State<ChargingPilePage>
    with WidgetsBindingObserver {
  static const _favoritesKey = 'charging_pile.favorites.v1';

  /// 上一次选中的「校区 + 分区」，形如 `weishui|渭水-北门`。下次打开页面直接
  /// 落回同一处，不用每次重选。分区字段是必填的，旧版本写下的空分区会在
  /// 目录加载后被补成该校区第一个分区。
  static const _selectionKey = 'charging_pile.selection.v1';
  late final ChargingPileRepository _repository;
  final _search = TextEditingController();
  final _scroll = ScrollController();
  final _deviceKeys = <String, GlobalKey>{};
  final _viewRevision = ValueNotifier<int>(0);
  final _requests = <ChargingPileCancellation>{};
  final _favorites = <String>{};
  VoidCallback? _release;
  ChargingPileCancellation? _batch;

  /// 当前选中的分区。面板没有「全部分区」这一项：只要目录里有分区，页面就
  /// 必须落在一个具体位置上。`null` 只可能出现在目录还没加载完或加载失败时。
  /// A map jump may narrow it to the device's area once the page receives a target.
  ChargingPileArea? _area;

  /// 当前校区；源站把多个校区的桩放在同一份目录里，页面按校区收窄。
  String? _campusId;

  /// 校区 id → 显示名，来自地图的校区清单；加载失败时退回 id 本身。
  Map<String, String> _campusNames = const <String, String>{};
  _PileSort _sort = _PileSort.number;
  bool _onlyFree = false;
  bool _searching = false;
  bool _visible = true;
  bool _foreground = true;
  bool _resumeScheduled = false;

  /// 「当前分区」视图下拉刷新的提示只弹一次，重选分区后复位。
  bool _areaHintShown = false;

  /// 记忆里的分区 id：分区对象要等目录加载完才拿得到，先存 id 再回填。
  String? _restoredAreaId;

  /// 本机是否已经记过选区；没有就说明是第一次进这个页面。
  bool _hasMemorizedSelection = false;
  String? _highlighted;
  int _favoriteRevision = 0;
  Future<void> _favoriteWrites = Future.value();

  @override
  void initState() {
    super.initState();
    _repository =
        widget.repositoryForTesting ?? ChargingPileRepository.shared();
    unawaited(_loadCampusNames());
    WidgetsBinding.instance.addObserver(this);
    _repository.addListener(_changed);
    _release = _repository.acquire();
    unawaited(_loadFavorites());
    unawaited(_ensureCatalog());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // 首屏不再逐台扫全目录：快照已经在 [_ensureCatalog] 里发出，1 个请求
      // 铺满全部设备。要实时状态就由用户选定分区后下拉。
      unawaited(_openInitialDevice());
    });
  }

  Future<void> _ensureCatalog() async {
    // 先读回上次的选区：分区对象要等目录加载完才知道还在不在。
    await _loadSelection();
    // 本机没记过选区（第一次进页面）时直接落在宿主「校区设置」的默认校区：
    // 学生已经在宿主层选过校区，这里不该再拦一道「必须选校区与分区」。
    // 之后 [_defaultArea] 会取该校区的第一个分区，页面立刻可用。
    if (!_hasMemorizedSelection && _campusId == null) {
      _campusId = await _readHostDefaultCampus();
    }
    try {
      await _repository.ensureCatalog();
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      // 目录失败时页面保留空列表 + 重试入口，不阻断其他功能。
    }
    if (!mounted) return;
    setState(() {
      // 面板里只有具体分区，页面不能停在「没有对应选项」的状态上：
      // 记忆里的分区还在就用它；分区被合并/改名、或记忆是旧格式（没有分区）
      // 时退到该校区第一个分区，绝不留一个永远空着的视图。
      final areaId = _restoredAreaId;
      _restoredAreaId = null;
      if (areaId != null) {
        final match = _repository.loadAreas()
            .where((area) => area.areaId == areaId)
            .firstOrNull;
        if (match != null) {
          _area = match;
          if (match.campusId.isNotEmpty) _campusId = match.campusId;
          return;
        }
      }
      final fallback = _area ?? _defaultArea();
      _area = fallback;
      if (fallback != null && fallback.campusId.isNotEmpty) {
        _campusId = fallback.campusId;
      }
    });
    // 首屏只拉当前分区的快照：1 个请求换这一个分区的状态，不碰其余分区。
    // 无条件拉一次（客户端 60 秒内自己去重）：本机缓存可能已经是几小时前的，
    // 只在「没有任何状态」时才拉，会让冷启动停在一份旧数据上。
    // 其余刷新/重试逻辑沿用上游。
    final area = _area;
    if (_visible && _foreground && area != null && area.key.isNotEmpty) {
      unawaited(_repository.refreshSnapshot(areaKey: area.key));
    }
  }

  /// 读回上次的「校区 + 分区」。读写都失败只影响便利性，不阻断页面。
  Future<void> _loadSelection() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final raw = preferences.getString(_selectionKey);
      if (!mounted || raw == null) return;
      final separator = raw.indexOf('|');
      if (separator < 0) return;
      final campusId = raw.substring(0, separator);
      final areaId = raw.substring(separator + 1);
      setState(() {
        _hasMemorizedSelection = true;
        if (campusId.isNotEmpty) _campusId = campusId;
        _restoredAreaId = areaId.isEmpty ? null : areaId;
      });
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
    }
  }

  /// 记住这次选择。写失败不弹提示：选区记忆是便利功能，不影响查询。
  Future<void> _rememberSelection(String campusId, ChargingPileArea? area) async {
    if (campusId.isEmpty && area == null) return;
    try {
      final preferences = await SharedPreferences.getInstance();
      final value = '$campusId|${area?.areaId ?? ''}';
      if (!await preferences.setString(_selectionKey, value)) {
        throw StateError('preference write failed');
      }
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
    }
  }

  Future<void> _loadFavorites() async {
    final revision = _favoriteRevision;
    try {
      final preferences = await SharedPreferences.getInstance();
      final saved =
          preferences.getStringList(_favoritesKey) ?? const <String>[];
      if (!mounted || revision != _favoriteRevision) return;
      setState(() => _favorites.addAll(saved));
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      _preferenceError();
    }
  }

  void _toggleFavorite(String id) {
    setState(() {
      if (!_favorites.remove(id)) _favorites.add(id);
      _favoriteRevision++;
    });
    _viewRevision.value++;
    final saved = _favorites.toList()..sort();
    _favoriteWrites = _favoriteWrites
        .then<void>((_) async {
          final preferences = await SharedPreferences.getInstance();
          if (!await preferences.setStringList(_favoritesKey, saved)) {
            throw StateError('preference write failed');
          }
        })
        .catchError((Object diagnosticError, StackTrace diagnosticStack) {
          AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
          _preferenceError();
        });
  }

  void _preferenceError() {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('收藏未能保存到本机，请稍后重试。')));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = TickerMode.valuesOf(context).enabled;
    if (_visible != visible) {
      _visible = visible;
      _updateLease();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _updateLease();
  }

  void _updateLease() {
    if (_visible && _foreground) {
      _release ??= _repository.acquire();
      _scheduleResumeRefresh();
    } else {
      for (final request in _requests) {
        request.cancel();
      }
      _release?.call();
      _release = null;
    }
  }

  /// Resumes an interrupted page transaction when the page becomes active
  /// again. Without this, backgrounding during a refresh would leave an empty
  /// grid until the user pulled to refresh manually. With a usable snapshot the
  /// page only re-queries devices that are no longer live.
  void _scheduleResumeRefresh() {
    if (_resumeScheduled) return;
    _resumeScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _resumeScheduled = false;
      if (!mounted || !_visible || !_foreground) return;
      // 回到前台：先补一次全校快照（1 个请求，客户端 60 秒内自己就回放了），
      // 再只刷当前选中的分区。不再用 refreshIfStale() 逐台补「过期」设备 ——
      // 快照的年龄本来就在站点的采样周期（每个分区 8 分钟）附近，
      // 一判过期就是三百多台回源，正好撞上服务端每分钟 160 台的硬闸。
      unawaited(_repository.refreshSnapshot());
      final area = _area;
      if (area != null && area.areaId.isNotEmpty) {
        unawaited(_repository.refreshArea(area.areaId));
      }
    });
  }

  /// Focuses the device the campus map asked for: switch to its area, reveal
  /// its card, then open the existing detail sheet.
  Future<void> _openInitialDevice() async {
    final deviceId = widget.initialDeviceId;
    if (deviceId == null) return;
    final device = _repository.deviceFor(deviceId);
    if (device == null) return;
    final area = device.area;
    setState(() {
      // 未归属分区的桩没有对应的分区视图可切：保持当前选区，别把它换成
      // 一个面板里已经不存在的位置。
      if (area != ChargingPileArea.unknown) _area = area;
      // 校区跟着设备走，否则从校本部的设备跳进来会被当前校区过滤掉。
      if (area.campusId.isNotEmpty) _campusId = area.campusId;
      // 地图点进来的位置也是用户的选择：记下来，下次打开直接落在这一区。
      _hasMemorizedSelection = true;
      _highlighted = deviceId;
    });
    unawaited(_rememberSelection(_campusId ?? '', _area));
    await _revealDevice(device);
    if (!mounted) return;
    await _showDevice(device);
    if (!mounted) return;
    setState(() => _highlighted = null);
  }

  GlobalKey _deviceKey(String deviceId) =>
      _deviceKeys.putIfAbsent(deviceId, () => GlobalKey());

  /// Scrolls the virtualized grid until the target card has been built, then
  /// centers it. Bounded so a missing target can never spin forever.
  Future<void> _revealDevice(ChargingPileDevice device) async {
    for (var attempt = 0; attempt < 20; attempt++) {
      if (!mounted) return;
      await WidgetsBinding.instance.endOfFrame;
      final target = _deviceKeys[device.id]?.currentContext;
      if (target != null && target.mounted) {
        await Scrollable.ensureVisible(
          target,
          alignment: 0.2,
          duration: const Duration(milliseconds: 220),
        );
        return;
      }
      if (!_scroll.hasClients) return;
      final position = _scroll.position;
      if (position.pixels >= position.maxScrollExtent) return;
      _scroll.jumpTo(
        math.min(
          position.maxScrollExtent,
          position.pixels + position.viewportDimension * 0.8,
        ),
      );
    }
  }

  /// 校区显示名取自地图的校区清单（`assets/maps/campuses.json`），
  /// 这样新增校区时不用在充电桩这边再抄一份名字。
  Future<void> _loadCampusNames() async {
    try {
      final registry = await CampusRegistryLoader().load();
      if (!mounted) return;
      setState(() {
        _campusNames = <String, String>{
          for (final campus in registry.campuses)
            campus.campusId: campus.displayName,
        };
      });
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      // 名字读不出来不影响功能：下拉里显示 id。
    }
  }

  String get _activeCampusId =>
      _campusId ?? _repository.loadAreas().firstOrNull?.campusId ?? '';

  /// 宿主「校区设置」里的默认校区；读失败退回渭水，绝不让页面卡住。
  Future<String> _readHostDefaultCampus() async {
    try {
      return await campusSettingsService.read();
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(
        diagnosticError,
        stackTrace: diagnosticStack,
        context: '读取默认校区失败',
      );
      return CampusSettingsService.defaultCampusId;
    }
  }

  /// 页面必须落在一个具体分区上（面板里没有「全部分区」）。这里给一个不用
  /// 用户操作的兜底：优先当前校区的第一个分区，再退到目录第一个分区。
  ChargingPileArea? _defaultArea() {
    final areas = _repository.loadAreas();
    if (areas.isEmpty) return null;
    final campusId = _campusId;
    if (campusId == null) return areas.first;
    return areas.where((area) => area.campusId == campusId).firstOrNull ??
        areas.first;
  }

  String _campusLabel(String campusId) => _campusNames[campusId] ?? campusId;

  /// 设备详情副标题：校区 · 分区。
  ///
  /// 校区取自目录派生的归属，不能写死渭水 —— 站点目录里已经有北院、雁塔与小寨的桩。
  /// 平台设备编号（`XLB02992` 这类 `device.id`）只是查询键，按产品要求不再出现在
  /// 任何界面上，所以这里只用校区与分区定位。
  String _deviceSubtitle(ChargingPileDevice device) {
    final campus = _campusLabel(device.campusId);
    return <String>[
      if (campus.isNotEmpty) campus,
      device.area.label,
    ].join(' · ');
  }

  /// 当前校区的分区；没选校区（目录为空）时退回整个目录。
  List<ChargingPileArea> get _campusAreas {
    final areas = _repository.loadAreas();
    final campusId = _activeCampusId;
    if (campusId.isEmpty) return areas;
    return areas.where((area) => area.campusId == campusId).toList();
  }

  /// 打开统一的校区/分区面板：选中的项同时决定校区与分区。
  ///
  /// 选完就地记住（下次打开直接落回这里）。同一个选项重复选时不再写一次，
  /// 但「第一次进页面被弹出、用户就选了默认项」这种情况必须写，否则下次
  /// 还会被问一遍。
  Future<void> _openAreaPicker() async {
    final selection = await showChargingPileAreaPicker(
      context,
      areas: _repository.loadAreas(),
      activeCampusId: _activeCampusId,
      activeArea: _area,
      campusLabel: _campusLabel,
    );
    if (!mounted || selection == null) return;
    if (selection.campusId == _activeCampusId &&
        selection.area == _area &&
        _hasMemorizedSelection) {
      return;
    }
    final areaChanged = selection.area != _area;
    setState(() {
      _campusId = selection.campusId;
      _area = selection.area;
      _hasMemorizedSelection = true;
      _areaHintShown = false;
    });
    await _rememberSelection(selection.campusId, selection.area);
    // 切到新分区时按需补拉该区快照（客户端 60 秒按分区去重）。
    if (areaChanged &&
        _visible &&
        _foreground &&
        selection.area.key.isNotEmpty) {
      unawaited(_repository.refreshSnapshot(areaKey: selection.area.key));
    }
  }

  void _changed() {
    if (!mounted) return;
    final areas = _campusAreas;
    if (_area != null && areas.isNotEmpty && !areas.contains(_area)) {
      _area = areas.first;
    }
    setState(() {});
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _repository.removeListener(_changed);
    for (final request in _requests) {
      request.cancel();
    }
    _release?.call();
    _search.dispose();
    _scroll.dispose();
    _viewRevision.dispose();
    super.dispose();
  }

  /// 下拉刷新 / 重试。
  ///
  /// 只查**当前选中的分区**。没有分区（目录还没加载完或加载失败）时没有逐台
  /// 查询的目标，只会提示先选位置；`sync`（错误卡片上的「重试」）在这种情况下
  /// 用来重新拉一次快照，不让重试按钮变成死路。
  Future<void> _refresh({bool sync = false, bool force = false}) async {
    if (!_visible || !_foreground) return;
    final area = _area;
    if (area == null && !sync) {
      _hintPickArea();
      return;
    }
    _batch?.cancel();
    final request = ChargingPileCancellation();
    _batch = request;
    _requests.add(request);
    try {
      if (!mounted || request.isCancelled) return;
      if (sync) {
        await _repository.syncCredential(force: force);
        if (_repository.failure != null) return;
        if (!mounted || request.isCancelled) return;
        // 重试是「把页面拉回可用状态」：先补一次快照，失败态才真的被清掉。
        await _repository.refreshSnapshot(force: true);
      }
      // 没有分区就没有逐台查询的目标：到此为止，页面上只有快照。
      if (area == null || area.areaId.isEmpty) return;
      if (!mounted || request.isCancelled) return;
      await _repository.refreshArea(area.areaId, force: force);
    } finally {
      _requests.remove(request);
      // The source reports a degraded scan as a transient toast and keeps the
      // previous numbers on screen, never as a page-wide banner.
      if (mounted && _repository.consumeDegradation()) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('这一分钟查得太多，先用最近一次的结果，过十几秒再点')),
        );
      }
    }
  }

  /// 目录还没给出分区时下拉只需提示一次，别让用户以为下拉坏了。
  void _hintPickArea() {
    if (_areaHintShown || !mounted) return;
    _areaHintShown = true;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('请先在上方选择一个位置，下拉刷新只会查当前分区'),
      ),
    );
  }

  /// 排序与「只看空闲」共用的排序键：未知 -1、已满 0、空闲为插座数。
  ///
  /// 按最近一次成功数据排序与筛选。
  int _freeRank(ChargingPileDevice device) {
    return switch (_repository.availabilityFor(device.id)) {
      ChargingPileAvailability.unknown => -1,
      ChargingPileAvailability.occupied => 0,
      ChargingPileAvailability.free =>
        _repository.stateFor(device.id).status?.freeSlots ?? 1,
    };
  }

  Future<void> _showDevice(ChargingPileDevice device) {
    return showAppBottomSheet<void>(
      context: context,
      builder:
          (context) => AnimatedBuilder(
            animation: Listenable.merge([_repository, _viewRevision]),
            builder: (context, _) {
              final entry = _repository.stateFor(device.id);
              final status = entry.status;
              final theme = Theme.of(context);
              return SafeArea(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              '${device.code} 号桩',
                              style: theme.textTheme.headlineSmall,
                            ),
                          ),
                          IconButton(
                            tooltip:
                                _favorites.contains(device.id) ? '取消收藏' : '收藏',
                            isSelected: _favorites.contains(device.id),
                            icon: const Icon(Icons.star_outline_rounded),
                            selectedIcon: const Icon(Icons.star_rounded),
                            onPressed: () => _toggleFavorite(device.id),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        _deviceSubtitle(device),
                        style: theme.textTheme.bodyMedium,
                      ),
                      const SizedBox(height: 20),
                      if (status != null) ...[
                        Text(
                          '空闲 ${status.freeSlots} · 占用 ${status.occupiedSlots} · 其他 ${status.otherSlots}',
                          style: theme.textTheme.titleMedium,
                        ),
                        const SizedBox(height: 16),
                        ChargingPilePorts(slots: status.slots),
                        const SizedBox(height: 16),
                        Text(
                          '更新时间 ${chargingPileTime(status.fetchedAt, _repository.now)}',
                          style: theme.textTheme.bodySmall,
                        ),
                      ] else if (entry.failure == null)
                        const Text('尚无插座状态'),
                      if (entry.failure != null) ...[
                        const SizedBox(height: 12),
                        const Text('设备状态未知，请重新查询。'),
                      ],
                    ],
                  ),
                ),
              );
            },
          ),
    );
  }

  /// 打开校园地图并聚焦该设备；不使用任何绕过地图 Capability 的跳转方式。
  Future<void> _openOnMap(ChargingPileDevice device) async {
    final result = await openChargingPileOnMap(
      context,
      deviceId: device.id,
      campusId: device.campusId,
    );
    if (!mounted) return;
    final message = switch (result) {
      MapLayerOpenResult.opened => null,
      MapLayerOpenResult.unknownLayer => '地图图层暂不可用，请稍后重试。',
      MapLayerOpenResult.unsupportedCampus => '该校区暂不支持充电桩地图。',
      MapLayerOpenResult.openFailed => '暂时无法打开地图，请稍后重试。',
    };
    if (message == null) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final now = _repository.now;
    final campusId = _activeCampusId;
    final devices =
        _repository
            .loadCatalog()
            .where(
              (device) =>
                  (campusId.isEmpty || device.campusId == campusId) &&
                  (_area == null || device.area == _area),
            )
            .toList();
    final query = _search.text.trim().toLowerCase();
    final filtered =
        devices
            .where(
              // 设备编号不再展示，也就不再作为搜索依据：否则搜一串界面上看不到的
              // 编号会命中一堆看不出为什么的桩。
              (device) =>
                  '${device.code} ${device.name}'.toLowerCase().contains(
                    query,
                  ) &&
                  (!_onlyFree || _freeRank(device) > 0),
            )
            .toList();
    filtered.sort((a, b) {
      if (_sort == _PileSort.available) {
        final rank = _freeRank(b).compareTo(_freeRank(a));
        if (rank != 0) return rank;
      } else if (_sort == _PileSort.favorite) {
        final rank = (_favorites.contains(b.id) ? 1 : 0).compareTo(
          _favorites.contains(a.id) ? 1 : 0,
        );
        if (rank != 0) return rank;
      }
      return a.code.compareTo(b.code);
    });
    // 汇总统计所有有成功数据的设备。
    final live =
        devices
            .where(
              (device) =>
                  _repository.freshnessFor(device.id) ==
                  ChargingPileStatusFreshness.live,
            )
            .toList();
    final error = _repository.failure;
    return Scaffold(
      appBar: AppBar(
        title: const Text('空闲充电桩'),
        actions: [
          IconButton(
            tooltip: '一周回顾',
            icon: const Icon(Icons.insights_outlined),
            onPressed:
                () => showChargingPileStats(
                  context,
                  areas: _repository.loadAreas(),
                ),
          ),
          IconButton(
            tooltip: '致谢&贡献名单',
            icon: const Icon(Icons.help_outline),
            onPressed: () => showChargingPileCredits(context),
          ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1120),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
              final cardWidth = 180 * textScale.clamp(1.0, 2.0);
              final columns =
                  ((constraints.maxWidth - 32 + 8) / (cardWidth + 8))
                      .floor()
                      .clamp(1, 4)
                      .toInt();
              return RefreshIndicator(
                onRefresh: () => _refresh(force: true),
                child: CustomScrollView(
                  controller: _scroll,
                  physics: const AlwaysScrollableScrollPhysics(),
                  slivers: [
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                      sliver: SliverToBoxAdapter(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: InkWell(
                                    borderRadius: BorderRadius.circular(8),
                                    onTap: _openAreaPicker,
                                    child: ConstrainedBox(
                                      constraints: const BoxConstraints(
                                        minHeight: 48,
                                      ),
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 4,
                                        ),
                                        child: Row(
                                          children: [
                                            // 只显示分区名：校区已经在面板的胶囊里，
                                            // 头部再复述一遍会让这一行读起来像两段信息。
                                            Flexible(
                                              child: Text(
                                                _area?.label ?? '选择位置',
                                                style: theme
                                                    .textTheme
                                                    .titleMedium
                                                    ?.copyWith(
                                                      fontWeight:
                                                          FontWeight.w600,
                                                    ),
                                              ),
                                            ),
                                            const SizedBox(width: 4),
                                            const Icon(Icons.arrow_drop_down),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                IconButton(
                                  tooltip: _searching ? '关闭搜索' : '搜索',
                                  isSelected: _searching,
                                  icon: const Icon(Icons.search),
                                  onPressed:
                                      () => setState(() {
                                        _searching = !_searching;
                                        if (!_searching) _search.clear();
                                      }),
                                ),
                                PopupMenuButton<_PileSort>(
                                  tooltip: '排序：${_sort.label}',
                                  icon: const Icon(Icons.sort),
                                  initialValue: _sort,
                                  onSelected:
                                      (value) => setState(() => _sort = value),
                                  itemBuilder:
                                      (context) =>
                                          _PileSort.values
                                              .map(
                                                (sort) => CheckedPopupMenuItem(
                                                  value: sort,
                                                  checked: _sort == sort,
                                                  child: Text(sort.label),
                                                ),
                                              )
                                              .toList(),
                                ),
                                const SizedBox(width: 4),
                                FilterChip(
                                  side: BorderSide.none,
                                  backgroundColor:
                                      theme.colorScheme.surfaceContainerHigh,
                                  label: Text(
                                    _onlyFree
                                        ? '${filtered.length} 台有空闲'
                                        : '只看空闲',
                                  ),
                                  selected: _onlyFree,
                                  onSelected:
                                      (value) =>
                                          setState(() => _onlyFree = value),
                                ),
                              ],
                            ),
                            if (_area == null) ...[
                              const SizedBox(height: 2),
                              Text(
                                // 只有目录还没加载完（或加载失败）才会出现：
                                // 此时位置列表是空的，标题上点也点不出选项。
                                '正在读取校区与位置…',
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: theme.colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                            if (_searching) ...[
                              const SizedBox(height: 8),
                              AppSearchField(
                                controller: _search,
                                autofocus: true,
                                hintText: '桩号',
                                onChanged: (_) => setState(() {}),
                              ),
                            ],
                            const SizedBox(height: 8),
                            ChargingPileSummary(
                              freeSlots: live.fold(
                                0,
                                (sum, device) =>
                                    sum +
                                    _repository.confirmedFreeSlots(device.id),
                              ),
                              knownSlots: live.fold(
                                0,
                                (sum, device) =>
                                    sum +
                                    (_repository
                                            .stateFor(device.id)
                                            .status
                                            ?.slots
                                            .length ??
                                        0),
                              ),
                              updatedDevices: live.length,
                              totalDevices: devices.length,
                              latest: _repository.updatedAt,
                              now: now,
                            ),
                            if (_repository.isRefreshing) ...[
                              const SizedBox(height: 8),
                              LinearProgressIndicator(
                                value:
                                    _repository.total == 0
                                        ? null
                                        : _repository.completed /
                                            _repository.total,
                              ),
                              const SizedBox(height: 6),
                              Text(
                                '查询中 ${_repository.completed}/${_repository.total}',
                                style: theme.textTheme.bodySmall,
                              ),
                            ],
                            if (error != null) ...[
                              const SizedBox(height: 12),
                              SizedBox(
                                width: double.infinity,
                                child: Card.filled(
                                  margin: EdgeInsets.zero,
                                  child: Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                      16,
                                      12,
                                      8,
                                      8,
                                    ),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(error.message),
                                        if (_repository.pausedUntil
                                            case final until?)
                                          Text(
                                            '已暂停自动刷新，手动「重试」不受影响 · 恢复于 ${chargingPileTime(until, now)}',
                                          ),
                                        TextButton.icon(
                                          onPressed:
                                              _repository.isRefreshing
                                                  ? null
                                                  : () => _refresh(
                                                    sync: true,
                                                    force: true,
                                                  ),
                                          icon: const Icon(Icons.refresh),
                                          label: const Text('重试'),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    if (!_repository.hasCatalog)
                      const SliverToBoxAdapter(
                        child: Padding(
                          padding: EdgeInsets.all(48),
                          child: Center(child: CircularProgressIndicator()),
                        ),
                      )
                    else if (filtered.isEmpty &&
                        _repository.loadCatalog().isNotEmpty)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: const EdgeInsets.all(32),
                          child: Column(
                            children: [
                              Icon(
                                Icons.search_off,
                                size: 36,
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                              const SizedBox(height: 12),
                              Text(
                                _onlyFree ? '暂无已确认空闲的设备' : '没有匹配的设备',
                                style: theme.textTheme.titleMedium,
                              ),
                              const SizedBox(height: 8),
                              TextButton(
                                onPressed:
                                    () => setState(() {
                                      _search.clear();
                                      _onlyFree = false;
                                    }),
                                child: const Text('清除筛选'),
                              ),
                            ],
                          ),
                        ),
                      )
                    else if (filtered.isNotEmpty)
                      SliverPadding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        sliver: SliverList.builder(
                          itemCount: (filtered.length / columns).ceil(),
                          itemBuilder:
                              (context, row) => Padding(
                                padding: const EdgeInsets.only(bottom: 8),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: List.generate(columns, (column) {
                                    final index = row * columns + column;
                                    return Expanded(
                                      child: Padding(
                                        padding: EdgeInsets.only(
                                          left: column == 0 ? 0 : 8,
                                        ),
                                        child:
                                            index >= filtered.length
                                                ? const SizedBox()
                                                : _buildCard(
                                                  filtered[index],
                                                  theme,
                                                ),
                                      ),
                                    );
                                  }),
                                ),
                              ),
                        ),
                      ),
                    SliverToBoxAdapter(
                      child: SafeArea(
                        top: false,
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Text(
                            '数据来自第三方充电平台，请以现场为准。',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  /// One grid card, wrapped with a reveal key and tinted while the map-opened
  /// device is being focused.
  Widget _buildCard(ChargingPileDevice device, ThemeData theme) {
    final card = ChargingPileDeviceCard(
      device: device,
      entry: _repository.stateFor(device.id),
      freshness: _repository.freshnessFor(device.id),
      loading: _repository.isRefreshing,
      favorite: _favorites.contains(device.id),
      onFavorite: () => _toggleFavorite(device.id),
      onMap: () => _openOnMap(device),
      onOpen: () => _showDevice(device),
      showArea: _area == null,
    );
    if (device.id != _highlighted) return card;
    return KeyedSubtree(
      key: _deviceKey(device.id),
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          color: theme.colorScheme.primary.withValues(alpha: 0.12),
        ),
        child: card,
      ),
    );
  }
}
