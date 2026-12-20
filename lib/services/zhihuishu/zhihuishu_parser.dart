import 'dart:convert';

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;

import '../../capabilities/east8_time.dart';
import 'zhihuishu_endpoints.dart';
import 'zhihuishu_models.dart';

class ZhihuishuNeedsKeyRefreshException implements Exception {
  const ZhihuishuNeedsKeyRefreshException([this.detail = '']);
  final String detail;
}

class ZhihuishuUserCacheInfo {
  const ZhihuishuUserCacheInfo({
    required this.schoolId,
    required this.realName,
  });

  final String schoolId;
  final String realName;
}

class ZhihuishuShareHomeworkPage {
  const ZhihuishuShareHomeworkPage({
    required this.items,
    required this.isTruncated,
  });

  final List<ZhihuishuTaskItem> items;
  final bool isTruncated;
}

class ZhihuishuParser {
  const ZhihuishuParser._();

  static const int shareHomeworkPageSize = 100;
  static const int _legacySmartCutoffMs = 1757433600000;

  static final RegExp _dateTimePattern = RegExp(
    r'^(\d{4})-(\d{2})-(\d{2})(?:[ T](\d{2}):(\d{2})(?::(\d{2}))?)?$',
  );
  static final RegExp _loginSignaturePattern = RegExp(
    r'passport\.zhihuishu\.com|login\.zhihuishu\.com|ids\.chd\.edu\.cn|'
    r'authserver/login|统一身份认证|扫码登录',
    caseSensitive: false,
  );

  /// 校验接口状态、重定向和 JSON 包络；明确区分认证失效、密钥刷新与畸形响应。
  static Map<String, dynamic> checkApiResponse(
    int statusCode,
    String body, {
    Uri? location,
    bool allowNotFoundAsKeyRefresh = false,
  }) {
    if (location != null &&
        _loginSignaturePattern.hasMatch(location.toString())) {
      throw const ZhihuishuException(ZhihuishuFailure.authentication);
    }
    if (statusCode == 401 || statusCode == 403) {
      throw const ZhihuishuException(ZhihuishuFailure.authentication);
    }
    if (statusCode == 429) {
      throw const ZhihuishuException(ZhihuishuFailure.rateLimited);
    }
    if (statusCode == 404 && allowNotFoundAsKeyRefresh) {
      throw const ZhihuishuNeedsKeyRefreshException('http_404');
    }
    if (body.contains('aes解密异常')) {
      throw const ZhihuishuNeedsKeyRefreshException('aes_decrypt_error');
    }
    if (statusCode < 200 || statusCode >= 300) {
      if (_loginSignaturePattern.hasMatch(body)) {
        throw const ZhihuishuException(ZhihuishuFailure.authentication);
      }
      throw const ZhihuishuException(ZhihuishuFailure.unavailable);
    }
    final decoded = _decodeMapOrNull(body);
    if (decoded == null) {
      if (_loginSignaturePattern.hasMatch(body)) {
        throw const ZhihuishuException(ZhihuishuFailure.authentication);
      }
      throw const ZhihuishuException(ZhihuishuFailure.malformed);
    }
    final rawCode =
        decoded['code'] ??
        decoded['status'] ??
        decoded['errorCode'] ??
        decoded['state'];
    final message =
        _str(decoded['message']).isNotEmpty
            ? _str(decoded['message'])
            : _str(decoded['msg']);
    final codeStr = rawCode?.toString();
    if (codeStr == '401' ||
        codeStr == '403' ||
        message.contains('未登录') ||
        message.contains('登录失效') ||
        message.contains('请登录')) {
      throw const ZhihuishuException(ZhihuishuFailure.authentication);
    }
    final success = decoded['success'] == true;
    final okCode =
        codeStr == '200' ||
        codeStr == '0' ||
        codeStr == '1' ||
        (codeStr == null && success);
    if (!okCode) {
      throw const ZhihuishuException(ZhihuishuFailure.malformed);
    }
    return decoded;
  }

  /// 解析 `CASLOGC` Cookie 中的 `uuid` 与 `realName`。
  static ({String uuid, String realName})? parseCasLogCookie(String rawValue) {
    if (rawValue.isEmpty) return null;
    try {
      final decodedText = Uri.decodeComponent(rawValue);
      final map = _decodeMapOrNull(decodedText);
      if (map == null) return null;
      final uuid = _str(map['uuid']);
      if (uuid.isEmpty) return null;
      return (uuid: uuid, realName: _str(map['realName']));
    } on Object {
      return null;
    }
  }

  static ZhihuishuUserCacheInfo parseUserCache(String body) {
    final map = checkApiResponse(200, body);
    final rt = _map(map['rt']);
    if (rt == null) {
      throw const ZhihuishuException(ZhihuishuFailure.malformed);
    }
    final certifies = rt['certifyList'];
    if (certifies is! List || certifies.isEmpty) {
      throw const ZhihuishuException(ZhihuishuFailure.unboundAccount);
    }
    Map<String, dynamic>? chosen;
    for (final entry in certifies) {
      if (entry is! Map) continue;
      final item = Map<String, dynamic>.from(entry);
      final sid = _idStr(item['schoolId']);
      if (sid == ZhihuishuEndpoints.defaultSchoolId) {
        chosen = item;
        break;
      }
      chosen ??= item;
    }
    if (chosen == null) {
      throw const ZhihuishuException(ZhihuishuFailure.unboundAccount);
    }
    final schoolId = _idStr(chosen['schoolId']);
    if (schoolId.isEmpty) {
      throw const ZhihuishuException(ZhihuishuFailure.unboundAccount);
    }
    return ZhihuishuUserCacheInfo(
      schoolId: schoolId,
      realName: _str(rt['realName']),
    );
  }

  static String parseSkipSetPwd(String body) {
    final map = checkApiResponse(200, body);
    final rt = _map(map['rt']);
    final pwd = _str(rt?['pwd']);
    if (pwd.isEmpty) {
      throw const ZhihuishuException(ZhihuishuFailure.authentication);
    }
    return pwd;
  }

  static ({String uuid, String realName}) parseLoginUserInfo(String body) {
    final map = checkApiResponse(200, body);
    final result = _map(map['result']);
    final uuid = _str(result?['uuid']);
    if (uuid.isEmpty) {
      throw const ZhihuishuException(ZhihuishuFailure.authentication);
    }
    return (uuid: uuid, realName: _str(result?['realName']));
  }

  static String parseHandshakeKeyResponse(String body, int module) {
    final map = checkApiResponse(200, body);
    final rt = _map(map['rt']);
    final sl = _str(rt?['sl']);
    if (sl.isEmpty) {
      throw const ZhihuishuException(ZhihuishuFailure.malformed);
    }
    return sl;
  }

  // ── 课程解析 ──────────────────────────────────────────────────────────────

  static List<ZhihuishuCourseItem> parseSmartCourses(
    String body, {
    int statusBucket = 3,
  }) {
    final map = checkApiResponse(200, body);
    final rt = map['rt'];
    if (rt is! List) {
      throw const ZhihuishuException(ZhihuishuFailure.malformed);
    }
    final courses = <ZhihuishuCourseItem>[];
    for (final raw in rt) {
      if (raw is! Map) {
        throw const ZhihuishuException(ZhihuishuFailure.malformed);
      }
      final row = Map<String, dynamic>.from(raw);
      final courseId = _idStr(row['courseId']);
      final classId = _idStr(row['classId']);
      final name = _str(row['courseName']).trim();
      if (courseId.isEmpty || name.isEmpty) continue;
      final newFlag = row['newFlag'] == true;
      final startAt = parseEast8Time(row['startTime']);
      final endAt = parseEast8Time(row['endTime']);
      final isPro =
          newFlag &&
          (endAt == null ||
              endAt.millisecondsSinceEpoch >= _legacySmartCutoffMs);
      final linkRaw = _str(row['linkUrl']);
      final parsedLink = linkRaw.isEmpty ? null : Uri.tryParse(linkRaw);
      final effectiveLink =
          parsedLink != null && ZhihuishuEndpoints.allowsDetailUri(parsedLink)
              ? parsedLink
              : (classId.isNotEmpty
                  ? ZhihuishuEndpoints.smartCourseUri(courseId, classId)
                  : null);
      courses.add(
        ZhihuishuCourseItem(
          id: 'smart:$courseId:$classId',
          courseId: courseId,
          classId: classId,
          kind: ZhihuishuCourseKind.smart,
          name: name,
          className: _str(row['className']).trim(),
          teacherName: _str(row['teacherUserName']).trim(),
          termOrStatusLabel: statusBucket == 3 ? '进行中' : '已完成',
          progressPercent: _intOrNull(row['schedule']),
          startAt: startAt,
          endAt: endAt,
          supportsTaskLists: isPro && classId.isNotEmpty,
          launchUri: effectiveLink,
          canonicalUri: ZhihuishuEndpoints.sanitizeCanonicalUri(effectiveLink),
        ),
      );
    }
    return List<ZhihuishuCourseItem>.unmodifiable(courses);
  }

  static List<ZhihuishuCourseItem> parseShareCourses(
    String body, {
    int statusBucket = 0,
  }) {
    final map = checkApiResponse(200, body);
    final result = _map(map['result']);
    if (result == null) {
      throw const ZhihuishuException(ZhihuishuFailure.malformed);
    }
    final totalCount = _intOrNull(result['totalCount']);
    final dtos = result['courseOpenDtos'];
    if (totalCount == 0 && dtos == null) {
      return const [];
    }
    if (dtos is! List) {
      throw const ZhihuishuException(ZhihuishuFailure.malformed);
    }
    final courses = <ZhihuishuCourseItem>[];
    for (final raw in dtos) {
      if (raw is! Map) {
        throw const ZhihuishuException(ZhihuishuFailure.malformed);
      }
      final row = Map<String, dynamic>.from(raw);
      final courseId = _idStr(row['courseId']);
      final recruitId = _idStr(row['recruitId']);
      final name = _str(row['courseName']).trim();
      if (courseId.isEmpty || recruitId.isEmpty || name.isEmpty) continue;
      final uri = ZhihuishuEndpoints.onlineWebHomeUri;
      courses.add(
        ZhihuishuCourseItem(
          id: 'shared:$courseId:$recruitId',
          courseId: courseId,
          recruitId: recruitId,
          kind: ZhihuishuCourseKind.shared,
          name: name,
          teacherName: _str(row['teacherName']).trim(),
          termOrStatusLabel: statusBucket == 1 ? '已完成' : '在学',
          progressPercent: _parseProgressPercent(row['progress']),
          startAt: parseEast8Time(row['startTime']),
          endAt: parseEast8Time(row['endTime']),
          supportsTaskLists: true,
          launchUri: uri,
          canonicalUri: uri,
        ),
      );
    }
    return List<ZhihuishuCourseItem>.unmodifiable(courses);
  }

  static List<ZhihuishuCourseItem> parseFlippedCourses(String body) {
    final map = checkApiResponse(200, body);
    final rt = _map(map['rt']);
    if (rt == null) {
      throw const ZhihuishuException(ZhihuishuFailure.malformed);
    }
    final list = rt['pageList'];
    if (list is! List) {
      throw const ZhihuishuException(ZhihuishuFailure.malformed);
    }
    final courses = <ZhihuishuCourseItem>[];
    for (final raw in list) {
      if (raw is! Map) {
        throw const ZhihuishuException(ZhihuishuFailure.malformed);
      }
      final row = Map<String, dynamic>.from(raw);
      final courseId = _idStr(row['courseId']);
      final name = _str(row['courseName']).trim();
      if (courseId.isEmpty || name.isEmpty) continue;
      final uri = ZhihuishuEndpoints.onlineWebHomeUri;
      courses.add(
        ZhihuishuCourseItem(
          id: 'flipped:$courseId',
          courseId: courseId,
          kind: ZhihuishuCourseKind.flipped,
          name: name,
          className: _str(row['className']).trim(),
          teacherName: _str(row['teacherName']).trim(),
          termOrStatusLabel: _str(row['termName']).trim(),
          startAt: parseEast8Time(row['startTime']),
          endAt: parseEast8Time(row['endTime']),
          supportsTaskLists: true,
          launchUri: uri,
          canonicalUri: uri,
        ),
      );
    }
    return List<ZhihuishuCourseItem>.unmodifiable(courses);
  }

  // ── 作业与考试解析 ────────────────────────────────────────────────────────

  static List<ZhihuishuTaskItem> parseSmartTasks(
    String body,
    ZhihuishuCourseItem course, {
    required bool isExam,
    required int statusBucket,
  }) {
    final map = checkApiResponse(200, body);
    final data = map['data'];
    if (data is! List) {
      throw const ZhihuishuException(ZhihuishuFailure.malformed);
    }
    final expectedType = isExam ? 2 : 1;
    final tasks = <ZhihuishuTaskItem>[];
    for (final raw in data) {
      if (raw is! Map) {
        throw const ZhihuishuException(ZhihuishuFailure.malformed);
      }
      final row = Map<String, dynamic>.from(raw);
      final taskType = _intOrNull(row['taskType']);
      if (taskType != null && taskType != expectedType) continue;
      final id = _idStr(row['id']);
      final title = _str(row['taskName']).trim();
      if (id.isEmpty || title.isEmpty) continue;

      final examStatus = _intOrNull(row['examStatus']);
      final statusInt = _intOrNull(row['status']);
      final isPeerReview = row['isPeerReview'] == true;
      final submitMode = _intOrNull(row['submitMode']);

      var status = _mapSmartStatus(
        statusInt: statusInt,
        examStatus: examStatus,
        bucket: statusBucket,
      );
      if (isPeerReview || submitMode == 2) {
        status = ZhihuishuTaskStatus.needsCheck;
      }

      var rawLabel = _smartExamStatusLabel(examStatus);
      if (status == ZhihuishuTaskStatus.needsCheck &&
          !rawLabel.contains('互评') &&
          !rawLabel.contains('组')) {
        rawLabel = '$rawLabel · 待核对';
      }

      final uri =
          course.classId.isNotEmpty
              ? ZhihuishuEndpoints.smartTaskListUri(
                course.courseId,
                course.classId,
                isExam: isExam,
                taskId: id,
              )
              : null;

      tasks.add(
        ZhihuishuTaskItem(
          id: 'smart:${course.courseId}:$id',
          taskId: id,
          examId: _idStr(row['examTestId']),
          courseId: course.courseId,
          classId: course.classId,
          courseKind: ZhihuishuCourseKind.smart,
          courseName: course.name,
          title: title,
          isExam: isExam,
          status: status,
          rawStatusLabel: rawLabel,
          kindLabel: isExam ? '智慧课程考试' : '智慧课程作业',
          startAt: parseEast8Time(row['startTime']),
          dueAt: parseEast8Time(row['endTime']),
          latestSubmitAt: parseEast8Time(row['latestSubmitTime']),
          peerReviewEndAt: parseEast8Time(row['peerReviewEndTime']),
          score: _scoreText(row['score']),
          totalScore: _scoreText(row['totalScore']),
          examMode: isExam ? ZhihuishuExamMode.online : ZhihuishuExamMode.none,
          launchUri: uri,
          canonicalUri: uri,
        ),
      );
    }
    return List<ZhihuishuTaskItem>.unmodifiable(tasks);
  }

  static List<ZhihuishuTaskItem> parseSmartExamTodoTasks(
    String body,
    ZhihuishuCourseItem course,
  ) {
    final map = checkApiResponse(200, body);
    final data = map['data'];
    if (data == null) return const [];
    if (data is! List) {
      throw const ZhihuishuException(ZhihuishuFailure.malformed);
    }
    final tasks = <ZhihuishuTaskItem>[];
    for (final raw in data) {
      if (raw is! Map) continue;
      final row = Map<String, dynamic>.from(raw);
      final id = _idStr(row['id'] ?? row['taskId'] ?? row['examId']);
      final title = _str(row['taskName']).isNotEmpty
          ? _str(row['taskName']).trim()
          : _str(row['examName']).trim();
      if (id.isEmpty || title.isEmpty) continue;
      final uri =
          course.classId.isNotEmpty
              ? ZhihuishuEndpoints.smartTaskListUri(
                course.courseId,
                course.classId,
                isExam: true,
                taskId: id,
              )
              : null;
      tasks.add(
        ZhihuishuTaskItem(
          id: 'smart:${course.courseId}:$id',
          taskId: id,
          courseId: course.courseId,
          classId: course.classId,
          courseKind: ZhihuishuCourseKind.smart,
          courseName: course.name,
          title: title,
          isExam: true,
          status: ZhihuishuTaskStatus.pending,
          rawStatusLabel: '待完成',
          kindLabel: '智慧课程考试',
          startAt: parseEast8Time(row['startTime']),
          dueAt: parseEast8Time(row['endTime'] ?? row['endDate']),
          examMode: ZhihuishuExamMode.online,
          launchUri: uri,
          canonicalUri: uri,
        ),
      );
    }
    return List<ZhihuishuTaskItem>.unmodifiable(tasks);
  }

  static ZhihuishuShareHomeworkPage parseShareHomework(
    String body,
    ZhihuishuCourseItem course, {
    required bool submitted,
  }) {
    final map = checkApiResponse(200, body);
    final rt = _map(map['rt']);
    // 已完成或无作业的共享课可能返回 rt:null / 空信封，这是「没有作业」而非畸形响应。
    if (rt == null) {
      return const ZhihuishuShareHomeworkPage(items: [], isTruncated: false);
    }
    final list =
        rt['studentHomeworkList'] ??
        rt['data'] ??
        rt['homeworkList'] ??
        rt['list'];
    if (list == null) {
      return const ZhihuishuShareHomeworkPage(items: [], isTruncated: false);
    }
    if (list is! List) {
      throw const ZhihuishuException(ZhihuishuFailure.malformed);
    }
    final nextVal = _intOrNull(rt['next']);
    final isTruncated =
        list.length >= shareHomeworkPageSize ||
        (nextVal != null && nextVal != -1);

    final tasks = <ZhihuishuTaskItem>[];
    for (final raw in list) {
      if (raw is! Map) {
        throw const ZhihuishuException(ZhihuishuFailure.malformed);
      }
      final row = Map<String, dynamic>.from(raw);
      final studentTaskId = _idStr(row['id']);
      final examId = _idStr(row['examId']);
      final title = _str(row['examName']).trim();
      final effectiveId = studentTaskId.isNotEmpty ? studentTaskId : examId;
      if (effectiveId.isEmpty || title.isEmpty) continue;

      final state = _intOrNull(row['state']);
      final backStatus = _intOrNull(row['backStatus']);
      final meetType = _intOrNull(row['meetCourseType']) ?? -1;
      final reviewType = _intOrNull(row['reviewType']);

      ZhihuishuTaskStatus status;
      String rawLabel;
      if (reviewType == 1) {
        status = ZhihuishuTaskStatus.needsCheck;
        rawLabel = '互评任务';
      } else if (!submitted && (backStatus == 1 || state == 5)) {
        status = ZhihuishuTaskStatus.returned;
        rawLabel = '退回重做';
      } else if (!submitted && (state == 1 || state == 2)) {
        status = ZhihuishuTaskStatus.pending;
        rawLabel = state == 2 ? '进行中' : '未提交';
      } else if (submitted && (state == 3 || state == 4)) {
        status = ZhihuishuTaskStatus.completed;
        rawLabel = state == 3 ? '待批阅' : '已批阅';
      } else {
        status = ZhihuishuTaskStatus.needsCheck;
        rawLabel = '状态待核对';
      }

      final kindLabel = switch (meetType) {
        0 => '单元测试',
        1 => '见面课测验',
        _ => '共享课作业',
      };

      final detailUri =
          reviewType == 1 || status == ZhihuishuTaskStatus.needsCheck
              ? null
              : ZhihuishuEndpoints.shareHomeworkDetailUri(
                courseId: course.courseId,
                recruitId: course.recruitId,
                studentTaskId: studentTaskId,
                examId: examId,
                meetCourseType: meetType,
                submitted: submitted,
              );

      tasks.add(
        ZhihuishuTaskItem(
          id: 'shared:${course.courseId}:$effectiveId',
          taskId: effectiveId,
          examId: examId,
          courseId: course.courseId,
          recruitId: course.recruitId,
          courseKind: ZhihuishuCourseKind.shared,
          courseName:
              _str(row['courseName']).isNotEmpty
                  ? _str(row['courseName']).trim()
                  : course.name,
          title: title,
          isExam: false,
          status: status,
          rawStatusLabel: rawLabel,
          kindLabel: kindLabel,
          startAt: parseEast8Time(row['startTime']),
          dueAt: parseEast8Time(row['endDate']),
          score: _scoreText(row['score']),
          totalScore: _scoreText(row['totalScore']),
          chapterLabel: _str(row['cpOrderNumber']).trim(),
          problemNum: _intOrNull(row['problemNum']),
          launchUri: detailUri,
          canonicalUri: detailUri,
        ),
      );
    }
    return ZhihuishuShareHomeworkPage(
      items: List<ZhihuishuTaskItem>.unmodifiable(tasks),
      isTruncated: isTruncated,
    );
  }

  static int? parseShareExamType(String body) {
    final map = checkApiResponse(200, body);
    final rt = _intOrNull(map['rt']);
    if (rt == null || rt < 1 || rt > 3) return null;
    return rt;
  }

  static List<ZhihuishuTaskItem> parseShareExams(
    String body,
    ZhihuishuCourseItem course, {
    required ZhihuishuExamMode mode,
    required bool submitted,
  }) {
    final map = checkApiResponse(200, body);
    final rt = map['rt'];
    if (rt == null) return const [];
    // 只有一场考试时接口返回单个考试对象而不是数组。
    final List<dynamic> rows;
    if (rt is Map) {
      rows = [rt];
    } else if (rt is List) {
      rows = rt;
    } else {
      throw const ZhihuishuException(ZhihuishuFailure.malformed);
    }
    final tasks = <ZhihuishuTaskItem>[];
    for (final raw in rows) {
      if (raw is! Map) {
        throw const ZhihuishuException(ZhihuishuFailure.malformed);
      }
      final row = Map<String, dynamic>.from(raw);
      final id = _idStr(row['id']);
      final examId = _idStr(row['examId']);
      final effectiveId = id.isNotEmpty ? id : examId;
      final title = _str(row['examName']).trim();
      if (effectiveId.isEmpty || title.isEmpty) continue;

      final state = _intOrNull(row['state']);
      final arrangeExam = _intOrNull(row['arrangeExam']);
      ZhihuishuTaskStatus status;
      String rawLabel;

      if (mode == ZhihuishuExamMode.offline) {
        status = ZhihuishuTaskStatus.needsCheck;
        rawLabel = '线下考试 · 以学校安排为准';
      } else if (!submitted && (state == 1 || state == 2)) {
        status = ZhihuishuTaskStatus.pending;
        rawLabel = state == 2 ? '考试中' : '未提交';
      } else if (!submitted && state == 5) {
        status = ZhihuishuTaskStatus.returned;
        rawLabel = '退回重做';
      } else if (submitted && (state == 3 || state == 4)) {
        status = ZhihuishuTaskStatus.completed;
        rawLabel = state == 3 ? '已提交，待批阅' : '已批阅';
      } else {
        status = ZhihuishuTaskStatus.needsCheck;
        rawLabel = '状态待核对';
      }

      final kindLabel = switch (mode) {
        ZhihuishuExamMode.online => '在线期末考试',
        ZhihuishuExamMode.room => '机房考试',
        ZhihuishuExamMode.offline => '线下考试',
        ZhihuishuExamMode.none => '共享课考试',
      };
      final address = _str(row['roomAddress']).trim();
      final effectiveAddress =
          mode == ZhihuishuExamMode.room && arrangeExam == 1 ? address : '';

      tasks.add(
        ZhihuishuTaskItem(
          id: 'shared-exam:${course.courseId}:$effectiveId',
          taskId: effectiveId,
          examId: examId,
          courseId: course.courseId,
          recruitId: course.recruitId,
          courseKind: ZhihuishuCourseKind.shared,
          courseName:
              _str(row['courseName']).isNotEmpty
                  ? _str(row['courseName']).trim()
                  : course.name,
          title: title,
          isExam: true,
          status: status,
          rawStatusLabel: rawLabel,
          kindLabel: kindLabel,
          startAt:
              mode == ZhihuishuExamMode.offline
                  ? null
                  : parseEast8Time(row['startTime']),
          dueAt:
              mode == ZhihuishuExamMode.offline
                  ? null
                  : parseEast8Time(row['endDate']),
          score: _scoreText(row['score']),
          totalScore: _scoreText(row['totalScore']),
          problemNum: _intOrNull(row['problemNum']),
          limitMinutes: _intOrNull(row['limitTime']),
          remainCount: _intOrNull(row['faStudentExamRemainCount']),
          examMode: mode,
          roomAddress: effectiveAddress,
          teacherName: _str(row['examUserName']).trim(),
          // 期末/机房/线下考试不伪造直达答题入口，须经官网核验进入。
          launchUri: null,
          canonicalUri: ZhihuishuEndpoints.onlineWebHomeUri,
        ),
      );
    }
    return List<ZhihuishuTaskItem>.unmodifiable(tasks);
  }

  static List<ZhihuishuTaskItem> parseImportantReminders(
    String body, {
    required bool isExam,
  }) {
    final map = checkApiResponse(200, body);
    final rt = map['rt'];
    if (rt is! List) {
      throw const ZhihuishuException(ZhihuishuFailure.malformed);
    }
    final targetType = isExam ? 2 : 1;
    final tasks = <ZhihuishuTaskItem>[];
    for (final raw in rt) {
      if (raw is! Map) {
        throw const ZhihuishuException(ZhihuishuFailure.malformed);
      }
      final row = Map<String, dynamic>.from(raw);
      final type = _intOrNull(row['type']) ?? 1;
      if (type != targetType) continue;
      final hwId = _idStr(row['homeworkId'] ?? row['id']);
      final courseId = _idStr(row['courseId']);
      final title = _str(row['title']).trim();
      if (hwId.isEmpty || title.isEmpty) continue;
      final isComplete = row['isComplete'] == true || _intOrNull(row['isComplete']) == 1;
      final status =
          isComplete ? ZhihuishuTaskStatus.completed : ZhihuishuTaskStatus.pending;
      tasks.add(
        ZhihuishuTaskItem(
          id: 'reminder:${isExam ? 'exam' : 'hw'}:$courseId:$hwId',
          taskId: hwId,
          courseId: courseId,
          courseKind: ZhihuishuCourseKind.flipped,
          courseName: _str(row['courseName']).trim(),
          title: title,
          isExam: isExam,
          status: status,
          rawStatusLabel: isComplete ? '已完成' : '待完成',
          kindLabel: isExam ? '考试提醒' : '作业提醒',
          dueAt: parseEast8Time(row['endTime']),
          latestSubmitAt: parseEast8Time(row['submitDate']),
          score: _scoreText(row['score']),
          teacherName: _str(row['teacherName']).trim(),
          supportsNativeDetail: !isExam && courseId.isNotEmpty,
          launchUri: ZhihuishuEndpoints.onlineWebHomeUri,
          canonicalUri: ZhihuishuEndpoints.onlineWebHomeUri,
        ),
      );
    }
    return List<ZhihuishuTaskItem>.unmodifiable(tasks);
  }

  static List<ZhihuishuTaskItem> parseNoCommitExams(String body) {
    final map = checkApiResponse(200, body);
    final rt = _map(map['rt']);
    if (rt == null) {
      throw const ZhihuishuException(ZhihuFailureFallback.malformed);
    }
    final data = rt['data'];
    if (data == null) return const [];
    if (data is! List) {
      throw const ZhihuishuException(ZhihuFailureFallback.malformed);
    }
    final tasks = <ZhihuishuTaskItem>[];
    for (final raw in data) {
      if (raw is! Map) continue;
      final row = Map<String, dynamic>.from(raw);
      final examId = _idStr(row['examId'] ?? row['id']);
      final title =
          _str(row['examName']).isNotEmpty
              ? _str(row['examName']).trim()
              : _str(row['name']).trim();
      if (examId.isEmpty || title.isEmpty) continue;
      final courseId = _idStr(row['courseId']);
      tasks.add(
        ZhihuishuTaskItem(
          id: 'nocommit:$courseId:$examId',
          taskId: examId,
          examId: examId,
          courseId: courseId,
          courseKind: ZhihuishuCourseKind.shared,
          courseName: _str(row['courseName']).trim(),
          title: title,
          isExam: true,
          status: ZhihuishuTaskStatus.pending,
          rawStatusLabel: '未提交',
          kindLabel: '未提交考试',
          dueAt: parseEast8Time(
            row['endTime'] ?? row['endDate'] ?? row['examEndTime'],
          ),
          examMode: ZhihuishuExamMode.online,
          canonicalUri: ZhihuishuEndpoints.onlineWebHomeUri,
        ),
      );
    }
    return List<ZhihuishuTaskItem>.unmodifiable(tasks);
  }

  static List<ZhihuishuTaskItem> parseFlippedTasks(
    String body,
    ZhihuishuCourseItem course, {
    required bool isExam,
  }) {
    final map = checkApiResponse(200, body);
    final rt = map['rt'];
    if (rt is! List) {
      throw const ZhihuishuException(ZhihuishuFailure.malformed);
    }
    final tasks = <ZhihuishuTaskItem>[];
    for (final raw in rt) {
      if (raw is! Map) {
        throw const ZhihuishuException(ZhihuishuFailure.malformed);
      }
      final row = Map<String, dynamic>.from(raw);
      final id = _idStr(row['homeworkId'] ?? row['examId'] ?? row['id']);
      final title =
          _str(row['title']).isNotEmpty
              ? _str(row['title']).trim()
              : _str(row['name']).trim();
      if (id.isEmpty || title.isEmpty) continue;

      final isComplete =
          row['isComplete'] == true ||
          _intOrNull(row['isComplete']) == 1 ||
          _intOrNull(row['status']) == 1 ||
          _intOrNull(row['status']) == 2;
      final status =
          isComplete
              ? ZhihuishuTaskStatus.completed
              : ZhihuishuTaskStatus.pending;

      tasks.add(
        ZhihuishuTaskItem(
          id: 'flipped:${isExam ? 'exam' : 'hw'}:${course.courseId}:$id',
          taskId: id,
          courseId: course.courseId,
          courseKind: ZhihuishuCourseKind.flipped,
          courseName: course.name,
          title: title,
          isExam: isExam,
          status: status,
          rawStatusLabel: isComplete ? '已完成' : '待完成',
          kindLabel: isExam ? '翻转课考试' : '翻转课作业',
          startAt: parseEast8Time(row['startTime']),
          dueAt: parseEast8Time(row['endTime'] ?? row['endDate']),
          score: _scoreText(row['score'] ?? row['homeworkScore']),
          supportsNativeDetail: !isExam,
          launchUri: ZhihuishuEndpoints.onlineWebHomeUri,
          canonicalUri: ZhihuishuEndpoints.onlineWebHomeUri,
        ),
      );
    }
    return List<ZhihuishuTaskItem>.unmodifiable(tasks);
  }

  // ── 原生作业详情（目录型 + 试卷型） ──────────────────────────────────────

  static ZhihuishuHomeworkDetail parseHomeworkDetail(
    String infoBody, {
    String? dirBody,
    String? paperBody,
    required String homeworkId,
    required String courseId,
    String fallbackCourseName = '',
    String fallbackTitle = '',
  }) {
    final infoMap = checkApiResponse(200, infoBody);
    final rt = _map(infoMap['rt']);
    if (rt == null) {
      throw const ZhihuishuException(ZhihuishuFailure.malformed);
    }

    var contentHtml = _str(rt['content']);
    final teacherFiles = <ZhihuishuHomeworkAttachment>[
      ..._parseAttachments(rt['homeworkFileList'], isStudentSubmission: false),
    ];
    final studentFiles = <ZhihuishuHomeworkAttachment>[
      ..._parseAttachments(rt['userAnswerFileList'], isStudentSubmission: true),
    ];

    if (dirBody != null && dirBody.isNotEmpty) {
      try {
        final dirMap = checkApiResponse(200, dirBody);
        final dirRt = _map(dirMap['rt']);
        if (dirRt != null) {
          final dirContent = _str(dirRt['content']);
          if (dirContent.length > contentHtml.length) {
            contentHtml = dirContent;
          }
          final dirFiles = _parseAttachments(
            dirRt['fileList'],
            isStudentSubmission: false,
          );
          if (dirFiles.isNotEmpty) {
            teacherFiles
              ..clear()
              ..addAll(dirFiles);
          }
        }
      } on ZhihuishuException {
        // 目录补充接口失败时保留主 Info 数据。
      }
    }

    final paperId = _idStr(rt['paperId']);
    final isPaper = paperId.isNotEmpty && paperId != '0';
    final questions = <ZhihuishuQuestionSummary>[];
    if (isPaper && paperBody != null && paperBody.isNotEmpty) {
      final paperMap = checkApiResponse(200, paperBody);
      final paperRt = _map(paperMap['rt']);
      final groups = paperRt?['groupDtoList'];
      if (groups is List) {
        for (final groupRaw in groups) {
          if (groupRaw is! Map) continue;
          final group = Map<String, dynamic>.from(groupRaw);
          final groupTitle =
              _str(group['groupName']).isNotEmpty
                  ? _str(group['groupName']).trim()
                  : _str(group['title']).trim();
          final qList = group['questionDtoList'];
          if (qList is! List) continue;
          for (final qRaw in qList) {
            if (qRaw is! Map) continue;
            final q = Map<String, dynamic>.from(qRaw);
            final stemHtml =
                _str(q['name']).isNotEmpty
                    ? _str(q['name'])
                    : _str(q['content']);
            final stem = htmlToReadableText(stemHtml).text;
            if (stem.isEmpty) continue;
            questions.add(
              ZhihuishuQuestionSummary(
                groupTitle: groupTitle,
                questionType: _str(q['questionTypeName']).trim(),
                stemText: stem,
                scoreText: _scoreText(q['score']),
              ),
            );
          }
        }
      }
    }

    final cleaned = htmlToReadableText(contentHtml);
    final title =
        _str(rt['title']).trim().isNotEmpty
            ? _str(rt['title']).trim()
            : fallbackTitle;
    final courseName =
        _str(rt['courseName']).trim().isNotEmpty
            ? _str(rt['courseName']).trim()
            : fallbackCourseName;
    final statusNum = _intOrNull(rt['status']);
    final submitted =
        studentFiles.isNotEmpty ||
        statusNum == 1 ||
        statusNum == 2 ||
        statusNum == 3 ||
        statusNum == 4;

    return ZhihuishuHomeworkDetail(
      homeworkId: homeworkId,
      courseId: courseId,
      title: title,
      courseName: courseName,
      requirementText: cleaned.text,
      links: cleaned.links,
      dueAt: parseEast8Time(rt['endTime']),
      scoreText: _scoreText(rt['homeworkScore']),
      submitted: submitted,
      isPaperHomework: isPaper,
      teacherAttachments: List<ZhihuishuHomeworkAttachment>.unmodifiable(
        teacherFiles,
      ),
      studentAttachments: List<ZhihuishuHomeworkAttachment>.unmodifiable(
        studentFiles,
      ),
      questions: List<ZhihuishuQuestionSummary>.unmodifiable(questions),
    );
  }

  /// 清理富文本 HTML 为可读纯文本，并提取 `http`/`https` 超链接。
  static ({String text, List<ZhihuishuHomeworkLink> links}) htmlToReadableText(
    String htmlContent,
  ) {
    if (htmlContent.trim().isEmpty) {
      return (text: '', links: const []);
    }
    final document = html_parser.parseFragment(htmlContent);
    final links = <ZhihuishuHomeworkLink>[];
    final seenUrls = <String>{};
    final buffer = StringBuffer();

    void visit(dom.Node node) {
      if (node is dom.Text) {
        buffer.write(node.text.replaceAll('\u00a0', ' ').replaceAll('\u3000', ' '));
        return;
      }
      if (node is! dom.Element) return;
      final tag = node.localName?.toLowerCase() ?? '';
      if (tag == 'script' || tag == 'style') return;
      if (tag == 'br') {
        buffer.write('\n');
        return;
      }
      if (tag == 'a') {
        final href = node.attributes['href']?.trim() ?? '';
        final uri = Uri.tryParse(href);
        final label = node.text.trim();
        if (uri != null &&
            (uri.scheme == 'http' || uri.scheme == 'https') &&
            uri.host.isNotEmpty) {
          final effectiveLabel = label.isEmpty ? href : label;
          if (seenUrls.add(uri.toString())) {
            links.add(ZhihuishuHomeworkLink(label: effectiveLabel, uri: uri));
          }
          buffer.write(effectiveLabel);
          if (label.isNotEmpty && label != href) {
            buffer.write('（$href）');
          }
          return;
        }
      }
      final isBlock = const {
        'p',
        'div',
        'li',
        'tr',
        'h1',
        'h2',
        'h3',
        'h4',
        'h5',
        'h6',
      }.contains(tag);
      for (final child in node.nodes) {
        visit(child);
      }
      if (isBlock) {
        buffer.write('\n');
      }
    }

    for (final node in document.nodes) {
      visit(node);
    }

    final normalizedLines = <String>[];
    for (final rawLine in buffer.toString().split('\n')) {
      final line = rawLine.replaceAll(RegExp(r'[ \t]+'), ' ').trim();
      if (line.isEmpty) {
        if (normalizedLines.isNotEmpty && normalizedLines.last.isNotEmpty) {
          normalizedLines.add('');
        }
      } else {
        normalizedLines.add(line);
      }
    }
    while (normalizedLines.isNotEmpty && normalizedLines.last.isEmpty) {
      normalizedLines.removeLast();
    }
    return (
      text: normalizedLines.join('\n'),
      links: List<ZhihuishuHomeworkLink>.unmodifiable(links),
    );
  }

  /// 解析平台时间（支持东八区无时区字符串与秒/毫秒时间戳）为 UTC `DateTime`。
  static DateTime? parseEast8Time(dynamic value) {
    if (value == null) return null;
    if (value is num) {
      return _epochToUtc(value.toInt());
    }
    final text = value.toString().trim();
    if (text.isEmpty) return null;
    if (RegExp(r'^\d+$').hasMatch(text)) {
      final digits = int.tryParse(text);
      return digits == null ? null : _epochToUtc(digits);
    }
    final matched = _dateTimePattern.firstMatch(text);
    if (matched != null) {
      final year = int.parse(matched.group(1)!);
      final month = int.parse(matched.group(2)!);
      final day = int.parse(matched.group(3)!);
      final hasTime = matched.group(4) != null;
      final hour = hasTime ? int.parse(matched.group(4)!) : 23;
      final minute = hasTime ? int.parse(matched.group(5)!) : 59;
      final second =
          matched.group(6) != null
              ? int.parse(matched.group(6)!)
              : (hasTime ? 0 : 59);
      if (year < 2000 ||
          year > 2100 ||
          month < 1 ||
          month > 12 ||
          day < 1 ||
          day > 31 ||
          hour > 23 ||
          minute > 59 ||
          second > 59) {
        return null;
      }
      final wall = DateTime(year, month, day, hour, minute, second);
      if (wall.year != year ||
          wall.month != month ||
          wall.day != day ||
          wall.hour != hour ||
          wall.minute != minute ||
          wall.second != second) {
        return null;
      }
      return east8WallClockToUtcInstant(wall);
    }
    final parsed = parseEast8(text);
    return parsed == null ? null : east8WallClockToUtcInstant(parsed);
  }

  static DateTime? _epochToUtc(int raw) {
    if (raw <= 0) return null;
    final ms = raw > 100000000000 ? raw : raw * 1000;
    final dt = DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
    if (dt.year < 2000 || dt.year > 2100) return null;
    return dt;
  }

  static List<ZhihuishuHomeworkAttachment> _parseAttachments(
    dynamic rawList, {
    required bool isStudentSubmission,
  }) {
    if (rawList is! List) return const [];
    final out = <ZhihuishuHomeworkAttachment>[];
    for (final raw in rawList) {
      if (raw is! Map) continue;
      final row = Map<String, dynamic>.from(raw);
      final rawUrl = _str(row['fileUrl']).trim();
      final uri = Uri.tryParse(rawUrl);
      if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http')) {
        continue;
      }
      final httpsUri =
          uri.scheme == 'http' && uri.host.toLowerCase().endsWith('.zhihuishu.com')
              ? uri.replace(scheme: 'https')
              : uri;
      final title =
          _str(row['fileTitle']).isNotEmpty
              ? _str(row['fileTitle']).trim()
              : _str(row['fileName']).trim();
      out.add(
        ZhihuishuHomeworkAttachment(
          title: title.isEmpty ? '附件' : title,
          url: httpsUri,
          fileType: _str(row['suffixTypeName']).isNotEmpty
              ? _str(row['suffixTypeName']).trim()
              : _str(row['fileType']).trim(),
          sizeBytes: _intOrNull(row['fileSize']),
          isStudentSubmission: isStudentSubmission,
        ),
      );
    }
    return out;
  }

  static ZhihuishuTaskStatus _mapSmartStatus({
    required int? statusInt,
    required int? examStatus,
    required int bucket,
  }) {
    if (statusInt == null || statusInt < 0 || statusInt > 2) {
      return ZhihuishuTaskStatus.needsCheck;
    }
    if (statusInt == 0 && examStatus != 0) {
      return ZhihuishuTaskStatus.needsCheck;
    }
    if ((statusInt == 0 || statusInt == 1) && examStatus == 7) {
      return ZhihuishuTaskStatus.needsCheck;
    }
    if (bucket == 0) {
      return switch (examStatus) {
        0 || 1 || 7 || 8 => ZhihuishuTaskStatus.pending,
        10 => ZhihuishuTaskStatus.returned,
        _ => ZhihuishuTaskStatus.needsCheck,
      };
    }
    if (bucket == 1) {
      return switch (examStatus) {
        5 || 6 => ZhihuishuTaskStatus.completed,
        _ => ZhihuishuTaskStatus.needsCheck,
      };
    }
    return ZhihuishuTaskStatus.needsCheck;
  }

  static String _smartExamStatusLabel(int? examStatus) => switch (examStatus) {
    0 => '未开始',
    1 => '进行中',
    5 => '已完成',
    6 => '已批阅',
    7 => '逾期未提交',
    8 => '可补交',
    10 => '退回重做',
    11 => '未组队',
    12 => '仅组长提交',
    13 => '互评',
    14 => '未通关',
    15 => '去组队',
    _ => '状态待核对',
  };

  static Map<String, dynamic>? _decodeMapOrNull(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      return null;
    } on Object {
      return null;
    }
  }

  static Map<String, dynamic>? _map(dynamic value) =>
      value is Map ? Map<String, dynamic>.from(value) : null;

  static String _str(dynamic value) => value is String ? value : '';

  static String _idStr(dynamic value) {
    if (value == null) return '';
    if (value is String) return value.trim();
    if (value is int) return value.toString();
    if (value is num) return value.toInt().toString();
    return '';
  }

  static int? _intOrNull(dynamic value) {
    if (value == null) return null;
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) {
      final trimmed = value.trim();
      if (trimmed.isEmpty) return null;
      return int.tryParse(trimmed) ?? double.tryParse(trimmed)?.toInt();
    }
    return null;
  }

  static int? _parseProgressPercent(dynamic value) {
    final numVal =
        value is num ? value.toDouble() : double.tryParse(value?.toString() ?? '');
    if (numVal == null || !numVal.isFinite) return null;
    if (numVal > 0 && numVal <= 1) return (numVal * 100).round();
    return numVal.round().clamp(0, 100);
  }

  static String? _scoreText(dynamic value) {
    if (value == null) return null;
    final text = value.toString().trim();
    if (text.isEmpty) return null;
    return text;
  }
}

typedef ZhihuFailureFallback = ZhihuishuFailure;
