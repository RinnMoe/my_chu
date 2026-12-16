import '../../capabilities/academic_schedule/academic_schedule_utils.dart';
import '../../capabilities/yui_query/registry.dart';
import 'academic_affairs_models.dart';
import 'academic_affairs_service.dart';

YuiQuery syllabusQuery({
  Future<List<AcademicSemesterOption>> Function()? semesters,
  Future<SyllabusPageData> Function(String, SyllabusSearchFilters, int)? search,
}) => YuiQuery(
  name: 'mychu_syllabus_search',
  label: '全校排课',
  fields: '查询的课程名、学期、课程名称、学分、校区、上课周次、时间和地点',
  icon: YuiQueryIcon.book,
  description:
      '按课程名查全校开课与排课，使用排课查询页默认的最新学期，不代表本人已选课。请注明学期。仅返回前 8 个教学班，truncated 为真时提醒用户在排课查询页查看全部。',
  parameters: const {
    'courseName': YuiParameter('用户明确指定的课程名称或关键词', maxLength: 40),
  },
  execute: (context, args) async {
    late final service = AcademicAffairsService(
      cancellation: context.cancellation,
    );
    final options = await (semesters ?? service.fetchSyllabusSemesters)();
    if (options.isEmpty) return {'error': 'unavailable'};
    final term = academicSemestersNewestFirst(options).first;
    if (!await context.stillAllowed()) return {'error': 'inactive'};
    final result = await (search ?? service.searchSyllabus)(
      term.id,
      SyllabusSearchFilters(courseName: args['courseName']!),
      1,
    );
    const limit = 8;
    return {
      'summary': term.label,
      'term': term.label,
      'truncated':
          result.hasMore ||
          result.rows.length > limit ||
          result.total > result.rows.length,
      'courses': [
        for (final row in result.rows.take(limit))
          {
            'name': row.courseName,
            if (row.credits.isNotEmpty) 'credits': row.credits,
            if (row.campus.isNotEmpty) 'campus': row.campus,
            'schedule': [
              for (final entry in row.scheduleEntries)
                {
                  'weekday': entry.weekdayLabel,
                  'period': entry.periodText,
                  'weeks': entry.weeksText,
                  'location': entry.location,
                },
            ],
          },
      ],
    };
  },
);
