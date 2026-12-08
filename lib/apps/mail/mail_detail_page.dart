import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../services/file_save_service.dart';
import '../../services/logging/logger.dart';
import '../../services/mail/mail_compose.dart';
import '../../services/mail/mail_error.dart';
import '../../services/mail/mail_html_document.dart';
import '../../services/mail/mail_mime.dart';
import '../../services/mail/mail_models.dart';
import '../../services/mail/mail_preferences.dart';
import '../../services/mail/mail_session.dart';
import '../../services/reliability_event.dart';
import '../../services/service_endpoints.dart';
import '../../services/user_error_message.dart';
import '../../widgets/adaptive_confirmation_dialog.dart';
import '../../widgets/adaptive_feedback.dart';
import 'mail_compose_page.dart';
import 'mail_html_view.dart';
import 'mail_widgets.dart';

class MailDetailPage extends StatefulWidget {
  final String folderPath;
  final MailHeader header;
  final ValueChanged<int>? onMarkedRead;
  final ValueChanged<bool>? onSeenChanged;
  final VoidCallback? onDeleted;
  final MailSession? session;
  final bool isTrashFolder;

  /// 回复/转发成功后通知上一页刷新文件夹与列表。
  final VoidCallback? onSent;

  const MailDetailPage({
    super.key,
    required this.folderPath,
    required this.header,
    this.onMarkedRead,
    this.onSeenChanged,
    this.onDeleted,
    this.session,
    this.onSent,
    this.isTrashFolder = false,
  });

  @override
  State<MailDetailPage> createState() => _MailDetailPageState();
}

class _MailDetailPageState extends State<MailDetailPage> {
  final GlobalKey<MailDetailViewState> _viewKey =
      GlobalKey<MailDetailViewState>();
  late MailHeader _header = widget.header;
  bool _mutating = false;

  String get _selfAddress =>
      (widget.session ?? MailSession.instance).state.value.config?.email ?? '';

  @override
  Widget build(BuildContext context) {
    final allowReplyAll = hasReplyAllRecipients(
      _header,
      _selfAddress,
      selfAlias: (widget.session ?? MailSession.instance).senderAlias,
    );
    return Scaffold(
      appBar: AppBar(
        actions: [
          IconButton(
            tooltip: '回复',
            onPressed:
                _mutating
                    ? null
                    : () => unawaited(_viewKey.currentState?.reply()),
            icon: const Icon(Icons.reply_outlined),
          ),
          IconButton(
            tooltip: _header.isRead ? '标为未读' : '标为已读',
            onPressed:
                _mutating
                    ? null
                    : () => unawaited(_viewKey.currentState?.toggleSeen()),
            icon: Icon(
              _header.isRead
                  ? Icons.mark_email_unread_outlined
                  : Icons.mark_email_read_outlined,
            ),
          ),
          IconButton(
            tooltip: widget.isTrashFolder ? '永久删除' : '删除',
            onPressed:
                _mutating
                    ? null
                    : () => unawaited(_viewKey.currentState?.confirmDelete()),
            icon: const Icon(Icons.delete_outline),
          ),
          PopupMenuButton<String>(
            tooltip: '更多操作',
            enabled: !_mutating,
            onSelected: (value) {
              final view = _viewKey.currentState;
              if (view == null) return;
              switch (value) {
                case 'reply-all':
                  unawaited(view.reply(replyAll: true));
                case 'forward':
                  unawaited(view.forward());
                case 'toggle-light-body':
                  view.toggleLightBody();
              }
            },
            itemBuilder: (menuContext) {
              final view = _viewKey.currentState;
              final darkWithHtml =
                  Theme.of(menuContext).brightness == Brightness.dark &&
                  (view?.hasHtmlBody ?? false);
              return [
                if (allowReplyAll)
                  const PopupMenuItem(
                    value: 'reply-all',
                    child: Text('回复全部'),
                  ),
                const PopupMenuItem(value: 'forward', child: Text('转发')),
                if (darkWithHtml)
                  PopupMenuItem(
                    value: 'toggle-light-body',
                    child: Text(
                      (view?.forceLightBody ?? false)
                          ? '恢复深色正文'
                          : '以浅色查看正文',
                    ),
                  ),
              ];
            },
          ),
        ],
      ),
      body: MailDetailView(
        key: _viewKey,
        folderPath: widget.folderPath,
        header: _header,
        isTrashFolder: widget.isTrashFolder,
        onMarkedRead: widget.onMarkedRead,
        onSeenChanged: (seen) {
          if (mounted) setState(() => _header = _header.copyWith(isRead: seen));
          widget.onSeenChanged?.call(seen);
        },
        onDeleted: () {
          widget.onDeleted?.call();
          if (mounted) Navigator.of(context).pop();
        },
        onMutatingChanged: (busy) {
          if (mounted) setState(() => _mutating = busy);
        },
        onDisplayModeChanged: () {
          if (mounted) setState(() {});
        },
        session: widget.session,
        onSent: widget.onSent,
      ),
    );
  }
}

/// 整封邮件由 WebView 按 HTML 排版，原生层负责取信、附件下载、应用内写信与外部链接跳转。
class MailDetailView extends StatefulWidget {
  final String folderPath;
  final MailHeader header;
  final ValueChanged<int>? onMarkedRead;
  final ValueChanged<bool>? onSeenChanged;
  final VoidCallback? onDeleted;
  final ValueChanged<bool>? onMutatingChanged;
  final VoidCallback? onDisplayModeChanged;
  final MailSession? session;
  final bool embedded;
  final bool isTrashFolder;
  final int preferencesVersion;

  /// 写信页回传发送成功结果后触发，用于刷新列表与文件夹未读数。
  final VoidCallback? onSent;

  const MailDetailView({
    super.key,
    required this.folderPath,
    required this.header,
    this.onMarkedRead,
    this.onSeenChanged,
    this.onDeleted,
    this.onMutatingChanged,
    this.onDisplayModeChanged,
    this.session,
    this.onSent,
    this.embedded = false,
    this.isTrashFolder = false,
    this.preferencesVersion = 0,
  });

  @override
  State<MailDetailView> createState() => MailDetailViewState();
}

class MailDetailViewState extends State<MailDetailView> {
  static final _remoteImagePattern = RegExp(
    r'''<img\b[^>]*\bsrc\s*=\s*["']?https?:''',
    caseSensitive: false,
  );

  late final MailSession _session = widget.session ?? MailSession.instance;
  final MailPreferences _preferences = MailPreferences();

  MailBody? _body;
  String? _error;
  String? _document;
  int? _signature;
  bool _loading = true;
  bool _preferencesReady = false;
  bool _allowRemoteImages = false;
  bool _forceLightBody = false;
  bool _downloading = false;
  bool _mutating = false;
  late bool _isRead = widget.header.isRead;
  int _loadGeneration = 0;

  bool get hasHtmlBody => _body?.html?.trim().isNotEmpty ?? false;

  bool get forceLightBody => _forceLightBody;

  void toggleLightBody() {
    if (!mounted || !hasHtmlBody) return;
    setState(() => _forceLightBody = !_forceLightBody);
    widget.onDisplayModeChanged?.call();
  }

  @override
  void initState() {
    super.initState();
    unawaited(_loadPreferences());
    unawaited(_load());
    if (!_isRead) {
      unawaited(_markRead());
    }
  }

  @override
  void didUpdateWidget(covariant MailDetailView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.folderPath != widget.folderPath ||
        oldWidget.header.uid != widget.header.uid) {
      _body = null;
      _error = null;
      _document = null;
      _signature = null;
      _forceLightBody = false;
      _loading = true;
      _isRead = widget.header.isRead;
      unawaited(_loadPreferences());
      unawaited(_load());
      if (!_isRead) {
        unawaited(_markRead());
      }
      return;
    }
    if (oldWidget.header.isRead != widget.header.isRead) {
      _isRead = widget.header.isRead;
    }
    if (oldWidget.preferencesVersion != widget.preferencesVersion) {
      unawaited(_loadPreferences());
    }
  }

  Future<void> _loadPreferences() async {
    var showRemoteImages = false;
    try {
      showRemoteImages = await _preferences.showRemoteImages();
    } on Object catch (error, stackTrace) {
      // 读取失败按默认值处理，不阻塞正文。
      AppLogger.error(error, stackTrace: stackTrace, context: '读取邮箱阅读偏好失败');
    }
    if (!mounted) return;
    setState(() {
      _allowRemoteImages = showRemoteImages;
      _preferencesReady = true;
    });
  }

  Future<void> _load({bool forceRefresh = false}) async {
    final generation = ++_loadGeneration;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final body = await _session.loadBody(
        widget.folderPath,
        widget.header.uid,
        forceRefresh: forceRefresh,
      );
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _body = body;
        _loading = false;
      });
      widget.onDisplayModeChanged?.call();
    } on Object catch (error, stackTrace) {
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _error = error is MailException ? error.userMessage : '邮件加载失败，请稍后重试';
        _loading = false;
      });
      logUserFacingError(
        UserErrorContext.network,
        error,
        stackTrace: stackTrace,
        operationId: UserOperationId.mailRead,
      );
    }
  }

  Future<void> _markRead() async {
    try {
      await _session.setSeen(
        widget.folderPath,
        widget.header.uid,
        true,
        previousSeen: _isRead,
      );
      if (!mounted) return;
      setState(() => _isRead = true);
      widget.onMarkedRead?.call(widget.header.uid);
      widget.onSeenChanged?.call(true);
    } on Object catch (error, stackTrace) {
      // 已读状态同步失败不阻塞阅读，下次刷新会重新对齐。
      AppLogger.error(error, stackTrace: stackTrace, context: '同步邮件已读状态失败');
    }
  }

  Future<void> toggleSeen() async {
    if (_mutating) return;
    final previous = _isRead;
    final next = !previous;
    _setMutating(true);
    try {
      await _session.setSeen(
        widget.folderPath,
        widget.header.uid,
        next,
        previousSeen: previous,
      );
      if (!mounted) return;
      setState(() => _isRead = next);
      if (next) widget.onMarkedRead?.call(widget.header.uid);
      widget.onSeenChanged?.call(next);
      showMailSnackBar(context, next ? '已标为已读' : '已标为未读');
    } on MailException catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '切换邮件已读状态失败');
      if (mounted) showMailSnackBar(context, error.userMessage);
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '切换邮件已读状态失败');
      if (mounted) showMailSnackBar(context, '操作失败，请稍后重试');
    } finally {
      _setMutating(false);
    }
  }

  Future<void> confirmDelete() async {
    if (_mutating) return;
    if (widget.isTrashFolder) {
      final confirmed = await confirmPermanentMailDelete(context);
      if (!confirmed || !mounted) return;
    }
    _setMutating(true);
    try {
      await _session.deleteMessage(
        widget.folderPath,
        widget.header.uid,
        permanent: widget.isTrashFolder,
        wasUnread: !_isRead,
      );
      if (!mounted) return;
      widget.onDeleted?.call();
    } on MailException catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '删除邮件失败');
      if (mounted) showMailSnackBar(context, error.userMessage);
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '删除邮件失败');
      if (mounted) showMailSnackBar(context, '删除失败，请稍后重试');
    } finally {
      _setMutating(false);
    }
  }

  void _setMutating(bool value) {
    if (!mounted) return;
    setState(() => _mutating = value);
    widget.onMutatingChanged?.call(value);
  }

  /// 当前配置邮箱：回复时把自己与发件人从抄送里排除。
  String get _selfAddress => _session.state.value.config?.email ?? '';

  /// 引用原文优先用纯文本，HTML 邮件先转成纯文本。
  String get _originalText {
    final text = _body?.text;
    if (text != null && text.trim().isNotEmpty) return text;
    return mailPlainTextFromHtml(_body?.html ?? '');
  }

  Future<void> reply({bool replyAll = false}) async {
    final header = widget.header;
    if ((header.from?.address ?? '').trim().isEmpty) {
      showMailSnackBar(context, '缺少发件人地址');
      return;
    }
    final draft = buildReplyDraft(
      header: header,
      selfAddress: _selfAddress,
      selfAlias: _session.senderAlias,
      senderAddress: _session.replySenderAddress(header),
      originalText: _originalText,
      replyAll: replyAll,
    );
    await _openCompose(draft, replyAll ? '回复全部' : '回复');
  }

  Future<void> forward() async {
    final draft = buildForwardDraft(
      header: widget.header,
      originalText: _originalText,
    );
    await _openCompose(draft, '转发');
  }

  Future<void> _openCompose(MailDraft draft, String title) async {
    final sent = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder:
            (_) => MailComposePage(
              initialDraft: draft,
              title: title,
              session: _session,
            ),
      ),
    );
    if (!mounted || sent != true) return;
    showMailSnackBar(context, '已发送');
    widget.onSent?.call();
  }

  Future<void> _openLink(Uri uri) async {
    if (uri.scheme.toLowerCase() == 'mailto') {
      final draft = parseMailtoUri(uri);
      if (draft != null) {
        await _openCompose(draft, '写信');
        return;
      }
      var launched = false;
      try {
        launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
      } on Object catch (error, stackTrace) {
        AppLogger.error(error, stackTrace: stackTrace, context: '打开外部链接失败');
        launched = false;
      }
      if (!launched && mounted) showMailSnackBar(context, '无法打开链接');
      return;
    }
    final host = uri.host;
    final isCampus = CampusServiceEndpoints.isChdHost(host);
    final confirmed = await showAdaptiveConfirmationDialog(
      context,
      title: '打开外部链接',
      message:
          isCampus ? '将离开 MyCHU 打开：\n$host' : '该链接不属于校园域名，请确认可信后继续：\n$host',
      confirmLabel: '打开',
    );
    if (confirmed != true || !mounted) return;
    var launched = false;
    try {
      launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '打开外部链接失败');
      launched = false;
    }
    if (!launched && mounted) showMailSnackBar(context, '无法打开链接');
  }

  void _enableRemoteImages() {
    if (_allowRemoteImages) return;
    setState(() => _allowRemoteImages = true);
  }

  Future<void> _handleAction(Uri uri) async {
    if (uri.host == 'attachment') {
      final index = int.tryParse(uri.queryParameters['index'] ?? '');
      final attachments = _body?.attachments ?? const <MailAttachment>[];
      if (index == null || index < 0 || index >= attachments.length) return;
      await _download(attachments[index]);
      return;
    }
    if (uri.host == 'reply') {
      await reply();
      return;
    }
    if (uri.host == 'reply-all') {
      await reply(replyAll: true);
      return;
    }
    if (uri.host == 'forward') {
      await forward();
      return;
    }
    if (uri.host == 'show-images') {
      _enableRemoteImages();
    }
  }

  Future<void> _download(MailAttachment attachment) async {
    if (_downloading) {
      showMailSnackBar(context, '正在下载附件');
      return;
    }
    _downloading = true;
    showMailSnackBar(context, '正在下载…');
    try {
      final bytes = await _session.downloadAttachment(
        widget.folderPath,
        widget.header.uid,
        attachment,
      );
      final displayName = sanitizeMailFileName(attachment.fileName);
      final saved = await FileSaveService.saveToDownloads(
        fileName: displayName,
        bytes: bytes,
      );
      if (!mounted) return;
      if (saved == null) {
        showMailSnackBar(context, '保存失败，请稍后重试');
      } else {
        showMailSnackBar(
          context,
          '已保存到下载目录',
          action: SnackBarAction(
            label: '打开',
            onPressed:
                () => unawaited(
                  FileSaveService.openFile(path: saved, fileName: displayName),
                ),
          ),
        );
      }
    } on Object catch (error, stackTrace) {
      if (mounted) {
        showMailSnackBar(
          context,
          error is MailException ? error.userMessage : '保存失败，请稍后重试',
        );
      }
      logUserFacingError(
        UserErrorContext.download,
        error,
        stackTrace: stackTrace,
        operationId: UserOperationId.mailAttachment,
      );
    } finally {
      _downloading = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading || !_preferencesReady) {
      return const AdaptiveLoadingState(label: '正在加载邮件…');
    }
    if (_error != null) {
      return AdaptiveErrorState(
        title: '邮件加载失败',
        message: _error!,
        onRetry: () => _load(forceRefresh: true),
      );
    }

    final webView = LayoutBuilder(
      builder: (context, constraints) {
        return MailHtmlView(
          document: _documentFor(context, constraints.maxWidth),
          onOpenLink: (uri) => unawaited(_openLink(uri)),
          onAction: (uri) => unawaited(_handleAction(uri)),
        );
      },
    );

    if (!widget.embedded) return webView;
    return Column(
      children: [
        _buildEmbeddedToolbar(context),
        const Divider(height: 1),
        Expanded(child: webView),
      ],
    );
  }

  Widget _buildEmbeddedToolbar(BuildContext context) {
    final allowReplyAll = hasReplyAllRecipients(
      widget.header,
      _selfAddress,
      selfAlias: _session.senderAlias,
    );
    final textScale = MediaQuery.textScalerOf(context).scale(1);
    return LayoutBuilder(
      builder: (context, constraints) {
        final showLabels = constraints.maxWidth >= 480 && textScale <= 1.15;
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Row(
            children: [
              if (showLabels) ...[
                TextButton.icon(
                  onPressed: _mutating ? null : () => unawaited(reply()),
                  icon: const Icon(Icons.reply_outlined, size: 18),
                  label: const Text('回复'),
                ),
                if (allowReplyAll)
                  TextButton.icon(
                    onPressed:
                        _mutating
                            ? null
                            : () => unawaited(reply(replyAll: true)),
                    icon: const Icon(Icons.reply_all_outlined, size: 18),
                    label: const Text('回复全部'),
                  ),
                TextButton.icon(
                  onPressed: _mutating ? null : () => unawaited(forward()),
                  icon: const Icon(Icons.forward_outlined, size: 18),
                  label: const Text('转发'),
                ),
              ] else ...[
                IconButton(
                  tooltip: '回复',
                  onPressed: _mutating ? null : () => unawaited(reply()),
                  icon: const Icon(Icons.reply_outlined),
                ),
                if (allowReplyAll)
                  IconButton(
                    tooltip: '回复全部',
                    onPressed:
                        _mutating
                            ? null
                            : () => unawaited(reply(replyAll: true)),
                    icon: const Icon(Icons.reply_all_outlined),
                  ),
                IconButton(
                  tooltip: '转发',
                  onPressed: _mutating ? null : () => unawaited(forward()),
                  icon: const Icon(Icons.forward_outlined),
                ),
              ],
              const Spacer(),
              if (Theme.of(context).brightness == Brightness.dark && hasHtmlBody)
                IconButton(
                  tooltip: _forceLightBody ? '恢复深色正文' : '以浅色查看正文',
                  onPressed: _mutating ? null : toggleLightBody,
                  icon: Icon(
                    _forceLightBody
                        ? Icons.dark_mode_outlined
                        : Icons.light_mode_outlined,
                  ),
                ),
              IconButton(
                tooltip: _isRead ? '标为未读' : '标为已读',
                onPressed: _mutating ? null : () => unawaited(toggleSeen()),
                icon: Icon(
                  _isRead
                      ? Icons.mark_email_unread_outlined
                      : Icons.mark_email_read_outlined,
                ),
              ),
              IconButton(
                tooltip: widget.isTrashFolder ? '永久删除' : '删除',
                onPressed: _mutating ? null : () => unawaited(confirmDelete()),
                icon: const Icon(Icons.delete_outline),
              ),
            ],
          ),
        );
      },
    );
  }

  String _documentFor(BuildContext context, double width) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final allowReplyAll = hasReplyAllRecipients(
      widget.header,
      _selfAddress,
      selfAlias: _session.senderAlias,
    );
    final signature = Object.hash(
      _body,
      _allowRemoteImages,
      _forceLightBody,
      allowReplyAll,
      dark,
      width.round(),
      colors.primary,
      colors.onPrimary,
      colors.onSurface,
      colors.onSurfaceVariant,
      colors.surfaceContainerHigh,
      colors.outlineVariant,
      colors.primaryContainer,
      colors.onPrimaryContainer,
    );
    final cached = _document;
    if (cached != null && signature == _signature) return cached;

    final header = widget.header;
    final body = _body;
    final sanitizedHtml =
        body?.html == null ? '' : MailHtmlSanitizer.sanitize(body!.html!);
    _signature = signature;
    _document = MailHtmlDocument.build(
      subject: header.displaySubject,
      senderName: header.from?.displayName ?? '未知发件人',
      senderAddress: header.from?.address ?? '',
      senderInitial: header.from?.initial ?? '?',
      dateText: formatMailFullDate(header.date),
      recipientsText:
          header.to.isEmpty
              ? ''
              : header.to.map((address) => address.displayName).join('、'),
      ccText:
          header.cc.isEmpty
              ? ''
              : header.cc.map((address) => address.displayName).join('、'),
      bodyHtml: sanitizedHtml,
      bodyText: body?.text ?? '',
      truncated: body?.truncated ?? false,
      allowRemoteImages: _allowRemoteImages,
      showImageAction:
          !_allowRemoteImages && _remoteImagePattern.hasMatch(sanitizedHtml),
      allowReplyAll: allowReplyAll,
      attachments: [
        for (final attachment in body?.attachments ?? const <MailAttachment>[])
          MailAttachmentLabel(
            name: sanitizeMailFileName(attachment.fileName),
            size: formatFileSize(attachment.size),
          ),
      ],
      inlineImages: body?.inlineImages ?? const {},
      theme: _themeFrom(colors, isDark: dark),
      forceLightBody: dark && _forceLightBody,
      availableWidth: (width - 32).clamp(120, 2000),
    );
    return _document!;
  }

  static MailDocumentTheme _themeFrom(
    ColorScheme colors, {
    required bool isDark,
  }) {
    return MailDocumentTheme(
      textColor: colors.onSurface,
      mutedColor: colors.onSurfaceVariant,
      linkColor: colors.primary,
      surfaceColor: colors.surfaceContainerHigh,
      borderColor: colors.outlineVariant,
      accentColor: colors.primary,
      onAccentColor: colors.onPrimary,
      avatarColor: colors.primaryContainer,
      onAvatarColor: colors.onPrimaryContainer,
      isDark: isDark,
    );
  }
}
