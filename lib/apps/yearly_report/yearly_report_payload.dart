import 'dart:convert';
import 'dart:typed_data';

import '../../capabilities/east8_time.dart';
import '../tronclass/tronclass_service.dart';

typedef YearlyJson = Map<String, Object?>;

/// Strict closed-whitelist request parsed from `MyCHUYearlyBridge`.
class YearlyBridgeRequest {
  const YearlyBridgeRequest({
    required this.id,
    required this.method,
    this.params,
  });

  final String id;
  final String method;
  final Map<String, Object?>? params;

  static const _maxSmallPayloadBytes = 512;
  static const _maxCardPayloadBytes = 11 * 1024 * 1024;
  static const _maxIdLength = 64;

  static const _noParamMethods = {
    'yearly.init',
    'yearly.close',
    'yearly.debug.export',
    'yearly.pk.submit',
  };
  static const _cardMethods = {'yearly.card.save', 'yearly.card.share'};

  static YearlyBridgeRequest? parse(Object? raw) {
    if (raw is! String || raw.isEmpty) return null;
    if (raw.length > _maxCardPayloadBytes) return null;
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    for (final key in decoded.keys) {
      if (key is! String ||
          (key != 'id' && key != 'method' && key != 'params')) {
        return null;
      }
    }
    final id = decoded['id'];
    final method = decoded['method'];
    if (id is! String || id.isEmpty || id.length > _maxIdLength) return null;
    if (method is! String) return null;

    final isCardMethod = _cardMethods.contains(method);
    if (!isCardMethod && raw.length > _maxSmallPayloadBytes) return null;

    final hasParams = decoded.containsKey('params');
    final rawParams = decoded['params'];

    if (_noParamMethods.contains(method)) {
      if (hasParams && rawParams != null) return null;
      return YearlyBridgeRequest(id: id, method: method);
    }

    if (method == 'yearly.collect') {
      if (!hasParams || rawParams == null) {
        return YearlyBridgeRequest(id: id, method: method);
      }
      if (rawParams is! Map) return null;
      final params = <String, Object?>{};
      for (final entry in rawParams.entries) {
        if (entry.key != 'force' || entry.value is! bool) return null;
        params['force'] = entry.value;
      }
      return YearlyBridgeRequest(id: id, method: method, params: params);
    }

    if (isCardMethod) {
      if (!hasParams || rawParams is! Map || rawParams.length != 1) return null;
      final pngBase64 = rawParams['pngBase64'];
      if (pngBase64 is! String || pngBase64.isEmpty) return null;
      return YearlyBridgeRequest(
        id: id,
        method: method,
        params: {'pngBase64': pngBase64},
      );
    }

    return null;
  }

  bool get forceCollect => params?['force'] == true;
  String? get pngBase64 => params?['pngBase64'] as String?;
}

const _pngDataUrlPrefix = 'data:image/png;base64,';
const _pngSignature = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];

/// Decodes and validates a PNG payload (with optional exact data-URL prefix).
Uint8List? decodeWrappedPngBase64(
  String raw, {
  int maxBytes = 8 * 1024 * 1024,
}) {
  final encoded =
      raw.startsWith(_pngDataUrlPrefix)
          ? raw.substring(_pngDataUrlPrefix.length)
          : raw;
  if (encoded.isEmpty) return null;
  Uint8List bytes;
  try {
    bytes = base64Decode(encoded);
  } on FormatException {
    return null;
  }
  if (bytes.length <= _pngSignature.length || bytes.length > maxBytes) {
    return null;
  }
  for (var i = 0; i < _pngSignature.length; i++) {
    if (bytes[i] != _pngSignature[i]) return null;
  }
  return bytes;
}

/// Converts a raw host `YearlyBridge.collect` snapshot into the view model
/// consumed by `assets/yearly_report/wrapped-2026.js`.
///
/// Only non-sensitive aggregate/display fields are emitted; raw account IDs,
/// names, note bodies, and friend names are never included.
class YearlyReportPayload {
  YearlyReportPayload._();

  static const _trackedSources = <String>[
    'schedule',
    'calendar',
    'exams',
    'tronclass',
    'electricity',
    'notes',
    'friends',
  ];

  static final _isoDatePrefix = RegExp(r'^(\d{4}-\d{2}-\d{2})');
  static final _monthKeyPattern = RegExp(r'^(\d{4})-(\d{2})$');

  static YearlyJson fromSnapshot(YearlyJson snapshot, {DateTime? now}) {
    final targetYear = snapshot['year'] as int? ?? (now ?? east8Now()).year;
    final generatedAt =
        snapshot['generatedAt'] as String? ??
        DateTime.now().toUtc().toIso8601String();
    final enrollmentYear = snapshot['enrollmentYear'] as int?;
    final studentEnrollmentYear =
        snapshot['studentEnrollmentYear'] as int? ?? enrollmentYear;
    final rawCollege = snapshot['college'];
    final college =
        rawCollege is String && rawCollege.trim().isNotEmpty
            ? rawCollege.trim()
            : null;
    final rawSources = snapshot['sources'];
    final sources =
        rawSources is Map
            ? <String, Object?>{
              for (final entry in rawSources.entries)
                if (entry.key is String) entry.key as String: entry.value,
            }
            : const <String, Object?>{};
    final rawCardOptions = snapshot['cardOptions'];
    final cardOptions =
        rawCardOptions is Map
            ? Map<String, Object?>.from(rawCardOptions)
            : <String, Object?>{};

    final parsedGenerated = parseEast8(generatedAt);
    final asOfDate = parsedGenerated ?? now ?? east8Now();
    final asOf = '${asOfDate.month} 月 ${asOfDate.day} 日';

    final scheduleMap = _asMap(sources['schedule']);
    final scheduleData = _buildSchedule(scheduleMap);

    final examsMap = _asMap(sources['exams']);
    final exams = _buildExams(
      examsMap,
      targetYear: targetYear,
      includeNextJan: enrollmentYear == targetYear,
    );

    final tronMap = _asMap(sources['tronclass']);
    final activity = _asMap(tronMap?['summary']) ?? <String, Object?>{};
    final completeKinds = _asStringList(tronMap?['completeKinds']);
    final tronRecords = _asMapList(tronMap?['records']);
    final deadline = _computeModalDeadline(tronRecords);
    final autumnActivity =
        enrollmentYear == targetYear
            ? _buildAutumnActivity(
              tronRecords,
              year: targetYear,
              now: now ?? east8Now(),
            )
            : null;

    final electricity = _buildElectricity(
      _asMap(sources['electricity']),
      targetYear,
    );
    final notes = _buildNotes(_asMap(sources['notes']));

    final sourceStatuses = <String, String>{
      for (final key in _trackedSources)
        key: (_asMap(sources[key])?['status'] as String?) ?? 'unavailable',
    };

    return <String, Object?>{
      'schemaVersion': 1,
      'year': targetYear,
      'generatedAt': generatedAt,
      'asOf': asOf,
      if (enrollmentYear != null) 'enrollmentYear': enrollmentYear,
      if (studentEnrollmentYear != null)
        'studentEnrollmentYear': studentEnrollmentYear,
      if (college != null) 'college': college,
      'rows': scheduleData.rows,
      'minutes': scheduleData.minutes,
      'exams': exams,
      if (deadline != null) 'deadline': deadline,
      'activity': activity,
      if (autumnActivity != null) 'autumnActivity': autumnActivity,
      'completeKinds': completeKinds,
      'cardOptions': cardOptions,
      'sourceStatuses': sourceStatuses,
      if (electricity != null) 'electricity': electricity,
      if (notes != null) 'notes': notes,
    };
  }

  static ({List<List<Object?>> rows, int minutes}) _buildSchedule(
    Map<String, Object?>? schedule,
  ) {
    final rawRecords = _asMapList(schedule?['records']);
    final sortable = <({String date, List<Object?> tuple})>[];
    for (final rec in rawRecords) {
      final date = rec['date'];
      final startTime = rec['startTime'];
      final startPeriod = rec['startPeriod'];
      final endPeriod = rec['endPeriod'];
      final name = rec['name'];
      final location = rec['location'];
      if (date is! String ||
          !_isoDatePrefix.hasMatch(date) ||
          startTime is! String ||
          startPeriod is! int ||
          endPeriod is! int ||
          name is! String) {
        continue;
      }
      final mmdd = date.substring(5, 10);
      final locText = location is String ? location : '';
      sortable.add((
        date: date,
        tuple: <Object?>[
          mmdd,
          startTime,
          startPeriod,
          endPeriod,
          name,
          locText,
        ],
      ));
    }
    sortable.sort((a, b) {
      final byDate = a.date.compareTo(b.date);
      if (byDate != 0) return byDate;
      final byTime = (a.tuple[1] as String).compareTo(b.tuple[1] as String);
      if (byTime != 0) return byTime;
      final byPeriod = (a.tuple[2] as int).compareTo(b.tuple[2] as int);
      if (byPeriod != 0) return byPeriod;
      return (a.tuple[4] as String).compareTo(b.tuple[4] as String);
    });
    final summary = _asMap(schedule?['summary']);
    final minutes = summary?['minutes'] is int ? summary!['minutes'] as int : 0;
    return (rows: [for (final item in sortable) item.tuple], minutes: minutes);
  }

  static List<List<String>> _buildExams(
    Map<String, Object?>? examsMap, {
    required int targetYear,
    required bool includeNextJan,
  }) {
    final seen = <(String, String)>{};
    final result = <List<String>>[];

    void addList(Object? raw) {
      for (final rec in _asMapList(raw)) {
        final rawDate = rec['date'];
        final name = rec['name'];
        if (rawDate is! String || name is! String || name.trim().isEmpty) {
          continue;
        }
        final match = RegExp(r'\b(\d{4}-\d{2}-\d{2})\b').firstMatch(rawDate);
        if (match == null) continue;
        final normalizedDate = match.group(1)!;
        final cleanName = name.trim();
        if (seen.add((normalizedDate, cleanName))) {
          result.add(<String>[normalizedDate, cleanName]);
        }
      }
    }

    addList(examsMap?['records']);
    if (includeNextJan) {
      final nextPrefix = '${targetYear + 1}-01-';
      for (final rec in _asMapList(examsMap?['nextJanRecords'])) {
        final rawDate = rec['date'];
        final name = rec['name'];
        if (rawDate is! String || name is! String || name.trim().isEmpty) {
          continue;
        }
        final match = RegExp(r'\b(\d{4}-\d{2}-\d{2})\b').firstMatch(rawDate);
        if (match == null) continue;
        final normalizedDate = match.group(1)!;
        if (!normalizedDate.startsWith(nextPrefix)) continue;
        final cleanName = name.trim();
        if (seen.add((normalizedDate, cleanName))) {
          result.add(<String>[normalizedDate, cleanName]);
        }
      }
    }

    result.sort((a, b) {
      final byDate = a[0].compareTo(b[0]);
      return byDate != 0 ? byDate : a[1].compareTo(b[1]);
    });
    return result;
  }

  static List<Object>? _computeModalDeadline(
    List<Map<String, Object?>> tronRecords,
  ) {
    final counts = <String, int>{};
    for (final rec in tronRecords) {
      if (rec['kind'] != 'homework_activities') continue;
      final endRaw = rec['end'];
      if (endRaw is! String) continue;
      final dt = parseEast8(endRaw);
      if (dt == null) continue;
      final hhmm = '${_two(dt.hour)}:${_two(dt.minute)}';
      counts.update(hhmm, (v) => v + 1, ifAbsent: () => 1);
    }
    if (counts.isEmpty) return null;
    String? bestKey;
    var bestCount = 0;
    for (final entry in counts.entries) {
      if (entry.value > bestCount ||
          (entry.value == bestCount &&
              (bestKey == null || entry.key.compareTo(bestKey) > 0))) {
        bestKey = entry.key;
        bestCount = entry.value;
      }
    }
    if (bestKey == null) return null;
    return <Object>[bestKey, bestCount];
  }

  static Map<String, Object?> _buildAutumnActivity(
    List<Map<String, Object?>> tronRecords, {
    required int year,
    required DateTime now,
  }) {
    final cutoff = '$year-09-01';
    final autumnRecords = <Map<String, Object?>>[
      for (final rec in tronRecords)
        if (rec['date'] is String &&
            (rec['date'] as String).compareTo(cutoff) >= 0)
          rec,
    ];
    final summary = TronclassService.activitySummary(autumnRecords, now);

    // Earliest autumn homework deadline.
    List<String>? firstDeadline;
    DateTime? earliestEnd;
    for (final rec in autumnRecords) {
      if (rec['kind'] != 'homework_activities') continue;
      final endDt = parseEast8(rec['end'] as String?);
      final course = rec['course'];
      if (endDt == null || course is! String) continue;
      if (endDt.year < year || (endDt.year == year && endDt.month < 9)) {
        continue;
      }
      if (earliestEnd == null || endDt.isBefore(earliestEnd)) {
        earliestEnd = endDt;
        firstDeadline = <String>[
          '${_two(endDt.month)}-${_two(endDt.day)}',
          '${_two(endDt.hour)}:${_two(endDt.minute)}',
          course,
        ];
      }
    }

    // Earliest autumn rollcall.
    List<String>? firstRollcall;
    DateTime? earliestRollcall;
    for (final rec in autumnRecords) {
      if (rec['kind'] != 'rollcalls') continue;
      final dt = parseEast8(rec['date'] as String?);
      final course = rec['course'];
      if (dt == null || course is! String) continue;
      if (earliestRollcall == null || dt.isBefore(earliestRollcall)) {
        earliestRollcall = dt;
        firstRollcall = <String>['${_two(dt.month)}-${_two(dt.day)}', course];
      }
    }

    return <String, Object?>{
      ...summary,
      if (firstDeadline != null) 'firstDeadline': firstDeadline,
      if (firstRollcall != null) 'firstRollcall': firstRollcall,
    };
  }

  static List<double>? _buildElectricity(
    Map<String, Object?>? elecMap,
    int targetYear,
  ) {
    final records = _asMapList(elecMap?['records']);
    if (records.isEmpty) return null;
    final months = List<double>.filled(12, 0.0);
    var hasPositive = false;
    for (final rec in records) {
      final monthStr = rec['month'];
      final kwh = rec['kwh'];
      if (monthStr is! String || kwh is! num || kwh.isNaN || kwh.isInfinite) {
        continue;
      }
      final match = _monthKeyPattern.firstMatch(monthStr.trim());
      if (match == null) continue;
      final y = int.tryParse(match.group(1)!);
      final m = int.tryParse(match.group(2)!);
      if (y != targetYear || m == null || m < 1 || m > 12) continue;
      months[m - 1] += kwh.toDouble();
      if (kwh > 0) hasPositive = true;
    }
    if (!hasPositive) return null;
    return [for (final v in months) double.parse(v.toStringAsFixed(2))];
  }

  static Map<String, Object?>? _buildNotes(Map<String, Object?>? notesMap) {
    if (notesMap?['status'] != 'ok') return null;
    final records = _asMapList(notesMap?['records']);
    if (records.isEmpty) return null;
    var characters = 0;
    for (final rec in records) {
      final count = rec['characters'];
      if (count is int && count > 0) characters += count;
    }
    return <String, Object?>{'count': records.length, 'characters': characters};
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

  static List<Map<String, Object?>> _asMapList(Object? value) {
    if (value is! List) return const [];
    return [
      for (final item in value)
        if (_asMap(item) case final map?) map,
    ];
  }

  static List<String> _asStringList(Object? value) {
    if (value is! List) return const [];
    return [
      for (final item in value)
        if (item is String) item,
    ];
  }

  static String _two(int n) => n.toString().padLeft(2, '0');
}
