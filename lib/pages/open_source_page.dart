import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/logging/logger.dart';

bool _openSourceAssetLicensesRegistered = false;
OpenSourceCatalog? _cachedOpenSourceCatalog;

/// External link item in the converged open-source catalog.
@immutable
class OpenSourceLinkEntry {
  const OpenSourceLinkEntry({
    required this.id,
    required this.title,
    required this.url,
    this.subtitle,
  });

  factory OpenSourceLinkEntry.fromJson(Map<String, dynamic> json) {
    return OpenSourceLinkEntry(
      id: json['id'] as String,
      title: json['title'] as String,
      url: json['url'] as String,
      subtitle: json['subtitle'] as String?,
    );
  }

  final String id;
  final String title;
  final String url;
  final String? subtitle;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is OpenSourceLinkEntry &&
          id == other.id &&
          title == other.title &&
          url == other.url &&
          subtitle == other.subtitle;

  @override
  int get hashCode => Object.hash(id, title, url, subtitle);
}

/// Dependency summary entry in the converged open-source catalog.
@immutable
class OpenSourceDependencyEntry {
  const OpenSourceDependencyEntry(this.name, this.purpose);

  factory OpenSourceDependencyEntry.fromJson(Map<String, dynamic> json) {
    return OpenSourceDependencyEntry(
      json['name'] as String,
      json['purpose'] as String,
    );
  }

  final String name;
  final String purpose;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is OpenSourceDependencyEntry &&
          name == other.name &&
          purpose == other.purpose;

  @override
  int get hashCode => Object.hash(name, purpose);
}

/// Bundled asset license entry registered with [LicenseRegistry].
@immutable
class OpenSourceAssetLicenseEntry {
  const OpenSourceAssetLicenseEntry({
    required this.packages,
    required this.asset,
  });

  factory OpenSourceAssetLicenseEntry.fromJson(Map<String, dynamic> json) {
    return OpenSourceAssetLicenseEntry(
      packages: (json['packages'] as List<dynamic>).cast<String>(),
      asset: json['asset'] as String,
    );
  }

  final List<String> packages;
  final String asset;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is OpenSourceAssetLicenseEntry &&
          listEquals(packages, other.packages) &&
          asset == other.asset;

  @override
  int get hashCode => Object.hash(Object.hashAll(packages), asset);
}

/// Authoritative open-source catalog shared with Kotlin `:shared-ui` via
/// `assets/data/open_source/catalog.json`.
@immutable
class OpenSourceCatalog {
  const OpenSourceCatalog({
    required this.licenseSummary,
    required this.repositoryUrl,
    required this.acknowledgements,
    required this.highlightedDependency,
    required this.dependencies,
    required this.bundledAssetLicenses,
  });

  factory OpenSourceCatalog.fromJson(Map<String, dynamic> json) {
    return OpenSourceCatalog(
      licenseSummary: json['licenseSummary'] as String,
      repositoryUrl: json['repositoryUrl'] as String,
      acknowledgements: [
        for (final item in json['acknowledgements'] as List<dynamic>)
          OpenSourceLinkEntry.fromJson(item as Map<String, dynamic>),
      ],
      highlightedDependency: OpenSourceLinkEntry.fromJson(
        json['highlightedDependency'] as Map<String, dynamic>,
      ),
      dependencies: [
        for (final item in json['dependencies'] as List<dynamic>)
          OpenSourceDependencyEntry.fromJson(item as Map<String, dynamic>),
      ],
      bundledAssetLicenses: [
        for (final item in json['bundledAssetLicenses'] as List<dynamic>)
          OpenSourceAssetLicenseEntry.fromJson(item as Map<String, dynamic>),
      ],
    );
  }

  static const String catalogAssetPath = 'assets/data/open_source/catalog.json';

  static const OpenSourceCatalog fallback = OpenSourceCatalog(
    licenseSummary: '本应用依照 Mozilla Public License 2.0 协议开源。',
    repositoryUrl: 'https://github.com/RinnMoe/my_chu',
    acknowledgements: [
      OpenSourceLinkEntry(
        id: 'hfut-schedule',
        title: 'HFUT-Schedule',
        url: 'https://github.com/Chiu-xaH/HFUT-Schedule',
      ),
      OpenSourceLinkEntry(
        id: 'danxi',
        title: 'DanXi',
        url: 'https://github.com/DanXi-Dev/DanXi',
      ),
    ],
    highlightedDependency: OpenSourceLinkEntry(
      id: 'bdfairy-fetch',
      title: 'bdfairy-Fetch（MIT）',
      subtitle: '宿舍电费协议与长安大学房间目录',
      url: 'https://github.com/RinnMoe/bdfairy-Fetch',
    ),
    dependencies: [
      OpenSourceDependencyEntry('Mapbox Maps Flutter', '校园地图展示'),
      OpenSourceDependencyEntry('Dio', '网络请求'),
      OpenSourceDependencyEntry('http', 'HTTP 请求工具'),
      OpenSourceDependencyEntry('flutter_inappwebview', '网页内容展示'),
      OpenSourceDependencyEntry('flutter_secure_storage', '安全存储'),
      OpenSourceDependencyEntry('shared_preferences', '本地设置存储'),
      OpenSourceDependencyEntry('mobile_scanner', '二维码与条码扫描'),
      OpenSourceDependencyEntry('flutter_blue_plus', '蓝牙设备连接'),
      OpenSourceDependencyEntry('geolocator', '定位'),
      OpenSourceDependencyEntry('flutter_local_notifications', '本地通知'),
      OpenSourceDependencyEntry('archive', '压缩包处理'),
      OpenSourceDependencyEntry('file_selector', '文件选择'),
      OpenSourceDependencyEntry('enough_mail', '校园邮箱收发协议'),
      OpenSourceDependencyEntry('dynamic_color', '动态配色'),
      OpenSourceDependencyEntry('material_symbols_icons', '底栏图标字形'),
      OpenSourceDependencyEntry('Compose Multiplatform', '共享原生 UI 框架'),
      OpenSourceDependencyEntry('AndroidX Activity Compose', 'Compose 宿主页面承载'),
    ],
    bundledAssetLicenses: [
      OpenSourceAssetLicenseEntry(
        packages: ['bdfairy-Fetch'],
        asset: 'assets/dorm_electricity/LICENSE',
      ),
      OpenSourceAssetLicenseEntry(
        packages: ['Primer Octicons'],
        asset: 'assets/images/github_mark.LICENSE',
      ),
      OpenSourceAssetLicenseEntry(
        packages: [
          'Compose Multiplatform',
          'Compose Material 3',
          'AndroidX Activity Compose',
        ],
        asset: 'assets/data/open_source/cmp_apache_2_0.LICENSE',
      ),
    ],
  );

  static OpenSourceCatalog get current => _cachedOpenSourceCatalog ?? fallback;

  static Future<OpenSourceCatalog> load({AssetBundle? bundle}) async {
    final cached = _cachedOpenSourceCatalog;
    if (cached != null) return cached;
    try {
      final raw = await (bundle ?? rootBundle).loadString(catalogAssetPath);
      final parsed = OpenSourceCatalog.fromJson(
        jsonDecode(raw) as Map<String, dynamic>,
      );
      _cachedOpenSourceCatalog = parsed;
      return parsed;
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      return fallback;
    }
  }

  final String licenseSummary;
  final String repositoryUrl;
  final List<OpenSourceLinkEntry> acknowledgements;
  final OpenSourceLinkEntry highlightedDependency;
  final List<OpenSourceDependencyEntry> dependencies;
  final List<OpenSourceAssetLicenseEntry> bundledAssetLicenses;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is OpenSourceCatalog &&
          licenseSummary == other.licenseSummary &&
          repositoryUrl == other.repositoryUrl &&
          listEquals(acknowledgements, other.acknowledgements) &&
          highlightedDependency == other.highlightedDependency &&
          listEquals(dependencies, other.dependencies) &&
          listEquals(bundledAssetLicenses, other.bundledAssetLicenses);

  @override
  int get hashCode => Object.hash(
    licenseSummary,
    repositoryUrl,
    Object.hashAll(acknowledgements),
    highlightedDependency,
    Object.hashAll(dependencies),
    Object.hashAll(bundledAssetLicenses),
  );
}

@visibleForTesting
void resetOpenSourceAssetLicensesForTest() {
  _openSourceAssetLicensesRegistered = false;
  _cachedOpenSourceCatalog = null;
}

/// Opens an external `https://` link from the open-source screen.
Future<void> openOpenSourceExternalUrl(String url) async {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.scheme.toLowerCase() != 'https') {
    return;
  }
  try {
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  } on Object catch (diagnosticError, diagnosticStack) {
    AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
    // An unavailable browser should not prevent reading the local license list.
  }
}

/// Registers bundled third-party licenses and displays Flutter's license page.
void showOpenSourceDependencyLicenses(BuildContext context) {
  if (!_openSourceAssetLicensesRegistered) {
    _openSourceAssetLicensesRegistered = true;
    LicenseRegistry.addLicense(() async* {
      final catalog = await OpenSourceCatalog.load();
      for (final entry in catalog.bundledAssetLicenses) {
        final licenseText = await rootBundle.loadString(entry.asset);
        yield LicenseEntryWithLineBreaks(entry.packages, licenseText);
      }
    });
  }
  showLicensePage(context: context, applicationName: 'MyCHU');
}

class OpenSourcePage extends StatefulWidget {
  const OpenSourcePage({super.key});

  @override
  State<OpenSourcePage> createState() => _OpenSourcePageState();
}

class _OpenSourcePageState extends State<OpenSourcePage> {
  OpenSourceCatalog _catalog = OpenSourceCatalog.current;

  @override
  void initState() {
    super.initState();
    unawaited(_syncCatalog());
  }

  Future<void> _syncCatalog() async {
    final loaded = await OpenSourceCatalog.load();
    if (!mounted || loaded == _catalog) return;
    setState(() {
      _catalog = loaded;
    });
  }

  Future<void> _openExternal(String url) => openOpenSourceExternalUrl(url);

  void _showDependencyLicenses(BuildContext context) =>
      showOpenSourceDependencyLicenses(context);

  Widget _acknowledgement(BuildContext context) {
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        const Text('本项目开发中受到了 '),
        for (var i = 0; i < _catalog.acknowledgements.length; i++) ...[
          if (i > 0) const Text('、'),
          _ProjectLink(
            title: _catalog.acknowledgements[i].title,
            url: _catalog.acknowledgements[i].url,
            onTap: _openExternal,
          ),
        ],
        const Text(' 等项目的灵感启发，以及许多同学的建言献策。在此向他们表示感谢。'),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final highlighted = _catalog.highlightedDependency;
    return Scaffold(
      appBar: AppBar(title: const Text('开源信息')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: [
          _MaterialSectionHeading('开源许可', style: theme.textTheme.titleSmall),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Text(_catalog.licenseSummary),
          ),
          ListTile(
            title: const Text('查看开源仓库'),
            trailing: const Icon(Icons.open_in_new),
            onTap: () => _openExternal(_catalog.repositoryUrl),
          ),
          const Divider(),
          _MaterialSectionHeading('特别鸣谢', style: theme.textTheme.titleSmall),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            child: _acknowledgement(context),
          ),
          const Divider(),
          _MaterialSectionHeading('主要依赖', style: theme.textTheme.titleSmall),
          ListTile(
            title: Text(highlighted.title),
            subtitle:
                highlighted.subtitle == null ? null : Text(highlighted.subtitle!),
            trailing: const Icon(Icons.open_in_new),
            onTap: () => _openExternal(highlighted.url),
          ),
          for (final dependency in _catalog.dependencies)
            ListTile(
              title: Text(dependency.name),
              subtitle: Text(dependency.purpose),
              dense: true,
            ),
          const Divider(),
          ListTile(
            title: const Text('查看第三方依赖许可证'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _showDependencyLicenses(context),
          ),
        ],
      ),
    );
  }
}

class _MaterialSectionHeading extends StatelessWidget {
  const _MaterialSectionHeading(this.title, {required this.style});

  final String title;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      child: Text(title, style: style),
    );
  }
}

class _ProjectLink extends StatelessWidget {
  const _ProjectLink({
    required this.title,
    required this.url,
    required this.onTap,
  });

  final String title;
  final String url;
  final Future<void> Function(String url) onTap;

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.primary;
    return Semantics(
      link: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => onTap(url),
        child: Text(
          title,
          style: TextStyle(color: color, decoration: TextDecoration.underline),
        ),
      ),
    );
  }
}
