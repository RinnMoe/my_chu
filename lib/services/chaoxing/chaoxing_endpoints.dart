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
  static final Uri librarySeatBase = Uri.https('reserve.chaoxing.com', '/');
  static final Uri librarySeatFrontPath = Uri.https(
    'reserve.chaoxing.com',
    '/front/apps/seatengine/index',
  );
  static final Uri librarySeatDataPath = Uri.https(
    'reserve.chaoxing.com',
    '/data/apps/seatengine/index',
  );
  static final Uri libraryShortReservation = Uri.https(
    'reserve.chaoxing.com',
    '/front/apps/seatengine/index',
    const {'seatId': '4306'},
  );
  static final Uri libraryLongReservation = Uri.https(
    'reserve.chaoxing.com',
    '/front/apps/seatengine/index',
    const {'seatId': '4314'},
  );
  static const Map<int, String> _librarySeatIdEnc = <int, String>{
    4306: 'b614b807a049ce8c',
    4314: '501541cfa57b2551',
  };

  /// 预约首页只读数据接口；[seatId] 必须是已声明的短约或长约应用。
  static Uri librarySeatIndex(int seatId) {
    final seatIdEnc = _librarySeatIdEnc[seatId];
    if (seatIdEnc == null) {
      throw ArgumentError.value(seatId, 'seatId');
    }
    return Uri.https('reserve.chaoxing.com', '/data/apps/seatengine/index', {
      'seatId': '$seatId',
      'seatIdEnc': seatIdEnc,
    });
  }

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
    // 预约页会在首次进入时签发 JSESSIONID/oa_* 等预约域 Cookie；纳入
    // 清理由宿主在每次打开、切号、退出登录和重新登录前移除旧状态。
    librarySeatBase,
  ]);

  /// 清理宿主浏览器学习通 Cookie 时读取的端点清单。
  ///
  /// 除登录采集端点外，额外包含预约域页面与数据路径，避免 Android CookieManager
  /// 按路径匹配时漏清 `/front/...` 或 `/data/...` 等路径限定 Cookie。
  static final List<Uri> cookieClearUris = List<Uri>.unmodifiable([
    ...cookieHarvestUris,
    librarySeatFrontPath,
    librarySeatDataPath,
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
    // 仅允许预约首页引导与只读首页数据；submit/cancel 等写接口不进入白名单。
    'reserve.chaoxing.com': [
      '/front/apps/seatengine/index',
      '/data/apps/seatengine/index',
    ],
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
