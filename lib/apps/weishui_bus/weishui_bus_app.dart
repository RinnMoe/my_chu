import 'package:flutter/material.dart';

import '../app.dart';
import 'weishui_bus_page.dart';

final weishuiBusApp = AppDefinition(
  requiresCampusAccount: false,
  metadata: AppMetadata(
    id: 'feature.weishui.bus',
    name: '渭水专线巴士',
    description: '查看北门、西南门至地铁口的计划发车时刻。',
    iconCodePoint: Icons.directions_bus_outlined.codePoint,
    category: AppCategory.life,
    developmentFlag: DevelopmentFlag.none,
  ),
  builder: (_) => const WeishuiBusPage(),
);
