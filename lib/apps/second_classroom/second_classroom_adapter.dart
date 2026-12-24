import 'dart:convert';

import '../../capabilities/east8_time.dart';

/// 第二课堂（青春长大）接口契约常量与 Dart 数据适配器。
///
/// 本文件只负责把接口数据归一化为平台无关语义；认证凭据、Cookie、token
/// 与 HTTP 传输由宿主能力持有，业务数据适配层不接收、不保存任何凭证。
const String secondClassroomSiteBase = 'https://win.9xueqi.com/';
const String secondClassroomApiBase =
    '${secondClassroomSiteBase}api/app/client/v1/';
const String secondClassroomSchoolCode = '10710';
const int secondClassroomPageSize = 50;
const int secondClassroomMaxListPages = 20;
const int secondClassroomDetailConcurrency = 4;
const Duration secondClassroomExpiredRetention = Duration(days: 30);
const Duration secondClassroomLongActivityThreshold = Duration(hours: 4);

/// 响应信封分类。
///
/// 服务端始终以 HTTP 200 承载业务结果；`Content-Type` 会在 `text/plain` 与
/// `application/json` 间漂移，因此解析只看响应体 JSON，不依赖媒体类型。
enum SecondClassroomEnvelopeKind {
  success,
  authExpired,
  invalidCredentials,
  serverError,
  malformed,
}

class SecondClassroomEnvelope {
  const SecondClassroomEnvelope({required this.kind, this.data, this.message});

  final SecondClassroomEnvelopeKind kind;
  final Object? data;
  final String? message;

  bool get isSuccess => kind == SecondClassroomEnvelopeKind.success;

  bool get hasData => data != null;

  Map<String, dynamic>? get dataMap {
    final value = data;
    if (value is Map<String, dynamic>) return value;
    if (value is Map) return Map<String, dynamic>.from(value);
    return null;
  }

  bool get listIsArray => dataMap?['list'] is List;

  int? get total => _intOrNull(dataMap?['total']);

  Object? get lastPage => dataMap?['lastPage'];

  List<Map<String, dynamic>>? get rows {
    final list = dataMap?['list'];
    if (list is! List) return null;
    return List.unmodifiable([
      for (final item in list)
        if (item is Map) Map<String, dynamic>.from(item),
    ]);
  }
}

SecondClassroomEnvelope decodeSecondClassroomEnvelope(String body) {
  Object? decoded;
  try {
    decoded = jsonDecode(body);
  } on FormatException {
    return const SecondClassroomEnvelope(
      kind: SecondClassroomEnvelopeKind.malformed,
    );
  }
  if (decoded is! Map) {
    return const SecondClassroomEnvelope(
      kind: SecondClassroomEnvelopeKind.malformed,
    );
  }
  final map = Map<String, dynamic>.from(decoded);
  final message = map['msg'] is String ? map['msg'] as String : null;
  final code = map['code'];
  if (code == 0) {
    return SecondClassroomEnvelope(
      kind: SecondClassroomEnvelopeKind.success,
      data: map['data'],
      message: message,
    );
  }
  if (code == 10001) {
    return SecondClassroomEnvelope(
      kind: SecondClassroomEnvelopeKind.authExpired,
      message: message,
    );
  }
  if (code == 20002) {
    return SecondClassroomEnvelope(
      kind: SecondClassroomEnvelopeKind.invalidCredentials,
      message: message,
    );
  }
  return SecondClassroomEnvelope(
    kind: SecondClassroomEnvelopeKind.serverError,
    message: message,
  );
}

enum SecondClassroomLifecycle {
  enrollPending,
  enrolling,
  enrollClosed,
  ongoing,
  ended,
  unknown,
}

/// 状态码映射。未知码与缺失值一律归入 unknown，不猜测为报名中或已结束。
SecondClassroomLifecycle secondClassroomLifecycle(Object? raw) {
  final status = _intOrNull(raw);
  return switch (status) {
    4 => SecondClassroomLifecycle.enrollPending,
    5 => SecondClassroomLifecycle.enrolling,
    6 => SecondClassroomLifecycle.enrollClosed,
    7 => SecondClassroomLifecycle.ongoing,
    8 => SecondClassroomLifecycle.ended,
    _ => SecondClassroomLifecycle.unknown,
  };
}

String? secondClassroomGenderLabel(Object? raw) {
  if (raw == null) return null;
  final normalized = _intOrNull(raw);
  switch (normalized) {
    case 0:
      return '不限';
    case 1:
      return '男';
    case 2:
      return '女';
  }
  final text = '$raw'.trim();
  return text.isEmpty ? null : text;
}

bool? secondClassroomUserIsMale(Object? raw) {
  if (raw == null) return null;
  final normalized = _intOrNull(raw);
  if (normalized == 1) return true;
  if (normalized == 2) return false;
  final text = '$raw'.trim();
  final hasMale = text.contains('男');
  final hasFemale = text.contains('女');
  if (hasMale == hasFemale) return null;
  return hasMale;
}

enum SecondClassroomEligibility { eligible, ineligible, unknown }

enum _GenderRestrictionKind { unrestricted, restricted, unknownCode, missing }

_GenderRestrictionKind _genderRestrictionKind(Object? raw) {
  if (raw == null) return _GenderRestrictionKind.missing;
  final normalized = _intOrNull(raw);
  if (normalized == 0) return _GenderRestrictionKind.unrestricted;
  if (normalized == 1 || normalized == 2) {
    return _GenderRestrictionKind.restricted;
  }
  final text = '$raw'.trim();
  if (text.isEmpty) return _GenderRestrictionKind.missing;
  final hasMale = text.contains('男');
  final hasFemale = text.contains('女');
  if (hasMale != hasFemale) return _GenderRestrictionKind.restricted;
  return _GenderRestrictionKind.unknownCode;
}

/// 性别资格三态。展示标签不参与判定；用户性别未知或限制语义未知一律 unknown。
SecondClassroomEligibility secondClassroomGenderEligibility({
  required Object? restriction,
  required bool restrictionPresent,
  required bool? userMale,
}) {
  if (!restrictionPresent || restriction == null) {
    return SecondClassroomEligibility.unknown;
  }
  final normalized = _intOrNull(restriction);
  if (normalized == 0) return SecondClassroomEligibility.eligible;

  bool? requiresMale;
  if (normalized == 1) {
    requiresMale = true;
  } else if (normalized == 2) {
    requiresMale = false;
  } else {
    final text = '$restriction'.trim();
    final hasMale = text.contains('男');
    final hasFemale = text.contains('女');
    if (hasMale == hasFemale) return SecondClassroomEligibility.unknown;
    requiresMale = hasMale;
  }
  if (userMale == null) return SecondClassroomEligibility.unknown;
  return userMale == requiresMale
      ? SecondClassroomEligibility.eligible
      : SecondClassroomEligibility.ineligible;
}

class SecondClassroomRestrictionState {
  const SecondClassroomRestrictionState({
    required this.complete,
    required this.unrestricted,
  });

  static const incomplete = SecondClassroomRestrictionState(
    complete: false,
    unrestricted: null,
  );

  final bool complete;
  final bool? unrestricted;
}

/// 限制字段完整性：三个名单必须是数组，genderLimit 必须存在且可解释。
/// 缺失、null 与错误类型都判为不完整，`unrestricted` 保持 null（未知）。
SecondClassroomRestrictionState secondClassroomRestrictionState(
  Map<String, dynamic> detail,
) {
  const listKeys = ['collegeList', 'gradeList', 'organizationList'];
  for (final key in listKeys) {
    if (!detail.containsKey(key) || detail[key] is! List) {
      return SecondClassroomRestrictionState.incomplete;
    }
  }
  if (!detail.containsKey('genderLimit')) {
    return SecondClassroomRestrictionState.incomplete;
  }
  final gender = _genderRestrictionKind(detail['genderLimit']);
  if (gender == _GenderRestrictionKind.missing) {
    return SecondClassroomRestrictionState.incomplete;
  }
  final listsEmpty = listKeys.every((key) => (detail[key] as List).isEmpty);
  if (!listsEmpty) {
    return const SecondClassroomRestrictionState(
      complete: true,
      unrestricted: false,
    );
  }
  return SecondClassroomRestrictionState(
    complete: true,
    unrestricted: gender == _GenderRestrictionKind.unrestricted,
  );
}

SecondClassroomEligibility secondClassroomRestrictionEligibility(
  SecondClassroomRestrictionState state,
  Map<String, dynamic> detail,
  Map<String, dynamic> user,
) {
  if (!state.complete) return SecondClassroomEligibility.unknown;
  if (state.unrestricted == true) return SecondClassroomEligibility.eligible;

  final colleges = _namesOf(detail['collegeList']);
  if (colleges.isNotEmpty &&
      !_matchesAny(colleges, '${user['collegeName'] ?? ''}')) {
    return SecondClassroomEligibility.ineligible;
  }
  final grades = _namesOf(detail['gradeList']);
  if (grades.isNotEmpty && !_matchesAny(grades, '${user['grade'] ?? ''}')) {
    return SecondClassroomEligibility.ineligible;
  }
  final organizations = _namesOf(detail['organizationList']);
  if (organizations.isNotEmpty &&
      !_matchesAny(organizations, '${user['organizationName'] ?? ''}')) {
    return SecondClassroomEligibility.ineligible;
  }

  final gender = _genderRestrictionKind(detail['genderLimit']);
  if (gender == _GenderRestrictionKind.unknownCode) {
    return SecondClassroomEligibility.unknown;
  }
  if (gender == _GenderRestrictionKind.restricted) {
    return secondClassroomGenderEligibility(
      restriction: detail['genderLimit'],
      restrictionPresent: true,
      userMale: secondClassroomUserIsMale(user['gender']),
    );
  }
  return SecondClassroomEligibility.eligible;
}

enum SecondClassroomPageStopReason {
  emptyList,
  pageCap,
  shortPage,
  totalReached,
  unknownTotal,
  morePages,
}

class SecondClassroomPageVerdict {
  const SecondClassroomPageVerdict({
    required this.terminates,
    required this.reason,
  });

  final bool terminates;
  final SecondClassroomPageStopReason reason;
}

/// 列表分页终止判定。`lastPage` 实测恒为 null，不能作为终止条件。
SecondClassroomPageVerdict secondClassroomPageVerdict({
  required int listLength,
  required int pageNum,
  required int pageSize,
  required int? total,
}) {
  if (listLength == 0) {
    return const SecondClassroomPageVerdict(
      terminates: true,
      reason: SecondClassroomPageStopReason.emptyList,
    );
  }
  if (pageNum >= secondClassroomMaxListPages) {
    return const SecondClassroomPageVerdict(
      terminates: true,
      reason: SecondClassroomPageStopReason.pageCap,
    );
  }
  if (listLength < pageSize) {
    return const SecondClassroomPageVerdict(
      terminates: true,
      reason: SecondClassroomPageStopReason.shortPage,
    );
  }
  if (total == null) {
    return const SecondClassroomPageVerdict(
      terminates: false,
      reason: SecondClassroomPageStopReason.unknownTotal,
    );
  }
  if (pageNum * pageSize >= total) {
    return const SecondClassroomPageVerdict(
      terminates: true,
      reason: SecondClassroomPageStopReason.totalReached,
    );
  }
  return const SecondClassroomPageVerdict(
    terminates: false,
    reason: SecondClassroomPageStopReason.morePages,
  );
}

/// 公开列表先行并标记未报名；我的列表按 id 覆盖并标记已报名。
/// 同 id 时我的列表字段优先，同时保留公开列表独有的字段（例如人数上限）。
List<Map<String, dynamic>> mergeSecondClassroomRows({
  required Iterable<Map<String, dynamic>> publicRows,
  required Iterable<Map<String, dynamic>> myRows,
}) {
  final merged = <String, Map<String, dynamic>>{};
  for (final row in publicRows) {
    merged['${row['id']}'] = {...row, 'registered': false};
  }
  for (final row in myRows) {
    final id = '${row['id']}';
    merged[id] = {...?merged[id], ...row, 'registered': true};
  }
  return List.unmodifiable(merged.values);
}

class SecondClassroomAttachment {
  const SecondClassroomAttachment({
    required this.name,
    required this.url,
    this.type = '',
  });

  final String name;
  final String url;
  final String type;

  static final _imageExtPattern = RegExp(
    r'\.(?:jpe?g|png|webp|gif|bmp)$',
    caseSensitive: false,
  );

  /// 根据接口 `type` 字段或文件名/URL 扩展名判定是否为图片。
  bool get isImage {
    final normalizedType = type.trim().toLowerCase();
    if (normalizedType.startsWith('image/') ||
        normalizedType == 'image' ||
        normalizedType == 'img' ||
        normalizedType == 'picture') {
      return true;
    }
    if (_imageExtPattern.hasMatch(name.trim())) return true;
    final path = Uri.tryParse(url)?.path ?? '';
    return _imageExtPattern.hasMatch(path);
  }
}

/// 附件地址按站点根解析相对路径；协议相对地址补 https；仅允许 http/https。
String? resolveSecondClassroomAttachmentUrl(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return null;
  Uri uri;
  try {
    final normalized = text.startsWith('//') ? 'https:$text' : text;
    uri = Uri.parse(secondClassroomSiteBase).resolve(normalized);
  } on FormatException {
    return null;
  }
  if (uri.scheme != 'http' && uri.scheme != 'https') return null;
  if (uri.host.isEmpty) return null;
  return uri.toString();
}

List<SecondClassroomAttachment> secondClassroomAttachments(
  Map<String, dynamic> detail,
) {
  final raw = detail['attachment'];
  if (raw is! List) return const [];
  final result = <SecondClassroomAttachment>[];
  for (final entry in raw) {
    if (entry is! Map) continue;
    final map = Map<String, dynamic>.from(entry);
    final url = resolveSecondClassroomAttachmentUrl('${map['url'] ?? ''}');
    if (url == null) continue;
    final rawName = '${map['name'] ?? ''}'.trim();
    final rawType = '${map['type'] ?? map['attachmentType'] ?? ''}'.trim();
    result.add(
      SecondClassroomAttachment(
        name: rawName.isEmpty ? '未命名附件' : rawName,
        url: url,
        type: rawType,
      ),
    );
  }
  return List.unmodifiable(result);
}

Map<String, String> secondClassroomDepartmentNamesById(
  Iterable<Map<String, dynamic>> departments,
) {
  final names = <String, String>{};
  for (final department in departments) {
    final id = '${department['id'] ?? ''}'.trim();
    if (id.isEmpty) continue;
    names[id] = '${department['name'] ?? ''}'.trim();
  }
  return Map.unmodifiable(names);
}

/// 承办单位优先 organizerList，其次 organizer 的 id 串映射，最后名称回退。
List<String> secondClassroomOrganizerNames(
  Map<String, dynamic> detail,
  Map<String, String> departmentNamesById,
) {
  final names = <String>[];
  final list = detail['organizerList'];
  if (list is List) {
    for (final entry in list) {
      final name =
          entry is Map ? '${entry['name'] ?? ''}'.trim() : '$entry'.trim();
      if (name.isNotEmpty) names.add(name);
    }
  }
  if (names.isNotEmpty) return List.unmodifiable(names);

  final organizer = detail['organizer'];
  if (organizer is String && organizer.trim().isNotEmpty) {
    for (final id in organizer.split(',')) {
      final name = departmentNamesById[id.trim()];
      if (name != null && name.isNotEmpty) names.add(name);
    }
  }
  if (names.isNotEmpty) return List.unmodifiable(names);

  final fallback =
      '${detail['organizerName'] ?? detail['organizationName'] ?? ''}'.trim();
  return fallback.isEmpty ? const [] : List.unmodifiable([fallback]);
}

int? secondClassroomEnrollCount({
  required Map<String, dynamic> detail,
  required Map<String, dynamic> row,
}) {
  for (final value in [
    detail['joinMemberCount'],
    detail['enrollCount'],
    row['enrollCount'],
    row['joinMemberCount'],
  ]) {
    final parsed = _intOrNull(value);
    if (parsed != null) return parsed;
  }
  return null;
}

enum SecondClassroomCapacity { unlimited, limited, unknown }

SecondClassroomCapacity secondClassroomCapacity(Map<String, dynamic> detail) {
  if (!detail.containsKey('peopleLimit')) {
    return SecondClassroomCapacity.unknown;
  }
  final limit = _intOrNull(detail['peopleLimit']);
  if (limit == null) return SecondClassroomCapacity.unknown;
  return limit <= 0
      ? SecondClassroomCapacity.unlimited
      : SecondClassroomCapacity.limited;
}

class SecondClassroomNotice {
  const SecondClassroomNotice({
    this.id,
    this.activityId,
    required this.subject,
    required this.content,
    this.createdAt,
    this.isPopup = false,
  });

  final Object? id;
  final Object? activityId;
  final String subject;
  final String content;
  final DateTime? createdAt;
  final bool isPopup;
}

List<SecondClassroomNotice> secondClassroomNotices(
  Iterable<Map<String, dynamic>> rows,
) {
  final result = <SecondClassroomNotice>[];
  for (final row in rows) {
    final deleted = row['is_del'];
    if (deleted == 1 || deleted == '1') continue;
    final subject = '${row['subject'] ?? ''}'.trim();
    final content = '${row['content'] ?? ''}'.trim();
    if (subject.isEmpty && content.isEmpty) continue;
    final popup = row['isPopup'];
    result.add(
      SecondClassroomNotice(
        id: row['id'],
        activityId: row['activityId'],
        subject: subject,
        content: content,
        createdAt: parseEast8Instant(row['ctime']),
        isPopup: popup == 1 || popup == '1' || popup == true,
      ),
    );
  }
  return List.unmodifiable(result);
}

String secondClassroomHourUnit(Map<String, dynamic> user) {
  final value = '${user['hourUnit'] ?? ''}'.trim();
  return value.isEmpty ? '积分' : value;
}

enum SecondClassroomConflict {
  noConflict,
  conflict,
  longActivityNeedsReview,
  insufficientData,
}

SecondClassroomConflict secondClassroomConflictVerdict({
  required DateTime? activityStart,
  required DateTime? activityEnd,
  required List<(DateTime, DateTime)> schedule,
  required bool scheduleAvailable,
  Duration longActivityThreshold = secondClassroomLongActivityThreshold,
}) {
  if (!scheduleAvailable) return SecondClassroomConflict.insufficientData;
  if (activityStart == null || activityEnd == null) {
    return SecondClassroomConflict.insufficientData;
  }
  if (activityEnd.isBefore(activityStart)) {
    return SecondClassroomConflict.insufficientData;
  }
  if (activityEnd.difference(activityStart) >= longActivityThreshold) {
    return SecondClassroomConflict.longActivityNeedsReview;
  }
  for (final (start, end) in schedule) {
    if (activityStart.isBefore(end) && start.isBefore(activityEnd)) {
      return SecondClassroomConflict.conflict;
    }
  }
  return SecondClassroomConflict.noConflict;
}

List<String> _namesOf(Object? list) {
  if (list is! List) return const [];
  final names = <String>[];
  for (final entry in list) {
    if (entry is Map && '${entry['name'] ?? ''}'.trim().isNotEmpty) {
      names.add('${entry['name']}'.trim());
    } else if (entry is String && entry.trim().isNotEmpty) {
      names.add(entry.trim());
    }
  }
  return names;
}

bool _matchesAny(List<String> entries, String value) {
  final target = value.replaceAll(RegExp(r'\s+'), '');
  if (target.isEmpty) return false;
  return entries.any((entry) {
    final normalized = entry.replaceAll(RegExp(r'\s+'), '');
    return normalized.isNotEmpty &&
        (target.contains(normalized) || normalized.contains(target));
  });
}

int? _intOrNull(Object? value) {
  if (value is num) {
    if (!value.isFinite) return null;
    return value.toInt();
  }
  if (value is String) return int.tryParse(value.trim());
  return null;
}
