import '../../capabilities/east8_time.dart';

/// Formats an absolute instant as the east-8 wall clock used by Chaoxing UI.
String formatChaoxingTime(DateTime instant, {bool includeYear = false}) {
  final east8 = east8WallClock(instant);
  String two(int value) => value.toString().padLeft(2, '0');
  final date =
      includeYear
          ? '${east8.year}-${two(east8.month)}-${two(east8.day)}'
          : '${two(east8.month)}-${two(east8.day)}';
  return '$date ${two(east8.hour)}:${two(east8.minute)}';
}
