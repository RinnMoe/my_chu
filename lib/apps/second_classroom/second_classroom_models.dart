import 'package:shared_preferences/shared_preferences.dart';

import '../../capabilities/east8_time.dart';
import 'second_classroom_adapter.dart';

/// 面向 UI 展示的第二课堂用户资料投影（不含 token/密码/手机号等敏感信息）。
class SecondClassroomUserProfile {
  const SecondClassroomUserProfile({
    required this.raw,
    required this.name,
    required this.collegeName,
    required this.grade,
    required this.organizationName,
    required this.hoursText,
    required this.hourUnit,
    this.gender,
  });

  factory SecondClassroomUserProfile.fromJson(Map<String, dynamic> raw) {
    final hours = raw['hours'];
    final hoursText =
        hours == null || '$hours'.trim().isEmpty ? '--' : '$hours'.trim();
    return SecondClassroomUserProfile(
      raw: Map<String, dynamic>.unmodifiable(raw),
      name: '${raw['name'] ?? ''}'.trim(),
      collegeName: '${raw['collegeName'] ?? ''}'.trim(),
      grade: '${raw['grade'] ?? ''}'.trim(),
      organizationName: '${raw['organizationName'] ?? ''}'.trim(),
      hoursText: hoursText,
      hourUnit: secondClassroomHourUnit(raw),
      gender: raw['gender'],
    );
  }

  final Map<String, dynamic> raw;
  final String name;
  final String collegeName;
  final String grade;
  final String organizationName;
  final String hoursText;
  final String hourUnit;
  final Object? gender;
}

/// 校区识别分组（参考 `CHU_9xueqi` v1.1 的长安大学南北校区规则，结果仅供参考）。
enum SecondClassroomCampus { north, south, online, other }

String secondClassroomCampusLabel(SecondClassroomCampus campus) =>
    switch (campus) {
      SecondClassroomCampus.north => '北校区',
      SecondClassroomCampus.south => '南校区',
      SecondClassroomCampus.online => '线上',
      SecondClassroomCampus.other => '其他/待定',
    };

const _northExplicitKeywords = ['北校区', '渭水'];
const _southExplicitKeywords = ['南校区', '本部', '雁塔校区', '小寨校区'];
final _dualCampusPattern = RegExp(r'(?:南北|南[、/与及和]北|北[、/与及和]南)校区');

const _northAddressKeywords = [
  // 教室/楼宇
  '鸿远', '明远', '修远', '12号楼', '21号楼',
  // 地名
  '鸿渐', '鸿翔', '弘毅园', '明德园', '厚德园', '乾健', '朝晖', '逸夫', '攀岩',
  // 食堂
  '兹兰', '滋兰', '树蕙', '树惠', '天行健', '小食空', '采芹',
  // 学院
  '公路学院', '汽车学院', '能源与电气工程学院', '能电学院', '具身智能学院', '体育系',
  '机器人学院', '信息工程学院', '信息学院', '地质工程与测绘学院', '地测学院',
  '地球科学与资源学院', '土木工程与智能建造学院', '土木学院', '水利与环境学院',
  '水环学院', '建筑学院', '材料科学与工程学院', '材料学院', '运输工程学院',
  '运输学院', '土地工程学院', '土地学院', '外国语学院', '交通学院',
  // 地标
  '致远大厦', '建工大楼', '汽车试验场', '性能试验场', '操稳性', '北辰楼',
  '交通馆', '建筑馆', '校史馆', '师生服务大厅', '现代工程训练中心',
  '文化艺术中心', '艺术文化中心', '艺术活动中心', '大学生活动中心',
  '艺术文化活动中心', '大活', '艺术工坊', '艺术工作坊', '骑行社', '朱雀幼儿园',
  // 道路
  '尚苑路', '尚耘路', '问远路', '草滩', '鼎新路', '天问路',
  '玉成路', '格诚路', '金石路', '天健路', '含章路', '含英路',
];
const _southAddressKeywords = [
  // 分区
  '北院', '东院', '西院', '南院',
  // 地标
  '雁博', '伯声', '彩虹桥', '交通科技大厦', '基础楼', '土工楼',
  // 学院
  '经济与管理学院', '经管', '人文学院', '理学院', '机械工程与智能装备学院',
  '机械学院', '马克思主义学院', '马院', '数据科学与人工智能', '数智院', '数智学院',
  // 道路
  '翠华', '求是路', '创新路', '敬业路', '笃学路', '安华南路',
  '安华北路', '安华西路', '长翠路', '学府北路', '学府南路', '英才路',
];
const _onlineAddressKeywords = [
  '线上', '直播', '在线', '腾讯会议', '钉钉', '飞书',
  '雨课堂', '学习通', 'qq群', '微信群', 'wx群', '云端', '网络平台',
];
const _onlineNameKeywords = ['线上', '直播', '在线', '腾讯会议'];

final _northRoomPattern = RegExp(
  r'(?<![a-z0-9])w[mhxt](?:[-_\s]?\d|[一二三四五六七八九十](?:楼|层)|教学楼|教室|楼)',
  caseSensitive: false,
);
final _northZonePattern = RegExp(r'(?<![陕华山广江河湖])(?:东区|西区)');
final _southRoomPattern = RegExp(
  r'(?<![a-z0-9])b\d{3}(?!\d)',
  caseSensitive: false,
);

Set<SecondClassroomCampus> secondClassroomCampusGroups({
  required String name,
  required String address,
}) {
  final normalizedAddress = address.toLowerCase();
  final normalizedName = name.toLowerCase();
  final result = <SecondClassroomCampus>{};

  final hasDualCampusExplicit =
      _dualCampusPattern.hasMatch(normalizedAddress) ||
      _dualCampusPattern.hasMatch(normalizedName);
  final northExplicit =
      hasDualCampusExplicit ||
      _northExplicitKeywords.any(normalizedAddress.contains) ||
      _northExplicitKeywords.any(normalizedName.contains);
  final southExplicit =
      hasDualCampusExplicit ||
      _southExplicitKeywords.any(normalizedAddress.contains) ||
      _southExplicitKeywords.any(normalizedName.contains);

  if (northExplicit || southExplicit) {
    if (northExplicit) result.add(SecondClassroomCampus.north);
    if (southExplicit) result.add(SecondClassroomCampus.south);
  } else {
    final northWeak =
        _northAddressKeywords.any(normalizedAddress.contains) ||
        _northRoomPattern.hasMatch(normalizedAddress) ||
        _northZonePattern.hasMatch(normalizedAddress);
    final southWeak =
        _southAddressKeywords.any(normalizedAddress.contains) ||
        _southRoomPattern.hasMatch(normalizedAddress);
    if (northWeak) result.add(SecondClassroomCampus.north);
    if (southWeak) result.add(SecondClassroomCampus.south);
  }

  if (_onlineAddressKeywords.any(normalizedAddress.contains) ||
      _onlineNameKeywords.any(normalizedName.contains)) {
    result.add(SecondClassroomCampus.online);
  }
  if (result.isEmpty) result.add(SecondClassroomCampus.other);
  return Set.unmodifiable(result);
}

/// 毕业学分重点类别归组（创新创业 / 劳育实践 / 美育实践 / 其他）。
const secondClassroomCategoryGroups = ['创新创业', '劳育实践', '美育实践', '其他'];

String secondClassroomCategoryGroup(String classifyName) {
  if (classifyName.contains('创新创业')) return '创新创业';
  if (classifyName.contains('劳育')) return '劳育实践';
  if (classifyName.contains('美育')) return '美育实践';
  return '其他';
}

bool secondClassroomIsSupplemental({
  required String name,
  String introduce = '',
  Iterable<SecondClassroomNotice> notices = const [],
}) {
  final noticeText = notices.map((n) => '${n.subject} ${n.content}').join(' ');
  return '$name $introduce $noticeText'.contains('补录');
}

/// 排序方式。
enum SecondClassroomSort { official, startTimeAsc, hoursDesc }

String secondClassroomSortLabel(SecondClassroomSort sort) => switch (sort) {
  SecondClassroomSort.official => '官方排序',
  SecondClassroomSort.startTimeAsc => '开始时间',
  SecondClassroomSort.hoursDesc => '积分优先',
};

/// 从活动简介/公告中提取公开 QQ 群号（5–12 位数字）。
String? extractSecondClassroomQqGroup(String text) {
  final patterns = [
    RegExp(r'[?&](?:group_code|groupUin|uin|gc)=(\d{5,12})', caseSensitive: false),
    RegExp(
      r'(?:活动群|QQ群|群号|群聊|加群|群|扣群|裙|企鹅|🐧)[^\d]{0,12}(\d{5,12})',
      caseSensitive: false,
    ),
  ];
  for (final pattern in patterns) {
    final match = pattern.firstMatch(text);
    if (match != null) return match.group(1);
  }
  return null;
}

String secondClassroomWeekdayText(DateTime instant) {
  final wall = east8WallClock(instant);
  return switch (wall.weekday) {
    DateTime.monday => '周一',
    DateTime.tuesday => '周二',
    DateTime.wednesday => '周三',
    DateTime.thursday => '周四',
    DateTime.friday => '周五',
    DateTime.saturday => '周六',
    DateTime.sunday => '周日',
    _ => '',
  };
}

/// 东八区带星期几的时间格式，如 `12-13 周日 13:00`。
String formatSecondClassroomTime(DateTime instant, {bool includeYear = false}) {
  final wall = east8WallClock(instant);
  String two(int v) => v.toString().padLeft(2, '0');
  final date =
      includeYear
          ? '${wall.year}-${two(wall.month)}-${two(wall.day)}'
          : '${two(wall.month)}-${two(wall.day)}';
  return '$date ${secondClassroomWeekdayText(instant)} ${two(wall.hour)}:${two(wall.minute)}';
}

/// 列表页活动摘要投影。
class SecondClassroomActivitySummary {
  const SecondClassroomActivitySummary({
    required this.id,
    required this.name,
    required this.hoursText,
    required this.hoursValue,
    required this.address,
    required this.classifyName,
    required this.category,
    required this.categoryGroup,
    required this.campusGroups,
    required this.isSupplemental,
    required this.organizationName,
    required this.lifecycle,
    required this.registered,
    required this.raw,
    this.enrollStartTime,
    this.enrollEndTime,
    this.startTime,
    this.endTime,
    this.peopleLimit,
    this.enrollCount,
  });

  factory SecondClassroomActivitySummary.fromRow(Map<String, dynamic> row) {
    final name = '${row['name'] ?? '未命名活动'}'.trim();
    final address = '${row['address'] ?? ''}'.trim();
    final rawStatus =
        row.containsKey('status') ? row['status'] : row['activityStatus'];
    final hours = row['hours'];
    final hoursText =
        hours == null || '$hours'.trim().isEmpty ? '' : '$hours'.trim();
    final hoursValue = _parseDouble(hours);
    final classify = '${row['classifyName'] ?? ''}'.trim();
    final subClassify = '${row['classifySecondName'] ?? ''}'.trim();
    final category =
        subClassify.isNotEmpty && classify.isNotEmpty
            ? '$classify · $subClassify'
            : (classify.isNotEmpty ? classify : subClassify);
    final peopleLimit = _parseInt(row['peopleLimit']);
    final enrollCount = secondClassroomEnrollCount(detail: const {}, row: row);
    return SecondClassroomActivitySummary(
      id: '${row['id'] ?? ''}'.trim(),
      name: name,
      hoursText: hoursText,
      hoursValue: hoursValue,
      address: address,
      classifyName: classify,
      category: category,
      categoryGroup: secondClassroomCategoryGroup(classify),
      campusGroups: secondClassroomCampusGroups(name: name, address: address),
      isSupplemental: secondClassroomIsSupplemental(name: name),
      organizationName: '${row['organizationName'] ?? ''}'.trim(),
      lifecycle: secondClassroomLifecycle(rawStatus),
      registered: row['registered'] == true,
      raw: Map<String, dynamic>.unmodifiable(row),
      enrollStartTime: parseEast8Instant(row['enrollStartTime']),
      enrollEndTime: parseEast8Instant(row['enrollEndTime']),
      startTime: parseEast8Instant(row['startTime']),
      endTime: parseEast8Instant(row['endTime']),
      peopleLimit: peopleLimit,
      enrollCount: enrollCount,
    );
  }

  final String id;
  final String name;
  final String hoursText;
  final double? hoursValue;
  final String address;
  final String classifyName;
  final String category;
  final String categoryGroup;
  final Set<SecondClassroomCampus> campusGroups;
  final bool isSupplemental;
  final String organizationName;
  final SecondClassroomLifecycle lifecycle;
  final bool registered;
  final Map<String, dynamic> raw;
  final DateTime? enrollStartTime;
  final DateTime? enrollEndTime;
  final DateTime? startTime;
  final DateTime? endTime;
  final int? peopleLimit;
  final int? enrollCount;

  /// 是否确认未报满。限制未知（peopleLimit 或 enrollCount 缺失）返回 null，
  /// 不误判为未报满。
  bool? get isUnfilled {
    final limit = peopleLimit;
    if (limit == null) return null;
    if (limit <= 0) return true;
    final enrolled = enrollCount;
    if (enrolled == null) return null;
    return enrolled < limit;
  }

  /// 官网详情页路由（仅作手动打开网页的降级入口，不携带任何 token）。
  String get officialWebUrl =>
      registered
          ? '$secondClassroomSiteBase#/activityShowNormal/$id'
          : '$secondClassroomSiteBase#/ActivityShow/$id';

  String get capacityText {
    final limit = peopleLimit;
    final enrolled = enrollCount;
    if (limit == null) {
      return enrolled == null ? '人数未知' : '已报 $enrolled 人';
    }
    if (limit <= 0) {
      return enrolled == null ? '不限人数' : '已报 $enrolled 人（不限）';
    }
    return enrolled == null ? '上限 $limit 人' : '$enrolled / $limit 人';
  }
}

/// 活动收藏本地存储（仅保存公开活动 ID 列表，不含任何敏感数据）。
class SecondClassroomFavoritesStore {
  static const String storageKey = 'preferences.v1.second_classroom.favorites';

  Future<Set<String>> load() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getStringList(storageKey) ?? const [];
    return saved.where((id) => id.trim().isNotEmpty).toSet();
  }

  Future<void> save(Set<String> ids) async {
    final prefs = await SharedPreferences.getInstance();
    final list = ids.toList()..sort();
    await prefs.setStringList(storageKey, list);
  }
}

/// 活动生命周期中文标签。
String secondClassroomLifecycleLabel(SecondClassroomLifecycle lifecycle) =>
    switch (lifecycle) {
      SecondClassroomLifecycle.enrollPending => '报名未开始',
      SecondClassroomLifecycle.enrolling => '报名中',
      SecondClassroomLifecycle.enrollClosed => '待开始',
      SecondClassroomLifecycle.ongoing => '进行中',
      SecondClassroomLifecycle.ended => '已结束',
      SecondClassroomLifecycle.unknown => '状态未知',
    };

/// 资格三态中文标签。
String secondClassroomEligibilityLabel(
  SecondClassroomEligibility eligibility,
) => switch (eligibility) {
  SecondClassroomEligibility.eligible => '符合条件',
  SecondClassroomEligibility.ineligible => '不符合条件',
  SecondClassroomEligibility.unknown => '待确认',
};

/// 限制列表名提取（只显示 `name`，兼容字符串数组）。
List<String> secondClassroomRestrictionNames(Object? rawList) {
  if (rawList is! List) return const [];
  final result = <String>[];
  for (final item in rawList) {
    if (item is Map) {
      final name = '${item['name'] ?? ''}'.trim();
      if (name.isNotEmpty) result.add(name);
    } else if (item is String && item.trim().isNotEmpty) {
      result.add(item.trim());
    }
  }
  return List.unmodifiable(result);
}

int? _parseInt(Object? raw) {
  if (raw is num && raw.isFinite) return raw.toInt();
  if (raw is String) return int.tryParse(raw.trim());
  return null;
}

double? _parseDouble(Object? raw) {
  if (raw is num && raw.isFinite) return raw.toDouble();
  if (raw is String) return double.tryParse(raw.trim());
  return null;
}
