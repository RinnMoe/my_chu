import 'package:flutter/foundation.dart';

import '../../apps/second_classroom/second_classroom_models.dart';
import '../focus_inbox.dart';
import '../privacy_agreement_service.dart';
import '../remote_feature_policy/feature_access_guard.dart';
import '../remote_feature_policy/remote_feature_policy_service.dart';
import 'second_classroom_focus_source.dart';

/// 将第二课堂已报名即将开始/进行中的活动接入宿主「焦点」消息页铃铛频道。
class SecondClassroomReminderSource implements FocusSource {
  SecondClassroomReminderSource({
    SecondClassroomFocusSource? source,
    bool Function()? isVisible,
    Listenable? revision,
  }) : _source = source ?? SecondClassroomFocusSource.instance,
       _isVisible = isVisible ?? _defaultIsVisible,
       revision =
           revision ??
           Listenable.merge([
             (source ?? SecondClassroomFocusSource.instance).revision,
             PrivacyAgreementService.revision,
             RemoteFeaturePolicyService.instance.revision,
           ]);

  final SecondClassroomFocusSource _source;
  final bool Function() _isVisible;

  static bool _defaultIsVisible() =>
      FeatureEntryVisibility.isVisibleById(
        SecondClassroomFocusSource.featureId,
      );

  @override
  String get id => 'second_classroom.reminders';

  @override
  String get label => '第二课堂提醒';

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
          _toMessage(candidate, snapshot.accountHint),
      ],
    );
  }

  FocusMessage _toMessage(
    SecondClassroomFocusCandidate candidate,
    String? accountHint,
  ) {
    final when = formatSecondClassroomTime(candidate.startTime);
    final statusText = candidate.isOngoing ? '进行中' : '$when 开始';
    final address = candidate.address.trim();
    return FocusMessage(
      id:
          accountHint == null
              ? 'second_classroom:${candidate.id}'
              : 'second_classroom:$accountHint:${candidate.id}',
      title: candidate.title,
      content: [
        statusText,
        if (address.isNotEmpty) address,
      ].join(' · '),
      publishedAt: candidate.startTime,
      expiresAt: candidate.endTime ?? candidate.startTime.add(const Duration(hours: 4)),
    );
  }
}
