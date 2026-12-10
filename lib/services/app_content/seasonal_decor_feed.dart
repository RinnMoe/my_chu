import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../app_remote_services_service.dart';
import '../logging/logger.dart';
import '../privacy_agreement_service.dart';
import '../public_http_client.dart';
import '../supabase/supabase_privacy_gate.dart';
import '../supabase/supabase_project_config.dart';
import 'seasonal_decor_config.dart';

class SeasonalDecorFeed {
  SeasonalDecorFeed({
    required Future<Iterable<SeasonalDecorCampaign>> Function() fetch,
    required Future<bool> Function() canRead,
    required this.permissions,
  }) : _fetch = fetch,
       _canRead = canRead;

  static final SeasonalDecorFeed shared = _create();
  static const table = 'app_seasonal_decor';
  static const pageSize = 20;
  static const requestTimeout = Duration(seconds: 8);

  static SeasonalDecorFeed _create() {
    final config = SupabaseEndpointConfig.fromEnvironment();
    final http = config == null ? null : PublicHttpClient();
    return SeasonalDecorFeed(
      permissions: Listenable.merge([
        AppRemoteServicesService.revision,
        PrivacyAgreementService.revision,
      ]),
      canRead:
          () async =>
              config != null &&
              await AppRemoteServicesService.isEnabled() &&
              await SupabasePrivacyGate.isAccepted(),
      fetch: () => read(config!, http!),
    );
  }

  final Listenable permissions;
  final Future<Iterable<SeasonalDecorCampaign>> Function() _fetch;
  final Future<bool> Function() _canRead;
  final Set<String> _played = {};
  Future<List<SeasonalDecorCampaign>>? _pending;
  int _generation = 0;

  bool claimPlayback(String id) => _played.add(id);

  void invalidate() {
    _generation++;
    _pending = null;
  }

  Future<List<SeasonalDecorCampaign>> refresh() =>
      _pending ??= _refresh(_generation);

  Future<List<SeasonalDecorCampaign>> _refresh(int generation) async {
    try {
      if (!await _canRead() || generation != _generation) return const [];
      final campaigns = await _fetch();
      if (generation != _generation || !await _canRead()) return const [];
      return generation == _generation ? campaigns.toList() : const [];
    } catch (error, stackTrace) {
      AppLogger.error(
        error,
        stackTrace: stackTrace,
        context: '首页彩蛋读取失败（已忽略：${error.runtimeType}）',
      );
      return const [];
    } finally {
      if (generation == _generation) _pending = null;
    }
  }

  static Future<Iterable<SeasonalDecorCampaign>> read(
    SupabaseEndpointConfig config,
    PublicHttpClient http,
  ) async {
    final response = await http.get(
      config.restUri(
        table,
        query: const {
          // 已发布且处于生效期由 RLS 约束；`status` 未授予 anon，显式过滤会
          // 触发列权限错误，不要把它当作“第二道防线”加回来。
          'select':
              'id,starts_at,ends_at,priority,schema_version,greeting,'
              'play_duration_ms,appearance',
          'schema_version': 'eq.1',
          'order': 'priority.desc,starts_at.desc,id.asc',
          'limit': '$pageSize',
        },
      ),
      headers: config.authHeaders,
      timeout: requestTimeout,
    );
    if (response.statusCode != 200) {
      throw PublicHttpException(
        'Supabase 彩蛋不可用（HTTP ${response.statusCode}）',
        statusCode: response.statusCode,
      );
    }
    final decoded = jsonDecode(
      utf8.decode(response.bodyBytes, allowMalformed: true),
    );
    if (decoded is! List || decoded.length > pageSize) {
      throw const FormatException('Supabase 彩蛋返回结构异常');
    }
    return decoded.map(SeasonalDecorCampaign.tryParse).nonNulls;
  }
}
