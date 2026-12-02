import 'dart:convert';

import '../../services/logging/logger.dart';

/// 教室占用状态归一化后的展示枚举。
enum RoomUsageStatus { free, occupied, unknown }

/// 两级位置节点（校区 -> 教学楼/区域）。
class RoomLocationNode {
  final String id;
  final String name;
  final String level;
  final List<RoomLocationNode> children;

  const RoomLocationNode({
    required this.id,
    required this.name,
    this.level = '',
    this.children = const [],
  });

  factory RoomLocationNode.fromJson(Map<String, dynamic> json) {
    final id = _stringField(json, 'id') ?? _stringField(json, 'locationId');
    final name =
        (_stringField(json, 'name') ??
                _stringField(json, 'buildingName') ??
                _stringField(json, 'title'))
            ?.trim();
    if (id == null || id.isEmpty || name == null || name.isEmpty) {
      throw const FormatException('位置节点缺少 id/name');
    }
    final rawChildren = json['children'];
    final children = <RoomLocationNode>[
      if (rawChildren is List)
        for (final item in rawChildren)
          if (item is Map)
            RoomLocationNode.fromJson(Map<String, dynamic>.from(item)),
    ];
    return RoomLocationNode(
      id: id,
      name: name,
      level: _stringField(json, 'level')?.trim() ?? '',
      children: List.unmodifiable(children),
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'level': level,
    if (children.isNotEmpty)
      'children': [for (final child in children) child.toJson()],
  };

  RoomLocationNode? findById(String targetId) {
    if (id == targetId) return this;
    for (final child in children) {
      final hit = child.findById(targetId);
      if (hit != null) return hit;
    }
    return null;
  }

  List<RoomLocationNode> flatten() => [
    this,
    for (final child in children) ...child.flatten(),
  ];
}

/// 位置树持久缓存条目（按账号冷缓存）。
class RoomLocationsCacheEntry {
  final List<RoomLocationNode> campuses;

  const RoomLocationsCacheEntry({required this.campuses});

  Map<String, dynamic> toJson() => {
    'campuses': [for (final campus in campuses) campus.toJson()],
  };

  factory RoomLocationsCacheEntry.fromJson(Map<String, dynamic> json) {
    final raw = json['campuses'];
    if (raw is! List) throw const FormatException('位置缓存缺少 campuses');
    return RoomLocationsCacheEntry(
      campuses: [
        for (final item in raw)
          if (item is Map)
            RoomLocationNode.fromJson(Map<String, dynamic>.from(item)),
      ],
    );
  }
}

/// 教室占用条目。
class RoomUsageItem {
  final String id;
  final String name;
  final String? campusName;
  final String? buildingName;
  final String status;
  final String? beginTime;
  final String? endTime;
  final String? capacity;

  const RoomUsageItem({
    required this.id,
    required this.name,
    required this.status,
    this.campusName,
    this.buildingName,
    this.beginTime,
    this.endTime,
    this.capacity,
  });

  RoomUsageStatus get displayStatus {
    final normalized = status.toLowerCase();
    if (normalized.contains('free') ||
        normalized.contains('available') ||
        normalized.contains('idle') ||
        normalized.contains('空闲') ||
        normalized.contains('未使用') ||
        normalized.contains('未预约') ||
        normalized.contains('可预约')) {
      return RoomUsageStatus.free;
    }
    if (normalized.contains('occupied') ||
        normalized.contains('booked') ||
        normalized.contains('busy') ||
        normalized.contains('占用') ||
        normalized.contains('使用中')) {
      return RoomUsageStatus.occupied;
    }
    return RoomUsageStatus.unknown;
  }

  factory RoomUsageItem.fromJson(Map<String, dynamic> json) {
    final id =
        _stringField(json, 'id') ??
        _stringField(json, 'roomId') ??
        _stringField(json, 'locationId');
    final name =
        (_stringField(json, 'name') ??
                _stringField(json, 'roomName') ??
                _stringField(json, 'title'))
            ?.trim();
    final status = _stringField(json, 'status') ?? '';
    if (id == null || id.isEmpty || name == null || name.isEmpty) {
      throw const FormatException('教室条目缺少 id/name');
    }

    String? campusFromLocation;
    String? buildingFromLocation;
    final rawLocation = json['location'];
    if (rawLocation is Map) {
      final location = Map<String, dynamic>.from(rawLocation);
      final locationLevel = _stringField(location, 'level')?.trim();
      final locationName = _stringField(location, 'name')?.trim();
      final rawParent = location['parent'];
      final parentName =
          rawParent is Map
              ? _stringField(
                Map<String, dynamic>.from(rawParent),
                'name',
              )?.trim()
              : null;
      if (locationLevel == 'LEVEL1') {
        campusFromLocation = locationName;
      } else {
        buildingFromLocation = locationName;
        campusFromLocation = parentName;
      }
    }

    return RoomUsageItem(
      id: id,
      name: name,
      status: status,
      campusName: campusFromLocation ?? _stringField(json, 'campusName')?.trim(),
      buildingName:
          buildingFromLocation ??
          _stringField(json, 'buildingName')?.trim() ??
          _stringField(json, 'locationName')?.trim() ??
          _stringField(json, 'level2Location')?.trim(),
      beginTime:
          _stringField(json, 'beginTime') ?? _stringField(json, 'startTime'),
      endTime: _stringField(json, 'endTime'),
      capacity: _stringField(json, 'capacity') ?? _stringField(json, 'num'),
    );
  }
}

/// 教室分页搜索结果。
class RoomUsageSearchPage {
  final List<RoomUsageItem> items;
  final int totalCount;
  final int pageIndex;
  final int pageSize;

  const RoomUsageSearchPage({
    required this.items,
    required this.totalCount,
    required this.pageIndex,
    required this.pageSize,
  });

  bool get hasMore =>
      pageSize > 0 && pageIndex * pageSize < totalCount;
}

/// 单教室占用事件类型。
enum RoomOccupancyEventType { timetable, booking, exam, other }

/// 单教室在某天的占用时段记录。
class RoomOccupancyEvent {
  final String id;
  final String title;
  final String date;
  final DateTime startTime;
  final DateTime endTime;
  final RoomOccupancyEventType type;
  final int? beginSlot;
  final int? endSlot;
  final List<String> teachers;
  final String? organizerName;
  final String? departmentName;

  const RoomOccupancyEvent({
    required this.id,
    required this.title,
    required this.date,
    required this.startTime,
    required this.endTime,
    required this.type,
    this.beginSlot,
    this.endSlot,
    this.teachers = const [],
    this.organizerName,
    this.departmentName,
  });

  String get timeRangeLabel =>
      '${_two(startTime.hour)}:${_two(startTime.minute)}–'
      '${_two(endTime.hour)}:${_two(endTime.minute)}';

  String? get slotLabel {
    if (beginSlot != null && endSlot != null) {
      return beginSlot == endSlot
          ? '第 $beginSlot 节'
          : '第 $beginSlot–$endSlot 节';
    }
    if (beginSlot != null) return '第 $beginSlot 节';
    return null;
  }

  factory RoomOccupancyEvent.fromJson(Map<String, dynamic> json) {
    final id = _stringField(json, 'id') ?? '';
    final rawTitle = _stringField(json, 'title')?.trim();
    final rawStart = _stringField(json, 'start');
    final rawEnd = _stringField(json, 'end');
    if (rawStart == null || rawEnd == null) {
      throw const FormatException('教室占用记录缺少起止时间');
    }
    final startTime = _parseEast8DateTime(rawStart);
    final endTime = _parseEast8DateTime(rawEnd);
    final date = _stringField(json, 'date')?.trim() ?? _formatDate(startTime);

    final beginSlot =
        _intField(json, 'beginSlot') ?? _intField(json, 'slotOfDay');
    final endSlot = _intField(json, 'endSlot') ?? beginSlot;

    final rawTeachers = json['teachersName'];
    final teachers = <String>[];
    if (rawTeachers is List) {
      for (final name in rawTeachers) {
        if (name is String && name.trim().isNotEmpty) {
          final trimmed = name.trim();
          if (!teachers.contains(trimmed)) teachers.add(trimmed);
        }
      }
    } else if (json['teachers'] is List) {
      for (final item in json['teachers'] as List) {
        if (item is Map) {
          final name = _stringField(
            Map<String, dynamic>.from(item),
            'name',
          )?.trim();
          if (name != null && name.isNotEmpty && !teachers.contains(name)) {
            teachers.add(name);
          }
        }
      }
    }

    return RoomOccupancyEvent(
      id: id,
      title: (rawTitle == null || rawTitle.isEmpty) ? '已占用' : rawTitle,
      date: date,
      startTime: startTime,
      endTime: endTime,
      type: _parseEventType(json),
      beginSlot: beginSlot,
      endSlot: endSlot,
      teachers: List.unmodifiable(teachers),
      organizerName: _stringField(json, 'organizerName')?.trim(),
      departmentName: _stringField(json, 'departmentName')?.trim(),
    );
  }
}

/// 解析 `/api/user/locations` 返回的校区-楼栋树。
List<RoomLocationNode> parseRoomLocations(String body) {
  final decoded = _decodeJson(body);
  final raw = _extractList(decoded);
  return raw
      .whereType<Map>()
      .map((item) => RoomLocationNode.fromJson(Map<String, dynamic>.from(item)))
      .toList(growable: false);
}

/// 解析 `/api/spaces/search`（或兼容结构）的分页结果。
RoomUsageSearchPage parseRoomUsageSearchPage(String body) {
  final decoded = _decodeJson(body);
  final raw = _extractList(decoded);
  final items = raw
      .whereType<Map>()
      .map((item) => RoomUsageItem.fromJson(Map<String, dynamic>.from(item)))
      .toList(growable: false);

  var totalCount = items.length;
  var pageIndex = 1;
  var pageSize = items.length;
  if (decoded is Map<String, dynamic> && decoded['pagination'] is Map) {
    final pagination = Map<String, dynamic>.from(decoded['pagination'] as Map);
    totalCount = _intField(pagination, 'totalCount') ?? totalCount;
    pageIndex = _intField(pagination, 'pageIndex') ?? pageIndex;
    pageSize = _intField(pagination, 'pageSize') ?? pageSize;
  }
  return RoomUsageSearchPage(
    items: items,
    totalCount: totalCount,
    pageIndex: pageIndex,
    pageSize: pageSize,
  );
}

/// 从响应体安全提取教室条目列表。
List<RoomUsageItem> parseRoomUsageItems(String body) =>
    parseRoomUsageSearchPage(body).items;

/// 解析 `/api/booking/spaces/{id}/events` 返回的单教室占用记录列表。
List<RoomOccupancyEvent> parseRoomOccupancyEvents(String body) {
  final decoded = _decodeJson(body);
  final raw = _extractList(decoded);
  return [
    for (final item in raw)
      if (item is Map<String, dynamic>)
        RoomOccupancyEvent.fromJson(item)
      else
        throw const FormatException('教室占用记录格式异常'),
  ];
}

/// 合并同一日期、同一课程、同教师的相邻节次，避免大课拆成多张单节卡片。
List<RoomOccupancyEvent> mergeAdjacentRoomEvents(
  List<RoomOccupancyEvent> events,
) {
  if (events.length <= 1) {
    return List.unmodifiable(events);
  }
  final sorted = [...events]..sort((a, b) {
    final startCompare = a.startTime.compareTo(b.startTime);
    return startCompare != 0 ? startCompare : a.endTime.compareTo(b.endTime);
  });

  final merged = <RoomOccupancyEvent>[sorted.first];
  for (var i = 1; i < sorted.length; i++) {
    final prev = merged.last;
    final next = sorted[i];
    if (_canMergeEvents(prev, next)) {
      final combinedTeachers = [...prev.teachers];
      for (final teacher in next.teachers) {
        if (!combinedTeachers.contains(teacher)) {
          combinedTeachers.add(teacher);
        }
      }
      merged[merged.length - 1] = RoomOccupancyEvent(
        id: prev.id,
        title: prev.title,
        date: prev.date,
        startTime: prev.startTime,
        endTime:
            next.endTime.isAfter(prev.endTime) ? next.endTime : prev.endTime,
        type: prev.type,
        beginSlot: _minNullable(prev.beginSlot, next.beginSlot),
        endSlot: _maxNullable(prev.endSlot, next.endSlot),
        teachers: List.unmodifiable(combinedTeachers),
        organizerName: prev.organizerName ?? next.organizerName,
        departmentName: prev.departmentName ?? next.departmentName,
      );
    } else {
      merged.add(next);
    }
  }
  return List.unmodifiable(merged);
}

bool _canMergeEvents(RoomOccupancyEvent prev, RoomOccupancyEvent next) {
  if (prev.type != RoomOccupancyEventType.timetable ||
      next.type != RoomOccupancyEventType.timetable) {
    return false;
  }
  if (prev.date != next.date || prev.title != next.title) return false;
  if (!_sameTeachers(prev, next)) return false;

  if (prev.endSlot != null &&
      next.beginSlot != null &&
      prev.beginSlot != null) {
    return next.beginSlot! >= prev.beginSlot! &&
        next.beginSlot! <= prev.endSlot! + 1;
  }
  return !next.startTime.isBefore(prev.startTime) &&
      next.startTime.difference(prev.endTime) <= const Duration(minutes: 25);
}

bool _sameTeachers(RoomOccupancyEvent a, RoomOccupancyEvent b) {
  if (a.teachers.isNotEmpty || b.teachers.isNotEmpty) {
    if (a.teachers.length != b.teachers.length) return false;
    for (var i = 0; i < a.teachers.length; i++) {
      if (a.teachers[i] != b.teachers[i]) return false;
    }
    return true;
  }
  return a.organizerName == b.organizerName;
}

RoomOccupancyEventType _parseEventType(Map<String, dynamic> json) {
  final raw = (_stringField(json, 'eventType') ?? '').toUpperCase();
  if (raw == 'TIMETABLE' || json['timetableEvent'] == true) {
    return RoomOccupancyEventType.timetable;
  }
  if (raw == 'EXAM' || json['examEvent'] == true) {
    return RoomOccupancyEventType.exam;
  }
  if (raw == 'BOOKING' || json['bookingEvent'] == true) {
    return RoomOccupancyEventType.booking;
  }
  return RoomOccupancyEventType.other;
}

DateTime _parseEast8DateTime(String raw) {
  final parsed = DateTime.parse(raw);
  final east8 =
      parsed.isUtc ? parsed.add(const Duration(hours: 8)) : parsed;
  return DateTime(
    east8.year,
    east8.month,
    east8.day,
    east8.hour,
    east8.minute,
    east8.second,
  );
}

String _formatDate(DateTime date) =>
    '${date.year}-${_two(date.month)}-${_two(date.day)}';

String _two(int value) => value.toString().padLeft(2, '0');

int? _minNullable(int? a, int? b) {
  if (a == null) return b;
  if (b == null) return a;
  return a < b ? a : b;
}

int? _maxNullable(int? a, int? b) {
  if (a == null) return b;
  if (b == null) return a;
  return a > b ? a : b;
}

Object? _decodeJson(String body) {
  try {
    return jsonDecode(body);
  } on FormatException catch (diagnosticError, diagnosticStack) {
    AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
    throw const FormatException('教室接口未返回 JSON');
  }
}

List<dynamic> _extractList(Object? decoded) {
  if (decoded is List) return decoded;
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('教室接口返回结构异常');
  }
  final data = decoded['data'];
  if (data is List) return data;
  if (data is Map<String, dynamic>) {
    final nested =
        data['list'] ?? data['records'] ?? data['rows'] ?? data['items'];
    if (nested is List) return nested;
  }
  final topLevel =
      decoded['list'] ??
      decoded['records'] ??
      decoded['rows'] ??
      decoded['items'];
  if (topLevel is List) return topLevel;
  throw const FormatException('教室接口缺少 data 列表');
}

String? _stringField(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value is String && value.isNotEmpty) return value;
  if (value is num) return value.toString();
  return null;
}

int? _intField(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value);
  return null;
}
