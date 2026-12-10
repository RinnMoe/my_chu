import 'package:flutter/material.dart';

import '../app.dart';
import 'course_space_page.dart';

const courseSpaceAppId = 'feature.course.space';

/// 课程空间（BETA）：汇总当前学期课程并进入对应课程记录。
final courseSpaceApp = AppDefinition(
  retainsGuestShell: true,
  metadata: AppMetadata(
    id: courseSpaceAppId,
    name: '课程空间',
    description: '汇总课程记录与笔记。',
    iconCodePoint: Icons.auto_stories_outlined.codePoint,
    category: AppCategory.learning,
    developmentFlag: DevelopmentFlag.beta,
    BETA_DES: '课程空间仍在开发中，部分功能可能缺失或不完善。',
  ),
  builder: (_) => const CourseSpacePage(),
);
