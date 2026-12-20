/// 声明学习通官方域名与允许边界。
///
/// 仅用于学习通独立账号请求与 WebView 校验，不扩展校园统一身份认证域信任。
class ChaoxingEndpoints {
  const ChaoxingEndpoints._();

  static const String featureId = 'feature.chaoxing';

  static final Uri courses = Uri.https(
    'mooc1-api.chaoxing.com',
    '/mycourse/backclazzdata',
    const {'view': 'json'},
  );
  static final Uri assignments = Uri.https(
    'mooc1-api.chaoxing.com',
    '/mooc-ans/work/stu-work',
  );
  static final Uri exams = Uri.https(
    'mooc1-api.chaoxing.com',
    '/exam-ans/exam/phone/examcode',
  );
  static final Uri notices = Uri.https(
    'notice.chaoxing.com',
    '/pc/notice/getNoticeList',
  );
  static final Uri profile = Uri.https('i.chaoxing.com', '/base');
  static final Uri login = Uri.https('passport2.chaoxing.com', '/login', const {
    'newversion': 'true',
    'refer': 'https://i.chaoxing.com/',
  });

  static Uri noticeDetail(String id) => Uri.https(
    'notice.chaoxing.com',
    '/pc/notice/$id/getNoticeDetail',
    const {'sendTag': '0'},
  );

  static final List<Uri> cookieHarvestUris = List<Uri>.unmodifiable([
    login,
    Uri.https('i.chaoxing.com', '/'),
    courses,
    assignments,
    exams,
    notices,
    Uri.https('mooc1.chaoxing.com', '/'),
  ]);

  static const Map<String, List<String>> apiPaths = <String, List<String>>{
    'mooc1-api.chaoxing.com': [
      '/mycourse/backclazzdata',
      '/mooc-ans/work',
      '/exam-ans/exam/phone',
    ],
    'mooc1.chaoxing.com': [
      '/mooc2-ans/mycourse',
      '/mycourse',
      '/mooc-ans/work',
      '/exam-ans/exam/phone',
    ],
    'notice.chaoxing.com': ['/pc/notice'],
    'i.chaoxing.com': ['/base'],
  };

  /// API HTTP 请求必须匹配声明主机与允许路径前缀。
  static bool allowsApiUri(Uri uri) {
    if (!_isHttpsWithoutUserInfo(uri)) return false;
    final prefixes = apiPaths[uri.host.toLowerCase()];
    if (prefixes == null) return false;
    return prefixes.any(
      (prefix) => uri.path == prefix || uri.path.startsWith('$prefix/'),
    );
  }

  /// 详情 WebView 允许访问 `*.chaoxing.com` HTTPS 页面。
  static bool allowsDetailUri(Uri uri) {
    if (!_isHttpsWithoutUserInfo(uri)) return false;
    final host = uri.host.toLowerCase();
    return host == 'chaoxing.com' || host.endsWith('.chaoxing.com');
  }

  /// 登录 WebView 允许学校 SSO/CAS 及验证码等 HTTPS 页面跳转。
  static bool allowsLoginUri(Uri uri) =>
      uri.scheme == 'https' && uri.userInfo.isEmpty && uri.host.isNotEmpty;

  static bool _isHttpsWithoutUserInfo(Uri uri) =>
      uri.scheme == 'https' &&
      uri.port == 443 &&
      uri.userInfo.isEmpty &&
      uri.host.isNotEmpty;
}
