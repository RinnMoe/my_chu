import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:html/parser.dart' as html_parser;
import 'package:url_launcher/url_launcher.dart';

import '../../capabilities/east8_time.dart';
import '../../capabilities/qq_group_join_capability.dart';
import '../../capabilities/second_classroom_account_capability.dart';
import '../../services/logging/logger.dart';
import '../../widgets/adaptive_feedback.dart';
import '../../widgets/compact_badge.dart';
import 'second_classroom_adapter.dart';
import 'second_classroom_conflict_checker.dart';
import 'second_classroom_models.dart';
import 'second_classroom_web_page.dart';

/// 第二课堂活动只读详情页。
///
/// 借鉴 `CHU_9xueqi` v1.1 将报名限制与三态资格信息置顶显示，时间附带星期几，
/// 并支持从简介/公告提取公开 QQ 群号一键进群或复制；写操作通过底部
/// “在官网打开”入口办理，官网会话按当前登录态由宿主播种或降级为手动登录。
class SecondClassroomDetailPage extends StatefulWidget {
  const SecondClassroomDetailPage({
    super.key,
    required this.capability,
    required this.activity,
    this.userProfile,
    this.isFavorite = false,
    this.onToggleFavorite,
    this.conflictChecker,
  });

  final SecondClassroomAccountCapability capability;
  final SecondClassroomActivitySummary activity;
  final SecondClassroomUserProfile? userProfile;
  final bool isFavorite;
  final VoidCallback? onToggleFavorite;
  final SecondClassroomConflictChecker? conflictChecker;

  @override
  State<SecondClassroomDetailPage> createState() =>
      _SecondClassroomDetailPageState();
}

class _SecondClassroomDetailPageState extends State<SecondClassroomDetailPage> {
  bool _loading = true;
  String? _error;
  Map<String, dynamic>? _detail;
  List<SecondClassroomNotice> _notices = const [];
  Map<String, String> _departments = const {};
  SecondClassroomUserProfile? _userProfile;
  SecondClassroomConflictResult? _conflict;
  int _loadToken = 0;
  late int _sessionGeneration;
  late bool _isFavorite = widget.isFavorite;
  late final SecondClassroomConflictChecker _conflictChecker =
      widget.conflictChecker ?? SecondClassroomConflictChecker();

  @override
  void initState() {
    super.initState();
    _sessionGeneration = widget.capability.sessionGeneration;
    widget.capability.changes.addListener(_onSessionChanged);
    _userProfile = widget.userProfile;
    _load();
  }

  @override
  void dispose() {
    widget.capability.changes.removeListener(_onSessionChanged);
    super.dispose();
  }

  void _onSessionChanged() {
    final session = widget.capability.sessionGeneration;
    if (!mounted || session == _sessionGeneration) return;
    _sessionGeneration = session;
    _userProfile = null;
    _detail = null;
    _notices = const [];
    _departments = const {};
    _conflict = null;
    _load();
  }

  Future<void> _load() async {
    final token = ++_loadToken;
    final session = _sessionGeneration;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final results = await Future.wait<Object?>([
        widget.capability.fetchActivityDetail(widget.activity.id),
        widget.capability
            .fetchNotices(activityId: widget.activity.id)
            .catchError((Object error, StackTrace stackTrace) {
              AppLogger.warn('第二课堂公告加载失败 (${error.runtimeType})');
              return const <SecondClassroomNotice>[];
            }),
        widget.capability.fetchDepartments().catchError((
          Object error,
          StackTrace stackTrace,
        ) {
          AppLogger.warn('第二课堂组织机构加载失败 (${error.runtimeType})');
          return const <String, String>{};
        }),
        if (_userProfile == null)
          widget.capability.fetchMyInfo().then<Object?>(
            (raw) => SecondClassroomUserProfile.fromJson(raw),
            onError: (Object error, StackTrace stackTrace) {
              AppLogger.warn('第二课堂用户信息加载失败 (${error.runtimeType})');
              return null;
            },
          ),
      ]);
      if (!mounted ||
          token != _loadToken ||
          session != widget.capability.sessionGeneration) {
        return;
      }
      setState(() {
        _detail = results[0] as Map<String, dynamic>;
        _notices = results[1] as List<SecondClassroomNotice>;
        _departments = results[2] as Map<String, String>;
        if (results.length > 3 && results[3] is SecondClassroomUserProfile) {
          _userProfile = results[3] as SecondClassroomUserProfile;
        }
        _loading = false;
      });
      _checkScheduleConflict(_detail!, token: token, session: session);
    } on SecondClassroomException catch (error) {
      if (!mounted ||
          token != _loadToken ||
          session != widget.capability.sessionGeneration) {
        return;
      }
      if (error.type == SecondClassroomErrorType.stale) return;
      setState(() {
        _error = error.userMessage;
        _loading = false;
      });
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      if (!mounted ||
          token != _loadToken ||
          session != widget.capability.sessionGeneration) {
        return;
      }
      setState(() {
        _error = '活动详情加载失败，请稍后重试。';
        _loading = false;
      });
    }
  }

  Future<void> _checkScheduleConflict(
    Map<String, dynamic> detail, {
    required int token,
    required int session,
  }) async {
    final start =
        parseEast8Instant(detail['startTime']) ?? widget.activity.startTime;
    final end = parseEast8Instant(detail['endTime']) ?? widget.activity.endTime;
    final result = await _conflictChecker.check(
      activityStart: start,
      activityEnd: end,
    );
    if (!mounted ||
        token != _loadToken ||
        session != widget.capability.sessionGeneration) {
      return;
    }
    setState(() => _conflict = result);
  }

  Future<void> _openAttachment(SecondClassroomAttachment attachment) async {
    final uri = Uri.tryParse(attachment.url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('附件地址无效，无法打开。')));
      return;
    }
    var opened = false;
    try {
      opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
    }
    if (!opened && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('未能打开附件链接。')));
    }
  }

  Future<void> _joinQqGroup(String groupNumber) async {
    final opened = await const QqGroupJoinCapability().joinGroupByNumber(
      groupNumber,
    );
    if (!opened && mounted) {
      await Clipboard.setData(ClipboardData(text: groupNumber));
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('已复制群号 $groupNumber')));
    }
  }

  void _previewImage(SecondClassroomAttachment attachment) {
    showDialog<void>(
      context: context,
      builder:
          (dialogContext) => Dialog.fullscreen(
            backgroundColor: Colors.black,
            child: Stack(
              children: [
                Center(
                  child: InteractiveViewer(
                    maxScale: 4,
                    child: Image.network(
                      attachment.url,
                      fit: BoxFit.contain,
                      errorBuilder:
                          (_, _, _) => const Text(
                            '图片加载失败',
                            style: TextStyle(color: Colors.white),
                          ),
                    ),
                  ),
                ),
                Positioned(
                  top: MediaQuery.paddingOf(dialogContext).top + 8,
                  right: 8,
                  child: IconButton.filledTonal(
                    tooltip: '关闭',
                    onPressed: () => Navigator.of(dialogContext).pop(),
                    icon: const Icon(Icons.close),
                  ),
                ),
              ],
            ),
          ),
    );
  }

  void _openOfficialWeb() {
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder:
            (_) => SecondClassroomWebPage(
              title: widget.activity.name,
              url: widget.activity.officialWebUrl,
              accountCapability: widget.capability,
            ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final detail = _detail;
    return Scaffold(
      appBar: AppBar(
        title: const Text('活动详情'),
        actions: [
          if (widget.onToggleFavorite != null)
            IconButton(
              tooltip: _isFavorite ? '取消收藏' : '收藏',
              onPressed: () {
                widget.onToggleFavorite?.call();
                setState(() => _isFavorite = !_isFavorite);
              },
              icon: Icon(_isFavorite ? Icons.star : Icons.star_border),
            ),
        ],
      ),
      body: _buildBody(context, detail),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: FilledButton.tonalIcon(
            onPressed: _openOfficialWeb,
            icon: const Icon(Icons.open_in_browser_outlined),
            label: const Text('在官网打开'),
          ),
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context, Map<String, dynamic>? detail) {
    if (_loading) {
      return const AdaptiveLoadingState();
    }
    if (_error != null && detail == null) {
      return AdaptiveErrorState(title: _error!, onRetry: _load);
    }
    final map = detail ?? const <String, dynamic>{};
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final rawStatus =
        map.containsKey('status') ? map['status'] : map['activityStatus'];
    final lifecycle =
        rawStatus != null
            ? secondClassroomLifecycle(rawStatus)
            : widget.activity.lifecycle;
    final enrollStart =
        parseEast8Instant(map['enrollStartTime']) ??
        widget.activity.enrollStartTime;
    final enrollEnd =
        parseEast8Instant(map['enrollEndTime']) ??
        widget.activity.enrollEndTime;
    final startTime =
        parseEast8Instant(map['startTime']) ?? widget.activity.startTime;
    final endTime =
        parseEast8Instant(map['endTime']) ?? widget.activity.endTime;
    final activityName = '${map['name'] ?? widget.activity.name}'.trim();
    final address =
        '${map['address'] ?? ''}'.trim().isNotEmpty
            ? '${map['address']}'.trim()
            : widget.activity.address;
    final organizers = secondClassroomOrganizerNames(map, _departments);
    final enrolled = secondClassroomEnrollCount(
      detail: map,
      row: widget.activity.raw,
    );
    final capacity = secondClassroomCapacity(map);
    final peopleLimit = map['peopleLimit'];
    final capacityLabel = switch (capacity) {
      SecondClassroomCapacity.unlimited =>
        enrolled == null ? '不限人数' : '已报 $enrolled 人（不限上限）',
      SecondClassroomCapacity.limited =>
        enrolled == null ? '上限 $peopleLimit 人' : '$enrolled / $peopleLimit 人',
      SecondClassroomCapacity.unknown =>
        enrolled == null ? '人数未知' : '已报 $enrolled 人',
    };

    final restrictionState = secondClassroomRestrictionState(map);
    final userProfile = _userProfile;
    final eligibility =
        userProfile == null
            ? SecondClassroomEligibility.unknown
            : secondClassroomRestrictionEligibility(
              restrictionState,
              map,
              userProfile.raw,
            );
    final colleges = secondClassroomRestrictionNames(map['collegeList']);
    final grades = secondClassroomRestrictionNames(map['gradeList']);
    final orgs = secondClassroomRestrictionNames(map['organizationList']);
    final genderLabel =
        map.containsKey('genderLimit')
            ? (secondClassroomGenderLabel(map['genderLimit']) ?? '未知')
            : '未知';

    final rawIntroduce = '${map['introduce'] ?? ''}'.trim();
    final introduceDoc =
        rawIntroduce.isEmpty ? null : html_parser.parse(rawIntroduce);
    final introduce =
        (introduceDoc?.body?.text ?? '')
            .replaceAll(RegExp(r'\n{3,}'), '\n\n')
            .trim();
    final noticeText = _notices
        .map((n) => '${n.subject}\n${n.content}')
        .join('\n');
    final qqGroup = extractSecondClassroomQqGroup('$introduce\n$noticeText');
    final campusLabels =
        secondClassroomCampusGroups(name: activityName, address: address)
            .where((c) => c != SecondClassroomCampus.other)
            .map(secondClassroomCampusLabel)
            .toList();
    final isSupplemental = secondClassroomIsSupplemental(
      name: activityName,
      introduce: introduce,
      notices: _notices,
    );
    final attachments = secondClassroomAttachments(map);
    final seenImageUrls = <String>{};
    final imageAttachments = <SecondClassroomAttachment>[
      for (final item in attachments)
        if (item.isImage && seenImageUrls.add(item.url)) item,
      if (introduceDoc != null)
        for (final img in introduceDoc.querySelectorAll('img'))
          if (resolveSecondClassroomAttachmentUrl(img.attributes['src'] ?? '')
              case final url?)
            if (seenImageUrls.add(url))
              SecondClassroomAttachment(
                name:
                    (img.attributes['alt'] ?? '').trim().isEmpty
                        ? '活动图片'
                        : img.attributes['alt']!.trim(),
                url: url,
                type: 'image',
              ),
    ];
    final fileAttachments = [
      for (final item in attachments)
        if (!item.isImage) item,
    ];
    final unit = userProfile?.hourUnit ?? '积分';
    final hours =
        '${map['hours'] ?? widget.activity.hoursText}'.trim().isNotEmpty
            ? '${map['hours'] ?? widget.activity.hoursText}'.trim()
            : '';

    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '报名限制与资格',
                          style: theme.textTheme.titleMedium,
                        ),
                      ),
                      _EligibilityChip(eligibility: eligibility),
                    ],
                  ),
                  const SizedBox(height: 10),
                  if (!restrictionState.complete)
                    Text(
                      '暂未提供完整限制信息，请以官网为准。',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    )
                  else ...[
                    _RestrictionLine(
                      label: '学院',
                      value: colleges.isEmpty ? '不限' : colleges.join('、'),
                    ),
                    _RestrictionLine(
                      label: '年级',
                      value: grades.isEmpty ? '不限' : grades.join('、'),
                    ),
                    _RestrictionLine(
                      label: '组织',
                      value: orgs.isEmpty ? '不限' : orgs.join('、'),
                    ),
                    _RestrictionLine(label: '性别', value: genderLabel),
                  ],
                  if (_conflict case final conflict?) ...[
                    const Divider(height: 18),
                    _RestrictionLine(label: '课表', value: conflict.displayLabel),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      CompactBadge(
                        label: secondClassroomLifecycleLabel(lifecycle),
                        backgroundColor: colors.surfaceContainerHighest,
                        foregroundColor: colors.onSurfaceVariant,
                      ),
                      if (widget.activity.registered)
                        CompactBadge(
                          label: '已报名',
                          backgroundColor: colors.primaryContainer,
                          foregroundColor: colors.onPrimaryContainer,
                        ),
                      if (hours.isNotEmpty)
                        CompactBadge(
                          label: '$hours $unit',
                          backgroundColor: colors.secondaryContainer,
                          foregroundColor: colors.onSecondaryContainer,
                        ),
                      if (isSupplemental)
                        CompactBadge(
                          label: '补录',
                          backgroundColor: colors.tertiaryContainer,
                          foregroundColor: colors.onTertiaryContainer,
                        ),
                      for (final label in campusLabels)
                        CompactBadge(
                          label: label,
                          backgroundColor: colors.surfaceContainerHighest,
                          foregroundColor: colors.onSurfaceVariant,
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Text(activityName, style: theme.textTheme.titleLarge),
                  const SizedBox(height: 12),
                  _InfoRow(
                    icon: Icons.event_available_outlined,
                    label: '报名时间',
                    value: _formatRange(enrollStart, enrollEnd),
                  ),
                  _InfoRow(
                    icon: Icons.schedule_outlined,
                    label: '活动时间',
                    value: _formatRange(startTime, endTime),
                  ),
                  if (address.isNotEmpty)
                    _InfoRow(
                      icon: Icons.location_on_outlined,
                      label: '活动地点',
                      value: address,
                    ),
                  _InfoRow(
                    icon: Icons.groups_outlined,
                    label: '报名人数',
                    value: capacityLabel,
                  ),
                  if (organizers.isNotEmpty)
                    _InfoRow(
                      icon: Icons.apartment_outlined,
                      label: '承办单位',
                      value: organizers.join('、'),
                    ),
                  if (qqGroup != null) ...[
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        OutlinedButton.icon(
                          onPressed: () => _joinQqGroup(qqGroup),
                          icon: const Icon(Icons.group_add_outlined, size: 18),
                          label: Text('进活动群 $qqGroup'),
                        ),
                        const SizedBox(width: 4),
                        IconButton(
                          tooltip: '复制群号',
                          onPressed: () async {
                            await Clipboard.setData(
                              ClipboardData(text: qqGroup),
                            );
                            if (!context.mounted) return;
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text('已复制群号 $qqGroup')),
                            );
                          },
                          icon: const Icon(Icons.copy, size: 18),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (introduce.isNotEmpty) ...[
            const SizedBox(height: 12),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('活动简介', style: theme.textTheme.titleMedium),
                    const SizedBox(height: 8),
                    SelectableText(
                      introduce,
                      style: theme.textTheme.bodyMedium,
                    ),
                  ],
                ),
              ),
            ),
          ],
          if (_notices.isNotEmpty) ...[
            const SizedBox(height: 12),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('活动公告', style: theme.textTheme.titleMedium),
                    const SizedBox(height: 8),
                    for (var i = 0; i < _notices.length; i++) ...[
                      if (i > 0) const Divider(height: 20),
                      _NoticeTile(notice: _notices[i]),
                    ],
                  ],
                ),
              ),
            ),
          ],
          if (imageAttachments.isNotEmpty) ...[
            const SizedBox(height: 12),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('图片', style: theme.textTheme.titleMedium),
                    const SizedBox(height: 10),
                    for (var i = 0; i < imageAttachments.length; i++) ...[
                      if (i > 0) const SizedBox(height: 10),
                      _InlineImageAttachment(
                        attachment: imageAttachments[i],
                        onTap: () => _previewImage(imageAttachments[i]),
                        onOpenExternal:
                            () => _openAttachment(imageAttachments[i]),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
          if (fileAttachments.isNotEmpty) ...[
            const SizedBox(height: 12),
            Card(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
                    child: Text('附件', style: theme.textTheme.titleMedium),
                  ),
                  for (final attachment in fileAttachments)
                    ListTile(
                      leading: const Icon(Icons.attach_file_outlined),
                      title: Text(attachment.name),
                      trailing: const Icon(Icons.open_in_new, size: 18),
                      onTap: () => _openAttachment(attachment),
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  String _formatRange(DateTime? start, DateTime? end) {
    if (start == null && end == null) return '未提供';
    if (start != null && end != null) {
      return '${formatSecondClassroomTime(start, includeYear: true)} 至 '
          '${formatSecondClassroomTime(end, includeYear: true)}';
    }
    if (start != null) {
      return '${formatSecondClassroomTime(start, includeYear: true)} 起';
    }
    return '至 ${formatSecondClassroomTime(end!, includeYear: true)}';
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({
    required this.icon,
    required this.label,
    required this.value,
  });

  final IconData icon;
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: theme.colorScheme.onSurfaceVariant),
          const SizedBox(width: 8),
          SizedBox(
            width: 64,
            child: Text(
              label,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          Expanded(child: Text(value, style: theme.textTheme.bodyMedium)),
        ],
      ),
    );
  }
}

class _RestrictionLine extends StatelessWidget {
  const _RestrictionLine({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 48,
            child: Text(
              label,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          Expanded(child: Text(value, style: theme.textTheme.bodyMedium)),
        ],
      ),
    );
  }
}

class _EligibilityChip extends StatelessWidget {
  const _EligibilityChip({required this.eligibility});

  final SecondClassroomEligibility eligibility;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final (bg, fg) = switch (eligibility) {
      SecondClassroomEligibility.eligible => (
        colors.primaryContainer,
        colors.onPrimaryContainer,
      ),
      SecondClassroomEligibility.ineligible => (
        colors.errorContainer,
        colors.onErrorContainer,
      ),
      SecondClassroomEligibility.unknown => (
        colors.surfaceContainerHighest,
        colors.onSurfaceVariant,
      ),
    };
    return CompactBadge(
      label: secondClassroomEligibilityLabel(eligibility),
      backgroundColor: bg,
      foregroundColor: fg,
    );
  }
}

class _InlineImageAttachment extends StatelessWidget {
  const _InlineImageAttachment({
    required this.attachment,
    required this.onTap,
    required this.onOpenExternal,
  });

  final SecondClassroomAttachment attachment;
  final VoidCallback onTap;
  final VoidCallback onOpenExternal;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: Material(
        color: colors.surfaceContainerHighest,
        child: InkWell(
          onTap: onTap,
          child: Image.network(
            attachment.url,
            width: double.infinity,
            fit: BoxFit.cover,
            loadingBuilder: (context, child, progress) {
              if (progress == null) return child;
              return const SizedBox(
                height: 160,
                child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
              );
            },
            errorBuilder:
                (_, _, _) => InkWell(
                  onTap: onOpenExternal,
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Row(
                      children: [
                        Icon(
                          Icons.broken_image_outlined,
                          color: colors.onSurfaceVariant,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            attachment.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const Icon(Icons.open_in_new, size: 18),
                      ],
                    ),
                  ),
                ),
          ),
        ),
      ),
    );
  }
}

class _NoticeTile extends StatelessWidget {
  const _NoticeTile({required this.notice});

  final SecondClassroomNotice notice;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (notice.subject.isNotEmpty)
          Text(notice.subject, style: theme.textTheme.titleSmall),
        if (notice.createdAt != null) ...[
          const SizedBox(height: 2),
          Text(
            formatSecondClassroomTime(notice.createdAt!, includeYear: true),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
        if (notice.content.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(notice.content, style: theme.textTheme.bodyMedium),
        ],
      ],
    );
  }
}
