import 'dart:convert';

import 'second_classroom_adapter.dart';

enum SecondClassroomApiEndpoint {
  token('POST', 'token'),
  myInfo('GET', 'student/user/my-info'),
  publicActivities('GET', 'page/activity/list'),
  myActivities('GET', 'activity/my-list'),
  activityDetail('GET', 'activity/detail/participant'),
  departments('GET', 'organization/department'),
  notices('GET', 'activity/noticeList');

  const SecondClassroomApiEndpoint(this.method, this.path);

  final String method;
  final String path;
}

/// 已序列化的请求描述。只描述路径、参数与表单体，不携带任何认证信息。
class SecondClassroomRequestSpec {
  const SecondClassroomRequestSpec({
    required this.endpoint,
    required this.uri,
    this.body,
    this.headers = const {'Accept': 'application/json'},
  });

  final SecondClassroomApiEndpoint endpoint;
  final Uri uri;
  final String? body;
  final Map<String, String> headers;

  String get method => endpoint.method;
}

/// 第二课堂接口请求描述器。
///
/// 所有参数按契约封装为名为 `params` 的 JSON 字符串：GET 放查询串，
/// POST 走 `application/x-www-form-urlencoded` 表单体。`Authorization`
/// 等凭证头由宿主能力添加，本层不发送网络请求、不持有凭证。
class SecondClassroomApi {
  const SecondClassroomApi._();

  static SecondClassroomRequestSpec get(
    SecondClassroomApiEndpoint endpoint, {
    Map<String, Object?>? params,
  }) {
    assert(endpoint.method == 'GET');
    final base = Uri.parse('$secondClassroomApiBase${endpoint.path}');
    final uri =
        params == null || params.isEmpty
            ? base
            : base.replace(queryParameters: {'params': jsonEncode(params)});
    return SecondClassroomRequestSpec(endpoint: endpoint, uri: uri);
  }

  static SecondClassroomRequestSpec postForm(
    SecondClassroomApiEndpoint endpoint,
    Map<String, Object?> params,
  ) {
    assert(endpoint.method == 'POST');
    final encoded = Uri.encodeQueryComponent(jsonEncode(params));
    return SecondClassroomRequestSpec(
      endpoint: endpoint,
      uri: Uri.parse('$secondClassroomApiBase${endpoint.path}'),
      body: 'params=$encoded',
      headers: const {
        'Accept': 'application/json',
        'Content-Type': 'application/x-www-form-urlencoded',
      },
    );
  }

  /// 登录换票请求。仅由宿主能力在显式登录或凭据续期时调用，业务层不持有凭据。
  static SecondClassroomRequestSpec token({
    required String code,
    required String password,
    String schoolCode = secondClassroomSchoolCode,
    String openId = '',
  }) => postForm(SecondClassroomApiEndpoint.token, {
    'schoolCode': schoolCode,
    'code': code,
    'password': password,
    'openId': openId,
  });

  /// 当前用户。限制匹配所需字段由该接口提供。
  static SecondClassroomRequestSpec myInfo() =>
      get(SecondClassroomApiEndpoint.myInfo);

  static Map<String, Object?> publicActivityParams({
    int pageNum = 1,
    int pageSize = secondClassroomPageSize,
    String search = '',
    int sortType = 2,
    int activityTime = 0,
    int classifyId = 0,
    String status = '4,5,6,7',
    int level = 0,
    String organizationName = '',
    String fieldType = 'activity_iseErollment',
    String keyWord = 'switch',
  }) => {
    'search': search,
    'sortType': sortType,
    'activityTime': activityTime,
    'classifyId': classifyId,
    'status': status,
    'level': level,
    'organizationName': organizationName,
    'fieldType': fieldType,
    'keyWord': keyWord,
    'pageNum': pageNum,
    'pageSize': pageSize,
  };

  static SecondClassroomRequestSpec publicActivities({
    int pageNum = 1,
    int pageSize = secondClassroomPageSize,
    String search = '',
    int sortType = 2,
    int activityTime = 0,
    int classifyId = 0,
    String status = '4,5,6,7',
    int level = 0,
    String organizationName = '',
    String fieldType = 'activity_iseErollment',
    String keyWord = 'switch',
  }) => get(
    SecondClassroomApiEndpoint.publicActivities,
    params: publicActivityParams(
      pageNum: pageNum,
      pageSize: pageSize,
      search: search,
      sortType: sortType,
      activityTime: activityTime,
      classifyId: classifyId,
      status: status,
      level: level,
      organizationName: organizationName,
      fieldType: fieldType,
      keyWord: keyWord,
    ),
  );

  static Map<String, Object?> myActivityParams({
    int pageNum = 1,
    int pageSize = secondClassroomPageSize,
    String search = '',
    String applyStatus = '',
    int classifyId = 0,
    int activityTime = 0,
    String status = '1,3,4,5,6,7,8,9,10,11,12',
  }) => {
    'search': search,
    'applyStatus': applyStatus,
    'classifyId': classifyId,
    'activityTime': activityTime,
    'status': status,
    'pageNum': pageNum,
    'pageSize': pageSize,
  };

  static SecondClassroomRequestSpec myActivities({
    int pageNum = 1,
    int pageSize = secondClassroomPageSize,
    String search = '',
    String applyStatus = '',
    int classifyId = 0,
    int activityTime = 0,
    String status = '1,3,4,5,6,7,8,9,10,11,12',
  }) => get(
    SecondClassroomApiEndpoint.myActivities,
    params: myActivityParams(
      pageNum: pageNum,
      pageSize: pageSize,
      search: search,
      applyStatus: applyStatus,
      classifyId: classifyId,
      activityTime: activityTime,
      status: status,
    ),
  );

  static SecondClassroomRequestSpec activityDetail(Object id) =>
      get(SecondClassroomApiEndpoint.activityDetail, params: {'id': id});

  static SecondClassroomRequestSpec departments({
    String nature = '1,2,3,4,7,19',
  }) => get(SecondClassroomApiEndpoint.departments, params: {'nature': nature});

  static SecondClassroomRequestSpec notices({
    required Object activityId,
    int pageNum = 1,
    int pageSize = secondClassroomPageSize,
  }) => get(
    SecondClassroomApiEndpoint.notices,
    params: {
      'activityId': activityId,
      'pageNum': pageNum,
      'pageSize': pageSize,
    },
  );
}
