import 'dart:convert';
import 'dart:math';

import '../../services/app_remote_services_service.dart';
import '../../services/logging/logger.dart';
import '../../services/public_http_client.dart';
import '../../services/supabase/supabase_privacy_gate.dart';
import '../../services/supabase/supabase_project_config.dart';

class WrappedCampaignStatus {
  const WrappedCampaignStatus({
    required this.status,
    this.startsAt,
    this.endsAt,
  });

  /// One of: `not_started`, `active`, `ended`, `disabled`, `unavailable`.
  final String status;
  final String? startsAt;
  final String? endsAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'status': status,
    if (startsAt != null) 'startsAt': startsAt,
    if (endsAt != null) 'endsAt': endsAt,
  };
}

class WrappedSubmitResult {
  const WrappedSubmitResult({
    required this.ok,
    required this.status,
    this.code,
    this.updated = false,
  });

  final bool ok;
  final String status;
  final String? code;
  final bool updated;

  Map<String, Object?> toJson() => <String, Object?>{
    'ok': ok,
    'status': status,
    'updated': updated,
    if (code != null) 'code': code,
  };
}

/// Handles anonymous campaign window checks and aggregate metric submissions
/// to the `wrapped-stats` Supabase Edge Function.
class WrappedStatsService {
  WrappedStatsService({
    SupabaseEndpointConfig? config,
    PublicHttpClient? httpClient,
    Future<bool> Function()? allowed,
  }) : _config = config ?? SupabaseEndpointConfig.fromEnvironment(),
       _ownsHttpClient = httpClient == null,
       _http = httpClient ?? PublicHttpClient(),
       _allowed = allowed ?? _defaultAllowed;

  static const _functionName = 'wrapped-stats';

  static Future<bool> _defaultAllowed() async =>
      await SupabasePrivacyGate.isAccepted() &&
      await AppRemoteServicesService.isEnabled();

  final SupabaseEndpointConfig? _config;
  final bool _ownsHttpClient;
  final PublicHttpClient _http;
  final Future<bool> Function() _allowed;

  void close() {
    if (_ownsHttpClient) {
      _http.close();
    }
  }

  static String generateActorId() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return 'wrapped_$hex';
  }

  /// Extracts only non-sensitive aggregate counts, 4-digit enrollment year, and
  /// college from a host snapshot. Never includes notes, friends, full rows,
  /// student IDs, names, or class codes.
  static Map<String, Object?> buildSubmissionPayload({
    required int year,
    required String actorId,
    required Map<String, Object?> snapshot,
  }) {
    final sources = _asMap(snapshot['sources']) ?? const <String, Object?>{};
    final enrollmentYear =
        _asInt(snapshot['studentEnrollmentYear']) ??
        _asInt(snapshot['enrollmentYear']);
    final rawCollege = snapshot['college'];
    final college =
        rawCollege is String && rawCollege.trim().isNotEmpty
            ? rawCollege.trim()
            : null;

    final schedule = _asMap(sources['schedule']);
    final scheduleStatus = schedule?['status'];
    final scheduleSummary =
        (scheduleStatus == 'ok' || scheduleStatus == 'partial')
            ? _asMap(schedule?['summary'])
            : null;

    final exams = _asMap(sources['exams']);
    final examsStatus = exams?['status'];
    final examRecords =
        exams != null && (examsStatus == 'ok' || examsStatus == 'partial')
            ? exams['records']
            : null;
    final examCount =
        examRecords is List &&
                (examsStatus == 'ok' || examRecords.isNotEmpty)
            ? examRecords.length
            : null;

    final tron = _asMap(sources['tronclass']);
    final tronSummary = _asMap(tron?['summary']);
    final rawCompleteKinds = tron?['completeKinds'];
    final completeKinds =
        rawCompleteKinds is List
            ? <String>{
              for (final item in rawCompleteKinds)
                if (item is String) item,
            }
            : const <String>{};
    final tronStatus = tron?['status'];
    final tronCourseCount =
        (tronStatus == 'ok' || tronStatus == 'partial')
            ? _asInt(tron?['courseCount'])
            : null;

    final rollcalls =
        completeKinds.contains('rollcalls')
            ? _asMap(tronSummary?['rollcalls'])
            : null;
    final homeworks =
        completeKinds.contains('homework_activities')
            ? _asMap(tronSummary?['homework_activities'])
            : null;
    final tronExams =
        completeKinds.contains('exams') ? _asMap(tronSummary?['exams']) : null;

    final electricityKwh = _sumElectricityKwh(_asMap(sources['electricity']), year);

    return <String, Object?>{
      'year': year,
      'actor_id': actorId,
      'enrollment_year': enrollmentYear,
      'college': college,
      'schedule_sessions': _asInt(scheduleSummary?['sessions']),
      'schedule_courses': _asInt(scheduleSummary?['courses']),
      'schedule_days': _asInt(scheduleSummary?['days']),
      'schedule_morning_days': _asInt(scheduleSummary?['morningDays']),
      'schedule_evening_days': _asInt(scheduleSummary?['eveningDays']),
      'schedule_minutes': _asInt(scheduleSummary?['minutes']),
      'exam_count': examCount,
      'tronclass_courses': tronCourseCount,
      'rollcall_count': _asInt(rollcalls?['count']),
      'rollcall_present': _asInt(rollcalls?['present']),
      'homework_count': _asInt(homeworks?['count']),
      'homework_submitted': _asInt(homeworks?['submittedTotal']),
      'tronclass_exam_count': _asInt(tronExams?['count']),
      'electricity_kwh': electricityKwh,
    };
  }

  Future<WrappedCampaignStatus> fetchCampaignStatus(int year) async {
    if (_config == null || !await _allowed()) {
      return const WrappedCampaignStatus(status: 'disabled');
    }
    try {
      final uri = _config.functionUri(_functionName).replace(
        queryParameters: {'year': '$year'},
      );
      final response = await _http.get(
        uri,
        headers: {'apikey': _config.anonKey, 'accept': 'application/json'},
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return const WrappedCampaignStatus(status: 'unavailable');
      }
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! Map) {
        return const WrappedCampaignStatus(status: 'unavailable');
      }
      final status = decoded['status'];
      if (status != 'not_started' && status != 'active' && status != 'ended') {
        return const WrappedCampaignStatus(status: 'unavailable');
      }
      return WrappedCampaignStatus(
        status: status as String,
        startsAt: decoded['starts_at'] as String?,
        endsAt: decoded['ends_at'] as String?,
      );
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      return const WrappedCampaignStatus(status: 'unavailable');
    }
  }

  Future<WrappedSubmitResult> submitSnapshot({
    required int year,
    required String actorId,
    required Map<String, Object?> snapshot,
  }) async {
    if (_config == null || !await _allowed()) {
      return const WrappedSubmitResult(
        ok: false,
        status: 'disabled',
        code: 'remote_disabled',
      );
    }
    try {
      final payload = buildSubmissionPayload(
        year: year,
        actorId: actorId,
        snapshot: snapshot,
      );
      final uri = _config.functionUri(_functionName);
      final response = await _http.postJson(
        uri,
        body: payload,
        headers: {'apikey': _config.anonKey, 'accept': 'application/json'},
      );
      Map<String, Object?>? decoded;
      try {
        final raw = jsonDecode(utf8.decode(response.bodyBytes));
        decoded = _asMap(raw);
      } on Object {
        decoded = null;
      }

      if (response.statusCode >= 200 &&
          response.statusCode < 300 &&
          decoded?['ok'] == true) {
        return WrappedSubmitResult(
          ok: true,
          status: 'active',
          updated: decoded?['updated'] == true,
        );
      }

      final code = decoded?['code'] as String?;
      final status = decoded?['status'] as String?;
      if (response.statusCode == 409 &&
          (code == 'campaign_not_started' || code == 'campaign_ended')) {
        return WrappedSubmitResult(
          ok: false,
          status:
              status ??
              (code == 'campaign_ended' ? 'ended' : 'not_started'),
          code: code,
        );
      }
      if (response.statusCode == 429) {
        return const WrappedSubmitResult(
          ok: false,
          status: 'active',
          code: 'rate_limited',
        );
      }
      return WrappedSubmitResult(
        ok: false,
        status: status ?? 'unavailable',
        code: code ?? 'submit_failed',
      );
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      return const WrappedSubmitResult(
        ok: false,
        status: 'unavailable',
        code: 'network_error',
      );
    }
  }

  static double? _sumElectricityKwh(Map<String, Object?>? elec, int year) {
    if (elec == null) return null;
    final status = elec['status'];
    if (status != 'ok' && status != 'partial') return null;
    final records = elec['records'];
    if (records is! List || records.isEmpty) return null;
    var total = 0.0;
    var hasPositive = false;
    final prefix = '$year-';
    for (final item in records) {
      final map = _asMap(item);
      final month = map?['month'];
      final kwh = map?['kwh'];
      if (month is! String ||
          !month.trim().startsWith(prefix) ||
          kwh is! num ||
          kwh.isNaN ||
          kwh.isInfinite ||
          kwh < 0) {
        continue;
      }
      total += kwh.toDouble();
      if (kwh > 0) hasPositive = true;
    }
    if (!hasPositive) return null;
    return double.parse(total.toStringAsFixed(2));
  }

  static Map<String, Object?>? _asMap(Object? value) {
    if (value is Map<String, Object?>) return value;
    if (value is Map) {
      return <String, Object?>{
        for (final entry in value.entries)
          if (entry.key is String) entry.key as String: entry.value,
      };
    }
    return null;
  }

  static int? _asInt(Object? value) => value is int ? value : null;
}
