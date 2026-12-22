import 'dart:convert';

import 'package:html/dom.dart';
import 'package:html/parser.dart' as html;

import '../../capabilities/east8_time.dart';
import 'chaoxing_endpoints.dart';
import 'chaoxing_models.dart';

/// 独立实现超星网页/接口解析，严格区分空列表与登录/验证/改版错误。
class ChaoxingParser {
  const ChaoxingParser._();

  static const invalid = ChaoxingException(ChaoxingFailure.invalidResponse);

  static void checkResponse(int statusCode, String body, {String? location}) {
    final lower = body.toLowerCase();
    final redirect = location?.toLowerCase() ?? '';
    if (statusCode == 202 ||
        redirect.contains('antispider') ||
        lower.contains('antispider') ||
        lower.contains('访问验证') ||
        lower.contains('安全验证')) {
      throw const ChaoxingException(ChaoxingFailure.verification);
    }
    if (statusCode == 401 ||
        statusCode == 403 ||
        redirect.contains('passport2') ||
        lower.contains('passport2.chaoxing.com/login') ||
        lower.contains('id="loginform"') ||
        (lower.contains('id="phone"') && lower.contains('id="pwd"'))) {
      throw const ChaoxingException(ChaoxingFailure.authentication);
    }
    if (statusCode != 200) {
      throw const ChaoxingException(ChaoxingFailure.unavailable);
    }
  }

  static Map<String, dynamic> _jsonObject(String body) {
    checkResponse(200, body);
    try {
      final decoded = jsonDecode(body);
      if (decoded is! Map) throw invalid;
      return Map<String, dynamic>.from(decoded);
    } on FormatException {
      throw invalid;
    }
  }

  static List<ChaoxingItem> courses(String body) {
    final data = _jsonObject(body);
    if (data['result'] != 1 && data['result'] != true) {
      throw const ChaoxingException(ChaoxingFailure.authentication);
    }
    final rows = data['channelList'];
    if (rows is! List) throw invalid;
    final result = <String, ChaoxingItem>{};
    for (final row in rows) {
      if (row is! Map) throw invalid;
      final content = row['content'];
      if (content is! Map) throw invalid;
      final container = content['course'];
      // 课程文件夹与占位目录不含课程实体，直接跳过。
      if (container == null) continue;
      final raw = container is Map ? container['data'] : container;
      if (raw is List && raw.isEmpty) continue;
      final course = raw is List ? raw.first : raw;
      if (course is! Map) throw invalid;
      final courseId = _id(course['id']);
      final classId = _id(content['id'] ?? content['clazzId'] ?? row['key']);
      final title = _text(course['name']);
      if (courseId.isEmpty || classId.isEmpty || title.isEmpty) throw invalid;
      final cpi = _id(content['cpi']);
      final uri = Uri.https('mooc1.chaoxing.com', '/mycourse/studentcourse', {
        'courseId': courseId,
        'clazzid': classId,
        if (cpi.isNotEmpty) 'cpi': cpi,
      });
      result['$courseId:$classId'] = ChaoxingItem(
        id: '$courseId:$classId',
        title: title,
        courseName: _text(course['teacherfactor']),
        canonicalUri: uri,
        launchUri: uri,
      );
    }
    return result.values.toList(growable: false);
  }

  static List<ChaoxingItem> tasks(
    String body, {
    required bool exams,
    required DateTime now,
  }) {
    checkResponse(200, body);
    final document = html.parse(body);
    final rows = document.querySelectorAll(
      exams ? '.ks_list li, li[data*="task-exam"]' : 'li[onclick^="goTask"]',
    );
    if (rows.isEmpty) {
      if (_confirmedEmpty(document, exams)) return const [];
      throw invalid;
    }
    final result = <String, ChaoxingItem>{};
    for (final row in rows) {
      final title =
          (exams
                  ? row.attributes['title'] ?? row.querySelector('dt')?.text
                  : row.querySelector('div[role="option"] p, p')?.text)
              ?.trim() ??
          '';
      final rawUri = row.attributes['data'];
      if (title.isEmpty || rawUri == null || rawUri.isEmpty) throw invalid;
      final resolved = (exams
              ? ChaoxingEndpoints.exams
              : ChaoxingEndpoints.assignments)
          .resolve(rawUri);
      if (!ChaoxingEndpoints.allowsDetailUri(resolved)) throw invalid;
      final params = resolved.queryParameters;
      final taskId = _id(
        params['taskrefId'] ?? params['examId'] ?? params['workId'],
      );
      final courseId = _id(params['courseId'] ?? params['courseid']);
      final classId = _id(
        params['clazzId'] ?? params['classId'] ?? params['clazzid'],
      );
      if (taskId.isEmpty) throw invalid;
      final courseName =
          RegExp(r'《([^》]+)》').firstMatch(row.text)?.group(1)?.trim() ?? '';
      final state =
          row.querySelector(exams ? '.ks_state' : '.status')?.text.trim() ?? '';
      final status = taskStatus(
        state,
        notOpen: row.attributes['data-stopexam'] == '1',
      );
      final explicit =
          row.attributes[exams ? 'data-starttime' : 'data-endtime'];
      final label =
          exams ? r'(?:考试时间|开始时间|领取时间)[：:]?\s*' : r'(?:截止时间|结束时间)[：:]?\s*';
      final exact =
          timestamp(explicit) ??
          timestamp(
            RegExp('$label($_datePattern)').firstMatch(row.text)?.group(1),
          );
      final estimated = exams ? null : _remaining(row.text, now);
      final canonicalUri = Uri.https(
        'mooc1-api.chaoxing.com',
        exams
            ? '/exam-ans/exam/phone/task-exam'
            : '/mooc-ans/work/phone/task-work',
        {
          'taskrefId': taskId,
          if (courseId.isNotEmpty) 'courseId': courseId,
          if (classId.isNotEmpty) 'classId': classId,
          'ut': 's',
        },
      );
      final key = '$courseId:$classId:$taskId';
      result[key] = ChaoxingItem(
        id: key,
        title: title,
        courseName: courseName,
        status: status,
        statusText: state,
        at: exact ?? estimated,
        timeQuality:
            exact != null
                ? ChaoxingTimeQuality.exact
                : estimated != null
                ? ChaoxingTimeQuality.estimated
                : ChaoxingTimeQuality.unknown,
        canonicalUri: canonicalUri,
        launchUri: resolved,
      );
    }
    return result.values.toList(growable: false);
  }

  static bool _confirmedEmpty(Document doc, bool exams) {
    final text = doc.body?.text.replaceAll(RegExp(r'\s+'), '') ?? '';
    return (exams ? ['暂无考试', '没有考试', '无考试'] : ['暂无作业', '没有作业', '无作业']).any(
      text.contains,
    );
  }

  static ChaoxingTaskStatus taskStatus(String text, {bool notOpen = false}) {
    if (notOpen || text.contains('未开始') || text.contains('未开放')) {
      return ChaoxingTaskStatus.notOpen;
    }
    if (text.contains('退回') || text.contains('打回')) {
      return ChaoxingTaskStatus.returned;
    }
    if (text.contains('未提交') || text.contains('未交') || text.contains('进行中')) {
      return ChaoxingTaskStatus.pending;
    }
    if (text.contains('已批阅') || text.contains('已完成')) {
      return ChaoxingTaskStatus.graded;
    }
    if (text.contains('已提交') || text.contains('待批阅')) {
      return ChaoxingTaskStatus.submitted;
    }
    if (text.contains('已截止') || text.contains('已结束')) {
      return ChaoxingTaskStatus.closed;
    }
    return ChaoxingTaskStatus.unknown;
  }

  static const _datePattern =
      r'20\d{2}[-/]\d{1,2}[-/]\d{1,2}[ T]\d{1,2}:\d{2}(?::\d{2})?(?:Z|[+-]\d{2}:\d{2})?';

  static DateTime? timestamp(String? value) {
    if (value == null || value.trim().isEmpty) return null;
    final raw = value.trim();
    final epoch = int.tryParse(raw);
    if (epoch != null && epoch > 1000000000) {
      return DateTime.fromMillisecondsSinceEpoch(
        epoch < 100000000000 ? epoch * 1000 : epoch,
        isUtc: true,
      );
    }
    final match = RegExp(_datePattern).firstMatch(raw);
    if (match == null) return null;
    final normalized = match.group(0)!.replaceAll('/', '-');
    final components =
        RegExp(
          r'^(\d+)-(\d+)-(\d+)[ T](\d+):(\d+)(?::(\d+))?',
        ).firstMatch(normalized)!;
    final numbers = [
      for (var i = 1; i <= 6; i++) int.parse(components.group(i) ?? '0'),
    ];
    final day = DateTime.utc(numbers[0], numbers[1], numbers[2]);
    if (day.year != numbers[0] ||
        day.month != numbers[1] ||
        day.day != numbers[2] ||
        numbers[3] > 23 ||
        numbers[4] > 59 ||
        numbers[5] > 59) {
      return null;
    }
    if (RegExp(r'(Z|[+-]\d{2}:\d{2})$').hasMatch(normalized)) {
      return DateTime.tryParse(normalized)?.toUtc();
    }
    // 源站无时区时间戳统一按东八区（UTC+8）解释。
    return DateTime.tryParse(
      '${normalized.replaceFirst(' ', 'T')}+08:00',
    )?.toUtc();
  }

  static DateTime? _remaining(String text, DateTime now) {
    final remaining = RegExp(
      r'剩余\s*((?:\d+\s*(?:天|小时|分钟)\s*)+)',
    ).firstMatch(text)?.group(1);
    if (remaining == null) return null;
    int count(String unit) =>
        int.tryParse(
          RegExp('(\\d+)\\s*$unit').firstMatch(remaining)?.group(1) ?? '',
        ) ??
        0;
    return now.toUtc().add(
      Duration(days: count('天'), hours: count('小时'), minutes: count('分钟')),
    );
  }

  static ChaoxingPageData notices(
    String body,
    DateTime now, {
    String? previousCursor,
  }) {
    final data = _jsonObject(body);
    final notices = data['notices'];
    if (notices is! Map || notices['list'] is! List) throw invalid;
    final result = <String, ChaoxingItem>{};
    for (final row in notices['list'] as List) {
      if (row is! Map) throw invalid;
      // 学习通通知的 uuid 形如 $fid$<uuid>，包含 $ 分隔符。
      final id = (row['uuid'] ?? row['id'])?.toString() ?? '';
      if (!RegExp(r'^[A-Za-z0-9_$-]+$').hasMatch(id)) throw invalid;
      final title = _noticeTitle(row);
      if (title.isEmpty) throw invalid;
      final noticeUri = Uri.https('notice.chaoxing.com', '/pc/notice/myNotice');
      result[id] = ChaoxingItem(
        id: id,
        title: title,
        courseName: _text(
          row['createrName'] ?? row['sendPersonName'] ?? row['senderName'],
        ),
        at: timestamp(
          row['sendTime']?.toString() ?? row['insertTime']?.toString(),
        ),
        unread: const [
          '0',
          'false',
        ].contains((row['isread'] ?? row['isRead'])?.toString()),
        canonicalUri: noticeUri,
        launchUri: noticeUri,
      );
    }
    final cursor = notices['lastGetId']?.toString();
    return ChaoxingPageData(
      items: result.values.toList(growable: false),
      fetchedAt: now.toUtc(),
      cursor:
          result.isEmpty ||
                  cursor == null ||
                  cursor.isEmpty ||
                  cursor == previousCursor
              ? null
              : cursor,
    );
  }

  static List<ChaoxingLibrarySeatReservation> librarySeatReservations(
    String body, {
    required ChaoxingLibrarySeatKind kind,
  }) {
    final root = _jsonObject(body);
    if (root['success'] != true) {
      final message = _text(root['msg'] ?? root['message']);
      if (message.contains('未登录') || message.contains('登录')) {
        throw const ChaoxingException(ChaoxingFailure.authentication);
      }
      throw invalid;
    }
    final payload = root['data'];
    if (payload is! Map) throw invalid;
    final config = payload['seatConfig'];
    if (config is! Map ||
        _id(config['id']) != '${kind.seatId}' ||
        _int(config['appType']) != kind.appType) {
      throw invalid;
    }
    final rows = payload['curReserves'];
    if (rows is! List) throw invalid;
    final useSeatAlias = payload['showSeatNumAlias'] == true;
    final reservations = <ChaoxingLibrarySeatReservation>[];
    for (final row in rows) {
      if (row is! Map) throw invalid;
      final id = _id(row['id']);
      if (id.isEmpty || _id(row['seatId']) != '${kind.seatId}') {
        throw invalid;
      }
      final seatNum = _text(row['seatNum']);
      final seatAlias = _text(row['seatAlias']);
      final seatLabel =
          useSeatAlias && seatAlias.isNotEmpty
              ? seatAlias
              : seatNum.isNotEmpty
              ? '$seatNum号'
              : '';
      if (seatLabel.isEmpty) throw invalid;
      final location = [
        _text(row['firstLevelName']),
        _text(row['secondLevelName']),
        _text(row['thirdLevelName']),
      ].where((value) => value.isNotEmpty).join('·');
      if (location.isEmpty) throw invalid;

      DateTime? startDay;
      DateTime? endDay;
      if (kind == ChaoxingLibrarySeatKind.long) {
        startDay = _dateOnly(row['startDay']);
        endDay = _dateOnly(row['endDay']);
        if (startDay == null || endDay == null || endDay.isBefore(startDay)) {
          throw invalid;
        }
      }
      final startAt =
          timestamp(row['startTime']?.toString()) ??
          (startDay == null ? null : east8WallClockToUtcInstant(startDay));
      final endAt =
          timestamp(row['endTime']?.toString()) ??
          (endDay == null
              ? null
              : east8WallClockToUtcInstant(
                DateTime(endDay.year, endDay.month, endDay.day + 1),
              ).subtract(const Duration(microseconds: 1)));
      if (startAt == null || endAt == null || !endAt.isAfter(startAt)) {
        throw invalid;
      }
      reservations.add(
        ChaoxingLibrarySeatReservation(
          id: id,
          kind: kind,
          status: _librarySeatStatus(row),
          location: location,
          seatLabel: seatLabel,
          startAt: startAt,
          endAt: endAt,
          startDay: startDay,
          endDay: endDay,
          signInDeadline: timestamp(row['expireTime']?.toString()),
        ),
      );
    }
    return List<ChaoxingLibrarySeatReservation>.unmodifiable(reservations);
  }

  static ChaoxingLibrarySeatStatus _librarySeatStatus(Map row) {
    if (row['specialSignBack'] == true || _int(row['specialSignBack']) == 1) {
      return ChaoxingLibrarySeatStatus.frozen;
    }
    final status = _int(row['status']);
    if (status == 0 && _int(row['aprvStatusTypeId']) == 1) {
      return ChaoxingLibrarySeatStatus.approvalPending;
    }
    return switch (status) {
      0 || 9 => ChaoxingLibrarySeatStatus.pending,
      1 => ChaoxingLibrarySeatStatus.inUse,
      3 => ChaoxingLibrarySeatStatus.away,
      5 => ChaoxingLibrarySeatStatus.supervised,
      _ => ChaoxingLibrarySeatStatus.unknown,
    };
  }

  static String _noticeTitle(Map row) {
    var title = _text(row['title']);
    if (title.isNotEmpty) return title;
    final attachment = row['attachment'];
    try {
      final values = attachment is String ? jsonDecode(attachment) : attachment;
      if (values is List) {
        for (final value in values) {
          if (value is! Map) continue;
          for (final data in value.values) {
            if (data is Map) {
              title = _text(data['title']);
              if (title.isNotEmpty) return title;
            }
          }
        }
      }
    } on FormatException {
      // 正文摘要仍可作为兜底标题。
    }
    final content = _text(row['content']).split(RegExp(r'[\r\n]')).first;
    if (content.isEmpty) return '无标题通知';
    return content.length > 100 ? content.substring(0, 100) : content;
  }

  static ChaoxingNoticeDetail noticeDetail(String body) {
    final data = _jsonObject(body);
    if (data['status'] != true || data['msg'] is! Map) throw invalid;
    final message = data['msg'] as Map;
    final content = message['content'];
    if (content is! String) throw invalid;
    final fragment = html.parseFragment(content);
    for (final element in fragment.querySelectorAll('script,style')) {
      element.remove();
    }
    for (final element in fragment.querySelectorAll('br,p,div,li')) {
      element.append(Text('\n'));
    }
    final text = fragment.text?.trim() ?? '';
    return ChaoxingNoticeDetail(
      text: text,
      attachments: _noticeAttachments(message['attachment']),
    );
  }

  static List<ChaoxingNoticeAttachment> _noticeAttachments(Object? raw) {
    if (raw == null) return const [];
    Object? decoded = raw;
    if (raw is String) {
      if (raw.trim().isEmpty) return const [];
      try {
        decoded = jsonDecode(raw);
      } on FormatException {
        return const [];
      }
    }
    if (decoded is! List) return const [];
    final items = <ChaoxingNoticeAttachment>[];
    for (final entry in decoded) {
      if (entry is! Map) continue;
      final candidate = _extractAttachmentEntry(entry);
      if (candidate != null) {
        items.add(candidate);
        continue;
      }
      for (final nested in entry.values) {
        if (nested is Map) {
          final nestedCandidate = _extractAttachmentEntry(nested);
          if (nestedCandidate != null) items.add(nestedCandidate);
        }
      }
    }
    return List<ChaoxingNoticeAttachment>.unmodifiable(items);
  }

  static ChaoxingNoticeAttachment? _extractAttachmentEntry(Map map) {
    final urlText =
        (map['url'] ?? map['downloadUrl'] ?? map['attUrl'])?.toString().trim();
    if (urlText == null || urlText.isEmpty) return null;
    final uri = Uri.tryParse(urlText);
    if (uri == null || !ChaoxingEndpoints.allowsDetailUri(uri)) return null;
    final name =
        _text(map['name'] ?? map['title'] ?? map['fileName']).isNotEmpty
            ? _text(map['name'] ?? map['title'] ?? map['fileName'])
            : '附件';
    return ChaoxingNoticeAttachment(name: name, uri: uri);
  }

  /// 从 `i.chaoxing.com/base` 页面尽力提取显示名称；页面改版时返回 null。
  static String? profileName(String body) {
    if (body.trim().isEmpty) return null;
    try {
      final doc = html.parse(body);
      for (final selector in const [
        'p.userName',
        '.user_name',
        '#userName',
        '.personalName',
        '[data-name]',
      ]) {
        final element = doc.querySelector(selector);
        if (element == null) continue;
        final text = (element.attributes['data-name'] ?? element.text).trim();
        if (text.isNotEmpty) return text;
      }
      return null;
    } on Object {
      return null;
    }
  }

  static String _id(Object? value) {
    final text = value?.toString() ?? '';
    return RegExp(r'^\d+$').hasMatch(text) ? text : '';
  }

  static int? _int(Object? value) {
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '');
  }

  static DateTime? _dateOnly(Object? value) {
    final text = value?.toString().trim() ?? '';
    final match = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(text);
    if (match == null) return null;
    final year = int.parse(match.group(1)!);
    final month = int.parse(match.group(2)!);
    final day = int.parse(match.group(3)!);
    final utc = DateTime.utc(year, month, day);
    if (utc.year != year || utc.month != month || utc.day != day) {
      return null;
    }
    return DateTime(year, month, day);
  }

  static String _text(Object? value) =>
      html.parseFragment(value?.toString() ?? '').text?.trim() ?? '';
}
