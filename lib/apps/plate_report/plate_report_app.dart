import 'package:flutter/material.dart';

import '../app.dart';
import 'plate_report_page.dart';

final plateReportApp = AppDefinition(
  requiresCampusAccount: false,
  metadata: AppMetadata(
    id: 'feature.plate.report',
    name: '违规车牌登记',
    description: '登记与查询校园违规车牌',
    iconCodePoint: Icons.assignment_late_outlined.codePoint,
    category: AppCategory.life,
    developmentFlag: DevelopmentFlag.none,
    defaultPinned: false,
    showInNavigation: false,
  ),
  builder: (_) => const PlateReportPage(),
);
