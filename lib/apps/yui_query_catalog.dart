import '../capabilities/yui_query/registry.dart';
import 'academic_affairs/yui_queries.dart';
import 'academic_affairs/yui_syllabus_query.dart';
import 'academic_calendar/yui_queries.dart';

/// Compile-time allowlist shared by the chat and account settings entry points.
/// Adapters read campus data only when invoked by the authorized runner.
final builtInYuiQueries = YuiQueryRegistry([
  scheduleDayQuery(),
  calendarQuery(),
  examsQuery(),
  syllabusQuery(),
]);
