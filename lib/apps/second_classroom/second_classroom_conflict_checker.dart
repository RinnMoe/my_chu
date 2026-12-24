import '../../capabilities/academic_schedule/recent_schedule.dart';
import '../../capabilities/academic_schedule/recent_schedule_loader.dart';
import '../../capabilities/east8_time.dart';
import '../../services/host_auth_state.dart';
import '../../services/logging/logger.dart';
import 'second_classroom_adapter.dart';

typedef SecondClassroomScheduleDaysLoader =
    Future<List<RecentScheduleDay>> Function(
      String accountKey,
      List<DateTime> dates,
    );

/// 第二课堂活动的课程冲突检查结果。
class SecondClassroomConflictResult {
  const SecondClassroomConflictResult({
    required this.verdict,
    this.conflictingCourses = const [],
    this.caveat,
  });

  static const insufficient = SecondClassroomConflictResult(
    verdict: SecondClassroomConflict.insufficientData,
  );

  final SecondClassroomConflict verdict;
  final List<String> conflictingCourses;
  final String? caveat;

  String get displayLabel {
    switch (verdict) {
      case SecondClassroomConflict.noConflict:
        return caveat == null || caveat!.isEmpty ? '与课表无冲突' : '暂未见冲突（$caveat）';
      case SecondClassroomConflict.conflict:
        if (conflictingCourses.isEmpty) return '与课表时间冲突';
        final preview = conflictingCourses.take(2).join('、');
        final suffix =
            conflictingCourses.length > 2
                ? '等 ${conflictingCourses.length} 门课程'
                : '';
        return '与 $preview$suffix 冲突';
      case SecondClassroomConflict.longActivityNeedsReview:
        return '时长较长，请核对课表';
      case SecondClassroomConflict.insufficientData:
        return '暂无课表数据';
    }
  }
}

/// 基于稳定按日课程契约 `loadRecentScheduleDays` 的课程冲突检查器。
///
/// 零改动 `lib/capabilities/academic_schedule/`（不依赖 `RIN-39` 渲染重构）：
/// - 校园账号未登录、时间缺失或任一覆盖日 `day.available == false` 时，
///   统一返回 `insufficientData`，绝不误报“无冲突”。
/// - 支持跨日活动：按活动覆盖的所有东八区公历日拉取课程。
/// - 活动时长 ≥ 4 小时（与 `CHU_9xueqi` v1.1 同步）直接返回
///   `longActivityNeedsReview`。
class SecondClassroomConflictChecker {
  SecondClassroomConflictChecker({
    String? Function()? accountKeyReader,
    SecondClassroomScheduleDaysLoader? scheduleDaysLoader,
  }) : _accountKeyReader = accountKeyReader ?? _defaultAccountKey,
       _scheduleDaysLoader = scheduleDaysLoader ?? loadRecentScheduleDays;

  final String? Function() _accountKeyReader;
  final SecondClassroomScheduleDaysLoader _scheduleDaysLoader;

  static String? _defaultAccountKey() {
    final snapshot = HostAuthState.snapshot.value;
    if (snapshot.blocksRequests) return null;
    final key = snapshot.accountKey;
    return (key == null || key.isEmpty) ? null : key;
  }

  /// 返回活动在东八区墙钟上覆盖的所有公历日（按日期升序去重）。
  static List<DateTime> coveredEast8Dates(DateTime start, DateTime end) {
    final startWall = east8WallClock(start);
    final endWall = east8WallClock(end);
    final firstDay = DateTime(startWall.year, startWall.month, startWall.day);
    final lastDay = DateTime(endWall.year, endWall.month, endWall.day);
    final dates = <DateTime>[];
    for (
      var day = firstDay;
      !day.isAfter(lastDay);
      day = DateTime(day.year, day.month, day.day + 1)
    ) {
      dates.add(day);
      if (dates.length >= 14) break;
    }
    return dates;
  }

  Future<SecondClassroomConflictResult> check({
    required DateTime? activityStart,
    required DateTime? activityEnd,
  }) async {
    if (activityStart == null || activityEnd == null) {
      return SecondClassroomConflictResult.insufficient;
    }
    final startUtc = activityStart.toUtc();
    final endUtc = activityEnd.toUtc();
    if (endUtc.isBefore(startUtc)) {
      return SecondClassroomConflictResult.insufficient;
    }
    if (endUtc.difference(startUtc) >= secondClassroomLongActivityThreshold) {
      return const SecondClassroomConflictResult(
        verdict: SecondClassroomConflict.longActivityNeedsReview,
      );
    }

    final accountKey = _accountKeyReader();
    if (accountKey == null || accountKey.isEmpty) {
      return SecondClassroomConflictResult.insufficient;
    }

    final dates = coveredEast8Dates(startUtc, endUtc);
    List<RecentScheduleDay> days;
    try {
      days = await _scheduleDaysLoader(accountKey, dates);
    } on Object catch (error) {
      AppLogger.warn('第二课堂课表冲突检查读取失败 (${error.runtimeType})');
      return SecondClassroomConflictResult.insufficient;
    }

    if (days.isEmpty || days.any((day) => !day.available)) {
      return SecondClassroomConflictResult.insufficient;
    }

    final intervals = <(DateTime, DateTime)>[];
    final conflicting = <String>{};
    String? caveat;
    for (final day in days) {
      if (caveat == null && day.sourceLabel.isNotEmpty) {
        caveat = day.sourceLabel;
      }
      for (final course in day.courses) {
        final courseStartUtc = east8WallClockToUtcInstant(course.start);
        final courseEndUtc = east8WallClockToUtcInstant(course.end);
        intervals.add((courseStartUtc, courseEndUtc));
        if (startUtc.isBefore(courseEndUtc) && courseStartUtc.isBefore(endUtc)) {
          final name = course.name.trim();
          if (name.isNotEmpty) conflicting.add(name);
        }
      }
    }

    final verdict = secondClassroomConflictVerdict(
      activityStart: startUtc,
      activityEnd: endUtc,
      schedule: intervals,
      scheduleAvailable: true,
    );
    return SecondClassroomConflictResult(
      verdict: verdict,
      conflictingCourses: List.unmodifiable(conflicting),
      caveat: caveat,
    );
  }
}
