import 'package:flutter/foundation.dart';

import '../../capabilities/east8_time.dart';
import '../auth_service.dart';
import '../focus_inbox.dart';
import '../host_auth_state.dart';
import '../privacy_agreement_service.dart';
import '../remote_feature_policy/feature_access_guard.dart';
import '../remote_feature_policy/remote_feature_policy_service.dart';
import 'zhihuishu_endpoints.dart';
import 'zhihuishu_focus_source.dart';

/// 将智慧树待办/考试提醒接入宿主「焦点」消息页的独立来源频道。
class ZhihuishuReminderSource implements FocusSource {
  ZhihuishuReminderSource({
    ZhihuishuFocusSource? source,
    bool Function()? isVisible,
    Listenable? revision,
  }) : _source = source ?? ZhihuishuFocusSource.instance,
       _isVisible = isVisible ?? _defaultIsVisible,
       revision =
           revision ??
           Listenable.merge([
             AuthService.identityRevisionNotifier,
             HostAuthState.snapshot,
             PrivacyAgreementService.revision,
             RemoteFeaturePolicyService.instance.revision,
           ]);

  final ZhihuishuFocusSource _source;
  final bool Function() _isVisible;

  static bool _defaultIsVisible() =>
      FeatureEntryVisibility.isVisibleById(ZhihuishuEndpoints.featureId);

  @override
  String get id => 'zhihuishu.reminders';

  @override
  String get label => '智慧树提醒';

  @override
  final Listenable revision;

  @override
  Future<FocusBatch> load({required bool force}) async {
    if (!_isVisible()) {
      return (status: FocusStatus.disabled, items: const <FocusMessage>[]);
    }
    final snapshot = await _source.load(force: force);
    if (snapshot == null) {
      return (status: FocusStatus.ready, items: const <FocusMessage>[]);
    }
    return (
      status: FocusStatus.ready,
      items: [
        for (final candidate in snapshot.items)
          _toMessage(candidate, snapshot.accountKey),
      ],
    );
  }

  FocusMessage _toMessage(
    ZhihuishuFocusCandidate candidate,
    String? accountKey,
  ) {
    final kind = candidate.isExam ? '考试' : '作业';
    final course = candidate.courseName.trim();
    final deadline = formatEast8DateTime(candidate.dueAt);
    return FocusMessage(
      id: accountKey == null ? candidate.id : '$accountKey:${candidate.id}',
      title: candidate.title,
      content: [
        if (course.isNotEmpty) course,
        '$kind · $deadline 截止',
      ].join(' · '),
      publishedAt: candidate.dueAt,
      expiresAt: candidate.dueAt,
    );
  }
}
