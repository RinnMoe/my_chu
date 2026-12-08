import 'package:flutter/material.dart';

import '../app.dart';
import 'mail_account.dart';
import 'mail_page.dart';

const mailAppId = 'feature.mail';

final mailApp = AppDefinition(
  requiresCampusAccount: false,
  metadata: AppMetadata(
    id: mailAppId,
    name: '校园邮箱',
    description: '收发校园邮件',
    iconCodePoint: Icons.mail_outline.codePoint,
    category: AppCategory.campus,
    developmentFlag: DevelopmentFlag.beta,
    BETA_DES: '校园邮箱通过 IMAP/SMTP 直连网易企业邮箱服务器，不经任何第三方中转；'
        '密码与邮件内容仅保存在本机。',
  ),
  builder: (_) => const MailPage(),
  account: MailAccountProvider(),
);
