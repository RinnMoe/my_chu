import '../../capabilities/east8_time.dart';
import 'academic_affairs_models.dart';

final _examTimePattern = RegExp(r'(\d{1,2}):(\d{2})');
final _examTimeRange = RegExp(
  r'\b(?:\d{1,2}):(?:\d{2})\s*[-~～—–－至]+\s*(\d{1,2}):(\d{2})\b',
);

DateTime? academicExamStart(
  AcademicExam exam, {
  bool requireExplicitTime = false,
}) {
  if (!exam.isScheduled) return null;

  final date = parseEast8(exam.examDate);
  if (date == null) return null;

  final match = _examTimePattern.firstMatch(exam.arrangement);
  if (match == null) {
    return requireExplicitTime
        ? null
        : DateTime(date.year, date.month, date.day);
  }

  final hour = int.tryParse(match.group(1)!);
  final minute = int.tryParse(match.group(2)!);
  if (hour == null || minute == null || hour > 23 || minute > 59) {
    return null;
  }
  return DateTime(date.year, date.month, date.day, hour, minute);
}

/// Exam times are East-8 wall clocks. When the end time is unknown, keep the
/// exam on the schedule through the end of its published date.
DateTime academicExamEnd(AcademicExam exam, DateTime start) {
  final range = _examTimeRange.firstMatch(exam.arrangement);
  if (range != null) {
    final hour = int.parse(range.group(1)!);
    final minute = int.parse(range.group(2)!);
    if (hour < 24 && minute < 60) {
      final end = DateTime(start.year, start.month, start.day, hour, minute);
      if (end.isAfter(start)) return end;
    }
  }
  return DateTime(start.year, start.month, start.day + 1);
}
