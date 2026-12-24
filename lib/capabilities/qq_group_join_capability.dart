import 'package:url_launcher/url_launcher.dart';

import '../services/logging/logger.dart';

/// 通过 QQ 群卡片深链调起手机 QQ 的加群界面。
///
/// 只携带公开群号，不涉及账号、Cookie 或任何本机标识。QQ 未安装、系统无应用
/// 可处理该 scheme 或调起被拒绝时返回 false，由入口提示群号让用户自行搜索。
class QqGroupJoinCapability {
  final Future<bool> Function(Uri uri)? _launcher;

  const QqGroupJoinCapability({Future<bool> Function(Uri uri)? launcher})
    : _launcher = launcher;

  /// 官方交流群，与页面展示的群号保持同一来源，避免文案与深链漂移。
  static const groupNumber = '1049712941';

  /// 手机 QQ 的群卡片页；`card_type=group` 直接落在加群入口，
  /// 已加群时显示群资料，未加群时显示“申请加群”。
  static Uri groupUriFor(String number) => Uri.parse(
    'mqqapi://card/show_pslcard'
    '?src_type=internal&version=1&uin=$number'
    '&card_type=group&source=qrcode',
  );

  static final Uri groupUri = groupUriFor(groupNumber);

  Future<bool> joinGroup() => joinGroupByNumber(groupNumber);

  Future<bool> joinGroupByNumber(String number) async {
    final trimmed = number.trim();
    if (!RegExp(r'^\d{5,12}$').hasMatch(trimmed)) return false;
    final uri = groupUriFor(trimmed);
    final launcher = _launcher ?? _launchExternally;
    try {
      final opened = await launcher(uri);
      if (!opened) AppLogger.warn('QQ 交流群入口未能打开\n$uri');
      return opened;
    } on Object catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      return false;
    }
  }

  static Future<bool> _launchExternally(Uri uri) =>
      launchUrl(uri, mode: LaunchMode.externalApplication);
}
