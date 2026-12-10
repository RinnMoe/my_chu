import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../capabilities/persistent_summary_cache.dart';
import '../../services/auth_service.dart';
import '../../services/campus_session.dart';
import '../../services/campus_settings_service.dart';
import '../../services/failure_details.dart';
import '../../services/logging/logger.dart';
import '../../services/service_endpoints.dart';
import '../../services/teaching_schedule_service.dart';
import 'classroom_usage_models.dart';

/// 空教室查询服务：复用 `roomisSchedule` OIDC Bearer 会话访问 `roomis-api`。
class ClassroomUsageService {
  static final _client = CampusSession.client(CampusServices.roomisSchedule);

  static const _locationsResourceKey = 'locations';
  static const _preferredLocationKey =
      'preferences.v1.classroom_usage.location_id';

  /// 校区与楼栋树：变动极不频繁，按账号冷缓存（内存 5 分钟 + 磁盘 30 天，登出即清）。
  static final _locationsCache =
      PersistentSummaryCache<RoomLocationsCacheEntry>(
        storageKey: 'roomis.locations.v2',
        ttl: const Duration(minutes: 5),
        persistTtl: const Duration(days: 30),
        maxEntries: 8,
        fromJson: RoomLocationsCacheEntry.fromJson,
        toJson: (entry) => entry.toJson(),
      );

  /// 读取两级位置树（校区 -> 楼栋），`force` 时绕过缓存。
  static Future<List<RoomLocationNode>> fetchLocations({
    bool force = false,
  }) async {
    final accountKey = await _tryCurrentAccountKey();
    if (accountKey == null) {
      return (await _fetchLocationsFromNetwork()).campuses;
    }
    final entry = await _locationsCache.load(
      accountKey,
      _locationsResourceKey,
      _fetchLocationsFromNetwork,
      force: force,
    );
    return entry.campuses;
  }

  static Future<RoomLocationsCacheEntry> _fetchLocationsFromNetwork() async {
    final response = await _client.request(
      'GET',
      CampusServiceEndpoints.roomisApiLocationsUri.toString(),
      extraHeaders: const {'Accept': 'application/json'},
      throwOnHttpError: false,
    );
    _throwIfFailed(response.body, response.statusCode, '校区楼栋列表');
    return RoomLocationsCacheEntry(
      campuses: parseRoomLocations(response.body),
    );
  }

  static Future<String?> _tryCurrentAccountKey() async {
    try {
      return (await AuthService.getCurrentAccount())?.accountKey;
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      return null;
    }
  }

  /// 分页查询空间列表；传入关键词时跨楼栋、不限状态查找，否则按区域/时段/状态查询。
  static Future<RoomUsageSearchPage> searchSpaces({
    String? date,
    String? beginTime,
    String? endTime,
    String? buildingId,
    RoomUsageStatus? statusFilter,
    String? keyword,
    int pageSize = 20,
    int pageIndex = 1,
  }) async {
    final trimmedKeyword = keyword?.trim() ?? '';
    final response = await _client.request(
      'GET',
      searchSpacesUri(
        date: date,
        beginTime: beginTime,
        endTime: endTime,
        buildingId: buildingId,
        statusFilter: statusFilter,
        keyword: trimmedKeyword,
        pageSize: pageSize,
        pageIndex: pageIndex,
      ).toString(),
      extraHeaders: const {'Accept': 'application/json'},
      throwOnHttpError: false,
    );
    _throwIfFailed(response.body, response.statusCode, '教室查询');
    final page = parseRoomUsageSearchPage(response.body);
    if (trimmedKeyword.isEmpty && statusFilter == RoomUsageStatus.free) {
      final filtered = page.items
          .where((item) => item.displayStatus == RoomUsageStatus.free)
          .toList(growable: false);
      return RoomUsageSearchPage(
        items: filtered,
        totalCount: page.totalCount,
        pageIndex: page.pageIndex,
        pageSize: page.pageSize,
      );
    }
    return page;
  }

  /// 查询指定教室在某日期范围的占用时段，并合并相邻同课节次。
  static Future<List<RoomOccupancyEvent>> fetchSpaceEvents({
    required String spaceId,
    required String startDate,
    String? endDate,
  }) async {
    final response = await _client.request(
      'GET',
      spaceEventsUri(
        spaceId: spaceId,
        startDate: startDate,
        endDate: endDate,
      ).toString(),
      extraHeaders: const {'Accept': 'application/json'},
      throwOnHttpError: false,
    );
    _throwIfFailed(response.body, response.statusCode, '教室占用时段');
    return mergeAdjacentRoomEvents(parseRoomOccupancyEvents(response.body));
  }

  @visibleForTesting
  static Uri searchSpacesUri({
    String? date,
    String? beginTime,
    String? endTime,
    String? buildingId,
    RoomUsageStatus? statusFilter,
    String? keyword,
    int pageSize = 20,
    int pageIndex = 1,
  }) {
    final trimmedKeyword = keyword?.trim() ?? '';
    final queryParameters = <String, String>{
      'pageIndex': '$pageIndex',
      'pageSize': '$pageSize',
    };
    if (trimmedKeyword.isNotEmpty) {
      queryParameters['keyWord'] = trimmedKeyword;
    } else {
      queryParameters['buildingId'] =
          (buildingId == null || buildingId.isEmpty) ? '0' : buildingId;
      queryParameters['date'] = date ?? '';
      queryParameters['beginTime'] = beginTime ?? '';
      queryParameters['endTime'] = endTime ?? '';
      if (statusFilter == RoomUsageStatus.free) {
        queryParameters['spaceUseStatus'] = 'FREE';
      } else if (statusFilter == RoomUsageStatus.occupied) {
        queryParameters['spaceUseStatus'] = 'OCCUPIED';
      }
    }
    return CampusServiceEndpoints.roomisApiSpacesSearchUri.replace(
      queryParameters: queryParameters,
    );
  }

  @visibleForTesting
  static Uri spaceEventsUri({
    required String spaceId,
    required String startDate,
    String? endDate,
  }) {
    return CampusServiceEndpoints.roomisApiSpaceEventsUri(spaceId).replace(
      queryParameters: {
        'startDate': startDate,
        'endDate': endDate ?? startDate,
      },
    );
  }

  /// 读取设备全局记忆的教室查询位置 ID。
  static Future<String?> readPreferredLocationId() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final value = prefs.getString(_preferredLocationKey);
      return (value == null || value.isEmpty) ? null : value;
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      return null;
    }
  }

  /// 保存设备全局教室查询位置 ID。
  static Future<void> savePreferredLocationId(String locationId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_preferredLocationKey, locationId);
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
    }
  }

  /// 解析初始位置 ID：已记忆位置优先，其次按全局校区偏好映射，最后回退 `'0'`（全部）。
  static String resolveDefaultLocationId(
    List<RoomLocationNode> campuses, {
    String? storedLocationId,
    String? preferredCampusId,
    String? preferredCampusName,
  }) {
    if (storedLocationId == '0') return '0';
    if (storedLocationId != null &&
        storedLocationId.isNotEmpty &&
        campuses.any((campus) => campus.findById(storedLocationId) != null)) {
      return storedLocationId;
    }

    final trimmedName = preferredCampusName?.trim();
    if (trimmedName != null && trimmedName.isNotEmpty) {
      for (final campus in campuses) {
        if (campus.name == trimmedName || campus.name.contains(trimmedName)) {
          return campus.id;
        }
      }
    }

    if (preferredCampusId == CampusSettingsService.defaultCampusId) {
      for (final campus in campuses) {
        if (campus.name.contains('北校区')) return campus.id;
      }
    } else if (preferredCampusId != null && preferredCampusId.isNotEmpty) {
      for (final campus in campuses) {
        if (campus.name.contains('南校区北院')) return campus.id;
      }
      for (final campus in campuses) {
        if (campus.name.contains('南校区')) return campus.id;
      }
    }

    return '0';
  }

  /// 根据当前选中位置所属校区确定作息节次表（北校区用渭水，南校区用南校区）。
  static TeachingScheduleMode scheduleModeForLocation(
    List<RoomLocationNode> campuses,
    String? locationId,
    TeachingScheduleMode fallback,
  ) {
    if (locationId == null || locationId.isEmpty || locationId == '0') {
      return fallback;
    }
    for (final campus in campuses) {
      if (campus.findById(locationId) != null) {
        if (campus.name.contains('北校区')) return TeachingScheduleMode.weishui;
        if (campus.name.contains('南校区')) {
          return TeachingScheduleMode.southCampus;
        }
        return fallback;
      }
    }
    return fallback;
  }

  @visibleForTesting
  static void validateResponse(
    String body,
    int statusCode, {
    String label = '教室查询',
  }) => _throwIfFailed(body, statusCode, label);

  static void _throwIfFailed(String body, int statusCode, String label) {
    if (statusCode == 200) return;
    final lower = body.toLowerCase();
    if (statusCode == 401 ||
        statusCode == 403 ||
        lower.contains('openid-connect') ||
        lower.contains('authserver') ||
        lower.contains('统一身份认证') ||
        lower.contains('login')) {
      throw const RoomUsageAuthenticationException();
    }
    throw RoomUsageApiException(
      '$label失败（HTTP $statusCode）',
      statusCode: statusCode,
    );
  }
}

class RoomUsageAuthenticationException implements Exception, ClassifiedFailure {
  final String message;

  const RoomUsageAuthenticationException([
    this.message = '教室平台登录状态已失效，请重新登录后重试。',
  ]);

  @override
  FailureReason get failureReason => FailureReason.authentication;

  @override
  String toString() => message;
}

class RoomUsageApiException implements Exception, ClassifiedFailure {
  final String message;
  final int? statusCode;
  final FailureReason _reason;

  const RoomUsageApiException(
    this.message, {
    this.statusCode,
    FailureReason reason = FailureReason.unexpected,
  }) : _reason = reason;

  @override
  FailureReason get failureReason => classifyHttpFailure(statusCode) ?? _reason;

  @override
  String toString() => message;
}
