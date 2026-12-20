import 'package:flutter/foundation.dart';

import '../cookie_domain_policy.dart';
import '../failure_details.dart';

enum ZhihuishuSection { courses, assignments, exams }

enum ZhihuishuCourseKind { smart, shared, flipped }

enum ZhihuishuTaskStatus { pending, returned, completed, needsCheck }

enum ZhihuishuExamMode { none, online, room, offline }

enum ZhihuishuFailure {
  privacyNotAccepted,
  notSignedIn,
  campusAuthExpired,
  unboundAccount,
  authentication,
  rateLimited,
  malformed,
  unavailable,
}

class ZhihuishuException implements Exception, ClassifiedFailure {
  const ZhihuishuException(this.kind, [this.overrideMessage]);

  final ZhihuishuFailure kind;
  final String? overrideMessage;

  @override
  FailureReason get failureReason => switch (kind) {
    ZhihuishuFailure.privacyNotAccepted => FailureReason.businessRejected,
    ZhihuishuFailure.notSignedIn => FailureReason.authentication,
    ZhihuishuFailure.campusAuthExpired => FailureReason.authentication,
    ZhihuishuFailure.unboundAccount => FailureReason.businessRejected,
    ZhihuishuFailure.authentication => FailureReason.authentication,
    ZhihuishuFailure.rateLimited => FailureReason.httpRateLimited,
    ZhihuishuFailure.malformed => FailureReason.malformedResponse,
    ZhihuishuFailure.unavailable => FailureReason.networkOrResponse,
  };

  String get message =>
      overrideMessage ??
      switch (kind) {
        ZhihuishuFailure.privacyNotAccepted => '请先同意用户协议后再使用智慧树。',
        ZhihuishuFailure.notSignedIn => '请先登录校园统一身份账号。',
        ZhihuishuFailure.campusAuthExpired => '校园统一身份已过期，请重新登录后重试。',
        ZhihuishuFailure.unboundAccount =>
          '当前校园账号尚未绑定智慧树学生身份，请先在智慧树网页版完成绑定。',
        ZhihuishuFailure.authentication => '智慧树登录态已失效，请刷新重试。',
        ZhihuishuFailure.rateLimited => '智慧树请求过于频繁，请稍后重试。',
        ZhihuishuFailure.malformed => '智慧树返回了无法识别的数据，请打开网页版查看。',
        ZhihuishuFailure.unavailable => '智慧树暂时无法连接，请稍后重试。',
      };

  @override
  String toString() => 'ZhihuishuException(${kind.name})';
}

@immutable
class ZhihuishuCourseItem {
  const ZhihuishuCourseItem({
    required this.id,
    required this.courseId,
    required this.kind,
    required this.name,
    this.classId = '',
    this.recruitId = '',
    this.className = '',
    this.teacherName = '',
    this.termOrStatusLabel = '',
    this.progressPercent,
    this.startAt,
    this.endAt,
    this.supportsTaskLists = true,
    this.canonicalUri,
    this.launchUri,
  });

  final String id;
  final String courseId;
  final String classId;
  final String recruitId;
  final ZhihuishuCourseKind kind;
  final String name;
  final String className;
  final String teacherName;
  final String termOrStatusLabel;
  final int? progressPercent;

  /// 绝对时间戳（UTC）。
  final DateTime? startAt;
  final DateTime? endAt;
  final bool supportsTaskLists;
  final Uri? canonicalUri;
  final Uri? launchUri;

  Uri? get effectiveUri => launchUri ?? canonicalUri;

  Map<String, dynamic> toJson() => {
    'id': id,
    'courseId': courseId,
    'classId': classId,
    'recruitId': recruitId,
    'kind': kind.name,
    'name': name,
    'className': className,
    'teacherName': teacherName,
    'termOrStatusLabel': termOrStatusLabel,
    'progressPercent': progressPercent,
    'startAt': startAt?.toUtc().toIso8601String(),
    'endAt': endAt?.toUtc().toIso8601String(),
    'supportsTaskLists': supportsTaskLists,
    'canonicalUri': canonicalUri?.toString(),
  };

  factory ZhihuishuCourseItem.fromJson(Map<String, dynamic> json) =>
      ZhihuishuCourseItem(
        id: json['id'] as String,
        courseId: json['courseId'] as String,
        classId: json['classId'] as String? ?? '',
        recruitId: json['recruitId'] as String? ?? '',
        kind: ZhihuishuCourseKind.values.byName(json['kind'] as String),
        name: json['name'] as String,
        className: json['className'] as String? ?? '',
        teacherName: json['teacherName'] as String? ?? '',
        termOrStatusLabel: json['termOrStatusLabel'] as String? ?? '',
        progressPercent: (json['progressPercent'] as num?)?.toInt(),
        startAt:
            json['startAt'] == null
                ? null
                : DateTime.parse(json['startAt'] as String),
        endAt:
            json['endAt'] == null
                ? null
                : DateTime.parse(json['endAt'] as String),
        supportsTaskLists: json['supportsTaskLists'] != false,
        canonicalUri:
            json['canonicalUri'] == null
                ? null
                : Uri.parse(json['canonicalUri'] as String),
      );
}

@immutable
class ZhihuishuTaskItem {
  const ZhihuishuTaskItem({
    required this.id,
    required this.taskId,
    required this.courseId,
    required this.courseKind,
    required this.courseName,
    required this.title,
    required this.isExam,
    required this.status,
    required this.rawStatusLabel,
    this.examId = '',
    this.classId = '',
    this.recruitId = '',
    this.kindLabel = '',
    this.startAt,
    this.dueAt,
    this.latestSubmitAt,
    this.peerReviewEndAt,
    this.score,
    this.totalScore,
    this.chapterLabel = '',
    this.problemNum,
    this.limitMinutes,
    this.remainCount,
    this.examMode = ZhihuishuExamMode.none,
    this.roomAddress = '',
    this.teacherName = '',
    this.supportsNativeDetail = false,
    this.canonicalUri,
    this.launchUri,
  });

  final String id;
  final String taskId;
  final String examId;
  final String courseId;
  final String classId;
  final String recruitId;
  final ZhihuishuCourseKind courseKind;
  final String courseName;
  final String title;
  final bool isExam;
  final ZhihuishuTaskStatus status;
  final String rawStatusLabel;
  final String kindLabel;
  final DateTime? startAt;
  final DateTime? dueAt;
  final DateTime? latestSubmitAt;
  final DateTime? peerReviewEndAt;
  final String? score;
  final String? totalScore;
  final String chapterLabel;
  final int? problemNum;
  final int? limitMinutes;
  final int? remainCount;
  final ZhihuishuExamMode examMode;
  final String roomAddress;
  final String teacherName;
  final bool supportsNativeDetail;
  final Uri? canonicalUri;
  final Uri? launchUri;

  Uri? get effectiveUri => launchUri ?? canonicalUri;

  bool get needsAction =>
      status == ZhihuishuTaskStatus.pending ||
      status == ZhihuishuTaskStatus.returned;

  Map<String, dynamic> toJson() => {
    'id': id,
    'taskId': taskId,
    'examId': examId,
    'courseId': courseId,
    'classId': classId,
    'recruitId': recruitId,
    'courseKind': courseKind.name,
    'courseName': courseName,
    'title': title,
    'isExam': isExam,
    'status': status.name,
    'rawStatusLabel': rawStatusLabel,
    'kindLabel': kindLabel,
    'startAt': startAt?.toUtc().toIso8601String(),
    'dueAt': dueAt?.toUtc().toIso8601String(),
    'latestSubmitAt': latestSubmitAt?.toUtc().toIso8601String(),
    'peerReviewEndAt': peerReviewEndAt?.toUtc().toIso8601String(),
    'score': score,
    'totalScore': totalScore,
    'chapterLabel': chapterLabel,
    'problemNum': problemNum,
    'limitMinutes': limitMinutes,
    'remainCount': remainCount,
    'examMode': examMode.name,
    'roomAddress': roomAddress,
    'teacherName': teacherName,
    'supportsNativeDetail': supportsNativeDetail,
    'canonicalUri': canonicalUri?.toString(),
  };

  factory ZhihuishuTaskItem.fromJson(Map<String, dynamic> json) =>
      ZhihuishuTaskItem(
        id: json['id'] as String,
        taskId: json['taskId'] as String,
        examId: json['examId'] as String? ?? '',
        courseId: json['courseId'] as String,
        classId: json['classId'] as String? ?? '',
        recruitId: json['recruitId'] as String? ?? '',
        courseKind: ZhihuishuCourseKind.values.byName(
          json['courseKind'] as String,
        ),
        courseName: json['courseName'] as String? ?? '',
        title: json['title'] as String,
        isExam: json['isExam'] == true,
        status: ZhihuishuTaskStatus.values.byName(json['status'] as String),
        rawStatusLabel: json['rawStatusLabel'] as String? ?? '',
        kindLabel: json['kindLabel'] as String? ?? '',
        startAt:
            json['startAt'] == null
                ? null
                : DateTime.parse(json['startAt'] as String),
        dueAt:
            json['dueAt'] == null
                ? null
                : DateTime.parse(json['dueAt'] as String),
        latestSubmitAt:
            json['latestSubmitAt'] == null
                ? null
                : DateTime.parse(json['latestSubmitAt'] as String),
        peerReviewEndAt:
            json['peerReviewEndAt'] == null
                ? null
                : DateTime.parse(json['peerReviewEndAt'] as String),
        score: json['score'] as String?,
        totalScore: json['totalScore'] as String?,
        chapterLabel: json['chapterLabel'] as String? ?? '',
        problemNum: (json['problemNum'] as num?)?.toInt(),
        limitMinutes: (json['limitMinutes'] as num?)?.toInt(),
        remainCount: (json['remainCount'] as num?)?.toInt(),
        examMode:
            json['examMode'] == null
                ? ZhihuishuExamMode.none
                : ZhihuishuExamMode.values.byName(json['examMode'] as String),
        roomAddress: json['roomAddress'] as String? ?? '',
        teacherName: json['teacherName'] as String? ?? '',
        supportsNativeDetail: json['supportsNativeDetail'] == true,
        canonicalUri:
            json['canonicalUri'] == null
                ? null
                : Uri.parse(json['canonicalUri'] as String),
      );
}

@immutable
class ZhihuishuHomeworkAttachment {
  const ZhihuishuHomeworkAttachment({
    required this.title,
    required this.url,
    this.fileType = '',
    this.sizeBytes,
    this.isStudentSubmission = false,
  });

  final String title;
  final Uri url;
  final String fileType;
  final int? sizeBytes;
  final bool isStudentSubmission;
}

@immutable
class ZhihuishuQuestionSummary {
  const ZhihuishuQuestionSummary({
    required this.groupTitle,
    required this.questionType,
    required this.stemText,
    this.scoreText,
  });

  final String groupTitle;
  final String questionType;
  final String stemText;
  final String? scoreText;
}

@immutable
class ZhihuishuHomeworkLink {
  const ZhihuishuHomeworkLink({required this.label, required this.uri});

  final String label;
  final Uri uri;
}

@immutable
class ZhihuishuHomeworkDetail {
  const ZhihuishuHomeworkDetail({
    required this.homeworkId,
    required this.courseId,
    required this.title,
    required this.courseName,
    required this.requirementText,
    this.links = const [],
    this.dueAt,
    this.scoreText,
    this.submitted = false,
    this.isPaperHomework = false,
    this.teacherAttachments = const [],
    this.studentAttachments = const [],
    this.questions = const [],
  });

  final String homeworkId;
  final String courseId;
  final String title;
  final String courseName;
  final String requirementText;
  final List<ZhihuishuHomeworkLink> links;
  final DateTime? dueAt;
  final String? scoreText;
  final bool submitted;
  final bool isPaperHomework;
  final List<ZhihuishuHomeworkAttachment> teacherAttachments;
  final List<ZhihuishuHomeworkAttachment> studentAttachments;
  final List<ZhihuishuQuestionSummary> questions;
}

@immutable
class ZhihuishuSectionPageData {
  const ZhihuishuSectionPageData({
    required this.section,
    required this.fetchedAt,
    this.courses = const [],
    this.tasks = const [],
    this.warnings = const [],
    this.isTruncated = false,
  });

  final ZhihuishuSection section;
  final DateTime fetchedAt;
  final List<ZhihuishuCourseItem> courses;
  final List<ZhihuishuTaskItem> tasks;
  final List<String> warnings;
  final bool isTruncated;

  bool get isEmpty =>
      section == ZhihuishuSection.courses ? courses.isEmpty : tasks.isEmpty;

  Map<String, dynamic> toJson() => {
    'schema': 1,
    'section': section.name,
    'fetchedAt': fetchedAt.toUtc().toIso8601String(),
    'courses': courses.map((c) => c.toJson()).toList(),
    'tasks': tasks.map((t) => t.toJson()).toList(),
    'warnings': warnings,
    'isTruncated': isTruncated,
  };

  factory ZhihuishuSectionPageData.fromJson(Map<String, dynamic> json) =>
      ZhihuishuSectionPageData(
        section: ZhihuishuSection.values.byName(json['section'] as String),
        fetchedAt: DateTime.parse(json['fetchedAt'] as String),
        courses: ((json['courses'] as List?) ?? const [])
            .map(
              (entry) => ZhihuishuCourseItem.fromJson(
                Map<String, dynamic>.from(entry as Map),
              ),
            )
            .toList(growable: false),
        tasks: ((json['tasks'] as List?) ?? const [])
            .map(
              (entry) => ZhihuishuTaskItem.fromJson(
                Map<String, dynamic>.from(entry as Map),
              ),
            )
            .toList(growable: false),
        warnings: ((json['warnings'] as List?) ?? const [])
            .map((e) => e.toString())
            .toList(growable: false),
        isTruncated: json['isTruncated'] == true,
      );
}

@immutable
class ZhihuishuSectionResult {
  const ZhihuishuSectionResult({this.data, this.fromCache = false, this.error});

  final ZhihuishuSectionPageData? data;
  final bool fromCache;
  final ZhihuishuException? error;
}

@immutable
class ZhihuishuCookie {
  const ZhihuishuCookie({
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
    if (!CookieDomainPolicy.domainMatches(
      host: uri.host,
      domain: domain,
      hostOnly: hostOnly,
    )) {
      return false;
    }
    final requestPath = uri.path.isEmpty ? '/' : uri.path;
    return CookieDomainPolicy.pathMatches(requestPath, path);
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

  factory ZhihuishuCookie.fromJson(Map<String, dynamic> json) =>
      ZhihuishuCookie(
        name: json['name'] as String,
        value: json['value'] as String,
        domain: json['domain'] as String,
        hostOnly: json['hostOnly'] == true,
        path: json['path'] as String? ?? '/',
        expires:
            json['expires'] == null
                ? null
                : DateTime.parse(json['expires'] as String),
        secure: json['secure'] == true,
        httpOnly: json['httpOnly'] == true,
      );
}
