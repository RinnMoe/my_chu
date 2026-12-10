/// Mainland China provincial license plate prefixes, with Shaanxi first for campus use.
const List<String> kPlateProvincePrefixes = <String>[
  '陕',
  '京',
  '津',
  '冀',
  '晋',
  '蒙',
  '辽',
  '吉',
  '黑',
  '沪',
  '苏',
  '浙',
  '皖',
  '闽',
  '赣',
  '鲁',
  '豫',
  '鄂',
  '湘',
  '粤',
  '桂',
  '琼',
  '渝',
  '川',
  '贵',
  '云',
  '藏',
  '甘',
  '青',
  '宁',
  '新',
];

final RegExp _hyphenVariantsPattern = RegExp(r'[\u2010-\u2015\u2212]');
final RegExp _fullWidthAsciiPattern = RegExp(r'[\uFF01-\uFF5E]');
final RegExp _whitespacePattern = RegExp(r'\s+');
final RegExp _singleChinesePattern = RegExp(r'^[\u4e00-\u9fa5]$');
final RegExp _leadingChinesePattern = RegExp(r'^[\u4e00-\u9fa5]');
final RegExp _validPlatePattern = RegExp(r'^[\u4e00-\u9fa5][A-Z0-9]{5,8}$');
final RegExp _nonPlateBodyCharPattern = RegExp(r'[^A-Z0-9]');

/// Normalizes a license plate string using the same rules as the backend worker:
/// unify dash variants, convert full-width ASCII to half-width, strip whitespace,
/// and convert to uppercase.
String normalizePlate(String raw) {
  final unified = raw.replaceAll(_hyphenVariantsPattern, '-');
  final halfWidth = unified.replaceAllMapped(
    _fullWidthAsciiPattern,
    (match) => String.fromCharCode(match.group(0)!.codeUnitAt(0) - 0xFEE0),
  );
  return halfWidth.replaceAll(_whitespacePattern, '').toUpperCase();
}

/// Returns true when [normalized] matches `<single CJK char><5-8 A-Z/0-9>`.
bool isValidPlate(String normalized) => _validPlatePattern.hasMatch(normalized);

/// Returns true when [value] is a single CJK unified ideograph.
bool isSingleChineseChar(String value) => _singleChinesePattern.hasMatch(value);

/// Splits raw text pasted or typed into the plate body field into an optional
/// leading Chinese prefix and an uppercase alphanumeric body. Length is
/// validated separately so the user can correct an overlong input.
({String? prefix, String body}) splitPlateInput(String raw) {
  final normalized = normalizePlate(raw);
  if (normalized.isEmpty) {
    return (prefix: null, body: '');
  }
  String? prefix;
  var remainder = normalized;
  if (_leadingChinesePattern.hasMatch(normalized)) {
    prefix = normalized.substring(0, 1);
    remainder = normalized.substring(1);
  }
  final body = remainder.replaceAll(_nonPlateBodyCharPattern, '');
  return (prefix: prefix, body: body);
}

class PlateOption {
  const PlateOption({required this.key, required this.name});

  final String key;
  final String name;
}

class PlateConfig {
  const PlateConfig({
    required this.enabled,
    required this.windowDays,
    required this.queryDays,
    required this.maxPerDay,
    required this.reportLimit,
    required this.queryLimit,
    required this.campuses,
    required this.reasons,
  });

  const PlateConfig.disabled({
    this.windowDays = 180,
    this.queryDays = 180,
    this.maxPerDay = 2,
    this.reportLimit = 5,
    this.queryLimit = 3,
  }) : enabled = false,
       campuses = const <PlateOption>[],
       reasons = const <PlateOption>[];

  final bool enabled;
  final int windowDays;
  final int queryDays;
  final int maxPerDay;
  final int reportLimit;
  final int queryLimit;
  final List<PlateOption> campuses;
  final List<PlateOption> reasons;

  String campusName(String key) {
    for (final campus in campuses) {
      if (campus.key == key) return campus.name;
    }
    return key;
  }
}

class PlateReportResult {
  const PlateReportResult({required this.total, required this.queryDays});

  final int total;
  final int queryDays;
}

class PlateQueryResult {
  const PlateQueryResult({
    required this.listed,
    required this.count,
    required this.lastAtEast8,
    required this.byCampus,
    required this.queryDays,
  });

  final bool listed;
  final int count;
  final DateTime? lastAtEast8;
  final Map<String, int> byCampus;
  final int queryDays;
}

enum PlateErrorCode {
  disabled,
  badPlate,
  badCampus,
  badReason,
  duplicate,
  dailyFull,
  reportLimit,
  queryLimit,
  globalLimit,
  storageCap,
  consentRequired,
  network,
  timeout,
  cancelled,
  malformed,
  unknown,
}

class PlateException implements Exception {
  const PlateException(this.code, this.message);

  final PlateErrorCode code;
  final String message;

  @override
  String toString() => message;
}
