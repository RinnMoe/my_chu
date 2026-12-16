import '../../capabilities/academic_schedule/recent_schedule.dart';
import '../../capabilities/yui_query/registry.dart';
import 'academic_calendar_models.dart';
import 'academic_calendar_service.dart';

YuiQuery calendarQuery({
  Future<AcademicCalendarData> Function()? loadCalendar,
}) => YuiQuery(
  name: 'mychu_calendar_current',
  permissionKey: 'calendar',
  label: '校历',
  fields: '当前学期的教学周、假期和校历事件',
  icon: YuiQueryIcon.calendar,
  description:
      '查询 MyCHU 当前学期校历，包括教学周、放假和开学等日期。结合 weeks 和 events，合并同一假期连续周，勿把未标注的日期推断为假期。',
  execute: (context, params) async {
    final data =
        await (loadCalendar?.call() ??
            AcademicCalendarService(
              cancellation: context.cancellation,
            ).fetchCurrentCalendar());
    final today = context.now;
    return {
      'term': data.term.label,
      'summary': data.term.label,
      'today': recentScheduleDate(today),
      'currentWeek': data.weekFor(today)?.week,
      'weeks': [
        for (final week in data.weeks)
          {
            'week': week.week,
            'start': recentScheduleDate(week.startDate),
            'end': recentScheduleDate(week.endDate),
            if (week.isHoliday) 'holiday': true,
            if (week.event.isNotEmpty) 'event': week.event,
          },
      ],
      'events': [
        for (final event in data.events)
          {'date': recentScheduleDate(event.date), 'title': event.title},
      ],
    };
  },
);
