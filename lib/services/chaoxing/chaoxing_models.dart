import 'package:flutter/foundation.dart';

import '../failure_details.dart';

enum ChaoxingSection { courses, assignments, exams, notices }

enum ChaoxingLibrarySeatKind {
  short(
    featureId: 'feature.library.seat.short',
    label: '图书馆短约',
    seatId: 4306,
    appType: 0,
  ),
  long(
    featureId: 'feature.library.seat.long',
    label: '图书馆长约',
    seatId: 4314,
    appType: 1,
  );

  const ChaoxingLibrarySeatKind({
    required this.featureId,
    required this.label,
    required this.seatId,
    required this.appType,
  });

  final String featureId;
  final String label;
  final int seatId;
  final int appType;
}

enum ChaoxingLibrarySeatStatus {
  pending,
  approvalPending,
  inUse,
  away,
  supervised,
  frozen,
  unknown,
}

extension ChaoxingLibrarySeatStatusSemantics on ChaoxingLibrarySeatStatus {
  String labelFor(ChaoxingLibrarySeatKind kind) => switch (this) {
    ChaoxingLibrarySeatStatus.pending =>
      kind == ChaoxingLibrarySeatKind.short ? '待履约' : '已预约',
    ChaoxingLibrarySeatStatus.approvalPending => '待审批',
    ChaoxingLibrarySeatStatus.inUse => '使用中',
    ChaoxingLibrarySeatStatus.away => '暂离中',
    ChaoxingLibrarySeatStatus.supervised => '被监督中',
    ChaoxingLibrarySeatStatus.frozen => '已冻结',
    ChaoxingLibrarySeatStatus.unknown => '未知状态',
  };

  bool get isPending =>
      this == ChaoxingLibrarySeatStatus.pending ||
      this == ChaoxingLibrarySeatStatus.approvalPending;

  bool get isInProgress =>
      this == ChaoxingLibrarySeatStatus.inUse ||
      this == ChaoxingLibrarySeatStatus.away ||
      this == ChaoxingLibrarySeatStatus.supervised;
}

@immutable
class ChaoxingLibrarySeatReservation {
  const ChaoxingLibrarySeatReservation({
    required this.id,
    required this.kind,
    required this.status,
    required this.location,
    required this.seatLabel,
    required this.startAt,
    required this.endAt,
    this.startDay,
    this.endDay,
    this.signInDeadline,
  });

  final String id;
  final ChaoxingLibrarySeatKind kind;
  final ChaoxingLibrarySeatStatus status;
  final String location;
  final String seatLabel;

  /// 预约开始/结束的绝对时刻（UTC）。
  final DateTime startAt;
  final DateTime endAt;

  /// 长约展示与有效性判断使用的东八区墙钟日期。
  final DateTime? startDay;
  final DateTime? endDay;

  /// 签到截止的绝对时刻（UTC）；未知时为 null。
  final DateTime? signInDeadline;
}

enum ChaoxingTimeQuality { exact, estimated, unknown }

enum ChaoxingTaskStatus {
  pending,
  submitted,
  graded,
  returned,
  notOpen,
  closed,
  unknown,
}

@immutable
class ChaoxingItem {
  const ChaoxingItem({
    required this.id,
    required this.title,
    this.courseName = '',
    this.status = ChaoxingTaskStatus.unknown,
    this.statusText = '',
    this.at,
    this.timeQuality = ChaoxingTimeQuality.unknown,
    this.canonicalUri,
    this.launchUri,
    this.unread = false,
  });

  final String id;
  final String title;
  final String courseName;
  final ChaoxingTaskStatus status;
  final String statusText;

  /// 绝对时间戳（UTC）；无时区源字符串按 UTC+8 解释。
  final DateTime? at;
  final ChaoxingTimeQuality timeQuality;

  /// 不含敏感 token 的脱敏官方地址（允许写入磁盘缓存）。
  final Uri? canonicalUri;

  /// 当次解析保留的原始可打开地址（仅驻留内存，不写入磁盘缓存）。
  final Uri? launchUri;
  final bool unread;

  Uri? get effectiveUri => launchUri ?? canonicalUri;

  bool get needsAction =>
      status == ChaoxingTaskStatus.pending ||
      status == ChaoxingTaskStatus.returned;

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'course': courseName,
    'status': status.name,
    'statusText': statusText,
    'at': at?.toUtc().toIso8601String(),
    'quality': timeQuality.name,
    'uri': canonicalUri?.toString(),
    'unread': unread,
  };

  factory ChaoxingItem.fromJson(Map<String, dynamic> json) => ChaoxingItem(
    id: json['id'] as String,
    title: json['title'] as String,
    courseName: json['course'] as String? ?? '',
    status: ChaoxingTaskStatus.values.byName(json['status'] as String),
    statusText: json['statusText'] as String? ?? '',
    at: json['at'] == null ? null : DateTime.parse(json['at'] as String),
    timeQuality: ChaoxingTimeQuality.values.byName(json['quality'] as String),
    canonicalUri: json['uri'] == null ? null : Uri.parse(json['uri'] as String),
    unread: json['unread'] == true,
  );
}

@immutable
class ChaoxingPageData {
  const ChaoxingPageData({
    required this.items,
    required this.fetchedAt,
    this.cursor,
  });

  final List<ChaoxingItem> items;
  final DateTime fetchedAt;
  final String? cursor;

  Map<String, dynamic> toJson() => {
    'items': items.map((item) => item.toJson()).toList(),
    'fetchedAt': fetchedAt.toUtc().toIso8601String(),
    'cursor': cursor,
  };

  factory ChaoxingPageData.fromJson(Map<String, dynamic> json) =>
      ChaoxingPageData(
        items: (json['items'] as List)
            .map(
              (entry) => ChaoxingItem.fromJson(
                Map<String, dynamic>.from(entry as Map),
              ),
            )
            .toList(growable: false),
        fetchedAt: DateTime.parse(json['fetchedAt'] as String),
        cursor: json['cursor'] as String?,
      );
}

@immutable
class ChaoxingNoticeAttachment {
  const ChaoxingNoticeAttachment({required this.name, required this.uri});

  final String name;
  final Uri uri;
}

@immutable
class ChaoxingNoticeDetail {
  const ChaoxingNoticeDetail({required this.text, this.attachments = const []});

  final String text;
  final List<ChaoxingNoticeAttachment> attachments;
}

@immutable
class ChaoxingSectionResult {
  const ChaoxingSectionResult({this.data, this.fromCache = false, this.error});

  final ChaoxingPageData? data;
  final bool fromCache;
  final ChaoxingException? error;
}

enum ChaoxingFailure {
  notSignedIn,
  authentication,
  verification,
  unavailable,
  invalidResponse,
  rejected,
}

class ChaoxingException implements Exception, ClassifiedFailure {
  const ChaoxingException(this.kind, [this.overrideMessage]);

  final ChaoxingFailure kind;
  final String? overrideMessage;

  @override
  FailureReason get failureReason => switch (kind) {
    ChaoxingFailure.notSignedIn => FailureReason.authentication,
    ChaoxingFailure.authentication => FailureReason.authentication,
    ChaoxingFailure.verification => FailureReason.riskGuardPage,
    ChaoxingFailure.unavailable => FailureReason.networkOrResponse,
    ChaoxingFailure.invalidResponse => FailureReason.malformedResponse,
    ChaoxingFailure.rejected => FailureReason.businessRejected,
  };

  String get message =>
      overrideMessage ??
      switch (kind) {
        ChaoxingFailure.notSignedIn => '请先登录学习通账号。',
        ChaoxingFailure.authentication => '学习通登录已失效，请重新登录。',
        ChaoxingFailure.verification => '学习通需要安全验证，请打开官方页面完成验证后重试。',
        ChaoxingFailure.unavailable => '学习通暂时无法连接，请稍后重试。',
        ChaoxingFailure.invalidResponse => '学习通返回了无法识别的数据，请打开官方页面查看。',
        ChaoxingFailure.rejected => '请先同意用户协议后再使用学习通。',
      };

  @override
  String toString() => 'ChaoxingException(${kind.name})';
}

enum ChaoxingSessionStatus { signedOut, available, unavailable }

@immutable
class ChaoxingSessionState {
  const ChaoxingSessionState({
    required this.status,
    this.uid,
    this.displayName,
  });

  static const initial = ChaoxingSessionState(
    status: ChaoxingSessionStatus.signedOut,
  );

  final ChaoxingSessionStatus status;
  final String? uid;
  final String? displayName;

  bool get isAuthenticated =>
      status == ChaoxingSessionStatus.available && uid != null;

  bool get hasIdentity =>
      status != ChaoxingSessionStatus.signedOut && uid != null;

  ChaoxingSessionState copyWith({
    ChaoxingSessionStatus? status,
    String? uid,
    String? displayName,
  }) {
    return ChaoxingSessionState(
      status: status ?? this.status,
      uid: uid ?? this.uid,
      displayName: displayName ?? this.displayName,
    );
  }
}

@immutable
class ChaoxingCookie {
  const ChaoxingCookie({
    required this.name,
    required this.value,
    required this.domain,
    required this.hostOnly,
    required this.path,
    this.expires,
    this.secure = true,
    this.httpOnly = false,
  });

  final String name;
  final String value;
  final String domain;
  final bool hostOnly;
  final String path;
  final DateTime? expires;
  final bool secure;
  final bool httpOnly;

  bool isExpired(DateTime now) =>
      expires != null && !expires!.toUtc().isAfter(now.toUtc());

  bool matches(Uri uri, DateTime now) {
    if (isExpired(now)) return false;
    if (secure && uri.scheme != 'https') return false;
    final host = uri.host.toLowerCase();
    final cookieDomain = domain.toLowerCase();
    final domainMatches =
        hostOnly
            ? host == cookieDomain
            : host == cookieDomain || host.endsWith('.$cookieDomain');
    if (!domainMatches) return false;
    final requestPath = uri.path.isEmpty ? '/' : uri.path;
    if (path == '/') return true;
    return requestPath == path || requestPath.startsWith('$path/');
  }

  Map<String, dynamic> toJson() => {
    'name': name,
    'value': value,
    'domain': domain,
    'hostOnly': hostOnly,
    'path': path,
    'expires': expires?.toUtc().toIso8601String(),
    'secure': secure,
    'httpOnly': httpOnly,
  };

  factory ChaoxingCookie.fromJson(Map<String, dynamic> json) => ChaoxingCookie(
    name: json['name'] as String,
    value: json['value'] as String,
    domain: json['domain'] as String,
    hostOnly: json['hostOnly'] == true,
    path: json['path'] as String? ?? '/',
    expires:
        json['expires'] == null
            ? null
            : DateTime.parse(json['expires'] as String),
    secure: json['secure'] != false,
    httpOnly: json['httpOnly'] == true,
  );
}
