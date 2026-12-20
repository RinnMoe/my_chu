import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../capabilities/east8_time.dart';
import '../../capabilities/file_size_format.dart';
import '../../capabilities/zhihuishu_web_view.dart';
import '../../services/logging/logger.dart';
import '../../services/reliability_event.dart';
import '../../services/user_error_message.dart';
import '../../services/zhihuishu/zhihuishu_endpoints.dart';
import '../../services/zhihuishu/zhihuishu_models.dart';
import '../../services/zhihuishu/zhihuishu_session.dart';
import '../../widgets/adaptive_confirmation_dialog.dart';
import '../../widgets/adaptive_feedback.dart';

class ZhihuishuHomeworkDetailPage extends StatefulWidget {
  const ZhihuishuHomeworkDetailPage({
    super.key,
    required this.task,
    this.session,
    this.onOpenDetail,
  });

  final ZhihuishuTaskItem task;
  final ZhihuishuSession? session;
  final Future<void> Function(BuildContext context, String title, Uri uri)?
  onOpenDetail;

  @override
  State<ZhihuishuHomeworkDetailPage> createState() =>
      _ZhihuishuHomeworkDetailPageState();
}

class _ZhihuishuHomeworkDetailPageState
    extends State<ZhihuishuHomeworkDetailPage> {
  late final ZhihuishuSession _session =
      widget.session ?? ZhihuishuSession.instance;

  ZhihuishuHomeworkDetail? _detail;
  ZhihuishuException? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final detail = await _session.loadHomeworkDetail(widget.task);
      if (!mounted) return;
      setState(() {
        _detail = detail;
        _loading = false;
      });
    } on ZhihuishuException catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = error;
      });
      logUserFacingError(
        UserErrorContext.network,
        error,
        operationId: UserOperationId.zhihuishuDetail,
      );
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = const ZhihuishuException(ZhihuishuFailure.unavailable);
      });
      logUserFacingError(
        UserErrorContext.network,
        error,
        operationId: UserOperationId.zhihuishuDetail,
      );
    }
  }

  Future<void> _openUri(String title, Uri uri) async {
    if (ZhihuishuEndpoints.allowsDetailUri(uri)) {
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
          ..showSnackBar(const SnackBar(content: Text('无法打开页面，请重试。')));
      }
      return;
    }
    final confirmed = await showAdaptiveConfirmationDialog(
      context,
      title: '打开外部链接',
      message: '即将使用系统浏览器访问：${uri.host}',
      confirmLabel: '打开',
    );
    if (confirmed != true) return;
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final task = widget.task;
    final detail = _detail;
    final officialUri = task.effectiveUri;
    final dueAt = detail?.dueAt ?? task.dueAt;
    final metaParts = <String>[
      if ((detail?.courseName ?? task.courseName).isNotEmpty)
        detail?.courseName ?? task.courseName,
      if (dueAt != null) '${formatEast8DateTime(dueAt, includeYear: true)} 截止',
      if (detail?.scoreText != null && detail!.scoreText!.isNotEmpty)
        '${detail.scoreText} 分',
    ];

    return Scaffold(
      appBar: AppBar(
        title: const Text('作业详情'),
        actions: [
          if (officialUri != null)
            IconButton(
              tooltip: '在智慧树打开',
              onPressed: () => _openUri(task.title, officialUri),
              icon: const Icon(Icons.open_in_browser_outlined),
            ),
        ],
      ),
      body:
          _loading
              ? const AdaptiveLoadingState()
              : _error != null
              ? AdaptiveErrorState(
                title: '作业详情加载失败',
                message: _error!.message,
                onRetry: _load,
              )
              : ListView(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
                children: [
                  Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 760),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(
                            detail?.title.isNotEmpty == true
                                ? detail!.title
                                : task.title,
                            style: theme.textTheme.titleLarge,
                          ),
                          if (metaParts.isNotEmpty) ...[
                            const SizedBox(height: 8),
                            Text(
                              metaParts.join(' · '),
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                          ],
                          const SizedBox(height: 16),
                          Container(
                            padding: const EdgeInsets.all(16),
                            decoration: BoxDecoration(
                              color: colors.surfaceContainerLow,
                              borderRadius: BorderRadius.circular(16),
                            ),
                            child: SelectableText(
                              (detail?.requirementText.isNotEmpty ?? false)
                                  ? detail!.requirementText
                                  : (detail?.isPaperHomework == true
                                      ? '本题为试卷型作业，请查看下方题目概览或前往智慧树作答。'
                                      : '暂无作业说明。'),
                              style: theme.textTheme.bodyMedium?.copyWith(
                                height: 1.55,
                              ),
                            ),
                          ),
                          if (detail != null && detail.links.isNotEmpty) ...[
                            const SizedBox(height: 20),
                            Text('相关链接', style: theme.textTheme.titleSmall),
                            const SizedBox(height: 8),
                            for (final link in detail.links)
                              Card(
                                margin: const EdgeInsets.only(bottom: 8),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(16),
                                ),
                                elevation: 0,
                                color: colors.surfaceContainerLow,
                                child: ListTile(
                                  leading: const Icon(Icons.link),
                                  title: Text(
                                    link.label,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  trailing: const Icon(Icons.open_in_new),
                                  onTap: () => _openUri(link.label, link.uri),
                                ),
                              ),
                          ],
                          if (detail != null &&
                              detail.teacherAttachments.isNotEmpty) ...[
                            const SizedBox(height: 20),
                            Text('教师附件', style: theme.textTheme.titleSmall),
                            const SizedBox(height: 8),
                            _AttachmentList(
                              attachments: detail.teacherAttachments,
                              onOpen: _openUri,
                            ),
                          ],
                          if (detail != null &&
                              detail.studentAttachments.isNotEmpty) ...[
                            const SizedBox(height: 20),
                            Text('已提交附件', style: theme.textTheme.titleSmall),
                            const SizedBox(height: 8),
                            _AttachmentList(
                              attachments: detail.studentAttachments,
                              onOpen: _openUri,
                            ),
                          ],
                          if (detail != null &&
                              detail.isPaperHomework &&
                              detail.questions.isNotEmpty) ...[
                            const SizedBox(height: 20),
                            Text(
                              '试卷题目（${detail.questions.length}）',
                              style: theme.textTheme.titleSmall,
                            ),
                            const SizedBox(height: 8),
                            for (var i = 0; i < detail.questions.length; i++)
                              _QuestionCard(
                                index: i + 1,
                                question: detail.questions[i],
                              ),
                          ],
                          if (officialUri != null) ...[
                            const SizedBox(height: 20),
                            FilledButton.icon(
                              onPressed:
                                  () => _openUri(task.title, officialUri),
                              icon: const Icon(Icons.open_in_browser_outlined),
                              label: const Text('在智慧树查看/作答'),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              ),
    );
  }
}

class _AttachmentList extends StatelessWidget {
  const _AttachmentList({required this.attachments, required this.onOpen});

  final List<ZhihuishuHomeworkAttachment> attachments;
  final Future<void> Function(String title, Uri uri) onOpen;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Column(
      children: [
        for (final file in attachments)
          Card(
            margin: const EdgeInsets.only(bottom: 8),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
            ),
            elevation: 0,
            color: colors.surfaceContainerLow,
            child: ListTile(
              leading: const Icon(Icons.attach_file),
              title: Text(
                file.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle:
                  file.fileType.isEmpty && file.sizeBytes == null
                      ? null
                      : Text(
                        [
                          if (file.fileType.isNotEmpty)
                            file.fileType.toUpperCase(),
                          if (file.sizeBytes != null)
                            formatFileSize(file.sizeBytes!),
                        ].join(' · '),
                      ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => onOpen(file.title, file.url),
            ),
          ),
      ],
    );
  }
}

class _QuestionCard extends StatelessWidget {
  const _QuestionCard({required this.index, required this.question});

  final int index;
  final ZhihuishuQuestionSummary question;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final headerParts = <String>[
      '$index.',
      if (question.questionType.isNotEmpty) question.questionType,
      if (question.groupTitle.isNotEmpty) question.groupTitle,
      if (question.scoreText != null) '${question.scoreText} 分',
    ];
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      elevation: 0,
      color: colors.surfaceContainerLow,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              headerParts.join(' · '),
              style: theme.textTheme.labelMedium?.copyWith(
                color: colors.primary,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              question.stemText,
              style: theme.textTheme.bodyMedium?.copyWith(height: 1.45),
            ),
          ],
        ),
      ),
    );
  }
}
