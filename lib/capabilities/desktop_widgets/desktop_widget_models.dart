import '../academic_schedule/recent_schedule.dart';
import 'dart:convert';

import '../../services/logging/logger.dart';
import 'desktop_widget_preferences.dart';

String formatDesktopWidgetWeekCellText(
  String raw, {
  int maxUnitsPerLine = 6,
  int maxLines = 2,
}) {
  final normalized = raw.trim().replaceAll(RegExp(r'\s+'), ' ');
  if (normalized.isEmpty || maxUnitsPerLine <= 0 || maxLines <= 0) return '';
  final cps = normalized.runes.toList(growable: false);
  int unitsOf(int cp) => cp <= 0x7F ? 1 : 2;
  final lines = <String>[];
  var index = 0;

  for (var lineIndex = 0; lineIndex < maxLines; lineIndex++) {
    while (index < cps.length && cps[index] == 0x20) {
      index++;
    }
    if (index >= cps.length) break;

    final isLast = lineIndex == maxLines - 1;
    if (isLast) {
      var remainingUnits = 0;
      for (var j = index; j < cps.length; j++) {
        remainingUnits += unitsOf(cps[j]);
      }
      if (remainingUnits <= maxUnitsPerLine) {
        lines.add(String.fromCharCodes(cps.sublist(index)).trimRight());
        index = cps.length;
        break;
      }
      final limit = (maxUnitsPerLine - 1).clamp(1, maxUnitsPerLine);
      final buf = StringBuffer();
      var used = 0;
      while (index < cps.length) {
        final w = unitsOf(cps[index]);
        if (used > 0 && used + w > limit) break;
        buf.writeCharCode(cps[index]);
        used += w;
        index++;
      }
      lines.add('${buf.toString().trimRight()}…');
      break;
    }

    final buf = StringBuffer();
    var used = 0;
    while (index < cps.length) {
      final w = unitsOf(cps[index]);
      if (used > 0 && used + w > maxUnitsPerLine) break;
      buf.writeCharCode(cps[index]);
      used += w;
      index++;
    }
    lines.add(buf.toString().trimRight());
    if (index >= cps.length) break;
  }

  return lines.join('\n');
}

enum DesktopWidgetScheduleStatus {
  signedOut,
  noSchedule,
  calendarUnavailable,
  ready,
}

class DesktopWidgetStyleV1 {
  final String palette;
  final bool showWeekend;
  final bool showTomorrowWhenDone;
  final double backgroundOpacity;
  final bool compatibilityMode;

  const DesktopWidgetStyleV1({
    this.palette = 'classic',
    this.showWeekend = true,
    this.showTomorrowWhenDone = true,
    this.backgroundOpacity = 1.0,
    this.compatibilityMode = false,
  });

  Map<String, Object?> toJson() => {
    'palette': normalizeDesktopWidgetPalette(palette),
    'showWeekend': showWeekend,
    'showTomorrowWhenDone': showTomorrowWhenDone,
    'backgroundOpacity': normalizeDesktopWidgetOpacity(backgroundOpacity),
    'compatibilityMode': compatibilityMode,
  };

  factory DesktopWidgetStyleV1.fromJson(Object? raw) {
    if (raw is! Map) return const DesktopWidgetStyleV1();
    final palette = raw['palette'];
    final showWeekend = raw['showWeekend'];
    final showTomorrowWhenDone = raw['showTomorrowWhenDone'];
    final compatibilityMode = raw['compatibilityMode'];
    return DesktopWidgetStyleV1(
      palette: normalizeDesktopWidgetPalette(
        palette is String ? palette : null,
      ),
      showWeekend: showWeekend is bool ? showWeekend : true,
      showTomorrowWhenDone:
          showTomorrowWhenDone is bool ? showTomorrowWhenDone : true,
      backgroundOpacity: normalizeDesktopWidgetOpacity(
        raw['backgroundOpacity'],
      ),
      compatibilityMode:
          compatibilityMode is bool ? compatibilityMode : false,
    );
  }
}

class DesktopWidgetPeriodTimeV1 {
  final int period;
  final String startTime;
  final String endTime;

  const DesktopWidgetPeriodTimeV1({
    required this.period,
    required this.startTime,
    required this.endTime,
  });

  Map<String, Object?> toJson() => {
    'period': period,
    'startTime': startTime,
    'endTime': endTime,
  };

  static final _timePattern = RegExp(r'^\d{2}:\d{2}$');

  factory DesktopWidgetPeriodTimeV1.fromJson(Map<String, dynamic> json) {
    final period = json['period'];
    final startTime = json['startTime'];
    final endTime = json['endTime'];
    if (period is! int ||
        period < 1 ||
        period > 11 ||
        startTime is! String ||
        endTime is! String ||
        !_timePattern.hasMatch(startTime) ||
        !_timePattern.hasMatch(endTime)) {
      throw const FormatException('桌面课表 periodTime 无效');
    }
    return DesktopWidgetPeriodTimeV1(
      period: period,
      startTime: startTime,
      endTime: endTime,
    );
  }
}

class DesktopWidgetOccurrenceV1 {
  final String id;
  final String date;
  final String courseName;
  final String location;
  final int startPeriod;
  final int endPeriod;
  final String periodLabel;
  final String? startTime;
  final String? endTime;

  const DesktopWidgetOccurrenceV1({
    required this.id,
    required this.date,
    required this.courseName,
    required this.location,
    required this.startPeriod,
    required this.endPeriod,
    required this.periodLabel,
    required this.startTime,
    required this.endTime,
  });

  Map<String, Object?> toJson() => {
    'id': id,
    'date': date,
    'courseName': courseName,
    'location': location,
    'startPeriod': startPeriod,
    'endPeriod': endPeriod,
    'periodLabel': periodLabel,
    'startTime': startTime,
    'endTime': endTime,
  };

  factory DesktopWidgetOccurrenceV1.fromJson(Map<String, dynamic> json) {
    final date = json['date'];
    final id = json['id'];
    final courseName = json['courseName'];
    final location = json['location'];
    final periodLabel = json['periodLabel'];
    final startPeriod = json['startPeriod'];
    final endPeriod = json['endPeriod'];
    final startTime = json['startTime'];
    final endTime = json['endTime'];
    if (date is! String ||
        !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(date) ||
        id is! String ||
        id.isEmpty ||
        courseName is! String ||
        courseName.isEmpty ||
        location is! String ||
        periodLabel is! String ||
        startPeriod is! int ||
        endPeriod is! int ||
        startPeriod < 1 ||
        endPeriod < startPeriod ||
        (startTime != null && startTime is! String) ||
        (endTime != null && endTime is! String)) {
      throw const FormatException('桌面课表 occurrence 无效');
    }
    return DesktopWidgetOccurrenceV1(
      id: id,
      date: date,
      courseName: courseName,
      location: location,
      startPeriod: startPeriod,
      endPeriod: endPeriod,
      periodLabel: periodLabel,
      startTime: startTime as String?,
      endTime: endTime as String?,
    );
  }
}

class DesktopWidgetScheduleV1 {
  final DesktopWidgetScheduleStatus status;
  final String? semesterId;
  final String? firstWeekStartDate;
  final int? maxWeek;
  final List<DesktopWidgetOccurrenceV1> occurrences;
  final List<DesktopWidgetPeriodTimeV1> periodTimes;

  DesktopWidgetScheduleV1({
    required this.status,
    this.semesterId,
    this.firstWeekStartDate,
    this.maxWeek,
    List<DesktopWidgetOccurrenceV1> occurrences = const [],
    List<DesktopWidgetPeriodTimeV1> periodTimes = const [],
  }) : occurrences = List.unmodifiable(occurrences),
       periodTimes = List.unmodifiable(periodTimes) {
    if ((firstWeekStartDate == null) != (maxWeek == null) ||
        (maxWeek != null && maxWeek! < 1)) {
      throw ArgumentError('周课表日期元数据无效');
    }
    if (firstWeekStartDate != null) {
      final date = DateTime.tryParse(firstWeekStartDate!);
      if (date == null ||
          date.toIso8601String().substring(0, 10) != firstWeekStartDate ||
          date.weekday != DateTime.monday ||
          status != DesktopWidgetScheduleStatus.ready) {
        throw ArgumentError('周课表首周必须从周一开始');
      }
    }
    if (status != DesktopWidgetScheduleStatus.ready && occurrences.isNotEmpty) {
      throw ArgumentError('只有 ready 课表可以包含课程 occurrence');
    }
    if (status != DesktopWidgetScheduleStatus.ready && semesterId != null) {
      throw ArgumentError('不可用课表不能包含 semesterId');
    }
    if (status == DesktopWidgetScheduleStatus.ready &&
        (semesterId == null || semesterId!.trim().isEmpty)) {
      throw ArgumentError('ready 课表必须包含 semesterId');
    }
  }

  Map<String, Object?> toJson() => {
    'status': status.name,
    if (semesterId != null) 'semesterId': semesterId,
    if (firstWeekStartDate != null) 'firstWeekStartDate': firstWeekStartDate,
    if (maxWeek != null) 'maxWeek': maxWeek,
    'occurrences': [for (final value in occurrences) value.toJson()],
    if (periodTimes.isNotEmpty)
      'periodTimes': [for (final value in periodTimes) value.toJson()],
  };

  factory DesktopWidgetScheduleV1.fromJson(Map<String, dynamic> json) {
    final statusName = json['status'];
    if (statusName is! String) {
      throw const FormatException('桌面课表状态缺失');
    }
    final status = DesktopWidgetScheduleStatus.values.firstWhere(
      (value) => value.name == statusName,
      orElse: () => throw const FormatException('桌面课表状态无效'),
    );
    final semesterId = json['semesterId'];
    final firstWeekStartDate = json['firstWeekStartDate'];
    final maxWeek = json['maxWeek'];
    final rawOccurrences = json['occurrences'];
    final rawPeriodTimes = json['periodTimes'];
    if ((semesterId != null && semesterId is! String) ||
        (firstWeekStartDate != null && firstWeekStartDate is! String) ||
        (maxWeek != null && maxWeek is! int) ||
        rawOccurrences is! List ||
        (rawPeriodTimes != null && rawPeriodTimes is! List)) {
      throw const FormatException('桌面课表字段无效');
    }
    final occurrences = rawOccurrences
        .map((raw) {
          if (raw is! Map) throw const FormatException('桌面课程字段无效');
          return DesktopWidgetOccurrenceV1.fromJson(
            Map<String, dynamic>.from(raw),
          );
        })
        .toList(growable: false);
    final periodTimes =
        rawPeriodTimes is List
            ? rawPeriodTimes
                .map((raw) {
                  if (raw is! Map) throw const FormatException('桌面节次时间字段无效');
                  return DesktopWidgetPeriodTimeV1.fromJson(
                    Map<String, dynamic>.from(raw),
                  );
                })
                .toList(growable: false)
            : const <DesktopWidgetPeriodTimeV1>[];
    try {
      return DesktopWidgetScheduleV1(
        status: status,
        semesterId: semesterId as String?,
        firstWeekStartDate: firstWeekStartDate as String?,
        maxWeek: maxWeek as int?,
        occurrences: occurrences,
        periodTimes: periodTimes,
      );
    } on ArgumentError catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      throw const FormatException('桌面课表状态与课程内容不匹配');
    }
  }
}

class DesktopWidgetSnapshotV1 {
  static const schemaVersion = 1;
  static const timezoneOffsetMinutes = 480;

  final DateTime generatedAt;
  final DesktopWidgetScheduleV1 schedule;
  final RecentScheduleWindow? recentSchedule;
  final bool recentScheduleFresh;
  final DesktopWidgetStyleV1 style;

  DesktopWidgetSnapshotV1({
    required this.generatedAt,
    required this.schedule,
    this.recentSchedule,
    this.recentScheduleFresh = false,
    this.style = const DesktopWidgetStyleV1(),
  });

  Map<String, Object?> toJson() => {
    'schemaVersion': schemaVersion,
    'generatedAt': generatedAt.toUtc().toIso8601String(),
    'timezoneOffsetMinutes': timezoneOffsetMinutes,
    'schedule': schedule.toJson(),
    'recentSchedule':
        recentSchedule == null
            ? null
            : {...recentSchedule!.toJson(), 'fresh': recentScheduleFresh},
    'style': style.toJson(),
  };

  String encode() => jsonEncode(toJson());

  /// Payload identity ignoring [generatedAt].
  ///
  /// Every rebuild stamps a new [generatedAt], so comparing [encode] output can
  /// never detect a no-op refresh. Consumers that only need "did the rendered
  /// content change" compare this instead.
  String get signature {
    final payload = Map<String, Object?>.from(toJson())..remove('generatedAt');
    return jsonEncode(payload);
  }

  factory DesktopWidgetSnapshotV1.fromJson(Map<String, dynamic> json) {
    if (json['schemaVersion'] != schemaVersion ||
        json['timezoneOffsetMinutes'] != timezoneOffsetMinutes) {
      throw const FormatException('不支持的桌面 Widget snapshot 版本');
    }
    final generatedAtText = json['generatedAt'];
    final rawSchedule = json['schedule'];
    if (generatedAtText is! String || rawSchedule is! Map) {
      throw const FormatException('桌面 Widget snapshot 字段无效');
    }
    final generatedAt = DateTime.tryParse(generatedAtText);
    if (generatedAt == null) {
      throw const FormatException('桌面 Widget snapshot 时间无效');
    }
    return DesktopWidgetSnapshotV1(
      generatedAt: generatedAt.toUtc(),
      schedule: DesktopWidgetScheduleV1.fromJson(
        Map<String, dynamic>.from(rawSchedule),
      ),
      recentSchedule:
          json['recentSchedule'] == null
              ? null
              : RecentScheduleWindow.fromJson(
                Map<String, dynamic>.from(json['recentSchedule'] as Map),
              ),
      recentScheduleFresh:
          json['recentSchedule'] is Map &&
          (json['recentSchedule'] as Map)['fresh'] == true,
      style: DesktopWidgetStyleV1.fromJson(json['style']),
    );
  }

  factory DesktopWidgetSnapshotV1.decode(String source) {
    final decoded = jsonDecode(source);
    if (decoded is! Map) {
      throw const FormatException('桌面 Widget snapshot 必须是对象');
    }
    return DesktopWidgetSnapshotV1.fromJson(Map<String, dynamic>.from(decoded));
  }
}

class DesktopWidgetLaunchRequestV1 {
  static const schemaVersion = 1;

  final String targetId;

  const DesktopWidgetLaunchRequestV1({required this.targetId});

  Map<String, Object?> toJson() => {
    'schemaVersion': schemaVersion,
    'targetId': targetId,
  };

  String encode() => jsonEncode(toJson());

  factory DesktopWidgetLaunchRequestV1.fromJson(Map<String, dynamic> json) {
    final targetId = json['targetId'];
    if (json['schemaVersion'] != schemaVersion ||
        targetId is! String ||
        targetId.trim().isEmpty) {
      throw const FormatException('不支持的桌面 Widget launch request');
    }
    return DesktopWidgetLaunchRequestV1(targetId: targetId);
  }

  static DesktopWidgetLaunchRequestV1? tryDecode(String? source) {
    if (source == null || source.isEmpty) return null;
    try {
      final decoded = jsonDecode(source);
      if (decoded is! Map) return null;
      return DesktopWidgetLaunchRequestV1.fromJson(
        Map<String, dynamic>.from(decoded),
      );
    } on Object catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      return null;
    }
  }
}
