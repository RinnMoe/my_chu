import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../capabilities/authenticated_web_view_capability.dart';
import '../../services/logging/logger.dart';
import '../../services/privacy_agreement_service.dart';
import '../../services/service_endpoints.dart';
import 'mail_widgets.dart';

/// 校园邮箱开通与使用的站内翻页指引。
///
/// 按两步分屏引导：激活邮箱、开启 IMAP/SMTP；
/// 开通在办事大厅完成，本页不代填也不收集学号与密码。
class MailRegistrationGuidePage extends StatefulWidget {
  static const imapSettingsGuideAsset =
      'assets/images/mail_imap_settings_guide.jpg';

  final Future<bool> Function(Uri)? openExternalUri;

  const MailRegistrationGuidePage({super.key, this.openExternalUri});

  @override
  State<MailRegistrationGuidePage> createState() =>
      _MailRegistrationGuidePageState();
}

class _MailRegistrationGuidePageState extends State<MailRegistrationGuidePage> {
  static const _totalPages = 2;

  late final PageController _controller = PageController();
  int _page = 0;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _goToPage(int index) {
    final target = index.clamp(0, _totalPages - 1);
    _controller.animateToPage(
      target,
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
    );
  }

  Future<void> _openServiceHall(BuildContext context) async {
    if (!await PrivacyAgreementService.isAccepted() || !context.mounted) return;
    await AuthenticatedWebViewCapability.openForService(
      context,
      title: '邮箱申请',
      url: CampusServiceEndpoints.serviceHallMailApplyUri.toString(),
      serviceId: CampusServices.serviceHall,
    );
  }

  Future<void> _openMailWeb(BuildContext context) async {
    if (!await PrivacyAgreementService.isAccepted() || !context.mounted) return;
    final uri = CampusServiceEndpoints.campusMailWebUri;
    var launched = false;
    try {
      final launcher =
          widget.openExternalUri ??
          (target) => launchUrl(target, mode: LaunchMode.externalApplication);
      launched = await launcher(uri);
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '打开网页版邮箱失败');
      launched = false;
    }
    if (!launched && context.mounted) {
      showMailSnackBar(context, '无法打开网页版邮箱');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final isLastPage = _page == _totalPages - 1;

    return Scaffold(
      appBar: AppBar(
        title: const Text('邮箱使用指引'),
        actions: [
          Padding(
            padding: const EdgeInsetsDirectional.only(end: 16),
            child: Center(
              child: Text(
                '${_page + 1} / $_totalPages',
                style: theme.textTheme.labelLarge?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
                child: _StepProgressBar(
                  total: _totalPages,
                  current: _page,
                  onSelect: _goToPage,
                ),
              ),
            ),
          ),
          Expanded(
            child: PageView(
              controller: _controller,
              onPageChanged: (index) => setState(() => _page = index),
              children: [
                _GuideStepPage(
                  badge: '步骤 1',
                  title: '激活校园邮箱',
                  paragraphs: const [
                    '2023 级及之后的学生需先在网上办事服务大厅「邮箱自助申请」开通校园邮箱。',
                  ],
                  action: FilledButton.tonalIcon(
                    onPressed: () => _openServiceHall(context),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(48),
                    ),
                    icon: const Icon(Icons.assignment_outlined),
                    label: const Text('去办事大厅申请'),
                  ),
                ),
                _GuideStepPage(
                  badge: '步骤 2',
                  title: '开启 IMAP / SMTP',
                  visual: const _GuideScreenshotCard(
                    assetPath: MailRegistrationGuidePage.imapSettingsGuideAsset,
                    semanticLabel: '网页版邮箱客户端设置勾选 IMAP/SMTP 协议示例图',
                  ),
                  paragraphs: const [
                    '登录长安大学邮件系统网页版，进入 设置 → 客户端设置，在「非网易官方客户端」下勾选「IMAP / SMTP协议」（可按需同时勾选 POP / SMTP）。',
                    '未勾选此项是无法在客户端登录的最常见原因。',
                  ],
                  action: FilledButton.tonalIcon(
                    onPressed: () => _openMailWeb(context),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(48),
                    ),
                    icon: const Icon(Icons.open_in_new),
                    label: const Text('打开网页版邮箱'),
                  ),
                ),
              ],
            ),
          ),
          Container(
            decoration: BoxDecoration(
              border: Border(top: BorderSide(color: colors.outlineVariant)),
            ),
            child: SafeArea(
              top: false,
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 560),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                    child:
                        _page == 0
                            ? FilledButton(
                              onPressed: () => _goToPage(_page + 1),
                              style: FilledButton.styleFrom(
                                minimumSize: const Size.fromHeight(48),
                              ),
                              child: const Text('下一步'),
                            )
                            : Row(
                              children: [
                                OutlinedButton(
                                  onPressed: () => _goToPage(_page - 1),
                                  style: OutlinedButton.styleFrom(
                                    minimumSize: const Size(0, 48),
                                  ),
                                  child: const Text('上一步'),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: FilledButton(
                                    onPressed:
                                        isLastPage
                                            ? () => Navigator.of(context).pop()
                                            : () => _goToPage(_page + 1),
                                    style: FilledButton.styleFrom(
                                      minimumSize: const Size.fromHeight(48),
                                    ),
                                    child: Text(isLastPage ? '返回登录' : '下一步'),
                                  ),
                                ),
                              ],
                            ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _StepProgressBar extends StatelessWidget {
  const _StepProgressBar({
    required this.total,
    required this.current,
    required this.onSelect,
  });

  final int total;
  final int current;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Row(
      children: [
        for (var i = 0; i < total; i++) ...[
          if (i > 0) const SizedBox(width: 6),
          Expanded(
            child: InkWell(
              onTap: () => onSelect(i),
              borderRadius: BorderRadius.circular(4),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 220),
                  height: 4,
                  decoration: BoxDecoration(
                    color:
                        i <= current
                            ? colors.primary
                            : colors.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _GuideStepPage extends StatelessWidget {
  const _GuideStepPage({
    required this.badge,
    required this.title,
    this.visual,
    required this.paragraphs,
    this.action,
  });

  final String badge;
  final String title;
  final Widget? visual;
  final List<String> paragraphs;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: colors.primaryContainer,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    badge,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: colors.onPrimaryContainer,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Text(
                title,
                style: theme.textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 16),
              if (visual != null) ...[visual!, const SizedBox(height: 16)],
              for (final paragraph in paragraphs)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Text(paragraph, style: theme.textTheme.bodyMedium),
                ),
              if (action != null) ...[const SizedBox(height: 6), action!],
            ],
          ),
        ),
      ),
    );
  }
}

class _GuideScreenshotCard extends StatelessWidget {
  const _GuideScreenshotCard({
    required this.assetPath,
    required this.semanticLabel,
  });

  final String assetPath;
  final String semanticLabel;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: colors.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: Image.asset(
        assetPath,
        fit: BoxFit.contain,
        semanticLabel: semanticLabel,
      ),
    );
  }
}
