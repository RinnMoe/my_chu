import 'dart:math';

import 'package:flutter/foundation.dart';

import '../app_remote_services_service.dart';
import '../host_platform.dart';
import '../host_version.dart';
import '../logging/logger.dart';
import '../privacy_agreement_service.dart';
import '../public_http_client.dart';
import '../supabase/supabase_privacy_gate.dart';
import 'announcement_repository.dart';
import 'app_announcement.dart';
import 'app_content_backend.dart';
import 'app_feedback.dart';
import 'feedback_repository.dart';
import 'supabase/supabase_announcement_repository.dart';
import 'supabase/supabase_feedback_repository.dart';

typedef _AccessRevision = ({int remote, int consent});

enum AnnouncementStatus { ready, disabled, failed }

typedef AnnouncementResult =
    ({List<AppAnnouncement> items, AnnouncementStatus status});

const _disabled = (
  items: <AppAnnouncement>[],
  status: AnnouncementStatus.disabled,
);

/// 应用公告与用户反馈的统一入口。
///
/// 职责：
/// - 遵守“应用远程服务”开关；
/// - 公告的短时缓存、单飞与失败空结果；
/// - 反馈的长度校验、单次提交与幂等键生命周期；
/// - 公告的平台/版本定向过滤。
///
/// 数据源只有 Supabase，由 [AppContentBackendConfig] 在构建期决定：连接不可用
/// 时公告为空、反馈不可提交。公告读取失败返回空；反馈固定单一目标，结果不确定
/// 时不自动重试。
class AppContentService {
  AppContentService({
    AnnouncementRepository? announcementRepository,
    FeedbackRepository? feedbackRepository,
    Future<bool> Function()? consentCheck,
    Future<bool> Function()? isRemoteServicesEnabled,
    ValueListenable<int>? remoteServicesRevision,
    Future<int> Function()? appVersionCode,
    String Function()? platformName,
    DateTime Function()? clock,
    String Function()? requestIdGenerator,
    this.announcementTtl = const Duration(minutes: 5),
  }) : _announcementRepository = announcementRepository,
       _feedbackRepository = feedbackRepository,
       _consentCheck = consentCheck ?? SupabasePrivacyGate.isAccepted,
       _isEnabled =
           isRemoteServicesEnabled ?? AppRemoteServicesService.isEnabled,
       _revision = remoteServicesRevision ?? AppRemoteServicesService.revision,
       _appVersionCode = appVersionCode ?? (() => AppHostVersion.buildNumber),
       _platformName = platformName ?? (() => HostPlatform.current.name),
       _clock = clock ?? DateTime.now,
       _requestIdGenerator = requestIdGenerator ?? _generateRequestId;

  /// 按构建期配置装配的数据源。
  factory AppContentService.fromConfig(
    AppContentBackendConfig config, {
    Future<bool> Function()? consentCheck,
    Future<bool> Function()? isRemoteServicesEnabled,
    ValueListenable<int>? remoteServicesRevision,
    Future<int> Function()? appVersionCode,
    String Function()? platformName,
    DateTime Function()? clock,
    String Function()? requestIdGenerator,
  }) {
    final selection = config.resolve();
    final endpoint = selection.endpoint;
    if (!selection.isAvailable || endpoint == null) {
      final degradedReason = selection.degradedReason;
      // “没有配置项目”是本地或开源构建的正常形态；只有配置存在却不可用时
      // 才值得告警。
      if (degradedReason != null && degradedReason != 'missing_url') {
        AppLogger.warn('应用内容数据源配置不可用（$degradedReason）');
      }
      return AppContentService(
        consentCheck: consentCheck,
        isRemoteServicesEnabled: isRemoteServicesEnabled,
        remoteServicesRevision: remoteServicesRevision,
        appVersionCode: appVersionCode,
        platformName: platformName,
        clock: clock,
        requestIdGenerator: requestIdGenerator,
      );
    }
    AppLogger.info('应用内容数据源：Supabase');
    return AppContentService(
      announcementRepository: SupabaseAnnouncementRepository(config: endpoint),
      feedbackRepository: SupabaseFeedbackRepository(config: endpoint),
      consentCheck: consentCheck,
      isRemoteServicesEnabled: isRemoteServicesEnabled,
      remoteServicesRevision: remoteServicesRevision,
      appVersionCode: appVersionCode,
      platformName: platformName,
      clock: clock,
      requestIdGenerator: requestIdGenerator,
    );
  }

  /// 进程内共享实例；焦点页与反馈页共用同一份缓存与幂等状态。
  static final AppContentService shared = AppContentService.fromConfig(
    AppContentBackendConfig.shared,
  );

  final Duration announcementTtl;

  final AnnouncementRepository? _announcementRepository;
  final FeedbackRepository? _feedbackRepository;
  final Future<bool> Function() _isEnabled;
  final Future<bool> Function() _consentCheck;

  Future<bool> _canRequest() async =>
      await _consentCheck() && await _isEnabled();
  final ValueListenable<int> _revision;

  late final Listenable announcementRevision = Listenable.merge([
    _revision,
    PrivacyAgreementService.authorizationRevision,
  ]);

  _AccessRevision get _accessRevision => (
    remote: _revision.value,
    consent: PrivacyAgreementService.authorizationRevision.value,
  );

  final Future<int> Function() _appVersionCode;
  final String Function() _platformName;
  final DateTime Function() _clock;
  final String Function() _requestIdGenerator;

  List<AppAnnouncement>? _cachedAnnouncements;
  DateTime? _announcementsFetchedAt;
  _AccessRevision? _announcementsCacheRevision;
  Future<AnnouncementResult>? _inFlightAnnouncements;
  _AccessRevision? _inFlightAnnouncementsRevision;

  bool _feedbackInFlight = false;
  _PendingFeedbackRequest? _pendingFeedbackRequest;

  Future<List<AppAnnouncement>> loadAnnouncements({bool force = false}) async =>
      (await loadAnnouncementResult(force: force)).items;

  Future<AnnouncementResult> loadAnnouncementResult({
    bool force = false,
  }) async {
    final revision = _accessRevision;
    final allowed = await _canRequest();
    if (_accessRevision != revision) return _disabled;
    if (!allowed) {
      _resetAnnouncementCache();
      return _disabled;
    }
    final repository = _announcementRepository;
    if (repository == null) {
      // 本次构建没有远程内容服务：清掉可能残留的缓存，保持“没有公告”的一致状态。
      _resetAnnouncementCache();
      return _disabled;
    }
    final running = _inFlightAnnouncements;
    if (running != null && _inFlightAnnouncementsRevision == revision) {
      return running;
    }
    final fetchedAt = _announcementsFetchedAt;
    final cached = _cachedAnnouncements;
    if (!force &&
        _announcementsCacheRevision == revision &&
        cached != null &&
        fetchedAt != null &&
        _clock().difference(fetchedAt) < announcementTtl) {
      return (items: cached, status: AnnouncementStatus.ready);
    }
    final future = _fetchAnnouncements(repository, revision);
    _inFlightAnnouncements = future;
    _inFlightAnnouncementsRevision = revision;
    try {
      return await future;
    } finally {
      if (identical(_inFlightAnnouncements, future)) {
        _inFlightAnnouncements = null;
        _inFlightAnnouncementsRevision = null;
      }
    }
  }

  Future<AnnouncementResult> _fetchAnnouncements(
    AnnouncementRepository repository,
    _AccessRevision revision,
  ) async {
    try {
      final items = await repository.fetchAnnouncements(
        canLoadMore:
            () async => await _canRequest() && _accessRevision == revision,
      );
      return await _commitAnnouncements(items, revision);
    } catch (error, diagnosticStack) {
      AppLogger.error(
        error,
        stackTrace: diagnosticStack,
        context: '应用公告读取失败（已忽略：${_describe(error)}）',
      );
      return (
        items: const <AppAnnouncement>[],
        status: AnnouncementStatus.failed,
      );
    }
  }

  /// 只记录异常类型与 HTTP 状态码，不记录 URL、请求参数或响应正文。
  static String _describe(Object error) {
    if (error is PublicHttpException) {
      final status = error.statusCode;
      return status == null
          ? '${error.runtimeType}/${error.failureReason.name}'
          : '${error.runtimeType}/HTTP $status';
    }
    return '${error.runtimeType}';
  }

  Future<AnnouncementResult> _commitAnnouncements(
    List<AppAnnouncement> items,
    _AccessRevision revision,
  ) async {
    // 请求期间开关被关闭或状态被修改时丢弃结果，避免过期公告进入首页。
    if (!await _canRequest() || _accessRevision != revision) return _disabled;
    final filtered = await _applyTargeting(items);
    if (_accessRevision != revision) return _disabled;
    _cachedAnnouncements = filtered;
    _announcementsFetchedAt = _clock();
    _announcementsCacheRevision = revision;
    return (items: filtered, status: AnnouncementStatus.ready);
  }

  Future<List<AppAnnouncement>> _applyTargeting(
    List<AppAnnouncement> items,
  ) async {
    if (items.isEmpty) return const [];
    final platform = _platformName();
    final versionCode = await _versionCodeOrUnknown();
    return [
      for (final item in items)
        if (item.targets(platform: platform, versionCode: versionCode)) item,
    ];
  }

  Future<int> _versionCodeOrUnknown() async {
    try {
      return await _appVersionCode();
    } catch (error, diagnosticStack) {
      AppLogger.error(
        error,
        stackTrace: diagnosticStack,
        context: '宿主构建号不可用，公告跳过版本定向（${error.runtimeType}）',
      );
      return 0;
    }
  }

  void _resetAnnouncementCache() {
    _cachedAnnouncements = null;
    _announcementsFetchedAt = null;
    _announcementsCacheRevision = null;
  }

  /// 提交匿名反馈。
  ///
  /// 单次提交固定一个目标：网络中断或 5xx 时抛出
  /// [FeedbackSubmissionUnknownException]，不自动重试、不改投其他目标。
  /// 用户主动重试同一份草稿时复用同一幂等请求 ID，由服务端去重。
  Future<void> submitFeedback(AppFeedbackDraft draft) async {
    if (!await _canRequest()) {
      throw const AppRemoteServicesDisabledException();
    }
    final repository = _feedbackRepository;
    if (repository == null) {
      throw const AppContentUnavailableException();
    }
    final normalized = _normalizeDraft(draft);
    if (_feedbackInFlight) {
      throw const FormatException('反馈正在提交，请稍候');
    }
    _feedbackInFlight = true;
    final fingerprint = _fingerprint(normalized);
    final pending = _pendingFeedbackRequest;
    final requestId =
        pending != null && pending.fingerprint == fingerprint
            ? pending.requestId
            : _requestIdGenerator();
    _pendingFeedbackRequest = _PendingFeedbackRequest(fingerprint, requestId);
    try {
      await repository.submitFeedback(normalized, requestId: requestId);
      _pendingFeedbackRequest = null;
    } on FeedbackSubmissionUnknownException catch (
      diagnosticError,
      diagnosticStack
    ) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      // 结果未知：保留幂等键，用户主动重试时复用。
      rethrow;
    } on PublicHttpException catch (error, diagnosticStack) {
      AppLogger.error(error, stackTrace: diagnosticStack);
      // 429 在服务端限流处就被拒绝，没有走到按 request_id 去重的写入，因此
      // 它不能证明上一次尝试没有入库。若此时丢弃幂等键，用户稍后重试会生成
      // 新键，把同一份反馈写第二次。
      if (error.statusCode == 429) rethrow;
      // 其余 4xx 在写入前被拒绝，可安全丢弃幂等键。
      _pendingFeedbackRequest = null;
      rethrow;
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      // 明确失败：服务端未写入，丢弃幂等键。
      _pendingFeedbackRequest = null;
      rethrow;
    } finally {
      _feedbackInFlight = false;
    }
  }

  static AppFeedbackDraft _normalizeDraft(AppFeedbackDraft draft) {
    final content = draft.content.trim();
    final contact = draft.contact.trim();
    final diagnosticLog = draft.diagnosticLog.trim();
    final normalized = AppFeedbackDraft(
      category: draft.category,
      content: content,
      contact: contact,
      diagnosticLog: diagnosticLog,
    );
    if (content.isEmpty) {
      throw const FormatException('反馈内容不能为空');
    }
    if (content.runes.length > normalized.contentLengthLimit) {
      throw const FormatException('反馈内容长度不合法');
    }
    if (diagnosticLog.runes.length > kFeedbackMaxDiagnosticLength) {
      throw const FormatException('诊断信息长度不合法');
    }
    if (contact.runes.length > kFeedbackMaxContactLength) {
      throw const FormatException('联系方式长度不合法');
    }
    return normalized;
  }

  static String _fingerprint(AppFeedbackDraft draft) => [
    draft.category.apiValue,
    draft.content,
    draft.contact,
    draft.diagnosticLog,
  ].join('\u0000');

  static String _generateRequestId() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex =
        bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
    return [
      hex.substring(0, 8),
      hex.substring(8, 12),
      hex.substring(12, 16),
      hex.substring(16, 20),
      hex.substring(20),
    ].join('-');
  }
}

class _PendingFeedbackRequest {
  const _PendingFeedbackRequest(this.fingerprint, this.requestId);

  final String fingerprint;
  final String requestId;
}
