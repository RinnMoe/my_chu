import 'dart:async';

import 'package:flutter/material.dart';

import '../../capabilities/east8_time.dart';
import '../../capabilities/zhihuishu_web_view.dart';
import '../../services/logging/logger.dart';
import '../../services/reliability_event.dart';
import '../../services/user_error_message.dart';
import '../../services/zhihuishu/zhihuishu_endpoints.dart';
import '../../services/zhihuishu/zhihuishu_models.dart';
import '../../services/zhihuishu/zhihuishu_session.dart';
import '../../widgets/adaptive_feedback.dart';
import '../../widgets/adaptive_status_banner.dart';
import '../../widgets/app_bottom_sheet.dart';
import '../../widgets/campus_auth_boundary.dart';
import '../../widgets/campus_auth_refresh.dart';
import 'zhihuishu_homework_detail_page.dart';

class ZhihuishuPage extends StatelessWidget {
  const ZhihuishuPage({
    super.key,
    this.session,
    this.initialSection = ZhihuishuSection.courses,
    this.onOpenDetail,
  });

  final ZhihuishuSession? session;
  final ZhihuishuSection initialSection;
  final Future<void> Function(BuildContext context, String title, Uri uri)?
  onOpenDetail;

  @override
  Widget build(BuildContext context) {
    return CampusAuthBoundary(
      title: '智慧树',
      builder:
          (_) => _ZhihuishuSignedInView(
            session: session,
            initialSection: initialSection,
            onOpenDetail: onOpenDetail,
          ),
    );
  }
}

class _ZhihuishuSignedInView extends StatefulWidget {
  const _ZhihuishuSignedInView({
    this.session,
    required this.initialSection,
    this.onOpenDetail,
  });

  final ZhihuishuSession? session;
  final ZhihuishuSection initialSection;
  final Future<void> Function(BuildContext context, String title, Uri uri)?
  onOpenDetail;

  @override
  State<_ZhihuishuSignedInView> createState() => _ZhihuishuSignedInViewState();
}

class _ZhihuishuSignedInViewState extends State<_ZhihuishuSignedInView>
    with CampusAuthRefresh<_ZhihuishuSignedInView> {
  late final ZhihuishuSession _session =
      widget.session ?? ZhihuishuSession.instance;
  late ZhihuishuSection _section = widget.initialSection;

  ZhihuishuSectionPageData? _data;
  ZhihuishuException? _error;
  bool _fromCache = false;
  bool _loading = true;
  bool _todoOnly = true;
  int _generation = 0;
  bool _cacheRefreshQueued = false;

  @override
  void initState() {
    super.initState();
    _session.revision.addListener(_onSessionRevision);
    unawaited(_load(force: false));
  }

  @override
  void dispose() {
    _generation++;
    _session.revision.removeListener(_onSessionRevision);
    super.dispose();
  }

  void _onSessionRevision() {
    if (!mounted || _cacheRefreshQueued) return;
    _cacheRefreshQueued = true;
    scheduleMicrotask(() {
      _cacheRefreshQueued = false;
      if (!mounted) return;
      unawaited(_refreshFromCache());
    });
  }

  Future<void> _refreshFromCache() async {
    final generation = _generation;
    final section = _section;
    try {
      final result = await _session.peekCachedSection(section);
      if (!mounted || generation != _generation || section != _section) return;
      final data = result?.data;
      if (data == null) return;
      if (identical(_data, data)) {
        if (_error == null) return;
        setState(() => _error = null);
        return;
      }
      setState(() {
        _data = data;
        _fromCache = true;
        _error = null;
      });
    } on ZhihuishuException {
      // Auth/privacy changes are handled by the host boundary and refresh flow.
    } on Object catch (error, stackTrace) {
      AppLogger.error(
        error,
        stackTrace: stackTrace,
        context: 'zhihuishu: 缓存更新回读失败',
      );
    }
  }

  @override
  FutureOr<void> onCampusAuthChanged() async {
    await _load(force: true);
  }

  Future<void> _load({required bool force}) async {
    final generation = ++_generation;
    final revisionAtStart = _session.revision.value;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final result = await _session.loadSection(_section, force: force);
      if (!mounted || generation != _generation) return;
      if (result.error != null) {
        logUserFacingError(
          UserErrorContext.network,
          result.error!,
          operationId: UserOperationId.zhihuishuSync,
        );
      }
      setState(() {
        _loading = false;
        _data = result.data;
        _fromCache = result.fromCache;
        _error = result.error;
      });
      if (result.fromCache && _session.revision.value != revisionAtStart) {
        unawaited(_refreshFromCache());
      }
    } on ZhihuishuException catch (error) {
      if (!mounted || generation != _generation) return;
      logUserFacingError(
        UserErrorContext.network,
        error,
        operationId: UserOperationId.zhihuishuSync,
      );
      setState(() {
        _loading = false;
        _error = error;
      });
    }
  }

  void _selectSection(ZhihuishuSection next) {
    if (_section == next) return;
    setState(() {
      _section = next;
      _data = null;
      _error = null;
      _fromCache = false;
    });
    unawaited(_load(force: false));
  }

  Future<void> _openWeb(String title, Uri uri) async {
    final opener =
        widget.onOpenDetail ??
        (ctx, t, u) => ZhihuishuWebViewCapability.openDetail(
          ctx,
          title: t,
          url: u,
          session: _session,
        );
    try {
      await opener(context, title, uri);
    } catch (error) {
      if (!mounted) return;
      logUserFacingError(
        UserErrorContext.webView,
        error,
        operationId: UserOperationId.zhihuishuDetail,
      );
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(const SnackBar(content: Text('无法打开网页，请重试。')));
    }
  }

  Future<void> _openCourse(ZhihuishuCourseItem course) async {
    final uri = course.effectiveUri ?? ZhihuishuEndpoints.onlineWebHomeUri;
    await _openWeb(course.name, uri);
  }

  Future<void> _openTask(ZhihuishuTaskItem task) async {
    if (!task.isExam && task.supportsNativeDetail) {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder:
              (_) => ZhihuishuHomeworkDetailPage(
                task: task,
                session: _session,
                onOpenDetail: widget.onOpenDetail,
              ),
        ),
      );
      return;
    }
    await showAppBottomSheet<void>(
      context: context,
      scrollBody: true,
      builder:
          (sheetContext) => _TaskDetailSheet(
            task: task,
            onOpenWeb:
                task.effectiveUri == null
                    ? null
                    : () {
                      Navigator.of(sheetContext).pop();
                      unawaited(_openWeb(task.title, task.effectiveUri!));
                    },
          ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('智慧树'),
        actions: [
          IconButton(
            tooltip: '刷新',
            onPressed: _loading ? null : () => _load(force: true),
            icon: const Icon(Icons.refresh_outlined),
          ),
          IconButton(
            tooltip: '智慧树网页版',
            onPressed:
                () => _openWeb('智慧树', ZhihuishuEndpoints.onlineWebHomeUri),
            icon: const Icon(Icons.open_in_browser_outlined),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 900),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SegmentedButton<ZhihuishuSection>(
                      segments: const [
                        ButtonSegment(
                          value: ZhihuishuSection.courses,
                          label: Text('课程'),
                        ),
                        ButtonSegment(
                          value: ZhihuishuSection.assignments,
                          label: Text('作业'),
                        ),
                        ButtonSegment(
                          value: ZhihuishuSection.exams,
                          label: Text('考试'),
                        ),
                      ],
                      selected: {_section},
                      showSelectedIcon: false,
                      onSelectionChanged:
                          (selection) => _selectSection(selection.first),
                    ),
                    if (_section != ZhihuishuSection.courses) ...[
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          ChoiceChip(
                            label: const Text('待办'),
                            selected: _todoOnly,
                            onSelected: (_) => setState(() => _todoOnly = true),
                          ),
                          const SizedBox(width: 8),
                          ChoiceChip(
                            label: const Text('全部'),
                            selected: !_todoOnly,
                            onSelected:
                                (_) => setState(() => _todoOnly = false),
                          ),
                        ],
                      ),
                    ],
                  ],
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

    if (_section == ZhihuishuSection.courses) {
      final courses = data?.courses ?? const <ZhihuishuCourseItem>[];
      if (courses.isEmpty) {
        return _buildList(data: data, emptyMessage: '暂无智慧树课程');
      }
      return _buildList(
        data: data,
        children: [
          for (final course in courses)
            _CourseCard(course: course, onTap: () => _openCourse(course)),
        ],
      );
    }

    final allTasks = data?.tasks ?? const <ZhihuishuTaskItem>[];
    final visibleTasks =
        _todoOnly
            ? allTasks
                .where(
                  (t) =>
                      t.needsAction ||
                      t.status == ZhihuishuTaskStatus.needsCheck,
                )
                .toList(growable: false)
            : allTasks;

    if (visibleTasks.isEmpty) {
      final emptyMsg =
          _section == ZhihuishuSection.assignments
              ? (_todoOnly && allTasks.isNotEmpty ? '暂无待办作业' : '暂无智慧树作业')
              : (_todoOnly && allTasks.isNotEmpty ? '暂无待办考试' : '暂无智慧树考试');
      return _buildList(data: data, emptyMessage: emptyMsg);
    }

    return _buildList(
      data: data,
      children: [
        for (final task in visibleTasks)
          _TaskCard(task: task, onTap: () => _openTask(task)),
      ],
    );
  }

  Widget _buildList({
    required ZhihuishuSectionPageData? data,
    List<Widget> children = const [],
    String? emptyMessage,
  }) {
    return RefreshIndicator(
      onRefresh: () => _load(force: true),
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
        children: [
          Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 900),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (data != null &&
                      (_error != null ||
                          _fromCache ||
                          data.warnings.isNotEmpty))
                    AdaptiveStatusBanner(
                      errorMessage: _error?.message,
                      warnings: data.warnings,
                      timestamp: _fromCache ? data.fetchedAt : null,
                      onRetry: _error == null ? null : () => _load(force: true),
                    ),
                  if (emptyMessage != null) ...[
                    const SizedBox(height: 64),
                    AdaptiveStatusState(
                      icon: Icons.inbox_outlined,
                      message: emptyMessage,
                    ),
                  ] else
                    ...children,
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildErrorState(ZhihuishuException error) {
    if (error.kind == ZhihuishuFailure.unboundAccount) {
      return AdaptiveStatusState(
        icon: Icons.link_off_outlined,
        message: error.message,
        error: true,
        action: FilledButton.icon(
          onPressed:
              () => _openWeb('绑定智慧树', ZhihuishuEndpoints.onlineWebHomeUri),
          icon: const Icon(Icons.open_in_browser_outlined),
          label: const Text('打开智慧树网页版'),
        ),
      );
    }
    return AdaptiveErrorState(
      title: '智慧树加载失败',
      message: error.message,
      onRetry: () => _load(force: true),
    );
  }
}

class _CourseCard extends StatelessWidget {
  const _CourseCard({required this.course, required this.onTap});

  final ZhihuishuCourseItem course;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final kindLabel = switch (course.kind) {
      ZhihuishuCourseKind.smart => '智慧课程',
      ZhihuishuCourseKind.shared => '共享课',
      ZhihuishuCourseKind.flipped => '翻转课',
    };
    final subParts = <String>[
      if (course.className.isNotEmpty) course.className,
      if (course.teacherName.isNotEmpty) course.teacherName,
      if (course.progressPercent != null) '${course.progressPercent}%',
      if (course.termOrStatusLabel.isNotEmpty) course.termOrStatusLabel,
    ];

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      elevation: 0,
      color: colors.surfaceContainerLow,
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
                      course.name,
                      style: theme.textTheme.titleMedium,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 8),
                  _Pill(
                    label: kindLabel,
                    background: colors.secondaryContainer,
                    foreground: colors.onSecondaryContainer,
                  ),
                ],
              ),
              if (subParts.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  subParts.join(' · '),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _TaskCard extends StatelessWidget {
  const _TaskCard({required this.task, required this.onTap});

  final ZhihuishuTaskItem task;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final (bg, fg) = _statusColors(colors, task.status);
    final subParts = <String>[
      if (task.courseName.isNotEmpty) task.courseName,
      if (task.kindLabel.isNotEmpty) task.kindLabel,
      if (task.chapterLabel.isNotEmpty) task.chapterLabel,
    ];
    final metaParts = <String>[
      if (task.dueAt != null) '${formatEast8DateTime(task.dueAt!)} 截止',
      if (task.score != null && task.totalScore != null)
        '${task.score}/${task.totalScore} 分'
      else if (task.score != null)
        '${task.score} 分'
      else if (task.totalScore != null)
        '满分 ${task.totalScore} 分',
      if (task.roomAddress.isNotEmpty) task.roomAddress,
    ];

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      elevation: 0,
      color: colors.surfaceContainerLow,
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
                      task.title,
                      style: theme.textTheme.titleMedium,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (task.rawStatusLabel.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    _Pill(
                      label: task.rawStatusLabel,
                      background: bg,
                      foreground: fg,
                    ),
                  ],
                ],
              ),
              if (subParts.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  subParts.join(' · '),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
              if (metaParts.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  metaParts.join(' · '),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color:
                        task.needsAction
                            ? colors.primary
                            : colors.onSurfaceVariant,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _TaskDetailSheet extends StatelessWidget {
  const _TaskDetailSheet({required this.task, required this.onOpenWeb});

  final ZhihuishuTaskItem task;
  final VoidCallback? onOpenWeb;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final rows = <(String, String)>[
      if (task.courseName.isNotEmpty) ('课程', task.courseName),
      if (task.kindLabel.isNotEmpty) ('类型', task.kindLabel),
      if (task.rawStatusLabel.isNotEmpty) ('状态', task.rawStatusLabel),
      if (task.startAt != null)
        ('开始', formatEast8DateTime(task.startAt!, includeYear: true)),
      if (task.dueAt != null)
        ('截止', formatEast8DateTime(task.dueAt!, includeYear: true)),
      if (task.latestSubmitAt != null)
        ('补交截止', formatEast8DateTime(task.latestSubmitAt!, includeYear: true)),
      if (task.peerReviewEndAt != null)
        ('互评截止', formatEast8DateTime(task.peerReviewEndAt!, includeYear: true)),
      if (task.problemNum != null && task.problemNum! > 0)
        ('题数', '${task.problemNum} 题'),
      if (task.limitMinutes != null && task.limitMinutes! > 0)
        ('限时', '${task.limitMinutes} 分钟'),
      if (task.remainCount != null) ('剩余次数', '${task.remainCount} 次'),
      if (task.score != null || task.totalScore != null)
        (
          '分数',
          task.score != null && task.totalScore != null
              ? '${task.score}/${task.totalScore}'
              : (task.score ?? '满分 ${task.totalScore}'),
        ),
      if (task.roomAddress.isNotEmpty) ('地点', task.roomAddress),
      if (task.teacherName.isNotEmpty) ('教师', task.teacherName),
    ];

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            AppSheetHeader(
              title: task.title,
              padding: const EdgeInsets.only(bottom: 12),
            ),
            for (final row in rows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 72,
                      child: Text(
                        row.$1,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                    Expanded(
                      child: Text(row.$2, style: theme.textTheme.bodyMedium),
                    ),
                  ],
                ),
              ),
            if (task.isExam && task.effectiveUri == null) ...[
              const SizedBox(height: 10),
              Text(
                '考试需从智慧树课程考试页核验后进入，请打开智慧树网页版查看。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
            ],
            if (onOpenWeb != null) ...[
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: onOpenWeb,
                icon: const Icon(Icons.open_in_browser_outlined),
                label: const Text('在智慧树打开'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _Pill extends StatelessWidget {
  const _Pill({
    required this.label,
    required this.background,
    required this.foreground,
  });

  final String label;
  final Color background;
  final Color foreground;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: Theme.of(
          context,
        ).textTheme.labelSmall?.copyWith(color: foreground),
      ),
    );
  }
}

(Color, Color) _statusColors(ColorScheme colors, ZhihuishuTaskStatus status) {
  return switch (status) {
    ZhihuishuTaskStatus.returned => (
      colors.errorContainer,
      colors.onErrorContainer,
    ),
    ZhihuishuTaskStatus.pending => (
      colors.secondaryContainer,
      colors.onSecondaryContainer,
    ),
    ZhihuishuTaskStatus.needsCheck => (
      colors.tertiaryContainer,
      colors.onTertiaryContainer,
    ),
    ZhihuishuTaskStatus.completed => (
      colors.surfaceContainerHighest,
      colors.onSurfaceVariant,
    ),
  };
}
