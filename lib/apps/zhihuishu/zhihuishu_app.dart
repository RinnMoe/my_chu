import 'package:flutter/material.dart';

import '../../services/zhihuishu/zhihuishu_endpoints.dart';
import '../app.dart';
import 'zhihuishu_page.dart';

final zhihuishuApp = AppDefinition(
  metadata: AppMetadata(
    id: ZhihuishuEndpoints.featureId,
    name: '智慧树',
    description: '查看智慧树课程、作业与考试。',
    iconCodePoint: Icons.park_outlined.codePoint,
    category: AppCategory.learning,
    developmentFlag: DevelopmentFlag.beta,
  ),
  builder: (_) => const ZhihuishuPage(),
);
