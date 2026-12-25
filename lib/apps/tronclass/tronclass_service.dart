import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueChanged, visibleForTesting;

import '../../capabilities/account_scoped_cache.dart';
import '../../capabilities/east8_time.dart';
import '../../capabilities/in_app_download/in_app_download.dart';
import '../../services/auth_service.dart';
import '../../services/campus_session.dart';
import '../../services/failure_details.dart';
import '../../services/logging/logger.dart';
import '../../services/service_endpoints.dart';
import '../../services/time_reminder_service.dart';
import 'tronclass_models.dart';

const _mobileUserAgent =
    'Mozilla/5.0 (Linux; Android 6.0; Nexus 5 Build/MRA58N) '
    'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0.0.0 '
    'Mobile Safari/537.36 TronClass/Common';

/// 畅课数据服务：待办列表与课件下载，全部通过 `CampusSession` 共享会话调用。
class TronclassService {
  static const todosTargetAppId = 'feature.portal.personal';

  TronclassService({
    String? baseUrl,
    CampusSessionClient? client,
    InAppDownloadCapability? downloadCapability,
  }) : baseUrl = (baseUrl ?? defaultBaseUrl).replaceFirst(RegExp(r'/+$'), ''),
       _client = client ?? CampusSession.client(CampusServices.courseOnline),
       _downloadCapability =
           downloadCapability ?? const InAppDownloadCapability();

  static const defaultBaseUrl = CampusServiceEndpoints.courseBase;
  static const _summaryTtl = Duration(seconds: 20);
  static const _requestTimeout = Duration(seconds: 12);
  static const _courseFields =
      'id,name,display_name,course_code,department(id,name),'
      'instructors(id,name),second_name,start_date,end_date';

  final CampusSessionClient _client;
  final InAppDownloadCapability _downloadCapability;
  static final AccountScopedCache<List<TronclassTodo>> _todosCache =
      AccountScopedCache<List<TronclassTodo>>(ttl: _summaryTtl);

  static Future<void> scheduleTodoReminders(
    String accountKey,
    List<TronclassTodo> todos,
  ) => TimeReminderService.replaceEvents(
    accountKey,
    TimeReminderCategory.deadline,
    () => todoReminderEvents(todos),
  );

  static List<TimeReminderEvent> todoReminderEvents(
    List<TronclassTodo> todos,
  ) => [
    for (final todo in todos)
      if (todo.endTime != null && todo.submitRate < 100)
        TimeReminderEvent(
          id: 'todo:${todo.id}',
          at: east8WallClockToUtcInstant(todo.endTime!),
          title: '待办即将截止：${todo.title}',
          body: '${todo.courseName} · ${_formatDeadline(todo.endTime!)}',
        ),
  ];

  final String baseUrl;

  /// 待办列表：`GET /api/todos`，按账号做短时内存缓存（单飞）。
  Future<List<TronclassTodo>> fetchTodos({
    bool force = false,
    bool evaluateAlerts = true,
  }) async {
    final account = await AuthService.getCurrentAccount();
    if (account == null) {
      throw const TronclassException('请先登录后再读取畅课待办');
    }
    final revision = AuthService.sessionRevision;
    final todos = await _todosCache.load(
      account.accountKey,
      _loadTodos,
      force: force,
    );
    if (evaluateAlerts && revision == AuthService.sessionRevision) {
      unawaited(scheduleTodoReminders(account.accountKey, todos));
    }
    return todos;
  }

  Future<List<TronclassTodo>> _loadTodos() async {
    final response = await _client.request(
      'GET',
      '$baseUrl/api/todos',
      extraHeaders: _headers(),
      requestTimeout: _requestTimeout,
      responseTimeout: _requestTimeout,
      throwOnHttpError: false,
    );
    if (response.statusCode != HttpStatus.ok) {
      // 带上状态码，否则 401 会被记成 unexpected，首页焦点与提醒诊断看不出
      // 是认证失败。
      throw TronclassException(
        '待办请求失败（HTTP ${response.statusCode}）',
        statusCode: response.statusCode,
      );
    }
    final decoded = _decodeJson(response.body);
    final rawList =
        decoded is Map<String, dynamic>
            ? decoded['todo_list']
            : decoded is List
            ? decoded
            : null;
    if (rawList is! List) {
      throw const TronclassException('待办接口返回格式异常');
    }
    return rawList
        .whereType<Map>()
        .map((item) => TronclassTodo.fromJson(Map<String, dynamic>.from(item)))
        .where((todo) => todo.title.isNotEmpty)
        .toList(growable: false);
  }

  /// 课程列表分页：`POST /api/my-courses`，一次只取一页，供列表懒加载使用。
  ///
  /// 接口请求 `classify_type=recently_started`（按最近开课分类），并返回
  /// 每门课的 `start_date`；客户端按 [TronclassCourse.startDate] 倒序排列，
  /// 保证最新课程在最上面。
  Future<TronclassCoursePage> fetchCoursesPage({
    int page = 1,
    int pageSize = 20,
  }) async {
    final response = await _client.request(
      'POST',
      '$baseUrl/api/my-courses',
      body: {
        'fields': _courseFields,
        'page': page,
        'page_size': pageSize,
        'conditions': {
          'keyword': '',
          'classify_type': 'recently_started',
          'display_studio_list': false,
        },
        'showScorePassedStatus': false,
      },
      extraHeaders: _headers(),
      requestTimeout: _requestTimeout,
      responseTimeout: _requestTimeout,
      throwOnHttpError: false,
    );
    if (response.statusCode != HttpStatus.ok) {
      throw TronclassException(
        '课程列表请求失败（HTTP ${response.statusCode}）',
        statusCode: response.statusCode,
      );
    }
    final decoded = _decodeJson(response.body);
    final data =
        decoded is Map<String, dynamic> ? decoded : const <String, dynamic>{};
    final rawCourses = data['courses'];
    final courses =
        rawCourses is List
            ? rawCourses
                .whereType<Map>()
                .map(
                  (item) =>
                      TronclassCourse.fromJson(Map<String, dynamic>.from(item)),
                )
                .where((course) => course.id.isNotEmpty)
                .toList(growable: false)
            : const <TronclassCourse>[];
    final rawPages = data['pages'];
    final pages = rawPages is num ? rawPages.toInt() : 1;
    return TronclassCoursePage(courses: courses, pages: pages);
  }

  /// 课件文件列表：一次读取课程活动及其 uploads。
  Future<List<TronclassCoursewareFile>> fetchCoursewareFiles(
    TronclassCourse course, {
    ValueChanged<TronclassCoursewareProgress>? onProgress,
    ValueChanged<List<TronclassCoursewareFile>>? onFilesUpdated,
  }) async {
    if (course.id.isEmpty) throw const TronclassException('课程缺少 ID');

    final data = await _requestJson(
      'GET',
      '$baseUrl/api/courses/${Uri.encodeComponent(course.id)}/activities?sub_course_id=0',
    );
    final activities = data['activities'];
    if (activities is! List) {
      throw const TronclassException(
        '课件活动响应格式异常',
        reason: FailureReason.malformedResponse,
      );
    }
    final files = parseCoursewareActivities(activities, course: course);
    onProgress?.call(
      TronclassCoursewareProgress(
        completed: activities.length,
        total: activities.length,
        found: files.length,
        failed: 0,
      ),
    );
    onFilesUpdated?.call(List<TronclassCoursewareFile>.unmodifiable(files));
    return files;
  }

  @visibleForTesting
  static List<TronclassCoursewareFile> parseCoursewareActivities(
    List<dynamic> activities, {
    required TronclassCourse course,
  }) {
    final files = <TronclassCoursewareFile>[];
    final seenKeys = <String>{};
    for (final rawActivity in activities) {
      if (rawActivity is! Map) {
        throw const TronclassException(
          '课件活动响应格式异常',
          reason: FailureReason.malformedResponse,
        );
      }
      final activity = Map<String, dynamic>.from(rawActivity);
      if (activity['type'] != 'material') continue;
      final activityId = activity['id']?.toString().trim() ?? '';
      if (activityId.isEmpty) {
        throw const TronclassException(
          '课件活动响应格式异常',
          reason: FailureReason.malformedResponse,
        );
      }
      final rawUploads = activity['uploads'];
      if (rawUploads == null) continue;
      if (rawUploads is! List) {
        throw const TronclassException(
          '课件活动响应格式异常',
          reason: FailureReason.malformedResponse,
        );
      }

      for (final rawUpload in rawUploads) {
        if (rawUpload is! Map) {
          throw const TronclassException(
            '课件活动响应格式异常',
            reason: FailureReason.malformedResponse,
          );
        }
        final upload = Map<String, dynamic>.from(rawUpload);
        // 保留上传 ID 以优先获取原件，引用 ID 用于文档预览回退。
        final file = TronclassCoursewareFile.fromJson(
          upload,
          course: course,
          activityId: activityId,
          activityTitle: activity['title']?.toString().trim() ?? '',
        );
        if (file.fileId.isEmpty) {
          throw const TronclassException(
            '课件活动响应格式异常',
            reason: FailureReason.malformedResponse,
          );
        }
        final key = '${course.id}:$activityId:${file.fileId}';
        if (seenKeys.add(key)) files.add(file);
      }
    }

    files.sort(_compareCoursewareFiles);
    return files;
  }

  /// 下载课件：优先读取原件，获取失败时回退到原有文档预览。
  Future<InAppDownloadedFile> downloadCoursewareFile(
    TronclassCoursewareFile file, {
    ValueChanged<InAppDownloadProgress>? onProgress,
  }) async {
    if (file.fileId.isEmpty) {
      throw const TronclassException(
        '课件缺少文件 ID',
        reason: FailureReason.malformedResponse,
      );
    }

    if (file.uploadId.isNotEmpty) {
      final originalUri = Uri.parse(baseUrl)
          .resolve('/api/uploads/${Uri.encodeComponent(file.uploadId)}/blob')
          .replace(
            queryParameters: {
              'preview': 'true',
              'refer_type': 'learning_activity',
              'refer_id': file.activityId,
            },
          );
      try {
        return await _downloadCapability.download(
          url: originalUri,
          fileName: file.name.isEmpty ? 'courseware' : file.name,
          extraHeaders: _headers(),
          followRedirects: true,
          onProgress: onProgress,
        );
      } on InAppDownloadException catch (error) {
        if (error.type != InAppDownloadErrorType.http &&
            error.type != InAppDownloadErrorType.network) {
          rethrow;
        }
      }
    }

    final data = await _requestJson(
      'GET',
      '$baseUrl/api/uploads/reference/document/${file.fileId}/url?preview=true',
    );
    final url = data['url']?.toString().trim() ?? '';
    if (url.isEmpty || data['status'] == 'failed') {
      AppLogger.error(
        data,
        context: '畅课课件下载链接异常\n${file.name} (${file.fileId})',
      );
      throw TronclassException(
        '无法获取下载链接',
        reason:
            data['status'] == 'failed'
                ? FailureReason.businessRejected
                : FailureReason.malformedResponse,
      );
    }
    final baseUri = Uri.parse(baseUrl);
    final downloadUri = baseUri.resolve(url);

    return _downloadCapability.download(
      url: downloadUri,
      fileName: file.name.isEmpty ? 'courseware' : file.name,
      extraHeaders: _headers(),
      requestTimeout: const Duration(seconds: 60),
      responseTimeout: const Duration(seconds: 60),
      onProgress: onProgress,
    );
  }

  /// Reads the signed-in student's activity history, never scores or answer text.
  Future<Map<String, Object?>> yearlyRecords(
    int year,
    bool Function() active, {
    void Function(int, int)? progress,
  }) async {
    final clock = Stopwatch()..start();
    const budget = Duration(seconds: 285);
    var retries = 0;
    Future<Map<String, dynamic>> get(
      String path, [
      Map<String, String>? query,
    ]) async {
      if (!active()) throw StateError('cancelled');
      final uri = Uri.parse(
        '$baseUrl/api/$path',
      ).replace(queryParameters: query);
      for (var attempt = 0; ; attempt++) {
        if (!active()) throw StateError('cancelled');
        if (clock.elapsed >= budget) {
          throw TimeoutException('yearly');
        }
        final response = await _client.request(
          'GET',
          uri.toString(),
          extraHeaders: _headers(),
          requestTimeout: _requestTimeout,
          responseTimeout: _requestTimeout,
          throwOnHttpError: false,
        );
        if (response.statusCode != 200) {
          throw TronclassException('请求失败', statusCode: response.statusCode);
        }
        // Some successful HTTP responses contain a transient non-JSON page.
        // Retry only this read, before adding any activity to the snapshot.
        try {
          final body = response.body.trim();
          return jsonDecode(
                body.startsWith('\uFEFF') ? body.substring(1) : body,
              )
              as Map<String, dynamic>;
        } on FormatException {
          if (attempt >= 2 || !active()) rethrow;
          retries++;
          await Future<void>.delayed(
            Duration(milliseconds: 500 * (attempt + 1)),
          );
        }
      }
    }

    final records = <Map<String, Object?>>[];
    final failed = <String>{};
    final fetched = <String, int>{};
    final unknownRollcallSources = <String, int>{};
    var completed = 0;
    final errors = <String, int>{};
    final initResults = await Future.wait([get('profile'), get('my-semesters')]);
    final profile = initResults[0];
    final user = int.parse(profile['id'].toString());
    final courses = <int, String>{};
    final terms = initResults[1]['semesters'] as List;
    final matchingTerms = terms.whereType<Map>().where((term) {
      final name = term['name'].toString();
      return name.contains('$year') &&
          !RegExp('$year[-/]${year + 1}.*第?2学期').hasMatch(name);
    }).toList(growable: false);

    await Future.wait(
      matchingTerms.map((term) async {
        for (var page = 1; page <= 10; page++) {
          final list =
              (await get('users/$user/courses', {
                    'page': '$page',
                    'page_size': '50',
                    'sort': 'all',
                    'fields': 'id,name',
                    'conditions': jsonEncode({
                      'semester_id': ['${term['id']}'],
                      'academic_year_id': ['${term['academic_year_id']}'],
                      'display_studio_list': false,
                    }),
                  }))['courses']
                  as List;
          for (final c in list.whereType<Map>()) {
            courses[int.parse(c['id'].toString())] = c['name'].toString();
          }
          if (list.length < 50) break;
          if (page == 10) failed.add('courses');
        }
      }),
    );

    final tasks = <({int id, String name, String key, String path})>[];
    final remainingByCourse = <int, int>{};
    for (final entry in courses.entries) {
      final id = entry.key;
      final name = entry.value;
      remainingByCourse[id] = 3;
      tasks.add((id: id, name: name, key: 'rollcalls', path: 'course/$id/student/$user/rollcalls'));
      tasks.add((id: id, name: name, key: 'homework_activities', path: 'courses/$id/homework-activities'));
      tasks.add((id: id, name: name, key: 'exams', path: 'courses/$id/exam-list'));
    }
    final queue = tasks.iterator;
    progress?.call(0, courses.length);

    Future<void> worker() async {
      while (active() && queue.moveNext()) {
        final task = queue.current;
        final key = task.key;
        final remaining = budget - clock.elapsed;
        if (remaining <= Duration.zero) {
          failed.add('timeout');
          return;
        }
        try {
          final response = await get(task.path, {
            'page': '1',
            'page_size': '100',
          }).timeout(remaining);
          final items = response[key] as List;
          fetched.update(key, (n) => n + 1, ifAbsent: () => 1);
          if (items.length >= 100) failed.add(key);
          for (final item in items.whereType<Map>()) {
            final stamp =
                (key == 'homework_activities' ? item['end_time'] : null) ??
                item['rollcall_time'] ??
                (key == 'rollcalls' ? item['published_at'] : null) ??
                item['start_time'] ??
                item['created_at'] ??
                item['end_time'];
            if (stamp is! String) {
              failed.add('undated_$key');
              continue;
            }
            final date = parseEast8(stamp);
            if (date == null) {
              failed.add('undated_$key');
              continue;
            }
            if (date.year != year) continue;
            final rollcallMethod =
                key == 'rollcalls' ? resolveRollcallMethod(item) : null;
            if (key == 'rollcalls' && rollcallMethod == null) {
              final rawSource = item['source'];
              final label =
                  rawSource == null
                      ? 'null'
                      : rawSource is String &&
                          RegExp(r'^[A-Za-z0-9_-]{1,32}$').hasMatch(rawSource)
                      ? rawSource
                      : 'other';
              unknownRollcallSources.update(label, (n) => n + 1, ifAbsent: () => 1);
            }
            records.add({
              'course': task.name,
              'kind': key,
              'date': date.toIso8601String(),
              if (item['end_time'] is String)
                'end': parseEast8(item['end_time'])?.toIso8601String(),
              if (rollcallMethod != null) 'method': rollcallMethod,
              if (key == 'rollcalls' && item['status'] is String)
                'status': item['status'],
              if (key == 'homework_activities' && item['submitted'] is bool)
                'submitted': item['submitted'],
              if (key == 'homework_activities' &&
                  item['submitted_at'] is String)
                'submittedAt':
                    parseEast8(item['submitted_at'])?.toIso8601String(),
              if (key == 'exams' && item['submission_count'] is num)
                'submitted': item['submission_count'] > 0,
            });
          }
        } on TimeoutException {
          failed.add('timeout');
          failed.add(key);
        } catch (e) {
          final reason =
              e is TronclassException && e.statusCode != null
                  ? 'http_${e.statusCode}'
                  : e is FormatException
                  ? 'response'
                  : e is TypeError
                  ? 'format'
                  : 'network';
          errors.update('$key.$reason', (n) => n + 1, ifAbsent: () => 1);
          failed.add(key);
        } finally {
          final left = (remainingByCourse[task.id] ?? 1) - 1;
          remainingByCourse[task.id] = left;
          if (left == 0 && active()) {
            progress?.call(++completed, courses.length);
          }
        }
      }
    }

    final workerCount = tasks.isEmpty ? 0 : (tasks.length < 10 ? tasks.length : 10);
    await Future.wait(List.generate(workerCount, (_) => worker()));
    records.sort(
      (a, b) => (a['date'] as String).compareTo(b['date'] as String),
    );
    return {
      'status':
          failed.isNotEmpty
              ? 'partial'
              : records.isEmpty
              ? 'empty'
              : 'ok',
      'courseCount': courses.length,
      'summary': activitySummary(records, east8Now()),
      'completeKinds': [
        for (final key in ['rollcalls', 'exams', 'homework_activities'])
          if (fetched[key] == courses.length &&
              !failed.contains('courses') &&
              !failed.contains(key) &&
              !failed.contains('undated_$key'))
            key,
      ],
      'retries': retries,
      'fetched': fetched,
      'errors': errors,
      if (unknownRollcallSources.isNotEmpty)
        'unknownRollcallSources': unknownRollcallSources,
      'records': records,
      'missing': failed.toList(),
    };
  }

  // Measured `source` values from `/api/course/:id/student/:uid/rollcalls`.
  // `merged` rollcalls wrap actual child rollcalls inside `children`.
  static const _rollcallMethods = {'number', 'radar', 'qr', 'manual'};

  @visibleForTesting
  static String? resolveRollcallMethod(Map<Object?, Object?> item) {
    final direct = _directRollcallMethod(item);
    if (direct != null) return direct;
    if (item['source'] == 'merged') {
      final children = item['children'];
      if (children is List) {
        for (final child in children) {
          if (child is Map) {
            final resolved = _directRollcallMethod(child);
            if (resolved != null) return resolved;
          }
        }
      }
    }
    return null;
  }

  static String? _directRollcallMethod(Map<Object?, Object?> item) {
    final source = item['source'];
    if (source is String && _rollcallMethods.contains(source)) return source;
    if (item['is_number'] == true) return 'number';
    if (item['is_radar'] == true) return 'radar';
    return null;
  }

  /// Rates cover closed activities with an explicit participation flag only.
  static Map<String, Object?> activitySummary(
    List<Map<String, Object?>> rows,
    DateTime now,
  ) {
    final summary = <String, Object?>{};
    final calls = rows.where((r) => r['kind'] == 'rollcalls').toList();
    if (calls.isNotEmpty) {
      Map<String, Object?> attendance(List<Map<String, Object?>> list) {
        final present = list.where((r) => r['status'] == 'on_call_fine').length;
        final absent = list.where((r) => r['status'] == 'absent').length;
        final leave =
            list
                .where(
                  (r) => const {
                    'on_sick_leave',
                    'on_personal_leave',
                  }.contains(r['status']),
                )
                .length;
        final known = present + absent;
        return {
          'count': list.length,
          'methods': {
            for (final method in _rollcallMethods)
              method: list.where((r) => r['method'] == method).length,
          },
          'present': present,
          'absent': absent,
          'leave': leave,
          'unknown': list.length - known - leave,
          if (known > 0 && known + leave == list.length)
            'rate': present / known,
        };
      }

      summary['rollcalls'] = {
        ...attendance(calls),
        'byCourse': {
          for (final name in calls.map((r) => r['course'] as String).toSet())
            name: attendance(calls.where((r) => r['course'] == name).toList()),
        },
      };
    }
    for (final kind in ['homework_activities', 'exams']) {
      final items = rows.where((row) => row['kind'] == kind).toList();
      if (items.isEmpty) continue;
      final closed =
          items.where((row) {
            final end = parseEast8(row['end'] as String?);
            return end != null && !end.isAfter(now) && row['submitted'] is bool;
          }).toList();
      Map<String, Object?> stats(List<Map<String, Object?>> list) {
        final submitted = list.where((row) => row['submitted'] == true).length;
        return {
          'closed': list.length,
          'submitted': submitted,
          'unsubmitted': list.length - submitted,
          if (list.isNotEmpty) 'rate': submitted / list.length,
        };
      }

      summary[kind] = {
        'count': items.length,
        'submittedTotal': items.where((r) => r['submitted'] == true).length,
        'excluded': items.length - closed.length,
        'noDeadline': items.where((r) => r['end'] == null).length,
        'open':
            items
                .where(
                  (r) => parseEast8(r['end'] as String?)?.isAfter(now) == true,
                )
                .length,
        ...stats(closed),
        'byCourse': {
          for (final name in closed.map((r) => r['course'] as String).toSet())
            name: stats(closed.where((r) => r['course'] == name).toList()),
        },
      };
    }
    return summary;
  }

  Future<Map<String, dynamic>> _requestJson(String method, String url) async {
    final response = await _client.request(
      method,
      url,
      extraHeaders: _headers(),
      requestTimeout: _requestTimeout,
      responseTimeout: const Duration(seconds: 15),
      throwOnHttpError: false,
    );
    if (response.statusCode != HttpStatus.ok) {
      AppLogger.error(
        response.body,
        context: '畅课接口请求失败\n$method $url\nHTTP ${response.statusCode}',
      );
      throw TronclassException(
        '请求失败（HTTP ${response.statusCode}）',
        statusCode: response.statusCode,
      );
    }
    final decoded = _decodeJson(response.body);
    if (decoded is! Map<String, dynamic>) {
      AppLogger.error(response.body, context: '畅课接口返回格式异常\n$method $url');
      throw const TronclassException(
        '接口返回格式异常',
        reason: FailureReason.malformedResponse,
      );
    }
    return decoded;
  }

  Map<String, String> _headers() {
    return {
      'Accept': 'application/json, text/plain, */*',
      'Accept-Language': 'zh-CN,zh;q=0.9',
      'User-Agent': _mobileUserAgent,
      'sec-ch-ua-platform': '"Android"',
      'x-requested-with': 'XMLHttpRequest',
    };
  }
}

String _formatDeadline(DateTime time) {
  String two(int value) => value.toString().padLeft(2, '0');
  return '${time.month}月${time.day}日 ${two(time.hour)}:${two(time.minute)}';
}

Object? _decodeJson(String body) {
  final text = body.trim();
  if (text.isEmpty) return null;
  final cleaned = text.startsWith('\uFEFF') ? text.substring(1) : text;
  try {
    return jsonDecode(cleaned);
  } catch (diagnosticError, diagnosticStack) {
    AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
    return null;
  }
}

int _compareCoursewareFiles(
  TronclassCoursewareFile a,
  TronclassCoursewareFile b,
) {
  final activityCompare = a.activityTitle.compareTo(b.activityTitle);
  if (activityCompare != 0) return activityCompare;
  return a.name.compareTo(b.name);
}
