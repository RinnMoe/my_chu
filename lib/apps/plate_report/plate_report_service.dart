import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../../capabilities/east8_time.dart';
import '../../services/failure_details.dart';
import '../../services/logging/logger.dart';
import '../../services/privacy_agreement_service.dart';
import '../../services/public_http_client.dart';
import 'plate_report_models.dart';

/// Persists a random 32-hex local ticket used solely for daily deduplication
/// and per-device rate limiting on `/api/plate*`. Independent of campus accounts.
class PlateDeviceTicketStore {
  PlateDeviceTicketStore({
    Future<SharedPreferences> Function()? prefs,
    Random? random,
  }) : _prefs = prefs ?? SharedPreferences.getInstance,
       _random = random;

  static const storageKey = 'plate_report.device_ticket.v1';
  static final RegExp _ticketPattern = RegExp(r'^[0-9a-f]{32}$');

  final Future<SharedPreferences> Function() _prefs;
  final Random? _random;
  String? _memoryTicket;

  Future<String> getOrCreate() async {
    final cached = _memoryTicket;
    if (cached != null) return cached;

    SharedPreferences? preferences;
    try {
      preferences = await _prefs();
      final existing = preferences.getString(storageKey);
      if (existing != null && _ticketPattern.hasMatch(existing)) {
        _memoryTicket = existing;
        return existing;
      }
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(
        diagnosticError,
        stackTrace: diagnosticStack,
        context: '读取车牌设备票据失败',
      );
    }

    final generated = _generateHexTicket();
    _memoryTicket = generated;
    if (preferences != null) {
      try {
        final saved = await preferences.setString(storageKey, generated);
        if (!saved) {
          AppLogger.error(
            StateError('SharedPreferences.setString returned false'),
            context: '保存车牌设备票据失败',
          );
        }
      } catch (diagnosticError, diagnosticStack) {
        AppLogger.error(
          diagnosticError,
          stackTrace: diagnosticStack,
          context: '保存车牌设备票据失败',
        );
      }
    }
    return generated;
  }

  String _generateHexTicket() {
    final rng = _random ?? Random.secure();
    final buffer = StringBuffer();
    for (var i = 0; i < 16; i++) {
      final byte = rng.nextInt(256);
      buffer.write(byte.toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }
}

class PlateReportService {
  PlateReportService({
    PublicHttpClient? httpClient,
    PlateDeviceTicketStore? ticketStore,
    Future<bool> Function()? consent,
  }) : _http = httpClient ?? PublicHttpClient(defaultTimeout: _requestTimeout),
       _ownsClient = httpClient == null,
       _ticketStore = ticketStore ?? PlateDeviceTicketStore(),
       _consent = consent ?? PrivacyAgreementService.isAccepted;

  static final Uri _plateEndpoint = Uri.parse(
    'https://chd-charge.pages.dev/api/plate',
  );
  static final Uri _reportEndpoint = Uri.parse(
    'https://chd-charge.pages.dev/api/plate/report',
  );
  static const Duration _requestTimeout = Duration(seconds: 10);

  /// 服务端返回体不合预期：所有解码分支共用同一句，不再逐处重复长句。
  static const PlateException _malformedResponse = PlateException(
    PlateErrorCode.malformed,
    '服务返回异常。',
  );

  /// 车牌号格式校验失败：本地校验与服务端 `bad_plate` 共用同一句。
  static const PlateException _badPlate = PlateException(
    PlateErrorCode.badPlate,
    '车牌号格式不正确。',
  );

  /// 功能关闭：503 与服务端 `plate_disabled` 共用同一句。
  static const PlateException _disabled = PlateException(
    PlateErrorCode.disabled,
    '该功能暂未开放。',
  );

  /// 校区/原因选项失效，两类错误都要求重新选择。
  static const String _invalidOptionMessage = '选项无效，请重选。';

  /// 请求被停止：关闭、取消与传输层中断共用同一句。
  static const PlateException _cancelled = PlateException(
    PlateErrorCode.cancelled,
    '请求已停止。',
  );

  /// 门禁拒绝时的兜底提示：协议被撤回后进程随即退出，页面无需单独的协议文案。
  static const String _gateClosedMessage = '加载失败，请稍后重试。';

  final PublicHttpClient _http;
  final bool _ownsClient;
  final PlateDeviceTicketStore _ticketStore;
  final Future<bool> Function() _consent;
  bool _closed = false;

  Future<PlateConfig> fetchConfig() async {
    await _ensureConsent();
    final response = await _sendGet(
      _plateEndpoint,
      headers: const <String, String>{
        'Accept': 'application/json',
        'Cache-Control': 'no-store',
      },
      context: '获取违规车牌配置失败',
    );
    if (response.statusCode == 503) {
      final body = _tryDecodeJson(response);
      if (body != null && body['error'] == 'plate_disabled') {
        return const PlateConfig.disabled();
      }
    }
    if (response.statusCode != 200) {
      throw _errorFromResponse(response);
    }
    final body = _decodeJsonOrThrow(response);
    if (body['ok'] != true) {
      throw _mapErrorCode(body['error']?.toString());
    }
    final enabled = body['enabled'] == true;
    final campuses = _parseOptions(body['campuses']);
    final reasons = _parseOptions(body['reasons']);
    if (enabled && (campuses.isEmpty || reasons.isEmpty)) {
      throw _malformedResponse;
    }
    return PlateConfig(
      enabled: enabled,
      windowDays: _parsePositiveInt(body['windowDays'], fallback: 180),
      queryDays: _parsePositiveInt(body['queryDays'], fallback: 180),
      maxPerDay: _parsePositiveInt(body['maxPerDay'], fallback: 2),
      reportLimit: _parsePositiveInt(body['reportLimit'], fallback: 5),
      queryLimit: _parsePositiveInt(body['queryLimit'], fallback: 3),
      campuses: campuses,
      reasons: reasons,
    );
  }

  Future<PlateReportResult> submitReport({
    required String plate,
    required String reason,
    required String campus,
  }) async {
    await _ensureConsent();
    final normalized = normalizePlate(plate);
    if (!isValidPlate(normalized)) {
      throw _badPlate;
    }
    final ticket = await _ticketStore.getOrCreate();
    final response = await _sendPostJson(
      _reportEndpoint,
      body: <String, Object>{
        'plate': normalized,
        'reason': reason,
        'campus': campus,
        'src': ticket,
      },
      headers: const <String, String>{
        'Accept': 'application/json',
        'Cache-Control': 'no-store',
      },
      context: '提交违规车牌登记失败',
    );
    if (response.statusCode != 200) {
      throw _errorFromResponse(response);
    }
    final body = _decodeJsonOrThrow(response);
    if (body['ok'] != true) {
      throw _mapErrorCode(body['error']?.toString());
    }
    final total = body['total'];
    if (total is! num || total < 0) {
      throw _malformedResponse;
    }
    return PlateReportResult(
      total: total.toInt(),
      queryDays: _parsePositiveInt(body['queryDays'], fallback: 180),
    );
  }

  Future<PlateQueryResult> queryPlate(String plate) async {
    await _ensureConsent();
    final normalized = normalizePlate(plate);
    if (!isValidPlate(normalized)) {
      throw _badPlate;
    }
    final ticket = await _ticketStore.getOrCreate();
    final uri = _plateEndpoint.replace(
      queryParameters: <String, String>{'q': normalized},
    );
    final response = await _sendGet(
      uri,
      headers: <String, String>{
        'Accept': 'application/json',
        'Cache-Control': 'no-store',
        'x-plate-src': ticket,
      },
      context: '查询违规车牌次数失败',
    );
    if (response.statusCode != 200) {
      throw _errorFromResponse(response);
    }
    final body = _decodeJsonOrThrow(response);
    if (body['ok'] != true) {
      throw _mapErrorCode(body['error']?.toString());
    }
    final countRaw = body['count'];
    if (countRaw is! num || countRaw < 0) {
      throw _malformedResponse;
    }
    final count = countRaw.toInt();
    final listed = body['listed'] == true || count > 0;
    final lastAtRaw = body['lastAt'];
    DateTime? lastAtEast8;
    if (lastAtRaw is num && lastAtRaw > 0) {
      final shifted = DateTime.fromMillisecondsSinceEpoch(
        lastAtRaw.toInt(),
        isUtc: true,
      ).add(east8Offset);
      lastAtEast8 = DateTime(
        shifted.year,
        shifted.month,
        shifted.day,
        shifted.hour,
        shifted.minute,
        shifted.second,
      );
    }
    final byCampus = <String, int>{};
    final rawByCampus = body['byCampus'];
    if (rawByCampus is Map) {
      for (final entry in rawByCampus.entries) {
        final key = entry.key?.toString() ?? '';
        final value = entry.value;
        if (key.isEmpty || value is! num) continue;
        final n = value.toInt();
        if (n > 0) byCampus[key] = n;
      }
    }
    return PlateQueryResult(
      listed: listed,
      count: count,
      lastAtEast8: lastAtEast8,
      byCampus: byCampus,
      queryDays: _parsePositiveInt(body['queryDays'], fallback: 180),
    );
  }

  /// 协议门禁：未同意时不发请求。
  ///
  /// 启动门禁已经保证进入应用即已同意，撤回同意又会直接退出进程，所以这里不再
  /// 输出「请先同意用户协议」这类面向用户的协议文案，只保留可重试的通用提示。
  Future<void> _ensureConsent() async {
    if (_closed) {
      throw _cancelled;
    }
    bool accepted;
    try {
      accepted = await _consent();
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(
        diagnosticError,
        stackTrace: diagnosticStack,
        context: '读取用户协议状态失败',
      );
      throw const PlateException(
        PlateErrorCode.consentRequired,
        _gateClosedMessage,
      );
    }
    if (!accepted) {
      throw const PlateException(
        PlateErrorCode.consentRequired,
        _gateClosedMessage,
      );
    }
  }

  Future<http.Response> _sendGet(
    Uri uri, {
    required Map<String, String> headers,
    required String context,
  }) async {
    try {
      return await _http.get(uri, headers: headers, timeout: _requestTimeout);
    } on PublicHttpException catch (error, diagnosticStack) {
      AppLogger.error(error, stackTrace: diagnosticStack, context: context);
      throw _mapTransportException(error);
    } on StateError catch (error, diagnosticStack) {
      AppLogger.error(error, stackTrace: diagnosticStack, context: context);
      throw _cancelled;
    }
  }

  Future<http.Response> _sendPostJson(
    Uri uri, {
    required Object body,
    required Map<String, String> headers,
    required String context,
  }) async {
    try {
      return await _http.postJson(
        uri,
        body: body,
        headers: headers,
        timeout: _requestTimeout,
      );
    } on PublicHttpException catch (error, diagnosticStack) {
      AppLogger.error(error, stackTrace: diagnosticStack, context: context);
      throw _mapTransportException(error);
    } on StateError catch (error, diagnosticStack) {
      AppLogger.error(error, stackTrace: diagnosticStack, context: context);
      throw _cancelled;
    }
  }

  PlateException _mapTransportException(PublicHttpException error) {
    return switch (error.failureReason) {
      FailureReason.timeout => const PlateException(
        PlateErrorCode.timeout,
        '请求超时，请稍后重试。',
      ),
      FailureReason.cancelled => _cancelled,
      _ => const PlateException(
        PlateErrorCode.network,
        '网络请求失败，请稍后重试。',
      ),
    };
  }

  Map<String, dynamic>? _tryDecodeJson(http.Response response) {
    try {
      return PublicHttpClient.decodeJsonMap(utf8.decode(response.bodyBytes));
    } catch (_) {
      return null;
    }
  }

  Map<String, dynamic> _decodeJsonOrThrow(http.Response response) {
    try {
      return PublicHttpClient.decodeJsonMap(utf8.decode(response.bodyBytes));
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(
        diagnosticError,
        stackTrace: diagnosticStack,
        context: '解析违规车牌服务响应失败',
      );
      throw _malformedResponse;
    }
  }

  PlateException _errorFromResponse(http.Response response) {
    final body = _tryDecodeJson(response);
    final code = body?['error']?.toString();
    if (code != null && code.isNotEmpty) {
      return _mapErrorCode(code);
    }
    if (response.statusCode == 503) {
      return _disabled;
    }
    if (response.statusCode >= 500) {
      return const PlateException(
        PlateErrorCode.network,
        '服务暂时不可用，请稍后重试。',
      );
    }
    return _malformedResponse;
  }

  PlateException _mapErrorCode(String? code) {
    return switch (code) {
      'plate_disabled' => _disabled,
      'duplicate' => const PlateException(
        PlateErrorCode.duplicate,
        '这台设备今天已经登记过这个车牌了。',
      ),
      'daily_full' => const PlateException(
        PlateErrorCode.dailyFull,
        '该车牌今日登记已达上限，明天再来。',
      ),
      'report_limit' => const PlateException(
        PlateErrorCode.reportLimit,
        '今日登记次数已用完，明天再来。',
      ),
      'global_limit' => const PlateException(
        PlateErrorCode.globalLimit,
        '今日全站登记名额已满，明天再来。',
      ),
      'storage_cap' => const PlateException(
        PlateErrorCode.storageCap,
        '登记记录已达容量上限，请待旧记录清理后再试。',
      ),
      'query_limit' => const PlateException(
        PlateErrorCode.queryLimit,
        '今日查询次数已用完，明天再来。',
      ),
      'bad_plate' => _badPlate,
      'bad_campus' => const PlateException(
        PlateErrorCode.badCampus,
        _invalidOptionMessage,
      ),
      'bad_reason' => const PlateException(
        PlateErrorCode.badReason,
        _invalidOptionMessage,
      ),
      _ => const PlateException(PlateErrorCode.unknown, '操作未成功，请稍后重试。'),
    };
  }

  List<PlateOption> _parseOptions(Object? raw) {
    if (raw is! List) return const <PlateOption>[];
    final options = <PlateOption>[];
    for (final item in raw) {
      if (item is! Map) continue;
      final key = item['key']?.toString().trim() ?? '';
      final name = item['name']?.toString().trim() ?? '';
      if (key.isEmpty || name.isEmpty) continue;
      options.add(PlateOption(key: key, name: name));
    }
    return List<PlateOption>.unmodifiable(options);
  }

  int _parsePositiveInt(Object? raw, {required int fallback}) {
    if (raw is num && raw > 0) return raw.toInt();
    return fallback;
  }

  void close() {
    if (_closed) return;
    _closed = true;
    if (_ownsClient) _http.close();
  }
}
