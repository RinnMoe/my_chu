import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/logging/logger.dart';
import '../../services/mail/mail_error.dart';
import '../../services/mail/mail_models.dart';
import '../../services/mail/mail_session.dart';
import '../../services/platform_environment.dart';
import '../../services/reliability_event.dart';
import '../../services/user_error_message.dart';
import '../../widgets/adaptive_action_sheet.dart';
import '../../widgets/adaptive_feedback.dart';
import '../../widgets/adaptive_settings.dart';
import '../../widgets/app_bottom_sheet.dart';
import '../../widgets/app_pagination_footer.dart';
import '../../widgets/dual_pane_placeholder.dart';
import 'mail_compose_page.dart';
import 'mail_detail_page.dart';
import 'mail_settings_page.dart';
import 'mail_setup_page.dart';
import 'mail_widgets.dart';

class MailPage extends StatefulWidget {
  final MailSession? session;

  const MailPage({super.key, this.session});

  @override
  State<MailPage> createState() => _MailPageState();
}

class _MailPageState extends State<MailPage> {
  late final MailSession _session = widget.session ?? MailSession.instance;

  MailSessionState _state = MailSessionState.initial;
  String? _folderPath;
  List<MailHeader> _headers = const [];
  int? _nextBeforeUid;
  bool _hasMore = false;
  bool _loading = true;
  bool _refreshing = false;
  bool _loadingMore = false;
  String? _loadMoreError;
  String? _error;
  MailHeader? _selected;
  int _generation = 0;
  int _preferencesVersion = 0;

  @override
  void initState() {
    super.initState();
    _state = _session.state.value;
    _session.state.addListener(_onStateChanged);
    unawaited(_bootstrap());
  }

  @override
  void dispose() {
    _session.state.removeListener(_onStateChanged);
    super.dispose();
  }

  void _onStateChanged() {
    if (!mounted) return;
    final next = _session.state.value;
    setState(() {
      _state = next;
      if (!next.isConfigured) {
        _headers = const [];
        _selected = null;
        _folderPath = null;
        _nextBeforeUid = null;
        _hasMore = false;
        _loadMoreError = null;
        _refreshing = false;
        _error = null;
      }
    });
  }

  Future<void> _bootstrap() async {
    try {
      await _session.initialize();
      if (!mounted) return;
      setState(() => _state = _session.state.value);
      if (!_state.isConfigured) {
        setState(() => _loading = false);
        return;
      }

      // 优先渲染本地缓存，避免冷启动白屏等待 IMAP。
      final cachedFolders = await _session.readCachedFolders();
      if (!mounted) return;
      final resolved = _resolveFolder(cachedFolders ?? _state.folders);
      if (resolved != null) {
        final cachedHeaders = await _session.readCachedHeaders(resolved.path);
        if (!mounted) return;
        if (cachedHeaders != null) {
          setState(() {
            _state = _session.state.value;
            _folderPath = resolved.path;
            _headers = cachedHeaders;
            _loading = false;
            _refreshing = true;
          });
        }
      }

      await _reload(refreshFolders: true);
    } on Object catch (error, stackTrace) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _refreshing = false;
        if (_headers.isEmpty) {
          _error = '邮箱初始化失败，请稍后重试';
        }
      });
      logUserFacingError(
        UserErrorContext.network,
        error,
        stackTrace: stackTrace,
        operationId: UserOperationId.mailSync,
      );
    }
  }

  Future<void> _reload({
    bool refreshFolders = false,
    bool resetSelection = false,
  }) async {
    final generation = ++_generation;
    final hasVisible = _headers.isNotEmpty;
    setState(() {
      _loading = !hasVisible;
      _refreshing = hasVisible;
      _loadingMore = false;
      _loadMoreError = null;
      _error = null;
    });
    try {
      List<MailFolder> folders;
      if (refreshFolders || _state.folders.isEmpty) {
        try {
          folders = await _session.refreshFolders();
        } on MailException catch (error) {
          if (_state.folders.isEmpty || !error.isRetryable) rethrow;
          folders = _state.folders;
        }
      } else {
        folders = _state.folders;
      }
      if (!mounted || generation != _generation) return;

      final folder = _resolveFolder(folders);
      if (folder == null) {
        setState(() {
          _headers = const [];
          _hasMore = false;
          _loading = false;
          _refreshing = false;
        });
        return;
      }
      final page = await _session.loadHeaders(folder.path, limit: 20);
      if (!mounted || generation != _generation) return;
      setState(() {
        _state = _session.state.value;
        _folderPath = folder.path;
        _headers = page.items;
        _nextBeforeUid = page.nextBeforeUid;
        _hasMore = page.hasMore;
        _selected =
            resetSelection
                ? null
                : _syncSelected(page.items, previous: _selected);
        _loading = false;
        _refreshing = false;
      });
    } on MailException catch (error, stackTrace) {
      if (!mounted || generation != _generation) return;
      _handleLoadError(
        error.userMessage,
        authError: error.kind == MailErrorKind.invalidCredentials,
      );
      logUserFacingError(
        UserErrorContext.network,
        error,
        stackTrace: stackTrace,
        operationId: UserOperationId.mailSync,
      );
    } on Object catch (error, stackTrace) {
      if (!mounted || generation != _generation) return;
      _handleLoadError('邮箱加载失败，请稍后重试');
      logUserFacingError(
        UserErrorContext.network,
        error,
        stackTrace: stackTrace,
        operationId: UserOperationId.mailSync,
      );
    }
  }

  void _handleLoadError(String message, {bool authError = false}) {
    final hasVisible = _headers.isNotEmpty;
    setState(() {
      _loading = false;
      _refreshing = false;
      if (!hasVisible) _error = message;
    });
    if (!hasVisible) return;
    showMailSnackBar(
      context,
      message,
      action:
          authError
              ? SnackBarAction(
                label: '去设置',
                onPressed: () => unawaited(_openSettings()),
              )
              : null,
    );
  }

  MailHeader? _syncSelected(List<MailHeader> items, {MailHeader? previous}) {
    if (previous == null) return null;
    for (final item in items) {
      if (item.uid == previous.uid) return item;
    }
    return null;
  }

  MailFolder? _resolveFolder(List<MailFolder> folders) {
    if (folders.isEmpty) return null;
    final preferred = _folderPath;
    if (preferred != null) {
      for (final folder in folders) {
        if (folder.path == preferred) return folder;
      }
    }
    for (final folder in folders) {
      if (folder.role == MailFolderRole.inbox) return folder;
    }
    return folders.first;
  }

  Future<void> _loadMore() async {
    final folder = _folderPath;
    if (_loadingMore || !_hasMore || folder == null) return;
    final generation = _generation;
    setState(() {
      _loadingMore = true;
      _loadMoreError = null;
    });
    try {
      final page = await _session.loadHeaders(
        folder,
        beforeUid: _nextBeforeUid,
        limit: 20,
      );
      if (!mounted || generation != _generation || folder != _folderPath) {
        return;
      }
      setState(() {
        _headers = [..._headers, ...page.items];
        _nextBeforeUid = page.nextBeforeUid;
        _hasMore = page.hasMore;
      });
    } on MailException catch (error, stackTrace) {
      if (!mounted || generation != _generation) return;
      setState(() => _loadMoreError = error.userMessage);
      logUserFacingError(
        UserErrorContext.network,
        error,
        stackTrace: stackTrace,
        operationId: UserOperationId.mailSync,
      );
    } on Object catch (error, stackTrace) {
      if (!mounted || generation != _generation) return;
      setState(() => _loadMoreError = '加载失败，请重试');
      logUserFacingError(
        UserErrorContext.network,
        error,
        stackTrace: stackTrace,
        operationId: UserOperationId.mailSync,
      );
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _loadingMore = false);
      }
    }
  }

  Future<void> _selectFolder(MailFolder folder) async {
    if (_folderPath == folder.path) return;
    setState(() {
      _folderPath = folder.path;
      _headers = const [];
      _selected = null;
      _nextBeforeUid = null;
      _hasMore = false;
      _loadingMore = false;
      _loadMoreError = null;
    });
    final cachedHeaders = await _session.readCachedHeaders(folder.path);
    if (!mounted || _folderPath != folder.path) return;
    if (cachedHeaders != null) {
      setState(() => _headers = cachedHeaders);
    }
    await _reload(resetSelection: true);
  }

  Future<void> _openMessage(MailHeader header) async {
    final folder = _folderPath;
    if (folder == null) return;
    if (PlatformEnvironment.fromContext(context).windowClass.isExpanded) {
      setState(() => _selected = header);
      return;
    }
    final isTrash = _currentFolder?.role == MailFolderRole.trash;
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder:
            (_) => MailDetailPage(
              folderPath: folder,
              header: header,
              isTrashFolder: isTrash,
              onMarkedRead: _setHeaderRead,
              onSeenChanged: (seen) => _setHeaderSeen(header.uid, seen),
              onDeleted: () => _removeHeader(header.uid),
              session: _session,
              onSent: _handleSent,
            ),
      ),
    );
  }

  /// 写信页发送成功后刷新文件夹未读数与列表。
  void _handleSent() => unawaited(_reload(refreshFolders: true));

  void _setHeaderRead(int uid) => _setHeaderSeen(uid, true);

  void _setHeaderSeen(int uid, bool seen) {
    if (!mounted) return;
    setState(() {
      _headers = [
        for (final item in _headers)
          item.uid == uid ? item.copyWith(isRead: seen) : item,
      ];
      final selected = _selected;
      if (selected != null && selected.uid == uid) {
        _selected = selected.copyWith(isRead: seen);
      }
    });
  }

  void _removeHeader(int uid) {
    if (!mounted) return;
    setState(() {
      _headers = [
        for (final item in _headers)
          if (item.uid != uid) item,
      ];
      if (_selected?.uid == uid) _selected = null;
    });
  }

  Future<void> _showItemActions(MailHeader header) async {
    final folder = _folderPath;
    if (folder == null) return;
    final isTrash = _currentFolder?.role == MailFolderRole.trash;
    final action = await showAdaptiveActionSheet<String>(
      context,
      title: header.displaySubject,
      options: [
        AdaptiveActionSheetOption(
          label: header.isRead ? '标为未读' : '标为已读',
          value: 'toggle-seen',
        ),
        AdaptiveActionSheetOption(
          label: isTrash ? '永久删除' : '删除',
          value: 'delete',
          destructive: true,
        ),
      ],
    );
    if (!mounted || action == null) return;
    if (action == 'toggle-seen') {
      final nextSeen = !header.isRead;
      try {
        await _session.setSeen(
          folder,
          header.uid,
          nextSeen,
          previousSeen: header.isRead,
        );
        _setHeaderSeen(header.uid, nextSeen);
      } on MailException catch (error, stackTrace) {
        AppLogger.error(error, stackTrace: stackTrace, context: '切换邮件已读状态失败');
        if (mounted) showMailSnackBar(context, error.userMessage);
      } on Object catch (error, stackTrace) {
        AppLogger.error(error, stackTrace: stackTrace, context: '切换邮件已读状态失败');
        if (mounted) showMailSnackBar(context, '操作失败，请稍后重试');
      }
      return;
    }
    if (action == 'delete') {
      if (isTrash) {
        final confirmed = await confirmPermanentMailDelete(context);
        if (!confirmed || !mounted) return;
      }
      try {
        await _session.deleteMessage(
          folder,
          header.uid,
          permanent: isTrash,
          wasUnread: !header.isRead,
        );
        _removeHeader(header.uid);
        if (mounted) showMailSnackBar(context, isTrash ? '已永久删除' : '已移至已删除');
      } on MailException catch (error, stackTrace) {
        AppLogger.error(error, stackTrace: stackTrace, context: '删除邮件失败');
        if (mounted) showMailSnackBar(context, error.userMessage);
      } on Object catch (error, stackTrace) {
        AppLogger.error(error, stackTrace: stackTrace, context: '删除邮件失败');
        if (mounted) showMailSnackBar(context, '删除失败，请稍后重试');
      }
    }
  }

  Future<void> _showFolderSheet() async {
    final folders = _state.folders;
    if (folders.isEmpty) return;
    final selected = await showAppBottomSheet<MailFolder>(
      context: context,
      builder:
          (sheetContext) => SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const AppSheetHeader(title: '文件夹'),
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    padding: const EdgeInsets.only(bottom: 16),
                    children: [
                      for (final folder in folders)
                        _FolderSheetTile(
                          folder: folder,
                          selected: folder.path == _folderPath,
                          onTap: () => Navigator.of(sheetContext).pop(folder),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
    );
    if (selected == null || !mounted) return;
    await _selectFolder(selected);
  }

  Future<void> _openSettings() async {
    final revisionBefore = _session.revision.value;
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => MailSettingsPage(session: _session)),
    );
    if (!mounted) return;
    final nextState = _session.state.value;
    setState(() {
      _state = nextState;
      _preferencesVersion++;
    });
    if (!nextState.isConfigured) {
      setState(() {
        _headers = const [];
        _selected = null;
        _folderPath = null;
        _nextBeforeUid = null;
        _hasMore = false;
        _loadMoreError = null;
        _error = null;
      });
      return;
    }
    if (_session.revision.value != revisionBefore) {
      await _reload(refreshFolders: true, resetSelection: true);
    }
  }

  Future<void> _openCompose() async {
    final result = await Navigator.of(context).push<MailSendResult>(
      MaterialPageRoute(builder: (_) => MailComposePage(session: _session)),
    );
    if (!mounted || result == null) return;
    showMailSnackBar(context, mailSentFeedbackMessage(result));
    await _reload(refreshFolders: true);
  }

  @override
  Widget build(BuildContext context) {
    final windowClass = PlatformEnvironment.fromContext(context).windowClass;
    final wide = windowClass.isAtLeastMedium;
    final expanded = windowClass.isExpanded;
    final folder = _currentFolder;
    final folderTitle = folder?.displayName ?? '校园邮箱';
    final canSwitchFolder =
        !wide && _state.isConfigured && _state.folders.isNotEmpty;

    return Scaffold(
      appBar: AppBar(
        title:
            canSwitchFolder
                ? Semantics(
                  button: true,
                  label: '$folderTitle，切换文件夹',
                  child: InkWell(
                    onTap: _showFolderSheet,
                    borderRadius: BorderRadius.circular(12),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 48),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 8,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: Text(
                                folderTitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            const SizedBox(width: 2),
                            const Icon(Icons.arrow_drop_down),
                          ],
                        ),
                      ),
                    ),
                  ),
                )
                : Text(folderTitle),
        actions: [
          if (_state.isConfigured) ...[
            IconButton(
              tooltip: '刷新',
              onPressed:
                  (_loading || _refreshing)
                      ? null
                      : () => _reload(refreshFolders: true),
              icon: const Icon(Icons.refresh),
            ),
            IconButton(
              tooltip: '设置',
              onPressed: _openSettings,
              icon: const Icon(Icons.settings_outlined),
            ),
          ],
        ],
      ),
      floatingActionButton:
          _state.isConfigured && !wide
              ? FloatingActionButton.extended(
                onPressed: () => unawaited(_openCompose()),
                icon: const Icon(Icons.edit_outlined),
                label: const Text('写信'),
              )
              : null,
      body: _buildBody(wide, expanded),
    );
  }

  MailFolder? get _currentFolder {
    for (final folder in _state.folders) {
      if (folder.path == _folderPath) return folder;
    }
    return _state.inbox;
  }

  bool get _isOutgoingFolder {
    final role = _currentFolder?.role;
    return role == MailFolderRole.sent || role == MailFolderRole.drafts;
  }

  Widget _buildBody(bool wide, bool expanded) {
    if (_loading) {
      return const AdaptiveLoadingState(label: '正在收取邮件…');
    }
    if (!_state.isConfigured) {
      return MailSetupView(
        initialConfig: _state.config,
        session: _session,
        onSaved: () => unawaited(_bootstrap()),
      );
    }
    if (_error != null) {
      return AdaptiveErrorState(
        title: '邮箱加载失败',
        message: _error,
        onRetry: () => _reload(refreshFolders: true),
      );
    }

    final listPane = _buildListPane();
    if (!wide) return listPane;

    final listWidth = MediaQuery.sizeOf(context).width >= 1200 ? 360.0 : 320.0;
    return Row(
      children: [
        SizedBox(width: 200, child: _buildFolderPane()),
        const VerticalDivider(width: 1),
        if (expanded) ...[
          SizedBox(width: listWidth, child: listPane),
          const VerticalDivider(width: 1),
          Expanded(child: _buildDetailPane()),
        ] else
          Expanded(child: listPane),
      ],
    );
  }

  Widget _buildFolderPane() {
    return ListView(
      padding: const EdgeInsets.symmetric(vertical: 12),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
          child: FilledButton.icon(
            onPressed: () => unawaited(_openCompose()),
            style: FilledButton.styleFrom(
              minimumSize: const Size.fromHeight(48),
            ),
            icon: const Icon(Icons.edit_outlined),
            label: const Text('写信'),
          ),
        ),
        const Padding(
          padding: EdgeInsets.fromLTRB(16, 4, 16, 0),
          child: AppSectionHeading('文件夹'),
        ),
        for (final folder in _state.folders)
          _FolderTile(
            folder: folder,
            selected: folder.path == _folderPath,
            onTap: () => _selectFolder(folder),
          ),
      ],
    );
  }

  Widget _buildListPane() {
    final outgoing = _isOutgoingFolder;
    final emptySpec = _emptySpec(_currentFolder?.role);

    final Widget content;
    if (_headers.isEmpty) {
      content = LayoutBuilder(
        builder:
            (context, constraints) => SingleChildScrollView(
              physics: const AlwaysScrollableScrollPhysics(),
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: constraints.maxHeight),
                child: AdaptiveStatusState(
                  icon: emptySpec.$1,
                  message: emptySpec.$2,
                ),
              ),
            ),
      );
    } else {
      content = NotificationListener<ScrollUpdateNotification>(
        onNotification: (notification) {
          if (_hasMore &&
              !_loadingMore &&
              _loadMoreError == null &&
              notification.metrics.pixels >=
                  notification.metrics.maxScrollExtent - 240) {
            unawaited(_loadMore());
          }
          return false;
        },
        child: ListView.separated(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(0, 4, 0, 96),
          itemCount: _headers.length + 1,
          separatorBuilder: (_, index) {
            if (index >= _headers.length - 1) return const SizedBox.shrink();
            final selectedUid = _selected?.uid;
            if (selectedUid != null &&
                (_headers[index].uid == selectedUid ||
                    _headers[index + 1].uid == selectedUid)) {
              return const SizedBox.shrink();
            }
            return const Divider(height: 1, indent: 68, endIndent: 16);
          },
          itemBuilder: (context, index) {
            if (index == _headers.length) {
              return AppPaginationFooter(
                loading: _loadingMore,
                hasMore: _hasMore,
                error: _loadMoreError,
                onLoadMore: _loadMore,
              );
            }
            final header = _headers[index];
            return MailListTile(
              header: header,
              selected: _selected?.uid == header.uid,
              isOutgoingFolder: outgoing,
              onTap: () => _openMessage(header),
              onLongPress: () => unawaited(_showItemActions(header)),
            );
          },
        ),
      );
    }

    return Column(
      children: [
        if (_refreshing) const LinearProgressIndicator(minHeight: 2),
        Expanded(
          child: RefreshIndicator(
            onRefresh: () => _reload(refreshFolders: true),
            child: content,
          ),
        ),
      ],
    );
  }

  (IconData, String) _emptySpec(MailFolderRole? role) => switch (role) {
    MailFolderRole.sent => (Icons.send_outlined, '还没有已发送邮件'),
    MailFolderRole.drafts => (Icons.drafts_outlined, '草稿箱为空'),
    MailFolderRole.trash => (Icons.delete_outline, '已删除邮件为空'),
    MailFolderRole.junk => (Icons.report_gmailerrorred_outlined, '没有垃圾邮件'),
    MailFolderRole.archive => (Icons.archive_outlined, '归档文件夹为空'),
    MailFolderRole.other => (Icons.folder_open_outlined, '该文件夹还没有邮件'),
    MailFolderRole.inbox || null => (Icons.inbox_outlined, '收件箱还没有邮件'),
  };

  Widget _buildDetailPane() {
    final folder = _folderPath;
    final selected = _selected;
    if (folder == null || selected == null) {
      return const DualPanePlaceholder(icon: Icons.mail_outline);
    }
    return MailDetailView(
      key: ValueKey('${folder}_${selected.uid}'),
      folderPath: folder,
      header: selected,
      session: _session,
      embedded: true,
      isTrashFolder: _currentFolder?.role == MailFolderRole.trash,
      preferencesVersion: _preferencesVersion,
      onMarkedRead: _setHeaderRead,
      onSeenChanged: (seen) => _setHeaderSeen(selected.uid, seen),
      onDeleted: () => _removeHeader(selected.uid),
      onSent: _handleSent,
    );
  }
}

class _FolderSheetTile extends StatelessWidget {
  final MailFolder folder;
  final bool selected;
  final VoidCallback onTap;

  const _FolderSheetTile({
    required this.folder,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      selected: selected,
      child: ListTile(
        leading: Icon(mailFolderIcon(folder.role)),
        title: Text(
          folder.displayName,
          style: TextStyle(
            fontWeight: selected ? FontWeight.w700 : FontWeight.w400,
          ),
        ),
        selected: selected,
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (folder.unread > 0)
              MailUnreadBadge(count: folder.unread, selected: selected),
            if (selected) ...[
              const SizedBox(width: 8),
              const Icon(Icons.check),
            ],
          ],
        ),
        onTap: onTap,
      ),
    );
  }
}

class _FolderTile extends StatelessWidget {
  final MailFolder folder;
  final bool selected;
  final VoidCallback onTap;

  const _FolderTile({
    required this.folder,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Semantics(
      selected: selected,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        child: Material(
          color: selected ? colors.primaryContainer : Colors.transparent,
          borderRadius: BorderRadius.circular(16),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                child: Row(
                  children: [
                    Icon(
                      mailFolderIcon(folder.role),
                      size: 20,
                      color:
                          selected
                              ? colors.onPrimaryContainer
                              : colors.onSurfaceVariant,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        folder.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight:
                              selected ? FontWeight.w700 : FontWeight.w500,
                          color:
                              selected
                                  ? colors.onPrimaryContainer
                                  : colors.onSurface,
                        ),
                      ),
                    ),
                    if (folder.unread > 0)
                      MailUnreadBadge(count: folder.unread, selected: selected),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
