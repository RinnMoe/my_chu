import 'package:flutter/foundation.dart';

import '../../services/auth_service.dart';
import '../../services/campus_settings_service.dart';
import '../../services/logging/logger.dart';
import '../../services/portal_route_service.dart';

/// 注入到「问 Yui」WebView 的非敏感用户画像字段（不含学号、姓名或凭证）。
class ChatDemoHostIdentity {
  final String? role;
  final String? campus;

  const ChatDemoHostIdentity({this.role, this.campus});

  /// Host-only generation check. Never serialize this value into the WebView.
  static Listenable get identityChanges => AuthService.identityRevisionNotifier;
  static int readIdentityRevision() => AuthService.identityRevision;

  static String? normalizeRole(String? rawIdentity) {
    final route = PortalRoute.fromIdentity(rawIdentity);
    if (route == null) return null;
    return switch (route.studentType) {
      PortalStudentType.graduate => '研究生',
      PortalStudentType.undergraduate => '本科生',
    };
  }

  static String? _normalizeText(String? raw) {
    final trimmed = raw?.trim() ?? '';
    return trimmed.isEmpty ? null : trimmed;
  }

  static Future<ChatDemoHostIdentity> read({
    Future<String?> Function()? readRawIdentity,
    Future<String?> Function()? readCampusName,
  }) async {
    String? rawIdentity;
    try {
      rawIdentity =
          readRawIdentity != null
              ? await readRawIdentity()
              : (await AuthService.getCurrentAccount())?.identity;
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '读取账号身份类别失败');
      rawIdentity = null;
    }

    String? campusName;
    try {
      campusName =
          readCampusName != null
              ? await readCampusName()
              : (await campusSettingsService.selectedCampus())?.displayName;
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '读取当前校区失败');
      campusName = null;
    }

    return ChatDemoHostIdentity(
      role: normalizeRole(rawIdentity),
      campus: _normalizeText(campusName),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'role': role,
    'campus': campus,
  };

  @override
  bool operator ==(Object other) =>
      other is ChatDemoHostIdentity &&
      other.role == role &&
      other.campus == campus;

  @override
  int get hashCode => Object.hash(role, campus);
}

/// 供原生设置页展示的只读 `user_identity` 完整内容快照。
class ChatDemoUserIdentityProfile {
  final String? school;
  final String? role;
  final String? campus;
  final String? region;
  final String? college;
  final String? major;
  final String? grade;
  final List<String> notes;

  const ChatDemoUserIdentityProfile({
    this.school,
    this.role,
    this.campus,
    this.region,
    this.college,
    this.major,
    this.grade,
    this.notes = const [],
  });

  factory ChatDemoUserIdentityProfile.fromHost(ChatDemoHostIdentity host) =>
      ChatDemoUserIdentityProfile(
        school: '长安大学',
        role: host.role,
        campus: host.campus,
        region: '陕西西安',
      );

  factory ChatDemoUserIdentityProfile.fromJson(Map<Object?, Object?> json) {
    String? readField(String key) {
      final raw = json[key];
      if (raw is! String) return null;
      final trimmed = raw.trim();
      return trimmed.isEmpty ? null : trimmed;
    }

    final rawNotes = json['notes'];
    final notes =
        rawNotes is Iterable
            ? rawNotes
                .whereType<String>()
                .map((item) => item.trim())
                .where((item) => item.isNotEmpty)
                .toList(growable: false)
            : const <String>[];

    return ChatDemoUserIdentityProfile(
      school: readField('school'),
      role: readField('role'),
      campus: readField('campus'),
      region: readField('region'),
      college: readField('college'),
      major: readField('major'),
      grade: readField('grade'),
      notes: notes,
    );
  }

  String get summaryLabel {
    final parts = [
      if (role != null) role!,
      if (campus != null) campus!,
    ];
    if (parts.isNotEmpty) {
      return parts.join(' · ');
    }
    return school ?? '查看';
  }
}
