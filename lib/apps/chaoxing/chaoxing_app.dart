import 'package:flutter/material.dart';

import '../../services/chaoxing/chaoxing_endpoints.dart';
import '../app.dart';
import 'chaoxing_account.dart';
import 'chaoxing_page.dart';

final chaoxingApp = AppDefinition(
  requiresCampusAccount: false,
  metadata: AppMetadata(
    id: ChaoxingEndpoints.featureId,
    name: '学习通',
    description: '查看超星课程、作业、考试与通知。',
    iconCodePoint: Icons.auto_stories_outlined.codePoint,
    category: AppCategory.learning,
    developmentFlag: DevelopmentFlag.beta,
  ),
  builder: (_) => const ChaoxingPage(),
  account: ChaoxingAccountProvider(),
);
