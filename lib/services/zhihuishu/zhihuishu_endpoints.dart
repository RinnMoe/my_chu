/// 智慧树平台稳定标识、API 端点、官网入口与受限域名策略。
class ZhihuishuEndpoints {
  const ZhihuishuEndpoints._();

  static const featureId = 'feature.zhihuishu';
  static const defaultSchoolId = '1165';

  // ── 统一身份 CAS 换票链路 ──────────────────────────────────────────────────

  static const _onlineGoLoginUrl =
      'https://onlineservice-api.zhihuishu.com/gateway/f/v1/login/gologin';
  static final String _polymasSsoTarget =
      'https://cloudapi.polymas.com/oauth/login/ssoLogin'
      '?redirect=${Uri.encodeComponent(_onlineGoLoginUrl)}';

  static final Uri casAuthorizeUri = Uri.parse(
    'https://zhsoc.zhihuishu.com/api/authorize'
    '?source=chd&targetUrl=${Uri.encodeComponent(_polymasSsoTarget)}',
  );

  static Uri userCacheUri(String cacheId) =>
      Uri.https('user.zhihuishu.com', '/zhsuser/user/cache/$cacheId');

  static Uri skipSetUri(String cacheId) =>
      Uri.https('user.zhihuishu.com', '/zhsuser/login/code/skipSet/$cacheId');

  static Uri selectSchoolUri(String cacheId, String schoolId) => Uri.https(
    'user.zhihuishu.com',
    '/zhsuser/login/selectSchool/$cacheId',
    {'schoolId': schoolId},
  );

  static Uri passportLoginUri(String pwd, Uri service) => Uri.https(
    'passport.zhihuishu.com',
    '/login',
    {'pwd': pwd, 'service': service.toString()},
  );

  static Uri passportCasLoginUri(Uri service) => Uri.https(
    'passport.zhihuishu.com',
    '/cas/login',
    {'service': service.toString()},
  );

  static final Uri onlineServiceGoLoginUri = Uri.parse(_onlineGoLoginUrl);

  static Uri loginUserInfoUri(int ms) => Uri.https(
    'onlineservice-api.zhihuishu.com',
    '/gateway/f/v1/login/getLoginUserInfo',
    {'time': '$ms'},
  );

  static Uri keyHandshakeUri(String encryptedUid) => Uri.https(
    'appcomm-user.zhihuishu.com',
    '/app-commserv-user/c/has',
    {'uid': encryptedUid},
  );

  // ── 课程目录接口 ──────────────────────────────────────────────────────────

  static final Uri smartCourseListUri = Uri.parse(
    'https://onlineservice-api.zhihuishu.com/gateway/t/v1/student/queryStudentAICourseList',
  );

  static final Uri shareCourseListUri = Uri.parse(
    'https://onlineservice-api.zhihuishu.com/gateway/t/v1/student/course/share/queryShareCourseInfo',
  );

  static final Uri flippedCourseListUri = Uri.parse(
    'https://hike-teaching-api.zhihuishu.com/gateway/t/v1/student/online/course/getCourseList',
  );

  // ── 作业与考试接口 ────────────────────────────────────────────────────────

  static final Uri smartTaskListApiUri = Uri.parse(
    'https://kg-run-student.zhihuishu.com/student/gateway/t/task/taskList',
  );

  static final Uri smartExamTodoTasksUri = Uri.parse(
    'https://kg-ai-run.zhihuishu.com/run/gateway/t/stu/task/v2/get-exam-todo-tasks',
  );

  static final Uri shareHomeworkUri = Uri.parse(
    'https://studentexam-api.zhihuishu.com/studentExam/gateway/t/v1/student/getStudentHomework',
  );

  static final Uri shareExamTypeUri = Uri.parse(
    'https://taurusexam-api.zhihuishu.com/taurusExam/gateway/t/v1/exam/getExamType',
  );

  static final Uri shareFinalExamUri = Uri.parse(
    'https://taurusexam-api.zhihuishu.com/taurusExam/gateway/t/v1/student/getStudentFinalExam',
  );

  static final Uri shareRoomExamUri = Uri.parse(
    'https://taurusexam-api.zhihuishu.com/taurusExam/gateway/t/v1/student/getStudentRoomExam',
  );

  static final Uri shareOfflineExamUri = Uri.parse(
    'https://taurusexam-api.zhihuishu.com/taurusExam/gateway/t/v1/student/getStudentOfflineExam',
  );

  static final Uri noCommitExamUri = Uri.parse(
    'https://onlineservice-api.zhihuishu.com/gateway/t/v1/student/getStudentNoCommitExam',
  );

  static final Uri importantReminderListUri = Uri.parse(
    'https://hike-examstu.zhihuishu.com/zhsathome/homework/findImportantReminderList',
  );

  static final Uri flippedHomeworkListUri = Uri.parse(
    'https://hiexam-server.zhihuishu.com/zhsathome/homeworkUser/List',
  );

  static final Uri flippedExamListUri = Uri.parse(
    'https://hike-examstu.zhihuishu.com/zhsathome/examStu/List',
  );

  // ── 原生作业详情三接口 ────────────────────────────────────────────────────

  static final Uri homeworkDetailInfoUri = Uri.parse(
    'https://hiexam-server.zhihuishu.com/zhsathome/homeworkUserDir/Info',
  );

  static final Uri homeworkDetailDirUri = Uri.parse(
    'https://hiexam-server.zhihuishu.com/zhsathome/homeworkDir/homeworkDirGet2',
  );

  static final Uri homeworkDetailPaperUri = Uri.parse(
    'https://hiexam-server.zhihuishu.com/zhsathome/homeworkUserPaper/getDetailList',
  );

  // ── 官网页面与受限白名单 ──────────────────────────────────────────────────

  static final Uri onlineWebHomeUri = Uri.parse(
    'https://onlineweb.zhihuishu.com/',
  );

  static const String onlineWebReferer = 'https://onlineweb.zhihuishu.com/';
  static const String aiWebReferer =
      'https://ai-smart-course-student-pro.zhihuishu.com/';
  static const String aiWebOrigin =
      'https://ai-smart-course-student-pro.zhihuishu.com';
  static const String examWebReferer =
      'https://onlineexamh5new.zhihuishu.com/stuExamWeb.html';
  static const String shareStudyReferer = 'https://studyh5.zhihuishu.com/';
  static const String flipExamDocumentReferer =
      'https://hiexam.zhihuishu.com/atHomeworkExam/';

  static Uri smartCourseUri(String courseId, String classId) => Uri.https(
    'ai-smart-course-student-pro.zhihuishu.com',
    '/singleCourse/knowledgeStudy/$courseId/$classId',
  );

  static Uri smartTaskListUri(
    String courseId,
    String classId, {
    required bool isExam,
    required String taskId,
  }) => Uri.https(
    'ai-smart-course-student-pro.zhihuishu.com',
    '/singleCourse/taskAndExam/$courseId/$classId',
    {'taskType': isExam ? '2' : '1', 'taskId': taskId},
  );

  static Uri? shareHomeworkDetailUri({
    required String courseId,
    required String recruitId,
    required String studentTaskId,
    required String examId,
    required int meetCourseType,
    required bool submitted,
  }) {
    if (meetCourseType != 0 && meetCourseType != 1) return null;
    if (submitted) {
      return Uri.https(
        'onlineexamh5new.zhihuishu.com',
        '/stuExamWeb.html',
        const {},
      ).replace(
        fragment:
            '/webExamList/doHomework/$courseId/$recruitId'
            '?id=$studentTaskId&examId=$examId&type=2',
      );
    }
    return Uri.https(
      'onlineexamh5new.zhihuishu.com',
      '/stuExamWeb.html',
    ).replace(
      fragment:
          '/webExamList/dohomework/$recruitId/$courseId'
          '?studentExamId=$studentTaskId&examId=$examId',
    );
  }

  static bool allowsDetailUri(Uri uri) {
    if (uri.scheme.toLowerCase() != 'https') return false;
    final host = uri.host.toLowerCase();
    return host == 'zhihuishu.com' ||
        host.endsWith('.zhihuishu.com') ||
        host == 'cloudapi.polymas.com';
  }

  static const Set<String> _sensitiveQueryKeys = <String>{
    'ticket',
    'pwd',
    'enc',
    'secretstr',
    'token',
    'auth',
  };

  /// 剥离敏感查询参数，仅保留适合落盘缓存的脱敏 URI。
  static Uri? sanitizeCanonicalUri(Uri? uri) {
    if (uri == null) return null;
    if (uri.queryParameters.isEmpty) return uri;
    final filtered = <String, List<String>>{};
    for (final entry in uri.queryParametersAll.entries) {
      if (_sensitiveQueryKeys.contains(entry.key.toLowerCase())) continue;
      filtered[entry.key] = entry.value;
    }
    if (filtered.isEmpty) {
      return Uri(
        scheme: uri.scheme,
        userInfo: uri.userInfo.isEmpty ? null : uri.userInfo,
        host: uri.host.isEmpty ? null : uri.host,
        port: uri.hasPort ? uri.port : null,
        path: uri.path,
        fragment: uri.hasFragment ? uri.fragment : null,
      );
    }
    return uri.replace(queryParameters: filtered);
  }
}
