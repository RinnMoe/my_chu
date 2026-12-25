import 'package:flutter/material.dart';
import 'ai_assistant/ai_assistant_app.dart';
import 'yearly_report/yearly_report_app.dart';
import 'wozaichangda/wozaichangda_page.dart';
import 'app.dart';
import 'academic_affairs/academic_exams_app.dart';
import 'channel_resources/channel_resources_app.dart';
import 'network_self_service/network_self_service_app.dart';
import 'academic_affairs/academic_grades_app.dart';
import 'academic_calendar/academic_calendar_app.dart';
import 'academic_affairs/academic_syllabus_app.dart';
import 'academic_web/academic_web_app.dart';
import 'charging_pile/charging_pile_app.dart';
import 'chaoxing/chaoxing_app.dart';
import 'chuxiaomai/chuxiaomai_app.dart';
import 'dorm_electricity/dorm_electricity_app.dart';
import 'plate_report/plate_report_app.dart';
import 'classroom_usage/classroom_usage_app.dart';
import 'smart_socket_yundaren/smart_socket_yundaren_app.dart';
import 'classroom_recording/classroom_recording_app.dart';
import 'course_space/course_space_app.dart';
import 'commuter_bus/commuter_bus_app.dart';
import 'computer_clinic/computer_clinic_app.dart';
import 'experiment_course_selection/experiment_course_selection_app.dart';
import 'fitness_test/fitness_test_app.dart';
import 'library/library_app.dart';
import 'library/library_seat_apps.dart';
import 'mail/mail_app.dart';
import 'parcel_identity_code/parcel_identity_code_app.dart';
import 'portal_notices/portal_notices_app.dart';
import 'portal_personal/portal_personal_app.dart';
import 'quality_assurance/quality_assurance_app.dart';
import 'second_classroom/second_classroom_app.dart';
import 'sports/sports_app.dart';
import 'tronclass/tronclass_app.dart';
import 'tronclass_mobile/tronclass_mobile_app.dart';
import 'tronclass_rollcall/tronclass_rollcall_app.dart';
import 'trusted_docs/trusted_docs_app.dart';
import 'weishui_bus/weishui_bus_app.dart';
import 'xuexin/xuexin_app.dart';
import 'zhihuishu/zhihuishu_app.dart';

class AppRegistry {
  static final List<AppDefinition> builtIns = [
    AppDefinition(
      metadata: AppMetadata(
        id: 'feature.wozaichangda',
        name: '我在长大',
        description: '查看学工服务与常用事务。',
        iconCodePoint: Icons.school_outlined.codePoint,
        category: AppCategory.campus,
        developmentFlag: DevelopmentFlag.none,
        defaultPinned: true,
      ),
      builder: (_) => const WozaichangdaPage(),
    ),
    academicExamsApp,
    academicGradesApp,
    academicCalendarApp,
    academicSyllabusApp,
    classroomUsageApp,
    classroomRecordingApp,
    courseSpaceApp,
    commuterBusApp,
    libraryApp,
    librarySeatApp,
    mailApp,
    chaoxingApp,
    academicWebApp,
    experimentCourseSelectionApp,
    qualityAssuranceApp,
    portalPersonalApp,
    portalNoticesApp,
    sportsApp,
    fitnessTestApp,
    secondClassroomApp,
    tronclassApp,
    tronclassMobileApp,
    tronclassRollcallApp,
    zhihuishuApp,
    trustedDocsApp,
    xuexinApp,
    channelResourcesApp,
    networkSelfServiceApp,
    parcelIdentityCodeApp,
    smartSocketYundarenApp,
    chargingPileApp,
    plateReportApp,
    dormElectricityApp,
    computerClinicApp,
    chuxiaomaiApp,
    weishuiBusApp,
    aiAssistantApp,
    yearlyReportApp,
  ];

  /// All built-in definitions including child apps registered inside groups.
  static Iterable<AppDefinition> get allBuiltIns sync* {
    for (final plugin in builtIns) {
      yield plugin;
      for (final entry in plugin.groupEntries) {
        yield entry.app;
      }
    }
  }

  static AppDefinition? builtInById(String id) {
    for (final plugin in allBuiltIns) {
      if (plugin.metadata.id == id) return plugin;
    }
    return null;
  }

  static AppDefinition? parentGroupOf(String id) {
    for (final plugin in builtIns) {
      if (!plugin.isGroup) continue;
      for (final entry in plugin.groupEntries) {
        if (entry.app.metadata.id == id) return plugin;
      }
    }
    return null;
  }

  /// 查找内置应用。
  static AppDefinition? publishedById(String id) {
    final plugin = builtInById(id);
    if (plugin != null) return plugin;

    return null;
  }
}
