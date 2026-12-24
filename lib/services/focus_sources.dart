import 'package:flutter/foundation.dart';

import 'app_content/app_content_service.dart';
import 'focus_inbox.dart';
import 'second_classroom/second_classroom_reminder_source.dart';
import 'zhihuishu/zhihuishu_reminder_source.dart';

/// 铃铛消息源在此静态注册，独立于首页摘要候选。
final focusInbox = FocusInbox([
  AnnouncementSource(AppContentService.shared),
  ZhihuishuReminderSource(),
  SecondClassroomReminderSource(),
]);

class AnnouncementSource implements FocusSource {
  AnnouncementSource(this.service);
  final AppContentService service;
  @override
  Listenable get revision => service.announcementRevision;
  @override
  String get id => 'app.announcements';
  @override
  String get label => '应用公告';

  @override
  Future<FocusBatch> load({required bool force}) async {
    final result = await service.loadAnnouncementResult(force: force);
    return (
      status: switch (result.status) {
        AnnouncementStatus.ready => FocusStatus.ready,
        AnnouncementStatus.failed => FocusStatus.failed,
        AnnouncementStatus.disabled => FocusStatus.disabled,
      },
      items: [
        for (final item in result.items)
          FocusMessage(
            id: item.id,
            title: item.title,
            content: item.content,
            publishedAt: item.publishedAt,
            expiresAt: item.expiresAt,
          ),
      ],
    );
  }
}
