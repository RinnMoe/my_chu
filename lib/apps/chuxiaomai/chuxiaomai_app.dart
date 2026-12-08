import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../services/logging/logger.dart';
import '../app.dart';

final chuxiaomaiUri = Uri.parse('https://chuxiaomai.cyou/');

/// 系统浏览器没能打开点歌网页时给用户的提示；页面与测试共用同一常量。
const String chuxiaomaiLaunchFailedMessage = '无法打开广播台点歌网页，请确认设备已安装浏览器。';

final chuxiaomaiApp = AppDefinition.action(
  metadata: AppMetadata(
    id: 'feature.chuxiaomai',
    name: '广播台点歌',
    description: '',
    iconCodePoint: Icons.music_note_outlined.codePoint,
    category: AppCategory.campus,
    developmentFlag: DevelopmentFlag.none,
  ),
  requiresCampusAccount: false,
  action: openChuxiaomaiInBrowser,
);

/// 站点移动端 QQ 一键登录依赖外部回跳与同源 state Cookie，需由系统浏览器承接。
Future<bool> openChuxiaomaiInBrowser(
  BuildContext context, {
  Future<bool> Function(Uri uri)? launcher,
}) async {
  final launchExternal = launcher ?? _launchExternally;
  try {
    if (await launchExternal(chuxiaomaiUri)) {
      return true;
    }
  } on PlatformException catch (error, stack) {
    AppLogger.error(error, stackTrace: stack);
  }
  if (context.mounted) {
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(content: Text(chuxiaomaiLaunchFailedMessage)),
      );
  }
  return false;
}

Future<bool> _launchExternally(Uri uri) =>
    launchUrl(uri, mode: LaunchMode.externalApplication);
