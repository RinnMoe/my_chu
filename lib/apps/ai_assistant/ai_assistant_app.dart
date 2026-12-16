import 'package:flutter/material.dart';

import '../app.dart';
import '../yui_query_catalog.dart';
import '../../capabilities/chat_demo/chat_demo_brand.dart';
import '../../capabilities/chat_demo/chat_demo_page.dart';
import 'ai_assistant_account.dart';

/// 问 Yui 的对话界面由随包 chat-demo 提供。
final AppDefinition aiAssistantApp = AppDefinition(
  requiresCampusAccount: false,
  metadata: AppMetadata(
    id: aiAssistantFeatureId,
    name: askYuiName,
    description: '校园问答、学习辅导与日常助手。',
    iconCodePoint: Icons.auto_awesome_outlined.codePoint,
    category: AppCategory.life,
    developmentFlag: DevelopmentFlag.beta,
    BETA_DES: '问 Yui 是基于 Deepseek 开发的AI助手，目前还在早期开发阶段。',
    defaultPinned: false,
  ),
  builder: (_) => ChatDemoPage(queries: builtInYuiQueries),
  account: DeepSeekAccountProvider(queries: builtInYuiQueries),
);
