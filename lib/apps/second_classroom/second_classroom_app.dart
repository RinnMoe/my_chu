import 'package:flutter/material.dart';

import '../app.dart';
import 'second_classroom_account_provider.dart';
import 'second_classroom_page.dart';

/// 第二课堂：课外活动浏览、详情、限制校验与公告查询。
///
/// 站点未接入统一身份认证（CAS），使用独立账号通过官方 API 直接访问；
/// 凭据与 access_token 由宿主 [SecondClassroomAccountCapability] 隔离持有。
/// 报名/签到等写操作通过官网 WebView 办理；已登录且隐私协议允许时由宿主
/// 同源播种会话，未登录、协议不允许或脚本不可用时降级为手动登录。
final secondClassroomApp = AppDefinition(
  requiresCampusAccount: false,
  metadata: AppMetadata(
    id: 'feature.second.classroom',
    name: '第二课堂',
    description: '浏览第二课堂活动与公告。',
    iconCodePoint: Icons.volunteer_activism_outlined.codePoint,
    category: AppCategory.learning,
    developmentFlag: DevelopmentFlag.none,
  ),
  builder: (_) => const SecondClassroomPage(),
  account: SecondClassroomAccountProvider(),
);
