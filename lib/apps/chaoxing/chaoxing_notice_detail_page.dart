import 'dart:async';

import 'package:flutter/material.dart';

import '../../capabilities/chaoxing_web_view.dart';
import '../../services/chaoxing/chaoxing_models.dart';
import '../../services/chaoxing/chaoxing_session.dart';
import '../../services/reliability_event.dart';
import '../../services/user_error_message.dart';
import '../../widgets/adaptive_feedback.dart';
import 'chaoxing_formatters.dart';

Future<void> openChaoxingPage(
  BuildContext context,
  ChaoxingSession session,
  String title,
  Uri uri,
  Future<void> Function(BuildContext, String, Uri)? opener,
) async {
  try {
    if (opener != null) {
      await opener(context, title, uri);
    } else {
      await ChaoxingWebViewCapability.openDetail(
        context,
        title: title,
        url: uri,
        session: session,
      );
    }
  } catch (error) {
    if (!context.mounted) return;
    logUserFacingError(
      UserErrorContext.webView,
      error,
      operationId: UserOperationId.chaoxingDetail,
    );
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(const SnackBar(content: Text('无法打开页面，请重试。')));
  }
}

class ChaoxingNoticeDetailPage extends StatefulWidget {
  const ChaoxingNoticeDetailPage({
    super.key,
    required this.item,
    this.session,
    this.openDetail,
  });

  final ChaoxingItem item;
  final ChaoxingSession? session;
  final Future<void> Function(BuildContext context, String title, Uri uri)?
  openDetail;

  @override
  State<ChaoxingNoticeDetailPage> createState() =>
      _ChaoxingNoticeDetailPageState();
}

class _ChaoxingNoticeDetailPageState extends State<ChaoxingNoticeDetailPage> {
  late final ChaoxingSession _session =
      widget.session ?? ChaoxingSession.instance;

  ChaoxingNoticeDetail? _detail;
  String? _error;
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
      final detail = await _session.loadNoticeDetail(widget.item.id);
      if (!mounted) return;
      setState(() {
        _detail = detail;
        _loading = false;
      });
    } on ChaoxingException catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = error.message;
      });
      logUserFacingError(
        UserErrorContext.network,
        error,
        operationId: UserOperationId.chaoxingDetail,
      );
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '通知加载失败，请稍后重试。';
      });
      logUserFacingError(
        UserErrorContext.network,
        error,
        operationId: UserOperationId.chaoxingDetail,
      );
    }
  }

  Future<void> _openWeb(String title, Uri uri) =>
      openChaoxingPage(context, _session, title, uri, widget.openDetail);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final item = widget.item;
    final metaParts = <String>[
      if (item.courseName.isNotEmpty) item.courseName,
      if (item.at != null) formatChaoxingTime(item.at!, includeYear: true),
    ];
    final officialUri = item.effectiveUri;

    return Scaffold(
      appBar: AppBar(
        title: const Text('通知详情'),
        actions: [
          if (officialUri != null)
            IconButton(
              tooltip: '打开官方页面',
              onPressed: () => _openWeb(item.title, officialUri),
              icon: const Icon(Icons.open_in_browser_outlined),
            ),
        ],
      ),
      body:
          _loading
              ? const AdaptiveLoadingState()
              : _error != null
              ? AdaptiveStatusState(
                icon: Icons.error_outline,
                message: _error!,
                action: FilledButton.icon(
                  onPressed: _load,
                  icon: const Icon(Icons.refresh),
                  label: const Text('重试'),
                ),
              )
              : ListView(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
                children: [
                  Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 760),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(item.title, style: theme.textTheme.titleLarge),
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
                          const Divider(height: 1),
                          const SizedBox(height: 16),
                          SelectableText(
                            (_detail?.text.isNotEmpty ?? false)
                                ? _detail!.text
                                : '暂无正文内容。',
                            style: theme.textTheme.bodyMedium?.copyWith(
                              height: 1.55,
                            ),
                          ),
                          if (_detail != null &&
                              _detail!.attachments.isNotEmpty) ...[
                            const SizedBox(height: 24),
                            Text('附件', style: theme.textTheme.titleSmall),
                            const SizedBox(height: 8),
                            for (final attachment in _detail!.attachments)
                              Card(
                                margin: const EdgeInsets.only(bottom: 8),
                                child: ListTile(
                                  leading: const Icon(Icons.attach_file),
                                  title: Text(attachment.name),
                                  trailing: const Icon(Icons.chevron_right),
                                  onTap:
                                      () => _openWeb(
                                        attachment.name,
                                        attachment.uri,
                                      ),
                                ),
                              ),
                          ],
                          if (officialUri != null) ...[
                            const SizedBox(height: 20),
                            OutlinedButton.icon(
                              onPressed:
                                  () => _openWeb(item.title, officialUri),
                              icon: const Icon(Icons.open_in_browser_outlined),
                              label: const Text('在官方页面查看'),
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
