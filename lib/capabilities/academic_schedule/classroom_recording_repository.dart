import 'dart:convert';
import 'dart:io';

import '../../services/campus_session.dart';
import '../../services/logging/logger.dart';
import '../../services/service_endpoints.dart';
import '../east8_time.dart';

/// Messages contain only fixed local descriptions, never server response text.
class ClassroomRecordingException extends FormatException {
  const ClassroomRecordingException(super.message);
}

class ClassroomLesson {
  const ClassroomLesson({
    required this.id,
    required this.teachingClassId,
    required this.courseCode,
    required this.courseName,
    required this.start,
    required this.end,
    required this.hasReplay,
    required this.isLive,
    this.weekNumber,
    this.weekday,
    this.periodNumber,
    this.classroom = '',
  });

  final String id;
  final String teachingClassId;
  final String courseCode;
  final String courseName;
  final DateTime start;
  final DateTime end;
  final bool hasReplay;
  final bool isLive;
  final int? weekNumber;
  final int? weekday;
  final int? periodNumber;
  final String classroom;

  static ClassroomLesson? fromJson(Object? raw, {DateTime? now}) {
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    final id = _text(map['id']);
    final start = _east8Time(map['courBeginTime']);
    final end = _east8Time(map['courEndTime']);
    if (id.isEmpty || start == null || end == null) return null;
    final liveStart = _east8Time(map['liveStartTime']) ?? start;
    final liveEnd = _east8Time(map['liveEndTime']) ?? end;
    final current = now ?? east8Now();
    final weekNumber = _integer(map['weekNumber'] ?? map['weekNo']);
    final weekday = _integer(map['week']);
    final periodNumber = _integer(map['letiNumber']);
    return ClassroomLesson(
      id: id,
      teachingClassId: _text(map['teclId']),
      courseCode: _text(map['subjCode']),
      courseName: _text(map['subjName']),
      start: start,
      end: end,
      hasReplay:
          _integer(map['vodStatus']) == 5 && _integer(map['courVodOpen']) == 1,
      isLive:
          _integer(map['courLiveOpen']) == 1 &&
          !current.isBefore(liveStart) &&
          current.isBefore(liveEnd),
      weekNumber: weekNumber != null && weekNumber > 0 ? weekNumber : null,
      weekday:
          weekday != null && weekday >= 1 && weekday <= 7 ? weekday : null,
      periodNumber:
          periodNumber != null && periodNumber > 0 ? periodNumber : null,
      classroom: _text(map['clroName']),
    );
  }
}

class ClassroomTeachingClass {
  const ClassroomTeachingClass({
    required this.teachingClassId,
    required this.courseCode,
    required this.courseName,
    this.teachingClassCode = '',
  });

  final String teachingClassId;
  final String courseCode;
  final String courseName;
  final String teachingClassCode;

  static ClassroomTeachingClass? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    final teachingClassId = _text(map['teclId']);
    if (teachingClassId.isEmpty) return null;
    return ClassroomTeachingClass(
      teachingClassId: teachingClassId,
      courseCode: _text(map['subjCode']),
      courseName: _text(map['subjName']),
      teachingClassCode: _text(map['teclCode']),
    );
  }
}

String _normalizeCourseName(String value) => value
    .replaceAll(RegExp(r'\s+'), '')
    .replaceAll('（', '(')
    .replaceAll('）', ')');

/// Match a schedule course to its teaching class catalog entries.
///
/// Priority: exact or prefix-matched teaching class code (`courseSequence`),
/// then exact course code, then normalized course name.
List<ClassroomTeachingClass> matchClassroomTeachingClass(
  List<ClassroomTeachingClass> classes, {
  required String courseSequence,
  required String courseCode,
  required String courseName,
}) {
  final sequence = courseSequence.trim().toLowerCase();
  if (sequence.isNotEmpty) {
    final bySequence =
        classes.where((item) {
          final classCode = item.teachingClassCode.trim().toLowerCase();
          return classCode == sequence || classCode.startsWith('$sequence-');
        }).toList();
    if (bySequence.isNotEmpty) return bySequence;
  }
  final code = courseCode.trim().toLowerCase();
  if (code.isNotEmpty) {
    final byCode =
        classes
            .where((item) => item.courseCode.trim().toLowerCase() == code)
            .toList();
    if (byCode.isNotEmpty) return byCode;
  }
  final expected = _normalizeCourseName(courseName);
  if (expected.isEmpty) return const [];
  return classes
      .where((item) => _normalizeCourseName(item.courseName) == expected)
      .toList();
}

/// Prefer a shared code, then an exact normalized name across platform catalogs.
/// Personal curriculum responses already restrict candidates to this student.
List<ClassroomLesson> matchClassroomLessons(
  List<ClassroomLesson> lessons, {
  required String courseCode,
  required String courseName,
}) {
  final code = courseCode.trim().toLowerCase();
  final byCode =
      lessons
          .where(
            (lesson) =>
                code.isNotEmpty &&
                lesson.courseCode.trim().toLowerCase() == code,
          )
          .toList();
  if (byCode.isNotEmpty) return byCode;
  String name(String value) => value
      .replaceAll(RegExp(r'\s+'), '')
      .replaceAll('（', '(')
      .replaceAll('）', ')');
  final expected = name(courseName);
  return lessons
      .where(
        (lesson) => expected.isNotEmpty && name(lesson.courseName) == expected,
      )
      .toList();
}

class ClassroomTranscriptLine {
  const ClassroomTranscriptLine({
    required this.startMs,
    required this.endMs,
    required this.text,
  });

  final int startMs;
  final int endMs;
  final String text;

  static ClassroomTranscriptLine? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    final start = _integer(map['bg']);
    final end = _integer(map['ed']);
    final text =
        _text(map['zh']).isNotEmpty ? _text(map['zh']) : _text(map['res']);
    if (start == null ||
        end == null ||
        start < 0 ||
        end < start ||
        text.isEmpty) {
      return null;
    }
    return ClassroomTranscriptLine(startMs: start, endMs: end, text: text);
  }
}

class ClassroomPptSlide {
  const ClassroomPptSlide({
    required this.imageId,
    required this.seekSecond,
    required this.imageUrl,
    required this.ocrText,
  });

  final int imageId;
  final int seekSecond;
  final String imageUrl;
  final String ocrText;

  static ClassroomPptSlide? fromJson(Object? raw, {required int fallbackId}) {
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    if (map['showFlag'] == false) return null;
    final seekSecond = _integer(map['imageSeekTime']);
    final imageUrl = _text(map['imageUrl']);
    final imageUri = Uri.tryParse(imageUrl);
    if (seekSecond == null ||
        seekSecond < 0 ||
        imageUri == null ||
        !_isSchoolHttpsUrl(imageUri)) {
      return null;
    }
    return ClassroomPptSlide(
      imageId: _integer(map['imageId']) ?? fallbackId,
      seekSecond: seekSecond,
      imageUrl: imageUrl,
      ocrText: _text(map['ocrText']),
    );
  }
}

class ClassroomMindmapNode {
  const ClassroomMindmapNode({
    required this.label,
    required this.seekSeconds,
    required this.children,
  });

  final String label;
  final List<int> seekSeconds;
  final List<ClassroomMindmapNode> children;
}

class ClassroomSummarySection {
  const ClassroomSummarySection({
    required this.overview,
    required this.content,
    required this.seekSeconds,
  });

  final String overview;
  final String content;
  final List<int> seekSeconds;
}

class ClassroomSummary {
  const ClassroomSummary({
    required this.fullOverview,
    required this.keyPoints,
    required this.sections,
    required this.mindmap,
  });

  final String fullOverview;
  final List<String> keyPoints;
  final List<ClassroomSummarySection> sections;
  final List<ClassroomMindmapNode> mindmap;

  bool get isEmpty =>
      fullOverview.isEmpty &&
      keyPoints.isEmpty &&
      sections.isEmpty &&
      mindmap.isEmpty;
}

/// Effective AI switches for one lesson.
///
/// The platform exposes two independent sources: a per-course switch
/// (`getAiFunctionShow`) and a per-teaching-class switch
/// (`tecl-ai-show-config`). A missing source, a missing field or a failed
/// request must never hide material the platform still serves, so every field
/// defaults to enabled and [merge] only ever narrows the result.
class ClassroomAiCapabilities {
  const ClassroomAiCapabilities({
    this.transcript = true,
    this.ppt = true,
    this.summary = true,
  });

  /// Used before the switches are known and whenever they cannot be read.
  static const all = ClassroomAiCapabilities();

  final bool transcript;
  final bool ppt;
  final bool summary;

  ClassroomAiCapabilities merge(ClassroomAiCapabilities other) =>
      ClassroomAiCapabilities(
        transcript: transcript && other.transcript,
        ppt: ppt && other.ppt,
        summary: summary && other.summary,
      );

  @override
  bool operator ==(Object other) =>
      other is ClassroomAiCapabilities &&
      other.transcript == transcript &&
      other.ppt == ppt &&
      other.summary == summary;

  @override
  int get hashCode => Object.hash(transcript, ppt, summary);
}

/// Channel names observed from the school player script. Unknown numbers stay
/// playable with a neutral label instead of being dropped.
const Map<int, String> _classroomPlaybackViewNames = {
  1: '教师1',
  2: '教师2',
  3: '学生1',
  4: '学生2',
  5: 'PPT',
  6: '电子白板',
  7: '合成通道',
};

class ClassroomPlaybackSource {
  const ClassroomPlaybackSource({
    required this.vodId,
    required this.viewNumber,
    required this.viewName,
    required this.duration,
    required this.uri,
  });

  final int vodId;
  final int viewNumber;
  final String viewName;
  final Duration duration;

  /// Signed media address. It only lives in memory and is never persisted.
  final Uri uri;

  bool get isTeacher => viewNumber == 1 || viewNumber == 2;

  bool get isPpt => viewNumber == 5;
}

/// The school requires its own page for this recording, for example when a
/// pre-play statement is enabled or cannot be verified.
class ClassroomPlaybackSchoolPageRequired extends ClassroomRecordingException {
  const ClassroomPlaybackSchoolPageRequired(super.message);
}

enum ClassroomLiveLink { hls, flv }

/// One live channel. The media address contains a short-lived
/// `account_token`; it stays in memory and is never persisted.
class ClassroomLiveSource {
  const ClassroomLiveSource({
    required this.viewNumber,
    required this.viewName,
    required this.uri,
  });

  final int viewNumber;
  final String viewName;
  final Uri uri;

  bool get isTeacher => viewNumber == 1 || viewNumber == 2;

  bool get isPpt => viewNumber == 5;
}

/// Live is unavailable, ended, or only playable in the school page.
class ClassroomLiveUnavailable extends ClassroomRecordingException {
  const ClassroomLiveUnavailable(super.message);
}

class _SummaryBudget {
  _SummaryBudget(this.remaining);

  int remaining;
}

bool _isSchoolHttpsUrl(Uri uri) {
  if (uri.scheme != 'https' || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
    return false;
  }
  final host = uri.host.toLowerCase();
  return host == 'chd.edu.cn' || host.endsWith('.chd.edu.cn');
}

String _text(Object? value) => value == null ? '' : '$value'.trim();
int? _integer(Object? value) =>
    value is int ? value : int.tryParse(_text(value));

/// Missing or unrecognised switches stay enabled so a partial payload never
/// hides material the platform still serves.
bool _flag(Object? value) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  final text = _text(value).toLowerCase();
  return text != 'false' && text != '0';
}

DateTime? _east8Time(Object? value) {
  final millis = _integer(value);
  if (millis != null) {
    if (millis <= 0 || millis > 8640000000000000) return null;
    return parseEast8(
      DateTime.fromMillisecondsSinceEpoch(
        millis,
        isUtc: true,
      ).toIso8601String(),
    );
  }
  return parseEast8(_text(value));
}

/// The platform credential remains entirely inside CampusSession.
class ClassroomRecordingRepository {
  const ClassroomRecordingRepository({this.fetch, this.post});

  final Future<Object?> Function(Uri uri)? fetch;

  /// Test seam for POST endpoints. A repository that stubs [fetch] but not
  /// [post] never escapes to the real campus session.
  final Future<Object?> Function(Uri uri, Object? body)? post;

  static const _base =
      '${CampusServiceEndpoints.classroomRecordingBase}/jy-application-resourcemanage';

  static const _maxSummaryItems = 200;
  static const _maxSummaryNodes = 500;
  static const _maxSummaryDepth = 8;

  Future<List<ClassroomLesson>> lessons({DateTime? from, DateTime? to}) async {
    // School acteId values belong to this platform, not to the EAMS semester.
    // The observed term endpoint returns a bare array rather than {data: ...}.
    final terms = await _get(Uri.parse('$_base/v1/list/termYear'), '学期列表');
    if (terms is! List) {
      throw const ClassroomRecordingException('课堂实录学期列表格式异常，请重试或打开网页版。');
    }
    Map? selected;
    for (final term in terms.whereType<Map>()) {
      if (from == null) {
        if (term['currentTerm'] == true) selected = term;
      } else {
        final start = _east8Time(term['acteBeginDate']);
        final end = _east8Time(term['acteEndDate']);
        if (start != null &&
            end != null &&
            !from.isBefore(DateTime(start.year, start.month, start.day)) &&
            from.isBefore(DateTime(end.year, end.month, end.day + 1))) {
          selected = term;
          break;
        }
      }
    }
    if (selected == null) {
      throw const ClassroomRecordingException('课堂实录未提供该日期的学期信息，请打开网页版查询。');
    }
    final termId = _text(selected['id']);
    if (termId.isEmpty) {
      throw const ClassroomRecordingException('课堂实录学期信息不完整，请打开网页版查询。');
    }
    final uri = Uri.parse('$_base/v1/myself/curriculum').replace(
      queryParameters: {
        'acteId': termId,
        'courBeginTime': from == null ? '' : _dateTime(from),
        'courEndTime': to == null ? '' : _dateTime(to),
        'page.pageIndex': '1',
        'page.pageSize': '1000',
      },
    );
    final body = await _get(uri, '课程列表');
    final records = _records(body, '课程列表');
    final lessons = records
        .map(ClassroomLesson.fromJson)
        .whereType<ClassroomLesson>()
        .toList(growable: false);
    if (records.isNotEmpty && lessons.isEmpty) {
      throw const ClassroomRecordingException('课堂实录课程时间或标识无法识别，请打开网页版查询。');
    }
    return lessons;
  }

  Future<List<ClassroomTeachingClass>> teachingClasses() async {
    final uri = Uri.parse('$_base/mobile/union/vod_live_new').replace(
      queryParameters: const {
        'orgaIds': '',
        'courTransferFlag': '',
        'labeIds': '',
        'page.pageIndex': '1',
        'page.pageSize': '100',
        'page.orders[0].asc': 'false',
        'page.orders[0].field': 'courBeginTime',
        'courStatus': '1',
      },
    );
    final records = _records(await _get(uri, '课程目录'), '课程目录');
    return records
        .map(ClassroomTeachingClass.fromJson)
        .whereType<ClassroomTeachingClass>()
        .toList(growable: false);
  }

  Future<List<ClassroomLesson>> teachingClassLessons(
    String teachingClassId,
  ) async {
    final id = teachingClassId.trim();
    if (id.isEmpty) return const [];
    final uri = Uri.parse('$_base/v1/subject_vod_list_new').replace(
      queryParameters: {
        'page.pageIndex': '1',
        'page.pageSize': '1000',
        'teclIds': id,
        'page.orders[0].asc': 'false',
        'page.orders[0].field': 'courBeginTime',
      },
    );
    final records = _records(await _get(uri, '课程选集'), '课程选集');
    final lessons = records
        .map(ClassroomLesson.fromJson)
        .whereType<ClassroomLesson>()
        .toList(growable: false);
    if (records.isNotEmpty && lessons.isEmpty) {
      throw const ClassroomRecordingException('课堂实录课程时间或标识无法识别，请打开网页版查询。');
    }
    return lessons;
  }

  Future<List<ClassroomLesson>> liveLessons({DateTime? now}) async {
    final uri = Uri.parse('$_base/v1/vod_live/t-1').replace(
      queryParameters: {
        'page.pageIndex': '1',
        'page.pageSize': '1000',
        'liveDay': '0',
        'page.orders[0].asc': '1',
        'page.orders[0].field': 'courBeginTime',
      },
    );
    final records = _records(
      await _get(uri, '直播列表'),
      '直播列表',
      formatError: '课堂实录直播列表格式异常，请重试。',
    );
    return records
        .map((raw) => ClassroomLesson.fromJson(raw, now: now))
        .whereType<ClassroomLesson>()
        .where((lesson) => lesson.isLive)
        .toList();
  }

  Future<List<ClassroomTranscriptLine>> transcript(String lessonId) async {
    if (lessonId.isEmpty) return const [];
    final uri = Uri.parse(
      '$_base/v1/course/ai/translate/${Uri.encodeComponent(lessonId)}',
    ).replace(queryParameters: {'useOriginal': 'false'});
    final body = await _get(uri, '字幕');
    final data = _optionalData(body, '字幕');
    if (data == null) return const [];
    final lines = data['afterAssemblyList'] ?? data['beforeAssemblyList'];
    if (lines is! List) {
      throw const ClassroomRecordingException('课堂实录字幕格式异常，请重试或打开网页版。');
    }
    return lines
        .map(ClassroomTranscriptLine.fromJson)
        .whereType<ClassroomTranscriptLine>()
        .toList(growable: false);
  }

  /// Read-only classroom slides. Seek times are whole seconds.
  Future<List<ClassroomPptSlide>> ppt(String lessonId) async {
    if (lessonId.isEmpty) return const [];
    final uri = Uri.parse(
      '$_base/v1/course/ai/ppt',
    ).replace(queryParameters: {'courseId': lessonId});
    final data = _optionalData(await _get(uri, 'PPT'), 'PPT');
    if (data == null) return const [];
    final records = data['docList'];
    if (records == null) return const [];
    if (records is! List) {
      throw const ClassroomRecordingException('课堂实录 PPT 格式异常，请重试或打开网页版。');
    }
    final slides = <ClassroomPptSlide>[];
    final seen = <int>{};
    for (var index = 0; index < records.length; index++) {
      final slide = ClassroomPptSlide.fromJson(
        records[index],
        fallbackId: index,
      );
      if (slide == null || !seen.add(slide.imageId)) continue;
      slides.add(slide);
    }
    if (records.isNotEmpty && slides.isEmpty) {
      throw const ClassroomRecordingException('课堂实录 PPT 数据无法识别，请打开网页版查询。');
    }
    slides.sort((a, b) {
      final bySeek = a.seekSecond.compareTo(b.seekSecond);
      return bySeek != 0 ? bySeek : a.imageId.compareTo(b.imageId);
    });
    return slides;
  }

  /// AI overview and mindmap for one recorded lesson. A null result means the
  /// platform has no generated summary yet; it is not a request failure.
  Future<ClassroomSummary?> summary(String lessonId) async {
    if (lessonId.isEmpty) return null;
    final uri = Uri.parse(
      '$_base/v1/course/ai/textSummary/${Uri.encodeComponent(lessonId)}',
    );
    final data = _optionalData(await _get(uri, 'AI 摘要'), 'AI 摘要');
    if (data == null) return null;
    final rawSummary = data['summary'];
    if (rawSummary != null && rawSummary is! Map) {
      throw const ClassroomRecordingException('课堂实录 AI 摘要格式异常，请重试或打开网页版。');
    }
    var fullOverview = '';
    var keyPoints = const <String>[];
    var sections = const <ClassroomSummarySection>[];
    if (rawSummary is Map) {
      final summary = Map<String, dynamic>.from(rawSummary);
      fullOverview = _text(summary['fullOverview']);
      keyPoints = _parseSummaryText(summary['keyPoints']);
      sections = _parseSummarySections(summary['documentSkims']);
    }
    return ClassroomSummary(
      fullOverview: fullOverview,
      keyPoints: keyPoints,
      sections: sections,
      mindmap: _parseMindmap(data['mindmap']),
    );
  }

  /// Per-course AI switches. `pptShow` and `courseSummaryShow` gate the slides
  /// and summary tabs. `translateShow` only controls translated captions and
  /// `transferShow` only controls real-time transcription, so neither hides the
  /// recorded transcript.
  Future<ClassroomAiCapabilities?> courseAiCapabilities(
    String lessonId,
  ) async {
    if (lessonId.isEmpty) return null;
    final data = _data(
      await _post(
        Uri.parse('$_base/v1/course/ai/getAiFunctionShow'),
        {'courseId': lessonId},
        'AI 功能开关',
      ),
      'AI 功能开关',
    );
    return ClassroomAiCapabilities(
      ppt: _flag(data['pptShow']),
      summary: _flag(data['courseSummaryShow']),
    );
  }

  /// Per-teaching-class AI switches. `offline_voice_transfer` is the recorded
  /// transcript, `ppt` the slides and `summary` the course summary.
  Future<ClassroomAiCapabilities?> classAiCapabilities(
    String teachingClassId,
  ) async {
    if (teachingClassId.isEmpty) return null;
    final data = _data(
      await _get(
        Uri.parse(
          '$_base/v1/tecl-ai-show-config/'
          '${Uri.encodeComponent(teachingClassId)}',
        ),
        'AI 展示配置',
      ),
      'AI 展示配置',
    );
    final configs = data['configList'];
    if (configs is! List) return null;
    final flags = <String, bool>{};
    for (final raw in configs) {
      if (raw is! Map) continue;
      final code = _text(raw['functionCode']);
      if (code.isEmpty) continue;
      flags[code] = _flag(raw['showFlag']);
    }
    if (flags.isEmpty) return null;
    return ClassroomAiCapabilities(
      transcript: flags['offline_voice_transfer'] ?? true,
      ppt: flags['ppt'] ?? true,
      summary: flags['summary'] ?? true,
    );
  }

  /// Fixed headers for replay and live media. Campus credentials stay in the
  /// classroom API session.
  static const mediaHeaders = <String, String>{
    'Origin': 'https://zlb.chd.edu.cn',
    'Referer': 'https://zlb.chd.edu.cn/',
  };

  /// Replay sources for one recorded lesson. The signed media URIs stay in
  /// memory; only local progress is persisted by the caller.
  Future<List<ClassroomPlaybackSource>> playbackSources(String lessonId) async {
    if (lessonId.isEmpty) return const [];
    Map<String, dynamic> prePlay;
    try {
      prePlay = _data(
        await _get(Uri.parse('$_base/v1/config/prePlayStatementInfo'), '播放前声明'),
        '播放前声明',
      );
    } catch (error, stackTrace) {
      // Compliance is fail-closed: without a verified statement the school
      // page keeps owning playback.
      AppLogger.error(error, stackTrace: stackTrace, context: '课堂实录读取播放前声明失败');
      throw const ClassroomPlaybackSchoolPageRequired('无法确认播放前声明，请打开网页版播放。');
    }
    final prePlayEnabled = prePlay['enable'];
    if (prePlayEnabled == true || prePlayEnabled == 1) {
      throw const ClassroomPlaybackSchoolPageRequired(
        '该课程需要先在网页中确认播放前声明，请打开网页版播放。',
      );
    }
    if (prePlayEnabled != false && prePlayEnabled != 0) {
      throw const ClassroomPlaybackSchoolPageRequired('无法确认播放前声明，请打开网页版播放。');
    }
    final data = _data(
      await _get(
        Uri.parse(
          '$_base/v1/course_vod_urls_new',
        ).replace(queryParameters: {'courseId': lessonId}),
        '回放资源',
      ),
      '回放资源',
    );
    final records = data['courseVodViewList'];
    if (records == null) return const [];
    if (records is! List) {
      throw const ClassroomRecordingException('课堂实录回放资源格式异常，请打开网页版查看。');
    }
    final sources = <ClassroomPlaybackSource>[];
    final seen = <int>{};
    for (final raw in records) {
      if (raw is! Map) continue;
      final map = Map<String, dynamic>.from(raw);
      final viewNumber = _integer(map['viewNum']);
      final vodId = _integer(map['vodId']);
      final uri = Uri.tryParse(_text(map['url']));
      if (viewNumber == null ||
          vodId == null ||
          uri == null ||
          !_isSchoolHttpsUrl(uri)) {
        continue;
      }
      if (!seen.add(vodId)) continue;
      final seconds = _integer(map['vodTime']);
      sources.add(
        ClassroomPlaybackSource(
          vodId: vodId,
          viewNumber: viewNumber,
          viewName: _classroomPlaybackViewNames[viewNumber] ?? '视角 $viewNumber',
          duration:
              seconds == null || seconds <= 0
                  ? Duration.zero
                  : Duration(seconds: seconds),
          uri: uri,
        ),
      );
    }
    if (records.isNotEmpty && sources.isEmpty) {
      throw const ClassroomRecordingException('课堂实录回放资源无法识别，请打开网页版查看。');
    }
    return sources;
  }

  /// Live channels for one course: HLS (3) by default, optionally FLV (2).
  /// Both use the existing native Android player. WebRTC (1) requires the web player.
  Future<List<ClassroomLiveSource>> liveSources(
    String lessonId, {
    DateTime? now,
    ClassroomLiveLink link = ClassroomLiveLink.hls,
  }) async {
    if (lessonId.isEmpty) return const [];
    final uri = Uri.parse('$_base/v1/course_vod_videoinfos').replace(
      queryParameters: {
        'courseId': lessonId,
        'playType': link == ClassroomLiveLink.hls ? '3' : '2',
      },
    );
    final data = _data(await _get(uri, '直播资源'), '直播资源');
    final liveStatus = _integer(data['lvcrLiveStatus']);
    final liveEnd = _integer(data['liveEndTime']);
    final current = (now ?? DateTime.now()).millisecondsSinceEpoch;
    if ((liveStatus != null && liveStatus == 0) ||
        (liveEnd != null && liveEnd > 0 && liveEnd <= current)) {
      throw const ClassroomLiveUnavailable('直播已结束，请查看回放。');
    }
    final records = data['courseDeviceViewDtoList'];
    if (records is! List) {
      throw const ClassroomRecordingException('课堂实录直播资源格式异常，请打开网页版。');
    }
    final sources = <ClassroomLiveSource>[];
    final seen = <int>{};
    for (final raw in records) {
      if (raw is! Map) continue;
      final map = Map<String, dynamic>.from(raw);
      final viewNumber = _integer(map['deviViewNum']);
      final parsed = Uri.tryParse(_text(map['chanNameMainPlayUrl']));
      final token = _text(map['mainTokenStr']);
      if (viewNumber == null ||
          parsed == null ||
          !_isSchoolHttpsUrl(parsed) ||
          !parsed.path.toLowerCase().endsWith(
            link == ClassroomLiveLink.hls ? '.m3u8' : '.flv',
          )) {
        continue;
      }
      final hasToken = parsed.query
          .split('&')
          .any((part) => part.split('=').first == 'account_token');
      if (!hasToken && token.isEmpty) continue;
      // Do not decode/re-encode the whole query: base64 tokens may contain
      // '+' and '=', and Uri.queryParameters would turn '+' into a space.
      final signed =
          hasToken
              ? parsed
              : Uri.parse(
                '${parsed.toString()}${parsed.hasQuery ? '&' : '?'}'
                'account_token=${Uri.encodeQueryComponent(token)}',
              );
      if (!seen.add(viewNumber)) continue;
      sources.add(
        ClassroomLiveSource(
          viewNumber: viewNumber,
          viewName: _classroomPlaybackViewNames[viewNumber] ?? '视角 $viewNumber',
          uri: signed,
        ),
      );
    }
    if (sources.isEmpty) {
      throw const ClassroomLiveUnavailable('暂无可播放直播画面，请打开网页版。');
    }
    return sources;
  }

  /// Live protocols the platform exposes, in native preference order.
  ///
  /// `mss_sdk_play_mode` maps first/second/last to WebRTC/FLV/HLS. WebRTC has
  /// no native player, so only HLS and FLV survive. An unreadable config keeps
  /// both native links rather than removing an option that may still work.
  Future<List<ClassroomLiveLink>> liveLinks() async {
    final response = await _get(
      Uri.parse('$_base/v1/mss_sdk_play_mode'),
      '播放线路配置',
    );
    _ensureOk(response, '播放线路配置');
    final raw = (response as Map)['data'];
    Map<String, dynamic>? config;
    if (raw is String && raw.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) config = Map<String, dynamic>.from(decoded);
      } on FormatException {
        config = null;
      }
    } else if (raw is Map) {
      config = Map<String, dynamic>.from(raw);
    }
    if (config == null) return ClassroomLiveLink.values;
    final ordered = <ClassroomLiveLink>[];
    for (final key in const ['first', 'second', 'last']) {
      final link = switch (_integer(config[key])) {
        2 => ClassroomLiveLink.flv,
        3 => ClassroomLiveLink.hls,
        _ => null,
      };
      if (link != null && !ordered.contains(link)) ordered.add(link);
    }
    if (ordered.isEmpty) return const [ClassroomLiveLink.hls];
    // HLS stays the documented default whenever the platform offers it.
    if (ordered.remove(ClassroomLiveLink.hls)) {
      ordered.insert(0, ClassroomLiveLink.hls);
    }
    return ordered;
  }

  static List<String> _parseSummaryText(Object? raw) {
    if (raw == null) return const [];
    if (raw is! List) {
      throw const ClassroomRecordingException('课堂实录 AI 摘要格式异常，请重试或打开网页版。');
    }
    final values = <String>[];
    for (final value in raw) {
      if (values.length >= _maxSummaryItems) break;
      final text = _text(value);
      if (text.isNotEmpty) values.add(text);
    }
    return values;
  }

  static List<ClassroomSummarySection> _parseSummarySections(Object? raw) {
    if (raw == null) return const [];
    if (raw is! List) {
      throw const ClassroomRecordingException('课堂实录 AI 摘要格式异常，请重试或打开网页版。');
    }
    final sections = <ClassroomSummarySection>[];
    for (final value in raw) {
      if (sections.length >= _maxSummaryItems) break;
      if (value is! Map) continue;
      final map = Map<String, dynamic>.from(value);
      final overview = _text(map['overview']);
      final content = _text(map['content']);
      if (overview.isEmpty && content.isEmpty) continue;
      sections.add(
        ClassroomSummarySection(
          overview: overview,
          content: content,
          seekSeconds: _parseSummarySeekSeconds(map['timeRanges']),
        ),
      );
    }
    return sections;
  }

  static List<ClassroomMindmapNode> _parseMindmap(Object? raw) {
    if (raw == null) return const [];
    if (raw is! Map) {
      throw const ClassroomRecordingException('课堂实录 AI 摘要格式异常，请重试或打开网页版。');
    }
    final nodes = raw['nodes'];
    if (nodes == null) return const [];
    if (nodes is! List) {
      throw const ClassroomRecordingException('课堂实录 AI 摘要格式异常，请重试或打开网页版。');
    }
    return _parseMindmapNodes(
      nodes,
      depth: 1,
      budget: _SummaryBudget(_maxSummaryNodes),
    );
  }

  static List<ClassroomMindmapNode> _parseMindmapNodes(
    List raw, {
    required int depth,
    required _SummaryBudget budget,
  }) {
    if (depth > _maxSummaryDepth || budget.remaining <= 0) return const [];
    final nodes = <ClassroomMindmapNode>[];
    for (final value in raw) {
      if (budget.remaining <= 0) break;
      if (value is! Map) continue;
      budget.remaining--;
      final map = Map<String, dynamic>.from(value);
      final label = _text(map['label']);
      final children = map['children'];
      final parsedChildren =
          children is List
              ? _parseMindmapNodes(children, depth: depth + 1, budget: budget)
              : const <ClassroomMindmapNode>[];
      if (label.isEmpty && parsedChildren.isEmpty) continue;
      nodes.add(
        ClassroomMindmapNode(
          label: label,
          seekSeconds: _parseSummarySeekSeconds(map['timeRanges']),
          children: parsedChildren,
        ),
      );
    }
    return nodes;
  }

  static List<int> _parseSummarySeekSeconds(Object? raw) {
    if (raw is! List) return const [];
    final seconds = <int>[];
    for (final value in raw) {
      if (seconds.length >= _maxSummaryItems) break;
      if (value is! Map) continue;
      final start = _integer(value['start']);
      final end = _integer(value['end']);
      if (start == null || end == null || start < 0 || end < start) continue;
      seconds.add(start);
    }
    return seconds..sort();
  }

  static Map<String, dynamic> _validateEnvelope(
    Object? response,
    String resource, {
    bool allowDataNotOk = false,
  }) {
    if (response is! Map) {
      throw ClassroomRecordingException('课堂实录$resource格式异常，请重试或打开网页版。');
    }
    final map = Map<String, dynamic>.from(response);
    final status = map['status'];
    if ((status != null && status != 200 && status != '200') ||
        map['ok'] == false ||
        (!allowDataNotOk && map['dataOk'] == false)) {
      throw ClassroomRecordingException(
        status == 401 || status == '401'
            ? '课堂实录登录状态未恢复，请打开网页版后重试。'
            : '课堂实录暂未允许读取$resource，请打开网页版确认。',
      );
    }
    return map;
  }

  static Map<String, dynamic>? _optionalData(
    Object? response,
    String resource,
  ) {
    final map = _validateEnvelope(response, resource, allowDataNotOk: true);
    // The platform reports an unfinished AI summary as dataOk=false with a
    // null data field. That is an empty state, not an authentication failure.
    if (map['dataOk'] == false) return null;
    final raw = map['data'];
    if (raw == null) return null;
    if (raw is! Map) {
      throw ClassroomRecordingException('课堂实录$resource格式异常，请重试或打开网页版。');
    }
    return Map<String, dynamic>.from(raw);
  }

  static Map<String, dynamic> _data(Object? response, String resource) {
    final map = _validateEnvelope(response, resource);
    final raw = map['data'];
    if (raw is Map) return Map<String, dynamic>.from(raw);
    final result = map['result'];
    if (result is Map) return Map<String, dynamic>.from(result);
    throw ClassroomRecordingException('课堂实录$resource格式异常，请重试或打开网页版。');
  }

  static List<dynamic> _records(
    Object? response,
    String resource, {
    String? formatError,
  }) {
    final map = _validateEnvelope(response, resource);
    final raw = map['data'] ?? map['result'];
    if (raw == null) return const [];
    if (raw is! Map) {
      throw ClassroomRecordingException(
        formatError ?? '课堂实录$resource格式异常，请重试或打开网页版。',
      );
    }
    final records = raw['records'];
    if (records == null) return const [];
    if (records is! List) {
      throw ClassroomRecordingException(
        formatError ?? '课堂实录$resource格式异常，请重试或打开网页版。',
      );
    }
    return records;
  }

  Future<Object?> _get(Uri uri, String resource) async {
    final loader = fetch;
    if (loader != null) return loader(uri);
    final response = await CampusSession.client(
      CampusServices.classroomRecording,
    ).request(
      'GET',
      uri.toString(),
      extraHeaders: const {'Accept': 'application/json, text/plain, */*'},
    );
    try {
      return jsonDecode(response.body);
    } on FormatException catch (_, stackTrace) {
      AppLogger.error(
        const FormatException('课堂实录响应非 JSON'),
        stackTrace: stackTrace,
        context: '课堂实录$resource返回非 JSON 响应',
      );
      throw ClassroomRecordingException(
        '课堂实录$resource返回了非 JSON 内容，请重试或打开网页版。',
      );
    }
  }

  Future<Object?> _post(Uri uri, Object body, String resource) async {
    final loader = post;
    if (loader != null) return loader(uri, body);
    if (fetch != null) {
      // A test seam that stubs GET must never escape to the real session.
      throw ClassroomRecordingException('课堂实录$resource不可用，请重试。');
    }
    final response = await CampusSession.client(
      CampusServices.classroomRecording,
    ).request(
      'POST',
      uri.toString(),
      body: body,
      contentType: ContentType.json,
      extraHeaders: const {'Accept': 'application/json, text/plain, */*'},
    );
    try {
      return jsonDecode(response.body);
    } on FormatException catch (_, stackTrace) {
      AppLogger.error(
        const FormatException('课堂实录响应非 JSON'),
        stackTrace: stackTrace,
        context: '课堂实录$resource返回非 JSON 响应',
      );
      throw ClassroomRecordingException(
        '课堂实录$resource返回了非 JSON 内容，请重试或打开网页版。',
      );
    }
  }

  static void _ensureOk(Object? response, String resource) {
    _validateEnvelope(response, resource);
  }

  static String _dateTime(DateTime value) =>
      '${value.year.toString().padLeft(4, '0')}-${value.month.toString().padLeft(2, '0')}-${value.day.toString().padLeft(2, '0')} '
      '${value.hour.toString().padLeft(2, '0')}:${value.minute.toString().padLeft(2, '0')}:${value.second.toString().padLeft(2, '0')}';
}
