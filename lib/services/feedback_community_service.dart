import 'dart:convert';

import 'app_remote_services_service.dart';
import 'privacy_agreement_service.dart';
import 'public_http_client.dart';
import 'supabase/anonymous_identity.dart';
import 'supabase/supabase_privacy_gate.dart';
import 'supabase/supabase_project_config.dart';

import 'logging/logger.dart';

export 'supabase/anonymous_identity.dart' show CommunityException;

/// Optional public feedback. This identity is separate from all campus sessions.
class FeedbackCommunityService {
  FeedbackCommunityService({
    SupabaseEndpointConfig? config,
    PublicHttpClient? httpClient,
    Future<bool> Function()? allowed,
    Future<String?> Function(String)? readSession,
    Future<void> Function(String, String)? writeSession,
    int Function()? epoch,
  }) : _config = config ?? SupabaseEndpointConfig.fromEnvironment(),
       _http = httpClient ?? PublicHttpClient(),
       _ownsHttp = httpClient == null,
       _allowed = allowed ?? _defaultAllowed,
       _identity =
           config == null &&
                   httpClient == null &&
                   allowed == null &&
                   readSession == null &&
                   writeSession == null &&
                   epoch == null
               ? SupabaseAnonymousIdentity.shared
               : SupabaseAnonymousIdentity(
                 config: config,
                 httpClient: httpClient,
                 allowed: allowed,
                 readSession: readSession,
                 writeSession: writeSession,
                 epoch: epoch,
               ),
       _epoch =
           epoch ??
           (() =>
               PrivacyAgreementService.revision.value * 1000000 +
               AppRemoteServicesService.revision.value);

  static const requiredAgreementVersion =
      SupabasePrivacyGate.requiredAgreementVersion;
  static Future<bool> _defaultAllowed() async =>
      await SupabasePrivacyGate.isAccepted() &&
      await AppRemoteServicesService.isEnabled();

  final SupabaseEndpointConfig? _config;
  final PublicHttpClient _http;
  final bool _ownsHttp;
  final Future<bool> Function() _allowed;
  final SupabaseAnonymousIdentity _identity;
  final int Function() _epoch;
  bool _closed = false;

  static String requestId() => SupabaseAnonymousIdentity.requestId();

  Future<void> _check(int epoch) async {
    if (_closed ||
        _config == null ||
        epoch != _epoch() ||
        !await _allowed() ||
        epoch != _epoch() ||
        _closed) {
      throw const CommunityException(
        AppRemoteServicesDisabledException.gateMessage,
      );
    }
  }

  Future<Map<String, dynamic>> _post(
    Uri uri,
    Object body,
    int epoch, {
    String? token,
  }) async {
    await _check(epoch);
    final response = await _http.postJson(
      uri,
      body: body,
      headers: {
        ..._config!.authHeaders,
        if (token != null) 'Authorization': 'Bearer $token',
      },
    );
    await _check(epoch);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw CommunityException(
        response.statusCode == 429 ? '操作过于频繁，请稍后再试。' : '请求未完成，请刷新后重试。',
        uncertain: response.statusCode >= 500,
      );
    }
    try {
      return jsonDecode(utf8.decode(response.bodyBytes))
          as Map<String, dynamic>;
    } on Object catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      throw const CommunityException('响应未能确认，请刷新后重试。', uncertain: true);
    }
  }

  Future<Map<String, dynamic>> feed({
    String? proposal,
    int offset = 0,
    bool mine = false,
  }) async {
    final epoch = _epoch();
    await _check(epoch);
    final token = await _identity.accessToken(create: false);
    return _post(
      _config!.restUri('rpc/community_feed'),
      {'p_proposal': proposal, 'p_offset': offset, 'p_mine': mine},
      epoch,
      token: token,
    );
  }

  Future<void> write({
    required String action,
    required String id,
    String? proposal,
    String title = '',
    String body = '',
    bool supported = true,
  }) async {
    final epoch = _epoch();
    await _check(epoch);
    final token = await _identity.accessToken(create: true);
    try {
      final result = await _post(
        _config!.restUri('rpc/community_write'),
        {
          'p_action': action,
          'p_id': id,
          'p_proposal': proposal,
          'p_title': title,
          'p_body': body,
          'p_supported': supported,
        },
        epoch,
        token: token,
      );
      if (result['ok'] != true) throw const CommunityException('操作过于频繁，请稍后再试。');
    } on PublicHttpException catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      throw const CommunityException('提交结果未知，请刷新后确认。', uncertain: true);
    }
  }

  void close() {
    _closed = true;
    if (_ownsHttp) _http.close();
  }
}
