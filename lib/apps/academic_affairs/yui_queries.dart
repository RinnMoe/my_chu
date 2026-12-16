import '../../capabilities/academic_schedule/recent_schedule.dart';
import '../../capabilities/academic_schedule/recent_schedule_loader.dart';
import '../../capabilities/yui_query/registry.dart';
import 'academic_affairs_models.dart';
import 'academic_affairs_service.dart';

String? _day(String value, DateTime today) {
  for (var i = 0; i < 7; i++) {
    final date = recentScheduleDate(
      DateTime(today.year, today.month, today.day + i),
    );
    if (value == date ||
        (i == 0 && value == 'today') ||
        (i == 1 && value == 'tomorrow')) {
      return date;
    }
  }
  return null;
}

YuiQuery scheduleDayQuery({
  Future<List<RecentScheduleDay>> Function(String, List<DateTime>)? load,
}) => YuiQuery(
  name: 'mychu_schedule_day',
  permissionKey: 'schedule',
  label: '课表',
  fields: '日期、课程名称、时间、地点和来源',
  icon: YuiQueryIcon.calendar,
  description:
      '查询本人单日课表、上课地点或空闲时间。已有卡片，请简短回答并注明日期。roomisCache 表示缓存待更新，academic 可能未反映调休，均需提醒用户。失败或取消勿推测无课。',
  parameters: const {
    'date': YuiParameter(
      'today、tomorrow 或 YYYY-MM-DD，限今天起七天内。',
      maxLength: 10,
      normalize: _day,
      error: 'invalid_date',
    ),
  },
  execute: (context, params) async {
    final label = params['date']!;
    final dates = [DateTime.parse(label)];
    final day =
        (await (load?.call(context.accountKey, dates) ??
                loadRecentScheduleDays(
                  context.accountKey,
                  dates,
                  readCancellation: context.cancellation,
                )))
            .single;
    if (!day.available) return const {'error': 'unavailable'};
    return {
      'date': label,
      'source': day.source.name,
      'courses': [
        for (final course in day.courses)
          {
            'name': course.name,
            'time': course.timeLabel,
            if (course.location.trim().isNotEmpty) 'location': course.location,
          },
      ],
    };
  },
);

YuiQuery examsQuery({
  Future<List<AcademicExam>> Function()? loadExams,
}) => YuiQuery(
  name: 'mychu_exams_current',
  permissionKey: 'exams',
  label: '考试安排',
  fields: '当前学期的考试科目、类型、时间、地点和安排状态',
  icon: YuiQueryIcon.checklist,
  description:
      '查询当前用户本学期个人考试安排（不含成绩），包括科目、日期、时间、地点。结合 today 区分已考和待考，未排定的科目不得推测时间地点。',
  execute: (context, params) async {
    final exams =
        await (loadExams?.call() ??
            AcademicAffairsService(
              cancellation: context.cancellation,
            ).fetchAllExams(null, false));
    return {
      'today': recentScheduleDate(context.now),
      'summary': '共 ${exams.length} 条',
      'exams': [
        for (final exam in exams)
          {
            'name': exam.courseName,
            'type': exam.examType,
            'date': exam.examDate,
            'time': exam.arrangement,
            'location': exam.location,
            'scheduled': exam.isScheduled,
          },
      ],
    };
  },
);
