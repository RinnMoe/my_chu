const Duration east8Offset = Duration(hours: 8);

/// 应用内展示时间统一使用东八区墙钟。
///
/// 返回值按墙钟字段读取，不依赖设备时区；不要依赖 [DateTime.toUtc] 或
/// [DateTime.isUtc] 解释这些值的绝对时刻。
DateTime east8Now() => east8WallClock(DateTime.now());

/// 将绝对时刻转换为应用展示用的东八区墙钟。
DateTime east8WallClock(DateTime instant) =>
    _wallClock(instant.toUtc().add(east8Offset));

/// 将绝对时刻格式化为应用内统一的东八区墙钟文本。
///
/// 默认输出 `MM-dd HH:mm`；[includeYear] 为 true 时输出 `yyyy-MM-dd HH:mm`。
String formatEast8DateTime(
  DateTime instant, {
  bool includeYear = false,
}) {
  final wall = east8WallClock(instant);
  String two(int value) => value.toString().padLeft(2, '0');
  final date = includeYear
      ? '${wall.year}-${two(wall.month)}-${two(wall.day)}'
      : '${two(wall.month)}-${two(wall.day)}';
  return '$date ${two(wall.hour)}:${two(wall.minute)}';
}

/// Converts a DateTime whose fields represent an East-8 wall-clock value to
/// the corresponding absolute UTC instant.
///
/// [wallClock] is intentionally read by fields rather than by its existing
/// timezone metadata because values returned by [east8Now] and [parseEast8]
/// are display wall clocks, not instants.
DateTime east8WallClockToUtcInstant(DateTime wallClock) {
  return DateTime.utc(
    wallClock.year,
    wallClock.month,
    wallClock.day,
    wallClock.hour,
    wallClock.minute,
    wallClock.second,
    wallClock.millisecond,
    wallClock.microsecond,
  ).subtract(east8Offset);
}

/// 解析服务端/本地时间字符串为东八区墙钟。
///
/// 无时区字符串按原字段保留；带 `Z` 或显式偏移的字符串映射为东八区墙钟。
DateTime? parseEast8(String? value) {
  final text = value?.trim() ?? '';
  if (text.isEmpty) return null;
  final parsed = DateTime.tryParse(text);
  if (parsed == null) return null;
  if (text.endsWith('Z') ||
      text.endsWith('z') ||
      RegExp(r'[+-]\d{2}:?\d{2}$').hasMatch(text)) {
    return east8WallClock(parsed);
  }
  return _wallClock(parsed);
}

final RegExp _epochMillisecondsPattern = RegExp(r'^\d{13}$');
final RegExp _dateOnlyPattern = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$');
final RegExp _zonedDateTimePattern = RegExp(
  r'^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?'
  r'(Z|[+-]\d{2}(?::?\d{2})?)$',
);
final RegExp _naiveDateTimePattern = RegExp(
  r'^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?$',
);

/// 将接口时间字段严格解析为绝对 UTC 时间点。
///
/// - 数字或 13 位数字字符串按 epoch 毫秒解释；10 位 epoch 秒拒绝，避免静默落到 1970。
/// - 带 `Z` 或显式偏移量的 ISO 字符串按真实时间点解释。
/// - 无时区日期/日期时间按东八区墙钟解释，复用本文件的 `east8WallClockToUtcInstant`。
/// - 非法日历日期、越界时间或无法识别的输入返回 null，不自动滚动日期。
///
/// 这是第二课堂等接口时间字段与 KMP `East8Time` 共享的东八区时间设施，
/// 调用方不要另建并行时间转换函数。
DateTime? parseEast8Instant(Object? raw) {
  if (raw == null) return null;
  if (raw is num) {
    if (!raw.isFinite) return null;
    final milliseconds = raw.toInt();
    if (milliseconds >= 1000000000 && milliseconds < 100000000000) {
      return null;
    }
    return DateTime.fromMillisecondsSinceEpoch(milliseconds, isUtc: true);
  }
  if (raw is! String) return null;
  final text = raw.trim();
  if (text.isEmpty) return null;

  if (_epochMillisecondsPattern.hasMatch(text)) {
    return DateTime.fromMillisecondsSinceEpoch(int.parse(text), isUtc: true);
  }

  final dateOnly = _dateOnlyPattern.firstMatch(text);
  if (dateOnly != null) {
    final wall = _strictUtcWall(dateOnly, 0, 0, 0);
    return wall == null ? null : east8WallClockToUtcInstant(wall);
  }

  final zoned = _zonedDateTimePattern.firstMatch(text);
  if (zoned != null) {
    final wall = _strictUtcWall(zoned, 4, 5, 6);
    if (wall == null) return null;
    final zone = zoned.group(8)!;
    if (zone == 'Z' || zone == 'z') return wall;
    final sign = zone.startsWith('-') ? -1 : 1;
    final digits = zone.substring(1).replaceAll(':', '');
    final hours = int.parse(digits.substring(0, 2));
    final minutes = digits.length >= 4 ? int.parse(digits.substring(2, 4)) : 0;
    if (hours > 23 || minutes > 59) return null;
    return wall.subtract(Duration(hours: hours, minutes: minutes) * sign);
  }

  final naive = _naiveDateTimePattern.firstMatch(text);
  if (naive != null) {
    final wall = _strictUtcWall(naive, 4, 5, 6);
    return wall == null ? null : east8WallClockToUtcInstant(wall);
  }
  return null;
}

DateTime? _strictUtcWall(
  RegExpMatch match,
  int hourGroup,
  int minuteGroup,
  int secondGroup,
) {
  final year = int.parse(match.group(1)!);
  final month = int.parse(match.group(2)!);
  final day = int.parse(match.group(3)!);
  final hour = hourGroup == 0 ? 0 : int.parse(match.group(hourGroup)!);
  final minute = minuteGroup == 0 ? 0 : int.parse(match.group(minuteGroup)!);
  final second = secondGroup == 0 ? 0 : int.parse(match.group(secondGroup)!);
  final fraction = match.groupCount >= 7 ? match.group(7) : null;
  if (month < 1 ||
      month > 12 ||
      day < 1 ||
      day > 31 ||
      hour > 23 ||
      minute > 59 ||
      second > 59) {
    return null;
  }
  final microseconds =
      fraction == null
          ? 0
          : int.parse(fraction.padRight(6, '0').substring(0, 6));
  final wall = DateTime.utc(
    year,
    month,
    day,
    hour,
    minute,
    second,
    microseconds ~/ 1000,
    microseconds % 1000,
  );
  if (wall.year != year ||
      wall.month != month ||
      wall.day != day ||
      wall.hour != hour ||
      wall.minute != minute ||
      wall.second != second) {
    return null;
  }
  return wall;
}

DateTime _wallClock(DateTime value) {
  return DateTime(
    value.year,
    value.month,
    value.day,
    value.hour,
    value.minute,
    value.second,
    value.millisecond,
    value.microsecond,
  );
}
