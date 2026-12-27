import 'package:flutter/material.dart';

import '../../capabilities/second_classroom_account_capability.dart';
import '../../services/logging/logger.dart';
import '../../widgets/adaptive_confirmation_dialog.dart';
import '../../widgets/adaptive_feedback.dart';
import '../../widgets/app_bottom_sheet.dart';
import '../../widgets/app_pagination_footer.dart';
import '../../widgets/app_search_field.dart';
import '../../widgets/compact_badge.dart';
import 'second_classroom_account_page.dart';
import 'second_classroom_adapter.dart';
import 'second_classroom_detail_page.dart';
import 'second_classroom_login_form.dart';
import 'second_classroom_models.dart';
import 'second_classroom_web_page.dart';

enum _SecondClassroomTab { activities, mine }

class _RegisteredSnapshot {
  const _RegisteredSnapshot({
    required this.ids,
    required this.summaries,
    required this.complete,
  });

  final Set<String> ids;
  final List<SecondClassroomActivitySummary> summaries;
  final bool complete;
}

/// 第二课堂原生主页。
///
/// 底部采用 Material 3 `NavigationBar`（`活动 | 我的`）：
/// - `活动`：公开活动卡片流（首屏合并标注已报名，筛选面板支持「仅显示收藏」），
///   右下角悬浮按钮进入独立官网 WebView（已登录态由宿主注入会话）
/// - `我的`：合并原「第二课堂账号」与「我的活动」，上半部展示个人资料与账号操作，
///   下半部展示已报名活动卡片流（已登录态绝不再展示登录表单）
class SecondClassroomPage extends StatefulWidget {
  const SecondClassroomPage({
    super.key,
    this.accountCapability,
    this.favoritesStore,
  });

  final SecondClassroomAccountCapability? accountCapability;
  final SecondClassroomFavoritesStore? favoritesStore;

  @override
  State<SecondClassroomPage> createState() => _SecondClassroomPageState();
}

class _SecondClassroomPageState extends State<SecondClassroomPage> {
  final _searchController = TextEditingController();
  final _accountController = TextEditingController();
  final _passwordController = TextEditingController();

  late final SecondClassroomAccountCapability _capability =
      widget.accountCapability ?? SecondClassroomAccountCapability.current;
  late final SecondClassroomFavoritesStore _favoritesStore =
      widget.favoritesStore ?? SecondClassroomFavoritesStore();

  bool _checkingAuth = true;
  bool _authenticated = false;
  String? _savedUsername;
  bool _rememberCredentials = true;
  bool _signingIn = false;
  bool _signingOut = false;
  String? _loginError;

  _SecondClassroomTab _tab = _SecondClassroomTab.activities;
  bool _searchOpen = false;
  String _searchQuery = '';

  SecondClassroomLifecycle? _statusFilter;
  Set<SecondClassroomCampus> _campusFilters = {};
  String? _categoryFilter;
  bool _onlyFavorites = false;
  bool _onlyUnfilled = false;
  bool _onlyUnregistered = false;
  bool _excludeSupplemental = false;
  SecondClassroomSort _sort = SecondClassroomSort.official;
  Set<String> _favoriteIds = {};

  SecondClassroomUserProfile? _profile;
  bool _loadingProfile = false;

  final List<SecondClassroomActivitySummary> _items = [];
  List<SecondClassroomActivitySummary> _mySnapshot = const [];
  Set<String> _registeredIds = {};
  int _pageNum = 0;
  bool _hasMore = false;
  bool _loadingList = false;
  bool _loadingMore = false;
  String? _listError;
  String? _loadMoreError;
  int _requestToken = 0;
  int _profileRequestToken = 0;
  int _authSyncToken = 0;
  bool _registeredIdsComplete = false;
  bool _aggregateTruncated = false;
  String? _publicFullyLoadedQuery;

  @override
  void initState() {
    super.initState();
    _capability.changes.addListener(_onAuthChanged);
    _loadFavorites();
    _bootstrap();
  }

  @override
  void dispose() {
    _capability.changes.removeListener(_onAuthChanged);
    _searchController.dispose();
    _accountController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  Future<void> _loadFavorites() async {
    try {
      final loaded = await _favoritesStore.load();
      if (mounted) setState(() => _favoriteIds = loaded);
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
    }
  }

  Future<void> _toggleFavorite(String id) async {
    if (id.isEmpty) return;
    final next = Set<String>.from(_favoriteIds);
    if (!next.add(id)) {
      next.remove(id);
    }
    setState(() => _favoriteIds = next);
    try {
      await _favoritesStore.save(next);
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
    }
  }

  void _onAuthChanged() {
    _syncAuthState(reloadData: false);
  }

  Future<void> _bootstrap() async {
    await _syncAuthState(reloadData: true);
  }

  void _invalidateAccountScopedRequests() {
    _requestToken++;
    _profileRequestToken++;
    _loadingList = false;
    _loadingMore = false;
    _loadingProfile = false;
    _aggregateTruncated = false;
  }

  void _clearAccountScopedData() {
    _profile = null;
    _items.clear();
    _mySnapshot = const [];
    _registeredIds = {};
    _registeredIdsComplete = false;
    _pageNum = 0;
    _hasMore = false;
    _listError = null;
    _loadMoreError = null;
    _aggregateTruncated = false;
    _publicFullyLoadedQuery = null;
  }

  void _applyAuthFailure(SecondClassroomException error) {
    _authSyncToken++;
    _invalidateAccountScopedRequests();
    if (!mounted) return;
    setState(() {
      _authenticated = false;
      _checkingAuth = false;
      _loginError = error.userMessage;
      _clearAccountScopedData();
    });
  }

  Future<void> _syncAuthState({required bool reloadData}) async {
    final syncToken = ++_authSyncToken;
    try {
      final state = await _capability.readStatus();
      if (!mounted || syncToken != _authSyncToken) return;
      final wasAuthenticated = _authenticated;
      final previousUsername = _savedUsername;
      final authChanged =
          wasAuthenticated != state.isAuthenticated ||
          (state.isAuthenticated && previousUsername != state.savedUsername);
      if (authChanged) _invalidateAccountScopedRequests();
      setState(() {
        _authenticated = state.isAuthenticated;
        _savedUsername = state.savedUsername;
        _checkingAuth = false;
        if (authChanged) _clearAccountScopedData();
        if (!state.isAuthenticated &&
            state.savedUsername != null &&
            _accountController.text.isEmpty) {
          _accountController.text = state.savedUsername!;
        }
        if (!state.isAuthenticated) {
          _searchOpen = false;
          _searchController.clear();
          _searchQuery = '';
          _tab = _SecondClassroomTab.activities;
        }
      });
      if (state.isAuthenticated && (reloadData || authChanged)) {
        await Future.wait([_loadProfile(), _reloadList()]);
      }
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      if (!mounted || syncToken != _authSyncToken) return;
      _invalidateAccountScopedRequests();
      setState(() {
        _checkingAuth = false;
        _authenticated = false;
        _clearAccountScopedData();
      });
    }
  }

  Future<void> _handleSignIn() async {
    if (_signingIn) return;
    setState(() {
      _signingIn = true;
      _loginError = null;
    });
    try {
      await _capability.signIn(
        username: _accountController.text,
        password: _passwordController.text,
        rememberCredentials: _rememberCredentials,
      );
      if (!mounted) return;
      _passwordController.clear();
      setState(() {
        _signingIn = false;
        _loginError = null;
        _tab = _SecondClassroomTab.activities;
      });
      await _syncAuthState(reloadData: true);
    } on SecondClassroomException catch (error) {
      if (!mounted) return;
      setState(() {
        _loginError = error.userMessage;
        _signingIn = false;
      });
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      if (!mounted) return;
      setState(() {
        _loginError = '登录失败，请稍后重试';
        _signingIn = false;
      });
    }
  }

  Future<void> _handleSignOut() async {
    if (_signingOut) return;
    final confirmed = await showAdaptiveConfirmationDialog(
      context,
      title: '退出第二课堂？',
      message: '将清除本机保存的账号与登录状态，不影响校园账号。',
      confirmLabel: '退出',
      destructive: true,
    );
    if (confirmed != true || !mounted) return;
    _authSyncToken++;
    _invalidateAccountScopedRequests();
    setState(() => _signingOut = true);
    try {
      await _capability.signOut();
      if (!mounted) return;
      _accountController.clear();
      _passwordController.clear();
      setState(() {
        _authenticated = false;
        _savedUsername = null;
        _clearAccountScopedData();
        _signingOut = false;
        _tab = _SecondClassroomTab.activities;
        _searchOpen = false;
        _searchController.clear();
        _searchQuery = '';
      });
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已退出登录')));
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      if (!mounted) return;
      setState(() => _signingOut = false);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('退出失败，请稍后重试')));
    }
  }

  Future<void> _loadProfile() async {
    if (_loadingProfile) return;
    final requestToken = ++_profileRequestToken;
    final session = _capability.sessionGeneration;
    _loadingProfile = true;
    try {
      final raw = await _capability.fetchMyInfo();
      if (!mounted ||
          requestToken != _profileRequestToken ||
          session != _capability.sessionGeneration) {
        return;
      }
      setState(() => _profile = SecondClassroomUserProfile.fromJson(raw));
    } on SecondClassroomException catch (error) {
      if (!mounted ||
          requestToken != _profileRequestToken ||
          session != _capability.sessionGeneration) {
        return;
      }
      if (error.type == SecondClassroomErrorType.stale) return;
      if (error.type == SecondClassroomErrorType.notAuthenticated ||
          error.type == SecondClassroomErrorType.authExpired ||
          error.type == SecondClassroomErrorType.invalidCredentials) {
        _applyAuthFailure(error);
      }
    } on Object catch (error, stackTrace) {
      if (!mounted || requestToken != _profileRequestToken) return;
      AppLogger.error(error, stackTrace: stackTrace);
    } finally {
      if (requestToken == _profileRequestToken) {
        _loadingProfile = false;
      }
    }
  }

  Future<_RegisteredSnapshot?> _loadRegisteredSnapshot() async {
    try {
      final page = await _capability.fetchAllActivities(myOnly: true);
      return _RegisteredSnapshot(
        ids: {
          for (final row in page.rows)
            if ('${row['id'] ?? ''}'.trim().isNotEmpty)
              '${row['id'] ?? ''}'.trim(),
        },
        summaries: [
          for (final row in page.rows)
            SecondClassroomActivitySummary.fromRow(row),
        ],
        complete: !page.isTruncated,
      );
    } on Object catch (error) {
      AppLogger.warn('第二课堂已报名状态预取失败 (${error.runtimeType})');
      return null;
    }
  }

  Future<void> _reloadList() async {
    final tab = _tab;
    final token = ++_requestToken;
    final session = _capability.sessionGeneration;
    final myOnly = tab == _SecondClassroomTab.mine;
    final query = _searchQuery;
    final aggregate = !myOnly && _activeFilterCount > 0;
    setState(() {
      _loadingList = true;
      _loadingMore = false;
      _listError = null;
      _loadMoreError = null;
      _items.clear();
      _pageNum = 0;
      _hasMore = false;
      _aggregateTruncated = false;
      _publicFullyLoadedQuery = null;
    });
    try {
      final pageFuture =
          myOnly
              ? _capability.fetchActivitiesPage(myOnly: true, pageNum: 1)
              : aggregate
              ? _capability.fetchAllActivities(
                myOnly: false,
                search: query,
              )
              : _capability.fetchActivitiesPage(
                myOnly: false,
                pageNum: 1,
                search: query,
              );
      final registeredFuture = myOnly ? null : _loadRegisteredSnapshot();
      final page = await pageFuture;
      final registered =
          registeredFuture == null ? null : await registeredFuture;
      if (!mounted ||
          token != _requestToken ||
          session != _capability.sessionGeneration) {
        return;
      }

      final nextRegisteredIds =
          myOnly
              ? {
                for (final row in page.rows)
                  if ('${row['id'] ?? ''}'.trim().isNotEmpty)
                    '${row['id'] ?? ''}'.trim(),
              }
              : (registered?.ids ?? _registeredIds);
      final nextMySnapshot =
          myOnly
              ? page.rows.map(SecondClassroomActivitySummary.fromRow).toList()
              : (registered?.summaries ?? _mySnapshot);
      final normalizedRows =
          myOnly
              ? page.rows
              : page.rows
                  .map(
                    (row) =>
                        nextRegisteredIds.contains('${row['id'] ?? ''}'.trim())
                            ? {...row, 'registered': true}
                            : row,
                  )
                  .toList();
      setState(() {
        _registeredIds = nextRegisteredIds;
        _registeredIdsComplete =
            myOnly
                ? !page.hasMore
                : (registered?.complete ?? _registeredIdsComplete);
        _mySnapshot = nextMySnapshot;
        _items
          ..clear()
          ..addAll(normalizedRows.map(SecondClassroomActivitySummary.fromRow));
        _pageNum = page.pageNum;
        _hasMore = aggregate ? false : page.hasMore;
        _aggregateTruncated = !myOnly && page.isTruncated;
        _publicFullyLoadedQuery =
            !myOnly && (aggregate || !page.hasMore) ? query : null;
        _loadingList = false;
      });
    } on SecondClassroomException catch (error) {
      if (!mounted ||
          token != _requestToken ||
          session != _capability.sessionGeneration) {
        return;
      }
      if (error.type == SecondClassroomErrorType.stale) return;
      if (error.type == SecondClassroomErrorType.notAuthenticated ||
          error.type == SecondClassroomErrorType.authExpired ||
          error.type == SecondClassroomErrorType.invalidCredentials) {
        _applyAuthFailure(error);
        return;
      }
      setState(() {
        _listError = error.userMessage;
        _loadingList = false;
      });
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      if (!mounted ||
          token != _requestToken ||
          session != _capability.sessionGeneration) {
        return;
      }
      setState(() {
        _listError = '活动列表加载失败';
        _loadingList = false;
      });
    }
  }

  Future<void> _loadMore() async {
    if (_loadingList || _loadingMore || !_hasMore) return;
    final token = _requestToken;
    final session = _capability.sessionGeneration;
    final nextPage = _pageNum + 1;
    final myOnly = _tab == _SecondClassroomTab.mine;
    final query = _searchQuery;
    setState(() {
      _loadingMore = true;
      _loadMoreError = null;
    });
    try {
      final page = await _capability.fetchActivitiesPage(
        myOnly: myOnly,
        pageNum: nextPage,
        search: myOnly ? '' : query,
      );
      if (!mounted ||
          token != _requestToken ||
          session != _capability.sessionGeneration) {
        return;
      }
      final existingIds = {for (final item in _items) item.id};
      final incoming = page.rows
          .map(
            (row) =>
                !myOnly && _registeredIds.contains('${row['id'] ?? ''}')
                    ? {...row, 'registered': true}
                    : row,
          )
          .map(SecondClassroomActivitySummary.fromRow)
          .where((item) => item.id.isEmpty || existingIds.add(item.id));
      setState(() {
        if (myOnly) {
          _registeredIds = {
            ..._registeredIds,
            ...incoming.map((item) => item.id),
          };
          _registeredIdsComplete = !page.hasMore;
        }
        _items.addAll(incoming);
        _pageNum = page.pageNum;
        _hasMore = page.hasMore;
        if (!myOnly && !page.hasMore) {
          _publicFullyLoadedQuery = query;
          _aggregateTruncated = page.isTruncated;
        }
        _loadingMore = false;
      });
    } on SecondClassroomException catch (error) {
      if (!mounted ||
          token != _requestToken ||
          session != _capability.sessionGeneration) {
        return;
      }
      if (error.type == SecondClassroomErrorType.stale) return;
      if (error.type == SecondClassroomErrorType.notAuthenticated ||
          error.type == SecondClassroomErrorType.authExpired ||
          error.type == SecondClassroomErrorType.invalidCredentials) {
        _applyAuthFailure(error);
        return;
      }
      setState(() {
        _loadMoreError = error.userMessage;
        _loadingMore = false;
      });
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      if (!mounted ||
          token != _requestToken ||
          session != _capability.sessionGeneration) {
        return;
      }
      setState(() {
        _loadMoreError = '加载更多失败';
        _loadingMore = false;
      });
    }
  }

  int get _activeFilterCount {
    var count = 0;
    if (_statusFilter != null) count++;
    count += _campusFilters.length;
    if (_categoryFilter != null) count++;
    if (_onlyFavorites) count++;
    if (_onlyUnfilled) count++;
    if (_onlyUnregistered) count++;
    if (_excludeSupplemental) count++;
    if (_sort != SecondClassroomSort.official) count++;
    return count;
  }

  bool get _usesClientSideListTools =>
      _tab == _SecondClassroomTab.activities && _activeFilterCount > 0;

  String? get _listScopeNotice {
    if (!_usesClientSideListTools || _loadingList) return null;
    if (_onlyUnregistered && !_registeredIdsComplete) {
      return '已报名状态未完整获取，未报名筛选可能包含实际已报名的活动。';
    }
    final count = _items.length;
    if (_aggregateTruncated) {
      return '筛选与排序基于前 $count 条公开活动（接口最多 $secondClassroomMaxListPages 页）';
    }
    return '筛选与排序已扫描当前条件下全部 $count 条公开活动';
  }

  void _resetFilters() {
    setState(() {
      _statusFilter = null;
      _campusFilters = {};
      _categoryFilter = null;
      _onlyFavorites = false;
      _onlyUnfilled = false;
      _onlyUnregistered = false;
      _excludeSupplemental = false;
      _sort = SecondClassroomSort.official;
    });
  }

  List<SecondClassroomActivitySummary> get _filteredItems {
    if (_tab == _SecondClassroomTab.mine) return _items;
    final candidates = <SecondClassroomActivitySummary>[..._items];
    if (_onlyFavorites && _mySnapshot.isNotEmpty) {
      final existingIds = {for (final item in candidates) item.id};
      final query = _searchQuery.toLowerCase();
      for (final item in _mySnapshot) {
        if (!_favoriteIds.contains(item.id) || existingIds.contains(item.id)) {
          continue;
        }
        if (query.isNotEmpty &&
            !item.name.toLowerCase().contains(query) &&
            !item.address.toLowerCase().contains(query)) {
          continue;
        }
        candidates.add(item);
      }
    }
    final result =
        candidates.where((item) {
          if (_onlyFavorites && !_favoriteIds.contains(item.id)) {
            return false;
          }
          if (_statusFilter != null && item.lifecycle != _statusFilter) {
            return false;
          }
          if (_campusFilters.isNotEmpty &&
              !item.campusGroups.any(_campusFilters.contains)) {
            return false;
          }
          if (_categoryFilter != null &&
              item.categoryGroup != _categoryFilter) {
            return false;
          }
          if (_onlyUnfilled && item.isUnfilled != true) {
            return false;
          }
          if (_onlyUnregistered && item.registered) {
            return false;
          }
          if (_excludeSupplemental && item.isSupplemental) {
            return false;
          }
          return true;
        }).toList();

    switch (_sort) {
      case SecondClassroomSort.official:
        break;
      case SecondClassroomSort.startTimeAsc:
        result.sort((a, b) {
          if (a.startTime == null && b.startTime == null) return 0;
          if (a.startTime == null) return 1;
          if (b.startTime == null) return -1;
          return a.startTime!.compareTo(b.startTime!);
        });
      case SecondClassroomSort.hoursDesc:
        result.sort((a, b) {
          final av = a.hoursValue ?? -1;
          final bv = b.hoursValue ?? -1;
          return bv.compareTo(av);
        });
    }
    return result;
  }

  Future<void> _openFilterSheet() async {
    var status = _statusFilter;
    final campuses = Set<SecondClassroomCampus>.from(_campusFilters);
    var category = _categoryFilter;
    var onlyFavorites = _onlyFavorites;
    var onlyUnfilled = _onlyUnfilled;
    var onlyUnregistered = _onlyUnregistered;
    var excludeSupplemental = _excludeSupplemental;
    var sort = _sort;

    await showAppBottomSheet<void>(
      context: context,
      builder:
          (context) => StatefulBuilder(
            builder: (context, setSheetState) {
              final theme = Theme.of(context);
              return Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '筛选与排序',
                            style: theme.textTheme.titleLarge,
                          ),
                        ),
                        TextButton(
                          onPressed: () {
                            setSheetState(() {
                              status = null;
                              campuses.clear();
                              category = null;
                              onlyFavorites = false;
                              onlyUnfilled = false;
                              onlyUnregistered = false;
                              excludeSupplemental = false;
                              sort = SecondClassroomSort.official;
                            });
                          },
                          child: const Text('重置'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Flexible(
                      child: SingleChildScrollView(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text('状态', style: theme.textTheme.titleSmall),
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 8,
                              runSpacing: 6,
                              children: [
                                ChoiceChip(
                                  label: const Text('全部'),
                                  selected: status == null,
                                  onSelected:
                                      (_) => setSheetState(() => status = null),
                                ),
                                for (final entry in const [
                                  SecondClassroomLifecycle.enrollPending,
                                  SecondClassroomLifecycle.enrolling,
                                  SecondClassroomLifecycle.enrollClosed,
                                  SecondClassroomLifecycle.ongoing,
                                  SecondClassroomLifecycle.ended,
                                ])
                                  ChoiceChip(
                                    label: Text(
                                      secondClassroomLifecycleLabel(entry),
                                    ),
                                    selected: status == entry,
                                    onSelected:
                                        (_) =>
                                            setSheetState(() => status = entry),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 16),
                            Text('校区', style: theme.textTheme.titleSmall),
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 8,
                              runSpacing: 6,
                              children: [
                                ChoiceChip(
                                  label: const Text('全部'),
                                  selected: campuses.isEmpty,
                                  onSelected:
                                      (_) => setSheetState(campuses.clear),
                                ),
                                for (final entry
                                    in SecondClassroomCampus.values)
                                  FilterChip(
                                    label: Text(
                                      secondClassroomCampusLabel(entry),
                                    ),
                                    selected: campuses.contains(entry),
                                    onSelected:
                                        (selected) => setSheetState(() {
                                          if (selected) {
                                            campuses.add(entry);
                                          } else {
                                            campuses.remove(entry);
                                          }
                                        }),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 16),
                            Text('类别', style: theme.textTheme.titleSmall),
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 8,
                              runSpacing: 6,
                              children: [
                                ChoiceChip(
                                  label: const Text('全部'),
                                  selected: category == null,
                                  onSelected:
                                      (_) =>
                                          setSheetState(() => category = null),
                                ),
                                for (final group
                                    in secondClassroomCategoryGroups)
                                  ChoiceChip(
                                    label: Text(group),
                                    selected: category == group,
                                    onSelected:
                                        (_) => setSheetState(
                                          () => category = group,
                                        ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            Text('条件', style: theme.textTheme.titleSmall),
                            CheckboxListTile(
                              contentPadding: EdgeInsets.zero,
                              title: const Text('仅显示收藏'),
                              value: onlyFavorites,
                              onChanged:
                                  (v) => setSheetState(
                                    () => onlyFavorites = v ?? false,
                                  ),
                            ),
                            CheckboxListTile(
                              contentPadding: EdgeInsets.zero,
                              title: const Text('未报满'),
                              value: onlyUnfilled,
                              onChanged:
                                  (v) => setSheetState(
                                    () => onlyUnfilled = v ?? false,
                                  ),
                            ),
                            CheckboxListTile(
                              contentPadding: EdgeInsets.zero,
                              title: const Text('未报名'),
                              value: onlyUnregistered,
                              onChanged:
                                  (v) => setSheetState(
                                    () => onlyUnregistered = v ?? false,
                                  ),
                            ),
                            CheckboxListTile(
                              contentPadding: EdgeInsets.zero,
                              title: const Text('排除补录'),
                              value: excludeSupplemental,
                              onChanged:
                                  (v) => setSheetState(
                                    () => excludeSupplemental = v ?? false,
                                  ),
                            ),
                            const SizedBox(height: 8),
                            Text('排序', style: theme.textTheme.titleSmall),
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 8,
                              runSpacing: 6,
                              children: [
                                for (final entry in SecondClassroomSort.values)
                                  ChoiceChip(
                                    label: Text(
                                      secondClassroomSortLabel(entry),
                                    ),
                                    selected: sort == entry,
                                    onSelected:
                                        (_) =>
                                            setSheetState(() => sort = entry),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 8),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    FilledButton(
                      onPressed: () {
                        _updateFilters(() {
                          _statusFilter = status;
                          _campusFilters = Set.unmodifiable(campuses);
                          _categoryFilter = category;
                          _onlyFavorites = onlyFavorites;
                          _onlyUnfilled = onlyUnfilled;
                          _onlyUnregistered = onlyUnregistered;
                          _excludeSupplemental = excludeSupplemental;
                          _sort = sort;
                        });
                        Navigator.of(context).pop();
                      },
                      child: const Text('应用'),
                    ),
                  ],
                ),
              );
            },
          ),
    );
  }

  void _openOfficialWeb() {
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => SecondClassroomWebPage(accountCapability: _capability),
      ),
    );
  }

  void _openDetail(SecondClassroomActivitySummary item) {
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder:
            (_) => SecondClassroomDetailPage(
              capability: _capability,
              activity: item,
              userProfile: _profile,
              isFavorite: _favoriteIds.contains(item.id),
              onToggleFavorite: () => _toggleFavorite(item.id),
            ),
      ),
    );
  }

  void _toggleSearch() {
    setState(() {
      _searchOpen = !_searchOpen;
      if (!_searchOpen && _searchQuery.isNotEmpty) {
        _searchController.clear();
        _searchQuery = '';
        if (_tab == _SecondClassroomTab.activities) _reloadList();
      }
    });
  }

  void _selectTab(_SecondClassroomTab next) {
    if (_tab == next) return;
    setState(() {
      _tab = next;
      if (next == _SecondClassroomTab.mine) {
        _searchOpen = false;
        _publicFullyLoadedQuery = null;
      }
    });
    _reloadList();
  }

  void _updateFilters(VoidCallback update) {
    setState(update);
    if (_tab != _SecondClassroomTab.activities) return;
    final needsAggregate =
        _activeFilterCount > 0 &&
        (_listError != null || _publicFullyLoadedQuery != _searchQuery);
    final needsRegisteredRefresh =
        _onlyUnregistered && !_registeredIdsComplete;
    if (needsAggregate || needsRegisteredRefresh) {
      _reloadList();
    }
  }

  List<Widget> _buildActiveFilterChips() {
    if (_tab != _SecondClassroomTab.activities) return const [];
    final chips = <Widget>[];
    if (_onlyFavorites) {
      chips.add(
        InputChip(
          label: const Text('仅显示收藏'),
          onDeleted: () => _updateFilters(() => _onlyFavorites = false),
        ),
      );
    }
    if (_statusFilter case final status?) {
      chips.add(
        InputChip(
          label: Text(secondClassroomLifecycleLabel(status)),
          onDeleted: () => _updateFilters(() => _statusFilter = null),
        ),
      );
    }
    for (final campus in SecondClassroomCampus.values) {
      if (_campusFilters.contains(campus)) {
        chips.add(
          InputChip(
            label: Text(secondClassroomCampusLabel(campus)),
            onDeleted:
                () => _updateFilters(() {
                  _campusFilters = Set.unmodifiable(
                    Set<SecondClassroomCampus>.from(_campusFilters)
                      ..remove(campus),
                  );
                }),
          ),
        );
      }
    }
    if (_categoryFilter case final category?) {
      chips.add(
        InputChip(
          label: Text(category),
          onDeleted: () => _updateFilters(() => _categoryFilter = null),
        ),
      );
    }
    if (_onlyUnfilled) {
      chips.add(
        InputChip(
          label: const Text('未报满'),
          onDeleted: () => _updateFilters(() => _onlyUnfilled = false),
        ),
      );
    }
    if (_onlyUnregistered) {
      chips.add(
        InputChip(
          label: const Text('未报名'),
          onDeleted: () => _updateFilters(() => _onlyUnregistered = false),
        ),
      );
    }
    if (_excludeSupplemental) {
      chips.add(
        InputChip(
          label: const Text('排除补录'),
          onDeleted: () => _updateFilters(() => _excludeSupplemental = false),
        ),
      );
    }
    if (_sort != SecondClassroomSort.official) {
      chips.add(
        InputChip(
          label: Text(secondClassroomSortLabel(_sort)),
          onDeleted:
              () => _updateFilters(() => _sort = SecondClassroomSort.official),
        ),
      );
    }
    return chips;
  }

  @override
  Widget build(BuildContext context) {
    final filterCount = _activeFilterCount;
    final showListTools =
        _authenticated && _tab == _SecondClassroomTab.activities;
    final title = switch (_tab) {
      _SecondClassroomTab.activities => '第二课堂',
      _SecondClassroomTab.mine => '我的',
    };

    return Scaffold(
      appBar: AppBar(
        title: Text(_authenticated ? title : '第二课堂'),
        actions: [
          if (showListTools) ...[
            IconButton(
              tooltip: _searchOpen ? '收起搜索' : '搜索',
              onPressed: _toggleSearch,
              icon: Icon(_searchOpen ? Icons.close : Icons.search),
            ),
            Badge(
              isLabelVisible: filterCount > 0,
              label: Text('$filterCount'),
              child: IconButton(
                tooltip: '筛选与排序',
                onPressed: _openFilterSheet,
                icon: const Icon(Icons.tune),
              ),
            ),
          ] else if (!_authenticated)
            IconButton(
              tooltip: '官网网页',
              onPressed: _openOfficialWeb,
              icon: const Icon(Icons.open_in_browser_outlined),
            ),
        ],
      ),
      body:
          _checkingAuth
              ? const AdaptiveLoadingState()
              : _authenticated
              ? _buildAuthenticatedBody(context)
              : _buildLoginBody(context),
      floatingActionButton:
          showListTools
              ? FloatingActionButton(
                tooltip: '官网网页',
                onPressed: _openOfficialWeb,
                child: const Icon(Icons.language_outlined),
              )
              : null,
      bottomNavigationBar:
          _authenticated
              ? NavigationBar(
                selectedIndex: _tab.index,
                onDestinationSelected:
                    (index) => _selectTab(_SecondClassroomTab.values[index]),
                destinations: const [
                  NavigationDestination(
                    icon: Icon(Icons.explore_outlined),
                    selectedIcon: Icon(Icons.explore),
                    label: '活动',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.person_outline),
                    selectedIcon: Icon(Icons.person),
                    label: '我的',
                  ),
                ],
              )
              : null,
    );
  }

  Widget _buildLoginBody(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(24, 24, 24, 32),
          children: [
            const Icon(Icons.volunteer_activism_outlined, size: 48),
            const SizedBox(height: 12),
            Text(
              '登录第二课堂',
              textAlign: TextAlign.center,
              style: theme.textTheme.headlineSmall,
            ),
            const SizedBox(height: 8),
            Text(
              '独立于校园账号，密码可能不同。',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 24),
            SecondClassroomLoginForm(
              accountController: _accountController,
              passwordController: _passwordController,
              rememberCredentials: _rememberCredentials,
              onRememberChanged:
                  (value) => setState(() => _rememberCredentials = value),
              busy: _signingIn,
              errorText: _loginError,
              onSubmit: _handleSignIn,
              footer: TextButton.icon(
                onPressed: _openOfficialWeb,
                icon: const Icon(Icons.open_in_browser_outlined),
                label: const Text('官网网页'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAuthenticatedBody(BuildContext context) {
    if (_tab == _SecondClassroomTab.mine) {
      return _buildMineTab(context);
    }
    final activeChips = _buildActiveFilterChips();
    final showTopControls = _searchOpen || activeChips.isNotEmpty;

    return Column(
      children: [
        if (showTopControls)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 900),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_searchOpen)
                      AppSearchField(
                        controller: _searchController,
                        hintText: '搜索活动',
                        autofocus: true,
                        onSubmitted: (value) {
                          setState(() => _searchQuery = value.trim());
                          _reloadList();
                        },
                        onClear: () {
                          setState(() => _searchQuery = '');
                          _reloadList();
                        },
                      ),
                    if (activeChips.isNotEmpty) ...[
                      if (_searchOpen) const SizedBox(height: 8),
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            for (var i = 0; i < activeChips.length; i++) ...[
                              if (i > 0) const SizedBox(width: 6),
                              activeChips[i],
                            ],
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        if (_listScopeNotice case final scopeNotice?)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              scopeNotice,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        Expanded(child: _buildCardListTab(context)),
      ],
    );
  }

  Widget _buildMineTab(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final headerWidgets = <Widget>[
      SecondClassroomAccountCard(
        profile: _profile,
        savedUsername: _savedUsername,
        busy: _signingOut,
        onOpenOfficialWeb: _openOfficialWeb,
        onSignOut: _handleSignOut,
      ),
      const SizedBox(height: 16),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Text(
          '我的活动',
          style: theme.textTheme.titleSmall?.copyWith(
            color: colors.onSurfaceVariant,
          ),
        ),
      ),
      const SizedBox(height: 8),
    ];

    return RefreshIndicator(
      onRefresh: () => Future.wait([_loadProfile(), _reloadList()]),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 900),
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
            children: [
              ...headerWidgets,
              if (_loadingList)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 48),
                  child: AdaptiveLoadingState(),
                )
              else if (_listError != null)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 24),
                  child: AdaptiveErrorState(
                    title: _listError!,
                    onRetry: _reloadList,
                  ),
                )
              else if (_items.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 40),
                  child: AdaptiveStatusState(
                    icon: Icons.event_note_outlined,
                    message: '暂无已报名活动',
                  ),
                )
              else ...[
                for (var i = 0; i < _items.length; i++) ...[
                  if (i > 0) const SizedBox(height: 12),
                  _ActivityCard(
                    item: _items[i],
                    hourUnit: _profile?.hourUnit ?? '积分',
                    isFavorite: _favoriteIds.contains(_items[i].id),
                    onToggleFavorite: () => _toggleFavorite(_items[i].id),
                    onTap: () => _openDetail(_items[i]),
                  ),
                ],
                AppPaginationFooter(
                  loading: _loadingMore,
                  hasMore: _hasMore,
                  error: _loadMoreError,
                  onLoadMore: _loadMore,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCardListTab(BuildContext context) {
    if (_loadingList) {
      return const AdaptiveLoadingState();
    }
    if (_listError != null) {
      return AdaptiveErrorState(title: _listError!, onRetry: _reloadList);
    }
    final visibleItems = _filteredItems;
    if (visibleItems.isEmpty) {
      final hasFilters = _activeFilterCount > 0 || _searchQuery.isNotEmpty;
      final emptyMessage =
          _onlyFavorites
              ? (hasFilters && _activeFilterCount > 1 ? '没有符合条件的收藏' : '暂无收藏活动')
              : (hasFilters ? '没有符合条件的活动' : '暂无活动');
      final actions = <Widget>[
        if (_hasMore)
          TextButton.icon(
            onPressed: _loadingMore ? null : _loadMore,
            icon:
                _loadingMore
                    ? const SizedBox.square(
                      dimension: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                    : const Icon(Icons.expand_more),
            label: const Text('加载更多'),
          ),
        if (hasFilters)
          TextButton(
            onPressed: () {
              final queryChanged = _searchQuery.isNotEmpty;
              _searchController.clear();
              setState(() => _searchQuery = '');
              _resetFilters();
              if (queryChanged || _listError != null) {
                _reloadList();
              }
            },
            child: const Text('清除筛选'),
          ),
      ];
      return AdaptiveStatusState(
        icon: _onlyFavorites ? Icons.star_border : Icons.event_note_outlined,
        message: emptyMessage,
        action:
            actions.isEmpty
                ? null
                : Wrap(
                  spacing: 8,
                  alignment: WrapAlignment.center,
                  children: actions,
                ),
      );
    }

    final totalCount = visibleItems.length + 1;

    return RefreshIndicator(
      onRefresh: () => Future.wait([_loadProfile(), _reloadList()]),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 900),
          child: ListView.separated(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 88),
            itemCount: totalCount,
            separatorBuilder: (context, index) {
              if (index >= visibleItems.length - 1) {
                return const SizedBox.shrink();
              }
              return const SizedBox(height: 12);
            },
            itemBuilder: (context, index) {
              if (index == visibleItems.length) {
                return AppPaginationFooter(
                  loading: _loadingMore,
                  hasMore: _hasMore,
                  error: _loadMoreError,
                  onLoadMore: _loadMore,
                );
              }
              final item = visibleItems[index];
              return _ActivityCard(
                item: item,
                hourUnit: _profile?.hourUnit ?? '积分',
                isFavorite: _favoriteIds.contains(item.id),
                onToggleFavorite: () => _toggleFavorite(item.id),
                onTap: () => _openDetail(item),
              );
            },
          ),
        ),
      ),
    );
  }
}

class _ActivityCard extends StatelessWidget {
  const _ActivityCard({
    required this.item,
    required this.hourUnit,
    required this.isFavorite,
    required this.onToggleFavorite,
    required this.onTap,
  });

  final SecondClassroomActivitySummary item;
  final String hourUnit;
  final bool isFavorite;
  final VoidCallback onToggleFavorite;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final when =
        item.startTime == null
            ? null
            : formatSecondClassroomTime(item.startTime!);
    final campusLabels =
        item.campusGroups
            .where((c) => c != SecondClassroomCampus.other)
            .map(secondClassroomCampusLabel)
            .toList();
    final hasCapacity = item.capacityText != '人数未知';
    final isEnrolling = item.lifecycle == SecondClassroomLifecycle.enrolling;

    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 8, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        item.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium,
                      ),
                    ),
                  ),
                  if (item.hoursText.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        '+${item.hoursText} $hourUnit',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: colors.primary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: isFavorite ? '取消收藏' : '收藏',
                    onPressed: onToggleFavorite,
                    icon: Icon(
                      isFavorite ? Icons.star : Icons.star_border,
                      size: 20,
                      color:
                          isFavorite ? colors.primary : colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
              if (when != null) ...[
                const SizedBox(height: 8),
                _CardMetaLine(icon: Icons.schedule_outlined, text: when),
              ],
              if (item.address.isNotEmpty) ...[
                const SizedBox(height: 6),
                _CardMetaLine(
                  icon: Icons.location_on_outlined,
                  text: item.address,
                ),
              ],
              const SizedBox(height: 12),
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          CompactBadge(
                            label: secondClassroomLifecycleLabel(
                              item.lifecycle,
                            ),
                            backgroundColor:
                                isEnrolling
                                    ? colors.primaryContainer
                                    : colors.surfaceContainerHighest,
                            foregroundColor:
                                isEnrolling
                                    ? colors.onPrimaryContainer
                                    : colors.onSurfaceVariant,
                          ),
                          if (item.registered)
                            CompactBadge(
                              label: '已报名',
                              backgroundColor: colors.secondaryContainer,
                              foregroundColor: colors.onSecondaryContainer,
                            ),
                          if (item.isSupplemental)
                            CompactBadge(
                              label: '补录',
                              backgroundColor: colors.tertiaryContainer,
                              foregroundColor: colors.onTertiaryContainer,
                            ),
                          for (final label in campusLabels)
                            CompactBadge(
                              label: label,
                              backgroundColor: colors.surfaceContainerHighest,
                              foregroundColor: colors.onSurfaceVariant,
                            ),
                        ],
                      ),
                    ),
                    if (hasCapacity) ...[
                      const SizedBox(width: 8),
                      Text(
                        item.capacityText,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CardMetaLine extends StatelessWidget {
  const _CardMetaLine({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: Row(
        children: [
          Icon(icon, size: 15, color: color),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: color),
            ),
          ),
        ],
      ),
    );
  }
}
