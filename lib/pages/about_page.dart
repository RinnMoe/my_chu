import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../capabilities/dev_visibility.dart';
import '../capabilities/qq_group_join_capability.dart';
import '../capabilities/typed/cmp_navigation_bridge.dart';
import '../data/developers_catalog.dart';
import '../models/developers_catalog.dart';
import '../services/app_remote_services_service.dart';
import '../services/development_mode_service.dart';
import '../services/logging/logger.dart';
import '../widgets/adaptive_settings.dart';
import '../widgets/diagnostics_entries.dart';
import 'app_update_dialog.dart' show showAppRemoteServicesDisabledMessage;
import 'appreciation_page.dart';
import 'developer_tools_hub_page.dart';
import 'feedback_community_page.dart';
import 'open_source_page.dart';
import 'privacy_settings_page.dart';

Widget _aboutArtwork({required double width, required double height}) {
  return ClipRect(
    child: SizedBox(
      key: const ValueKey('about-building-artwork-frame'),
      width: width,
      height: height,
      child: Image.asset(
        'assets/splash/campus_building_splash.png',
        key: const ValueKey('about-building-artwork-image'),
        fit: BoxFit.cover,
        alignment: Alignment.center,
      ),
    ),
  );
}

/// 关于页：开发人员、项目交流、赞赏、诊断、协议与开源信息。
class AboutPage extends StatefulWidget {
  const AboutPage({
    super.key,
    this.qqGroup = const QqGroupJoinCapability(),
    this.cmpNavigation,
    this.developersCatalogLoader,
    this.externalUrlLauncher,
  });

  final QqGroupJoinCapability qqGroup;
  final CmpHybridNavigation? cmpNavigation;
  final Future<DevelopersCatalog> Function()? developersCatalogLoader;
  final Future<bool> Function(Uri uri)? externalUrlLauncher;

  @override
  State<AboutPage> createState() => _AboutPageState();
}

class _AboutPageState extends State<AboutPage> {
  final Object _cmpNavigationOwner = Object();
  DevelopersCatalog? _developersCatalog;

  @override
  void initState() {
    super.initState();
    _developersCatalog =
        widget.developersCatalogLoader == null
            ? DevelopersCatalogData.cached
            : null;
    unawaited(_loadDevelopersCatalog());
  }

  @override
  void didUpdateWidget(covariant AboutPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.developersCatalogLoader != widget.developersCatalogLoader) {
      unawaited(_loadDevelopersCatalog());
    }
  }

  Future<void> _loadDevelopersCatalog() async {
    final loaded =
        await (widget.developersCatalogLoader ?? DevelopersCatalogData.load)();
    if (!mounted || loaded == _developersCatalog) return;
    setState(() {
      _developersCatalog = loaded;
    });
  }

  @override
  void dispose() {
    (widget.cmpNavigation ?? CmpHybridNavigation.instance).cancelForOwner(
      _cmpNavigationOwner,
    );
    super.dispose();
  }

  Future<void> _launchExternal(Uri uri, {String? fallbackMessage}) async {
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'https' && scheme != 'mailto') {
      return;
    }
    var launched = false;
    try {
      final launcher =
          widget.externalUrlLauncher ??
          (target) => launchUrl(target, mode: LaunchMode.externalApplication);
      launched = await launcher(uri);
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      launched = false;
    }
    if (!mounted || launched || fallbackMessage == null) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(fallbackMessage)));
  }

  Future<void> _openFeedback() async {
    if (!await AppRemoteServicesService.isEnabled()) {
      if (mounted) showAppRemoteServicesDisabledMessage(context);
      return;
    }
    if (mounted) _pushPage((_) => const FeedbackCommunityPage());
  }

  Future<void> _joinQqGroup() async {
    final opened = await widget.qqGroup.joinGroup();
    if (!mounted || opened) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text(
          '未能唤起 QQ，可在 QQ 中搜索群号 ${QqGroupJoinCapability.groupNumber}',
        ),
      ),
    );
  }

  void _openDeveloperTools() {
    _pushPage((_) => const DeveloperToolsHubPage());
  }

  void _pushPage(WidgetBuilder builder) {
    Navigator.push<void>(context, MaterialPageRoute<void>(builder: builder));
  }

  void _openOpenSource() {
    final navigation = widget.cmpNavigation ?? CmpHybridNavigation.instance;
    unawaited(
      navigation.openOpenSource(
        context,
        owner: _cmpNavigationOwner,
        openFlutterFallback: () => _pushPage((_) => const OpenSourcePage()),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return _buildMaterial(context);
  }

  Widget _section(BuildContext context, String title, List<Widget> children) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppSectionHeading(title),
          Card(
            clipBehavior: Clip.antiAlias,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: children,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDevelopersSection(BuildContext context) {
    final catalog = _developersCatalog;
    if (catalog == null ||
        (catalog.developers.isEmpty && catalog.contributors.isEmpty)) {
      return const SizedBox.shrink();
    }

    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final children = <Widget>[];

    for (var i = 0; i < catalog.developers.length; i++) {
      if (i > 0) {
        children.add(const Divider(height: 1, indent: 16, endIndent: 16));
      }
      final developer = catalog.developers[i];
      children.add(
        InkWell(
          onTap: () => _launchExternal(Uri.parse(developer.profileUrl)),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: Row(
              children: [
                _GitHubCircleAvatar(person: developer, size: 40),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '开发者',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        developer.displayName,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
                if (developer.email != null)
                  IconButton.filledTonal(
                    tooltip: '发送邮件',
                    onPressed: () => _launchExternal(
                      Uri(scheme: 'mailto', path: developer.email),
                      fallbackMessage: '未能唤起邮件应用，开发者邮箱：${developer.email}',
                    ),
                    icon: const Icon(Icons.mail_outline, size: 20),
                  ),
              ],
            ),
          ),
        ),
      );
    }

    if (catalog.contributors.isNotEmpty) {
      if (children.isNotEmpty) {
        children.add(const Divider(height: 1, indent: 16, endIndent: 16));
      }
      children.add(
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '贡献者（按时间顺序）',
                style: theme.textTheme.labelMedium?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                catalog.contributors.map((c) => c.displayName).join(', '),
                style: theme.textTheme.bodyLarge,
              ),
              const SizedBox(height: 12),
              _OverlappingAvatars(
                people: catalog.contributors,
                avatarSize: 40,
                overlapFraction: 0.32,
              ),
            ],
          ),
        ),
      );
    }

    return _section(context, '开发人员', children);
  }

  Widget _buildMaterial(BuildContext context) {
    final theme = Theme.of(context);
    final body = ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        const SizedBox(height: 16),
        Center(
          child: Column(
            children: [
              _aboutArtwork(width: 260, height: 104),
              const SizedBox(height: 12),
              Text(
                'MyCHU',
                style: theme.textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
        _buildDevelopersSection(context),
        _section(context, '关于', [
          ListTile(
            leading: const Icon(Icons.feedback_outlined),
            title: const Text('建言献策'),
            subtitle: const Text('分享你遇到的问题或建议'),
            trailing: const Icon(Icons.chevron_right),
            onTap: _openFeedback,
          ),
          const Divider(height: 1, indent: 16, endIndent: 16),
          ListTile(
            leading: const Icon(Icons.groups_outlined),
            title: const Text('QQ交流群'),
            subtitle: const Text(QqGroupJoinCapability.groupNumber),
            trailing: const Icon(Icons.chevron_right),
            onTap: _joinQqGroup,
          ),
          const Divider(height: 1, indent: 16, endIndent: 16),
          ListTile(
            leading: const Icon(Icons.volunteer_activism_outlined),
            title: const Text('赞赏'),
            subtitle: const Text('支持本项目'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _pushPage((_) => const AppreciationPage()),
          ),
          const Divider(height: 1, indent: 16, endIndent: 16),
          ListTile(
            leading: const Icon(Icons.privacy_tip_outlined),
            title: const Text('用户协议'),
            subtitle: const Text('管理用户协议与在线功能'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _pushPage((_) => const PrivacySettingsPage()),
          ),
          const Divider(height: 1, indent: 16, endIndent: 16),
          ListTile(
            leading: const Icon(Icons.source_outlined),
            title: const Text('开源信息'),
            subtitle: const Text('本项目基于MPL v2开源'),
            trailing: const Icon(Icons.chevron_right),
            onTap: _openOpenSource,
          ),
        ]),
        _section(context, '修复', [
          const DiagnosticsEntries(),
          if (!kReleaseMode)
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Divider(height: 1, indent: 16, endIndent: 16),
                ListTile(
                  leading: const Icon(Icons.build_outlined),
                  title: const Text('开发者工具'),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (DevelopmentModeService.isDev) ...[
                        const DevBadge(),
                        const SizedBox(width: 8),
                      ],
                      const Icon(Icons.chevron_right),
                    ],
                  ),
                  onTap: _openDeveloperTools,
                ),
              ],
            ),
        ]),
      ],
    );
    return Scaffold(appBar: AppBar(title: const Text('关于')), body: body);
  }
}

class _GitHubCircleAvatar extends StatelessWidget {
  const _GitHubCircleAvatar({
    required this.person,
    required this.size,
    this.showRing = false,
  });

  final DeveloperPerson person;
  final double size;
  final bool showRing;

  String get _initial {
    final label = person.displayName.trim();
    if (label.isEmpty) return '?';
    return String.fromCharCode(label.runes.first).toUpperCase();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final ringColor = theme.cardTheme.color ?? colors.surfaceContainerLow;
    final fallback = ColoredBox(
      color: colors.secondaryContainer,
      child: Center(
        child: Text(
          _initial,
          style: theme.textTheme.titleSmall?.copyWith(
            color: colors.onSecondaryContainer,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );

    final avatarContent = ClipOval(
      child: SizedBox(
        width: size,
        height: size,
        child: Stack(
          fit: StackFit.expand,
          children: [
            fallback,
            Image.network(
              person.avatarUrl,
              width: size,
              height: size,
              fit: BoxFit.cover,
              excludeFromSemantics: true,
              frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
                if (wasSynchronouslyLoaded || frame != null) {
                  return child;
                }
                return const SizedBox.shrink();
              },
              errorBuilder: (_, _, _) => const SizedBox.shrink(),
            ),
          ],
        ),
      ),
    );

    if (!showRing) {
      return avatarContent;
    }

    return Container(
      width: size,
      height: size,
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: ringColor,
        boxShadow: [
          BoxShadow(
            color: colors.shadow.withValues(alpha: 0.14),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: avatarContent,
    );
  }
}

class _OverlappingAvatars extends StatelessWidget {
  const _OverlappingAvatars({
    required this.people,
    this.avatarSize = 40,
    this.overlapFraction = 0.32,
  });

  final List<DeveloperPerson> people;
  final double avatarSize;
  final double overlapFraction;

  @override
  Widget build(BuildContext context) {
    if (people.isEmpty) return const SizedBox.shrink();

    return LayoutBuilder(
      builder: (context, constraints) {
        final count = people.length;
        final defaultSpacing = avatarSize * (1.0 - overlapFraction);
        final maxWidth =
            constraints.hasBoundedWidth ? constraints.maxWidth : double.infinity;

        final double spacing;
        if (count <= 1) {
          spacing = 0;
        } else {
          final neededWidth = defaultSpacing * (count - 1) + avatarSize;
          if (maxWidth.isFinite && neededWidth > maxWidth) {
            spacing = ((maxWidth - avatarSize) / (count - 1)).clamp(
              0.0,
              defaultSpacing,
            );
          } else {
            spacing = defaultSpacing;
          }
        }

        final totalWidth = spacing * (count - 1) + avatarSize;
        return SizedBox(
          width: totalWidth,
          height: avatarSize,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              for (var index = 0; index < count; index++)
                Positioned(
                  left: spacing * index,
                  top: 0,
                  child: _GitHubCircleAvatar(
                    person: people[index],
                    size: avatarSize,
                    showRing: true,
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
