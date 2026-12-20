import 'dart:async';

import 'package:flutter/material.dart';

import '../../capabilities/chaoxing_web_view.dart';
import '../../services/chaoxing/chaoxing_endpoints.dart';
import '../../services/chaoxing/chaoxing_models.dart';
import '../../services/chaoxing/chaoxing_session.dart';
import '../../services/reliability_event.dart';
import '../../services/user_error_message.dart';
import '../../widgets/adaptive_feedback.dart';
import '../../widgets/app_pagination_footer.dart';
import '../../widgets/compact_badge.dart';
import 'chaoxing_formatters.dart';
import 'chaoxing_notice_detail_page.dart';
import 'chaoxing_settings_page.dart';

class ChaoxingPage extends StatefulWidget {
  const ChaoxingPage({
    super.key,
    this.session,
    this.initialSection = ChaoxingSection.courses,
    this.onLogin,
    this.onOpenDetail,
  });

  final ChaoxingSession? session;
  final ChaoxingSection initialSection;
  final Future<bool> Function(BuildContext context, ChaoxingSession session)?
  onLogin;
  final Future<void> Function(BuildContext context, String title, Uri uri)?
  onOpenDetail;

  @override
  State<ChaoxingPage> createState() => _ChaoxingPageState();
}

class _ChaoxingPageState extends State<ChaoxingPage> {
  late final ChaoxingSession _session =
      widget.session ?? ChaoxingSession.instance;
  late ChaoxingSection _section = widget.initialSection;

  ChaoxingSessionState _authState = ChaoxingSessionState.initial;
  ChaoxingPageData? _data;
  ChaoxingException? _error;
  bool _fromCache = false;
  bool _loading = true;
  bool _loadingMore = false;
  bool _loginBusy = false;
  int _generation = 0;
  int? _identityEpoch;

  @override
  void initState() {
    super.initState();
    _session.state.addListener(_onSessionStateChanged);
    unawaited(_bootstrap());
  }

  @override
  void dispose() {
    _generation++;
    _session.state.removeListener(_onSessionStateChanged);
    super.dispose();
  }

  void _onSessionStateChanged() {
    if (!mounted) return;
    final next = _session.state.value;
    final epoch = _session.identityEpoch;
    final changed = epoch != _identityEpoch;
    setState(() {
      _authState = next;
      if (!changed) return;
      _identityEpoch = epoch;
      _generation++;
      _data = null;
      _error = null;
      _fromCache = false;
      _loadingMore = false;
      _loading = next.hasIdentity;
    });
    if (changed && next.hasIdentity) {
      unawaited(_load(force: false));
    }
  }

  Future<void> _bootstrap() async {
    try {
      await _session.initialize();
      if (mounted && _identityEpoch == null) _onSessionStateChanged();
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = const ChaoxingException(ChaoxingFailure.unavailable);
      });
      logUserFacingError(
        UserErrorContext.network,
        error,
        operationId: UserOperationId.chaoxingSync,
      );
    }
  }

  Future<void> _load({required bool force, bool more = false}) async {
    if (more && (_loading || _loadingMore || _data?.cursor == null)) return;
    final generation = ++_generation;
    final cursor = more ? _data?.cursor : null;
    setState(() {
      if (more) {
        _loadingMore = true;
      } else {
        _loading = true;
        _error = null;
      }
    });
    try {
      final result = await _session.loadSection(
        _section,
        force: force || more,
        cursor: cursor,
      );
      if (!mounted || generation != _generation) return;
      if (result.error != null) {
        logUserFacingError(
          UserErrorContext.network,
          result.error!,
          operationId: UserOperationId.chaoxingSync,
        );
      }
      setState(() {
        _loading = false;
        _loadingMore = false;
        _error = result.error;
        _fromCache = result.fromCache;
        final incoming = result.data;
        if (more && incoming != null) {
          final merged = <String, ChaoxingItem>{
            for (final item in _data?.items ?? const <ChaoxingItem>[])
              item.id: item,
            for (final item in incoming.items) item.id: item,
          };
          _data = ChaoxingPageData(
            items: merged.values.toList(growable: false),
            fetchedAt: incoming.fetchedAt,
            cursor: incoming.cursor,
          );
        } else if (!more && incoming != null) {
          _data = incoming;
        } else if (!more && result.error != null && !result.fromCache) {
          _data = null;
        }
      });
    } on ChaoxingException catch (error) {
      if (!mounted || generation != _generation) return;
      logUserFacingError(
        UserErrorContext.network,
        error,
        operationId: UserOperationId.chaoxingSync,
      );
      setState(() {
        _loading = false;
        _loadingMore = false;
        _error = error;
      });
    }
  }

  Future<void> _login() async {
    if (_loginBusy) return;
    setState(() => _loginBusy = true);
    try {
      final loginHandler =
          widget.onLogin ??
          (ctx, session) =>
              ChaoxingWebViewCapability.login(ctx, session: session);
      await loginHandler(context, _session);
    } catch (error) {
      if (!mounted) return;
      logUserFacingError(
        UserErrorContext.webView,
        error,
        operationId: UserOperationId.chaoxingSync,
      );
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(const SnackBar(content: Text('登录未完成，请重试。')));
    } finally {
      if (mounted) setState(() => _loginBusy = false);
    }
  }

  Future<void> _openItem(ChaoxingItem item) async {
    if (_section == ChaoxingSection.notices) {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder:
              (_) => ChaoxingNoticeDetailPage(
                item: item,
                session: _session,
                openDetail: widget.onOpenDetail,
              ),
        ),
      );
      return;
    }
    final uri = item.effectiveUri;
    if (uri == null) return;
    await _openWeb(item.title, uri);
  }

  Future<void> _openWeb(String title, Uri uri) =>
      openChaoxingPage(context, _session, title, uri, widget.onOpenDetail);

  void _selectSection(ChaoxingSection next) {
    if (_section == next) return;
    setState(() {
      _section = next;
      _data = null;
      _error = null;
      _fromCache = false;
    });
    if (_authState.hasIdentity) {
      unawaited(_load(force: false));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('学习通'),
        actions: [
          if (_authState.hasIdentity) ...[
            IconButton(
              tooltip: '刷新',
              onPressed: _loading ? null : () => _load(force: true),
              icon: const Icon(Icons.refresh_outlined),
            ),
            IconButton(
              tooltip: '学习通设置',
              onPressed:
                  () => Navigator.of(context).push<void>(
                    MaterialPageRoute<void>(
                      builder: (_) => ChaoxingSettingsPage(session: _session),
                    ),
                  ),
              icon: const Icon(Icons.settings_outlined),
            ),
          ],
        ],
      ),
      body:
          !_authState.hasIdentity
              ? AdaptiveStatusState(
                icon: Icons.auto_stories_outlined,
                message: '登录后可查看学习通课程、作业、考试和通知。',
                action: FilledButton.icon(
                  onPressed: _loginBusy ? null : _login,
                  icon: const Icon(Icons.login),
                  label: Text(_loginBusy ? '准备中…' : '登录学习通'),
                ),
              )
              : Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 900),
                        child: SizedBox(
                          width: double.infinity,
                          child: SegmentedButton<ChaoxingSection>(
                            segments: const [
                              ButtonSegment(
                                value: ChaoxingSection.courses,
                                label: Text('课程'),
                              ),
                              ButtonSegment(
                                value: ChaoxingSection.assignments,
                                label: Text('作业'),
                              ),
                              ButtonSegment(
                                value: ChaoxingSection.exams,
                                label: Text('考试'),
                              ),
                              ButtonSegment(
                                value: ChaoxingSection.notices,
                                label: Text('通知'),
                              ),
                            ],
                            selected: {_section},
                            showSelectedIcon: false,
                            onSelectionChanged:
                                (selection) => _selectSection(selection.first),
                          ),
                        ),
                      ),
                    ),
                  ),
                  Expanded(child: _buildBody(context)),
                ],
              ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final data = _data;
    if (_loading && data == null) {
      return const AdaptiveLoadingState();
    }
    if (data == null && _error != null) {
      return _buildErrorState(_error!);
    }
    final items = data?.items ?? const <ChaoxingItem>[];
    if (items.isEmpty) {
      return RefreshIndicator(
        onRefresh: () => _load(force: true),
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          children: [
            const SizedBox(height: 72),
            AdaptiveStatusState(
              icon: Icons.inbox_outlined,
              message: _emptyMessage(_section),
            ),
          ],
        ),
      );
    }

    final width = MediaQuery.sizeOf(context).width;
    final textScale = MediaQuery.textScalerOf(context).scale(1);
    final useTwoColumns =
        _section == ChaoxingSection.courses && width >= 600 && textScale <= 1.3;

    return RefreshIndicator(
      onRefresh: () => _load(force: true),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
        children: [
          Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 900),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_error != null || (_fromCache && data != null))
                    _StatusBanner(
                      error: _error,
                      fetchedAt: data?.fetchedAt,
                      onAction:
                          _error?.kind == ChaoxingFailure.authentication
                              ? _login
                              : () => _load(force: true),
                    ),
                  if (useTwoColumns)
                    _buildCourseGrid(items)
                  else
                    for (final item in items)
                      _ItemCard(
                        section: _section,
                        item: item,
                        onTap: () => _openItem(item),
                      ),
                  if (_section == ChaoxingSection.notices)
                    AppPaginationFooter(
                      loading: _loadingMore,
                      hasMore: data?.cursor != null,
                      onLoadMore: () => _load(force: true, more: true),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCourseGrid(List<ChaoxingItem> items) {
    final rows = <Widget>[];
    for (var i = 0; i < items.length; i += 2) {
      final first = items[i];
      final second = i + 1 < items.length ? items[i + 1] : null;
      rows.add(
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: _ItemCard(
                section: _section,
                item: first,
                onTap: () => _openItem(first),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child:
                  second == null
                      ? const SizedBox.shrink()
                      : _ItemCard(
                        section: _section,
                        item: second,
                        onTap: () => _openItem(second),
                      ),
            ),
          ],
        ),
      );
    }
    return Column(children: rows);
  }

  Widget _buildErrorState(ChaoxingException error) {
    final needsLogin = error.kind == ChaoxingFailure.authentication;
    final needsVerify = error.kind == ChaoxingFailure.verification;
    return AdaptiveStatusState(
      icon: needsLogin ? Icons.lock_outline : Icons.cloud_off_outlined,
      message: error.message,
      action: FilledButton.icon(
        onPressed:
            needsLogin
                ? _login
                : needsVerify
                ? () => _openWeb('学习通安全验证', ChaoxingEndpoints.profile)
                : () => _load(force: true),
        icon: Icon(
          needsLogin
              ? Icons.login
              : needsVerify
              ? Icons.open_in_browser_outlined
              : Icons.refresh,
        ),
        label: Text(
          needsLogin
              ? '重新登录'
              : needsVerify
              ? '打开官方页面'
              : '重试',
        ),
      ),
    );
  }

  String _emptyMessage(ChaoxingSection section) => switch (section) {
    ChaoxingSection.courses => '暂无学习通课程',
    ChaoxingSection.assignments => '暂无学习通作业',
    ChaoxingSection.exams => '暂无学习通考试',
    ChaoxingSection.notices => '暂无学习通通知',
  };
}

class _StatusBanner extends StatelessWidget {
  const _StatusBanner({
    required this.error,
    required this.fetchedAt,
    required this.onAction,
  });

  final ChaoxingException? error;
  final DateTime? fetchedAt;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isError = error != null;
    final timeText =
        fetchedAt == null ? '' : '同步于 ${formatChaoxingTime(fetchedAt!)}';
    final text =
        isError
            ? '${error!.message}${timeText.isEmpty ? '' : '（$timeText）'}'
            : timeText;
    if (text.isEmpty) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: isError ? colors.errorContainer : colors.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(
            isError ? Icons.warning_amber_outlined : Icons.history,
            size: 18,
            color: isError ? colors.onErrorContainer : colors.onSurfaceVariant,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color:
                    isError ? colors.onErrorContainer : colors.onSurfaceVariant,
              ),
            ),
          ),
          if (isError)
            TextButton(
              onPressed: onAction,
              child: Text(
                error!.kind == ChaoxingFailure.authentication ? '重登' : '重试',
              ),
            ),
        ],
      ),
    );
  }
}

class _ItemCard extends StatelessWidget {
  const _ItemCard({
    required this.section,
    required this.item,
    required this.onTap,
  });

  final ChaoxingSection section;
  final ChaoxingItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final timeText = _timeLine();
    final showStatus =
        section != ChaoxingSection.courses &&
        section != ChaoxingSection.notices &&
        item.statusText.isNotEmpty;

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Text(
                      item.title,
                      style: theme.textTheme.titleMedium,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (section == ChaoxingSection.notices && item.unread) ...[
                    const SizedBox(width: 8),
                    const _ChaoxingStatusBadge(label: '未读', highlighted: true),
                  ] else if (showStatus) ...[
                    const SizedBox(width: 8),
                    _ChaoxingStatusBadge(
                      label: item.statusText,
                      highlighted: item.needsAction,
                    ),
                  ],
                ],
              ),
              if (item.courseName.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  item.courseName,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
              if (timeText != null) ...[
                const SizedBox(height: 4),
                Text(
                  timeText,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  String? _timeLine() {
    final at = item.at;
    if (at == null) return null;
    final formatted = formatChaoxingTime(at);
    return item.timeQuality == ChaoxingTimeQuality.estimated
        ? '约 $formatted'
        : formatted;
  }
}

class _ChaoxingStatusBadge extends StatelessWidget {
  const _ChaoxingStatusBadge({required this.label, required this.highlighted});

  final String label;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return CompactBadge(
      label: label,
      backgroundColor:
          highlighted
              ? colors.primaryContainer
              : colors.surfaceContainerHighest,
      foregroundColor:
          highlighted ? colors.onPrimaryContainer : colors.onSurfaceVariant,
      borderRadius: BorderRadius.circular(999),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
    );
  }
}
