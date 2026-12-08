import 'package:flutter/material.dart';

import '../../services/app_content/app_content_service.dart';
import '../../services/app_content/app_feedback.dart';
import '../../services/app_remote_services_service.dart';
import '../../services/feedback_community_service.dart';
import '../../services/logging/logger.dart';
import '../../services/public_http_client.dart';
import '../../services/supabase/supabase_privacy_gate.dart';
import '../../widgets/app_bottom_sheet.dart';

final RegExp _titlePrefixPattern = RegExp(
  r'^([A-Za-z\u4e00-\u9fa5]{1,8})\s*#\s*(\d{1,4})(?:\s+([\s\S]+))?$',
);

const int _maxSnippetLength = 300;
const int _minPublicTextLength = 3;
const int _maxPublicTitleLength = 120;

/// Agent 起草并在原生确认面板中由用户审核编辑的「建言献策」草稿。
class AgentFeedbackDraft {
  const AgentFeedbackDraft({
    required this.isPublic,
    this.title = '',
    this.category = AppFeedbackCategory.suggestion,
    required this.content,
    this.contact = '',
  });

  final bool isPublic;
  final String title;
  final AppFeedbackCategory category;
  final String content;
  final String contact;

  AgentFeedbackDraft normalized() {
    final trimmedTitle = title.trim();
    final trimmedContent = content.trim();
    final trimmedContact = isPublic ? '' : contact.trim();
    return AgentFeedbackDraft(
      isPublic: isPublic,
      title: trimmedTitle,
      category: category,
      content: trimmedContent,
      contact: trimmedContact,
    );
  }
}

/// 面向「问 Yui」可信桥的「建言献策」处理器。
class ChatDemoFeedbackToolHandler {
  ChatDemoFeedbackToolHandler({
    FeedbackCommunityService? communityService,
    AppContentService? feedbackService,
    Future<bool> Function()? isGateAllowed,
    Future<AgentFeedbackDraft?> Function(AgentFeedbackDraft draft)?
    confirmSubmission,
    String Function()? requestIdGenerator,
  }) : _communityService = communityService ?? FeedbackCommunityService(),
       _ownsCommunityService = communityService == null,
       _feedbackService = feedbackService ?? AppContentService.shared,
       _isGateAllowed = isGateAllowed ?? _defaultGateAllowed,
       _confirmSubmission = confirmSubmission,
       _requestIdGenerator =
           requestIdGenerator ?? FeedbackCommunityService.requestId;

  final FeedbackCommunityService _communityService;
  final bool _ownsCommunityService;
  final AppContentService _feedbackService;
  final Future<bool> Function() _isGateAllowed;
  final Future<AgentFeedbackDraft?> Function(AgentFeedbackDraft draft)?
  _confirmSubmission;
  final String Function() _requestIdGenerator;
  bool _disposed = false;

  static Future<bool> _defaultGateAllowed() async =>
      await SupabasePrivacyGate.isAccepted() &&
      await AppRemoteServicesService.isEnabled();

  static String? _categoryOf(Object? title) {
    if (title is! String) return null;
    return _titlePrefixPattern.firstMatch(title.trim())?.group(1);
  }

  static String _clip(Object? raw, [int limit = _maxSnippetLength]) {
    if (raw is! String) return '';
    final trimmed = raw.trim();
    if (trimmed.length <= limit) return trimmed;
    return '${trimmed.substring(0, limit)}…';
  }

  static AppFeedbackCategory _parseCategory(Object? raw) {
    return switch (raw) {
      'bug' => AppFeedbackCategory.bug,
      'other' => AppFeedbackCategory.other,
      _ => AppFeedbackCategory.suggestion,
    };
  }

  static String? _validateDraft(AgentFeedbackDraft draft) {
    if (draft.content.length < _minPublicTextLength ||
        draft.content.length > kFeedbackMaxContentLength) {
      return '反馈或建议内容需在 $_minPublicTextLength 至 $kFeedbackMaxContentLength 字之间。';
    }
    if (draft.isPublic) {
      if (draft.title.length < _minPublicTextLength ||
          draft.title.length > _maxPublicTitleLength) {
        return '公开建议标题需在 $_minPublicTextLength 至 $_maxPublicTitleLength 字之间。';
      }
    } else if (draft.contact.length > kFeedbackMaxContactLength) {
      return '联系方式不能超过 $kFeedbackMaxContactLength 个字符。';
    }
    return null;
  }

  Future<Map<String, Object?>> listProposals(Object? rawParams) async {
    if (_disposed) {
      return const {'ok': false, 'error': 'handler_disposed'};
    }
    if (!await _isGateAllowed()) {
      return const {
        'ok': false,
        'error': 'agreement_or_remote_disabled',
        'message': AppRemoteServicesDisabledException.gateMessage,
      };
    }

    final map = rawParams is Map ? rawParams : const <Object?, Object?>{};
    final mine = map['mine'] == true;
    final rawOffset = map['offset'];
    final offset =
        rawOffset is num ? rawOffset.toInt().clamp(0, 10000) : 0;
    final rawLimit = map['limit'];
    final limit = rawLimit is num ? rawLimit.toInt().clamp(1, 20) : 10;
    final query =
        (map['query'] is String ? (map['query'] as String).trim() : '')
            .toLowerCase();
    final category =
        (map['category'] is String ? (map['category'] as String).trim() : '')
            .toLowerCase();

    try {
      final result = await _communityService.feed(offset: offset, mine: mine);
      final rawRows = result['proposals'];
      final rows =
          rawRows is List
              ? rawRows.whereType<Map<Object?, Object?>>().toList()
              : const <Map<Object?, Object?>>[];

      final matched = <Map<String, Object?>>[];
      for (final item in rows) {
        final title = item['title'] is String ? item['title'] as String : '';
        final body = item['body'] is String ? item['body'] as String : '';
        if (category.isNotEmpty) {
          final itemCat = (_categoryOf(title) ?? '').toLowerCase();
          if (itemCat != category) continue;
        }
        if (query.isNotEmpty) {
          if (!title.toLowerCase().contains(query) &&
              !body.toLowerCase().contains(query)) {
            continue;
          }
        }
        matched.add(<String, Object?>{
          if (item['id'] != null) 'id': item['id'],
          'title': title,
          'body': _clip(body),
          if (item['state'] != null) 'state': item['state'],
          if (item['moderation'] != null) 'moderation': item['moderation'],
          'votes': item['votes'] is int ? item['votes'] : 0,
          'comments': item['comments'] is int ? item['comments'] : 0,
          if (item['official_reply'] is String &&
              (item['official_reply'] as String).trim().isNotEmpty)
            'officialReply': _clip(item['official_reply']),
          if (item['created_at'] != null)
            'createdAt': item['created_at']
          else if (item['inserted_at'] != null)
            'createdAt': item['inserted_at'],
        });
      }

      final visible = matched.take(limit).toList(growable: false);
      return <String, Object?>{
        'ok': true,
        'totalMatched': matched.length,
        'count': visible.length,
        'proposals': visible,
      };
    } on CommunityException catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      return <String, Object?>{
        'ok': false,
        'error': 'community_error',
        'message': error.message,
      };
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      return const <String, Object?>{
        'ok': false,
        'error': 'fetch_failed',
        'message': '读取建言献策列表失败，请稍后重试。',
      };
    }
  }

  Future<Map<String, Object?>> submitProposal(Object? rawParams) async {
    if (_disposed) {
      return const {'submitted': false, 'error': 'handler_disposed'};
    }
    if (rawParams is! Map) {
      return const {
        'submitted': false,
        'error': 'invalid_params',
        'message': '提交参数无效。',
      };
    }

    final isPublic = rawParams['visibility'] != 'private';
    final initial =
        AgentFeedbackDraft(
          isPublic: isPublic,
          title:
              rawParams['title'] is String ? rawParams['title'] as String : '',
          category: _parseCategory(rawParams['category']),
          content:
              rawParams['content'] is String
                  ? rawParams['content'] as String
                  : '',
          contact:
              !isPublic && rawParams['contact'] is String
                  ? rawParams['contact'] as String
                  : '',
        ).normalized();

    final initialError = _validateDraft(initial);
    if (initialError != null) {
      return <String, Object?>{
        'submitted': false,
        'error': 'invalid_draft',
        'message': initialError,
      };
    }

    if (!await _isGateAllowed()) {
      return const {
        'submitted': false,
        'error': 'agreement_or_remote_disabled',
        'message': AppRemoteServicesDisabledException.gateMessage,
      };
    }

    final confirm = _confirmSubmission;
    if (confirm == null) {
      return const {
        'submitted': false,
        'error': 'confirmation_unavailable',
        'message': '当前无法打开提交确认窗口。',
      };
    }

    final confirmedRaw = await confirm(initial);
    if (_disposed) {
      return const {'submitted': false, 'error': 'handler_disposed'};
    }
    if (confirmedRaw == null) {
      return const {
        'submitted': false,
        'cancelled': true,
        'message': '用户取消了提交。',
      };
    }

    final confirmed = confirmedRaw.normalized();
    final confirmError = _validateDraft(confirmed);
    if (confirmError != null) {
      return <String, Object?>{
        'submitted': false,
        'error': 'invalid_draft',
        'message': confirmError,
      };
    }

    final requestId = _requestIdGenerator();
    try {
      if (confirmed.isPublic) {
        await _communityService.write(
          action: 'propose',
          id: requestId,
          title: confirmed.title,
          body: confirmed.content,
        );
        return <String, Object?>{
          'submitted': true,
          'visibility': 'public',
          'pendingReview': true,
          'title': confirmed.title,
          'message': '已提交公开建议，审核通过后将在建言献策列表展示。',
        };
      }

      await _feedbackService.submitFeedback(
        AppFeedbackDraft(
          category: confirmed.category,
          content: confirmed.content,
          contact: confirmed.contact,
          diagnosticLog: '',
        ),
      );
      return <String, Object?>{
        'submitted': true,
        'visibility': 'private',
        'category': confirmed.category.apiValue,
        'message': '已提交私密反馈，仅开发者可见。',
      };
    } on CommunityException catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      return <String, Object?>{
        'submitted': false,
        'error': 'community_error',
        'uncertain': error.uncertain,
        'message': error.message,
      };
    } on AppRemoteServicesDisabledException catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      return const {
        'submitted': false,
        'error': 'agreement_or_remote_disabled',
        'message': AppRemoteServicesDisabledException.userMessage,
      };
    } on AppContentUnavailableException catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      return const {
        'submitted': false,
        'error': 'service_unavailable',
        'message': AppContentUnavailableException.userMessage,
      };
    } on FeedbackSubmissionUnknownException catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      return const {
        'submitted': false,
        'error': 'uncertain_result',
        'uncertain': true,
        'message': FeedbackSubmissionUnknownException.userMessage,
      };
    } on PublicHttpException catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      return <String, Object?>{
        'submitted': false,
        'error': error.statusCode == 429 ? 'rate_limited' : 'http_error',
        'message': error.statusCode == 429 ? '提交过于频繁，请稍后再试。' : '提交失败，请稍后重试。',
      };
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      return const {
        'submitted': false,
        'error': 'submit_failed',
        'message': '提交失败，请稍后重试。',
      };
    }
  }

  void dispose() {
    _disposed = true;
    if (_ownsCommunityService) {
      _communityService.close();
    }
  }
}

/// 打开原生「建言献策」提交确认与编辑弹窗。
Future<AgentFeedbackDraft?> showAgentFeedbackConfirmSheet(
  BuildContext context,
  AgentFeedbackDraft initialDraft,
) {
  return showAppBottomSheet<AgentFeedbackDraft>(
    context: context,
    scrollBody: true,
    builder: (_) => _AgentFeedbackConfirmSheet(initialDraft: initialDraft),
  );
}

class _AgentFeedbackConfirmSheet extends StatefulWidget {
  const _AgentFeedbackConfirmSheet({required this.initialDraft});

  final AgentFeedbackDraft initialDraft;

  @override
  State<_AgentFeedbackConfirmSheet> createState() =>
      _AgentFeedbackConfirmSheetState();
}

class _AgentFeedbackConfirmSheetState extends State<_AgentFeedbackConfirmSheet> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _titleController = TextEditingController(
    text: widget.initialDraft.title,
  );
  late final TextEditingController _contentController = TextEditingController(
    text: widget.initialDraft.content,
  );
  late final TextEditingController _contactController = TextEditingController(
    text: widget.initialDraft.contact,
  );
  late bool _isPublic = widget.initialDraft.isPublic;
  late AppFeedbackCategory _category = widget.initialDraft.category;

  @override
  void dispose() {
    _titleController.dispose();
    _contentController.dispose();
    _contactController.dispose();
    super.dispose();
  }

  void _confirm() {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    Navigator.of(context).pop(
      AgentFeedbackDraft(
        isPublic: _isPublic,
        title: _titleController.text,
        category: _category,
        content: _contentController.text,
        contact: _isPublic ? '' : _contactController.text,
      ).normalized(),
    );
  }

  String _categoryLabel(AppFeedbackCategory category) => switch (category) {
    AppFeedbackCategory.bug => '问题反馈',
    AppFeedbackCategory.suggestion => '功能建议',
    AppFeedbackCategory.other => '其他',
  };

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Form(
          key: _formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const AppSheetHeader(
                title: '确认提交建言献策',
                padding: EdgeInsets.only(bottom: 8),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: _isPublic,
                onChanged: (value) => setState(() => _isPublic = value),
                title: const Text('公开我的建议'),
                subtitle: Text(
                  _isPublic
                      ? '发布后其他人可以看到，请勿填写联系方式或个人隐私'
                      : '您的建议反馈仅开发者可见',
                ),
              ),
              const SizedBox(height: 8),
              if (_isPublic) ...[
                TextFormField(
                  controller: _titleController,
                  maxLength: _maxPublicTitleLength,
                  decoration: const InputDecoration(labelText: '标题'),
                  validator:
                      (value) =>
                          (value?.trim().length ?? 0) < _minPublicTextLength
                              ? '至少输入 $_minPublicTextLength 个字'
                              : null,
                ),
                const SizedBox(height: 8),
              ] else ...[
                DropdownButtonFormField<AppFeedbackCategory>(
                  initialValue: _category,
                  decoration: const InputDecoration(labelText: '反馈类型'),
                  items: [
                    for (final category in AppFeedbackCategory.values)
                      DropdownMenuItem(
                        value: category,
                        child: Text(_categoryLabel(category)),
                      ),
                  ],
                  onChanged: (value) {
                    if (value != null) setState(() => _category = value);
                  },
                ),
                const SizedBox(height: 12),
              ],
              TextFormField(
                controller: _contentController,
                minLines: 4,
                maxLines: 8,
                maxLength: kFeedbackMaxContentLength,
                textInputAction: TextInputAction.newline,
                decoration: InputDecoration(
                  alignLabelWithHint: true,
                  labelText: _isPublic ? '内容' : '反馈内容',
                ),
                validator:
                    (value) =>
                        (value?.trim().length ?? 0) < _minPublicTextLength
                            ? '至少输入 $_minPublicTextLength 个字'
                            : null,
              ),
              if (!_isPublic) ...[
                const SizedBox(height: 8),
                TextFormField(
                  controller: _contactController,
                  maxLength: kFeedbackMaxContactLength,
                  keyboardType: TextInputType.emailAddress,
                  decoration: const InputDecoration(labelText: '联系方式（可选）'),
                ),
              ],
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Navigator.of(context).pop(null),
                      child: const Text('取消'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton(
                      onPressed: _confirm,
                      child: const Text('确认提交'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
