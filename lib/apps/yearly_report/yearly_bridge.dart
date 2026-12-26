import 'dart:async';
import 'dart:math';

import '../../capabilities/academic_schedule/academic_schedule_store.dart';
import '../../capabilities/academic_schedule/course_record_store.dart';
import '../../capabilities/academic_schedule/friend_schedule_store.dart';
import '../../capabilities/dorm_electricity.dart' show dormElectricityFeatureId;
import '../../capabilities/east8_time.dart';
import '../../services/academic_affairs_backend.dart';
import '../../services/auth_service.dart';
import '../../services/campus_session.dart';
import '../../services/campus_settings_service.dart';
import '../../services/service_endpoints.dart';
import '../../services/teaching_schedule_service.dart';
import '../../services/remote_feature_policy/feature_access_guard.dart';
import '../academic_affairs/academic_affairs_models.dart';
import '../academic_affairs/academic_affairs_service.dart';
import '../academic_calendar/academic_calendar_service.dart';
import '../academic_web/shuwei_schedule_importer.dart';
import '../dorm_electricity/dorm_electricity_period.dart';
import '../dorm_electricity/dorm_electricity_repository.dart';
import '../tronclass/tronclass_service.dart';
import 'yearly_report_cache.dart';
import 'yearly_report_payload.dart';

typedef Json = Map<String, Object?>;
typedef Reader = Future<Json> Function();
typedef YearlyStudentProfile = ({int? enrollmentYear, String? college});

/// Structured progress event emitted during `YearlyBridge.collect`.
class YearlyCollectProgress {
  const YearlyCollectProgress({
    required this.source,
    required this.status,
    required this.done,
    required this.total,
    this.detail,
  });

  final String source;
  final String status;
  final int done;
  final int total;
  final String? detail;

  Json toJson() => <String, Object?>{
    'source': source,
    'status': status,
    'done': done,
    'total': total,
    if (detail != null) 'detail': detail,
  };
}

/// Only typed annual-report fields cross the channel. No raw response or
/// serialized account, note body, friend name, grade, seat or meter identifier.
class YearlyBridge {
  YearlyBridge(
    this._owner,
    this._active, {
    this.progress,
    this.onProgress,
    Future<int?> Function()? readEnrollmentYear,
    Future<YearlyStudentProfile?> Function()? readStudentProfile,
    YearlyReportCache? cache,
  }) : _readEnrollmentYear = readEnrollmentYear,
       _readStudentProfile = readStudentProfile,
       _cache = cache ?? YearlyReportCache();

  static const _portalProfileCardId = 'CUS_CARD_CHU_DATA_INTER';
  static const _portalProfileCardWid = '8323608899385005';
  static final _controlChars = RegExp(r'[\x00-\x1F\x7F]');

  final void Function(int, int)? progress;
  final void Function(YearlyCollectProgress)? onProgress;
  final Future<int?> Function()? _readEnrollmentYear;
  final Future<YearlyStudentProfile?> Function()? _readStudentProfile;
  final YearlyReportCache _cache;
  final String _owner;
  final bool Function() _active;
  final _calendar = AcademicCalendarService();
  final _academic = AcademicAffairsService();
  final _slots = <String, Set<int>>{};
  late final int year;
  void _check() {
    if (!_active()) throw StateError('cancelled');
  }

  /// Extracts a 4-digit enrollment year prefix from a student number without
  /// retaining or exposing the full student number.
  static int? parseStudentEnrollmentYear({
    required String? uid,
    required int targetYear,
  }) {
    if (uid == null) return null;
    final match = RegExp(r'^(\d{4})').firstMatch(uid.trim());
    final parsed = match == null ? null : int.tryParse(match.group(1)!);
    if (parsed == null || parsed < 2000 || parsed > targetYear) return null;
    return parsed;
  }

  /// Derives undergraduate enrollment year from student number prefix only.
  /// Never returns or stores the student number itself.
  static int? parseUndergraduateEnrollmentYear({
    required String? uid,
    required String? identity,
    required int targetYear,
  }) {
    if (identity == null || !identity.contains('本科')) return null;
    return parseStudentEnrollmentYear(uid: uid, targetYear: targetYear);
  }

  /// Parses only the 4-digit enrollment year and college name from the portal
  /// `xsgrsj` card response; explicitly discards full student ID, name, and
  /// class code.
  static YearlyStudentProfile? parsePortalStudentProfile(
    Object? decoded, {
    required int targetYear,
  }) {
    if (decoded is! Map) return null;
    if (decoded['errcode']?.toString() != '0') return null;
    final data = decoded['data'];
    if (data is! Map) return null;
    final list = data['list'];
    if (list is! List || list.isEmpty) return null;
    final first = list.first;
    if (first is! Map) return null;
    final enrollmentYear = parseStudentEnrollmentYear(
      uid: first['xh']?.toString(),
      targetYear: targetYear,
    );
    final rawCollege = first['dwbzmc']?.toString().trim();
    final college =
        rawCollege != null &&
                rawCollege.isNotEmpty &&
                rawCollege.length <= 64 &&
                !_controlChars.hasMatch(rawCollege)
            ? rawCollege
            : null;
    if (enrollmentYear == null && college == null) return null;
    return (enrollmentYear: enrollmentYear, college: college);
  }

  Future<YearlyStudentProfile?> _resolveStudentProfile(int targetYear) async {
    try {
      if (_readStudentProfile != null) {
        final raw = await _readStudentProfile();
        if (raw == null) return null;
        final year =
            raw.enrollmentYear != null &&
                    raw.enrollmentYear! >= 2000 &&
                    raw.enrollmentYear! <= targetYear
                ? raw.enrollmentYear
                : null;
        final trimmed = raw.college?.trim();
        final college =
            trimmed != null &&
                    trimmed.isNotEmpty &&
                    trimmed.length <= 64 &&
                    !_controlChars.hasMatch(trimmed)
                ? trimmed
                : null;
        if (year == null && college == null) return null;
        return (enrollmentYear: year, college: college);
      }
      final url =
          CampusServiceEndpoints.portalCardMethodUri(
            _portalProfileCardWid,
            _portalProfileCardId,
          ).toString();
      final decoded = await CampusSession.client(
            CampusServices.informationPortal,
          )
          .post(
            url,
            body: <String, dynamic>{
              'cardId': _portalProfileCardId,
              'cardWid': _portalProfileCardWid,
              'method': 'getCommonData',
              'param': const <String, dynamic>{
                'interName': 'xsgrsj',
                'lang': 'zh_CN',
                'platformType': 0,
              },
              'n': Random().nextDouble().toString(),
            },
            extraHeaders: const <String, String>{
              'Accept': 'application/json, text/plain, */*',
              'Content-Type': 'application/json',
              'X-Requested-With': 'XMLHttpRequest',
              'Origin': CampusServiceEndpoints.portalBase,
              'Referer': '${CampusServiceEndpoints.portalBase}/stu/index.html',
            },
          )
          .timeout(const Duration(seconds: 15));
      return parsePortalStudentProfile(decoded, targetYear: targetYear);
    } on Object {
      return null;
    }
  }

  Future<({int? undergraduateYear, int? studentYear, String? college})>
  _resolveIdentitySummary(int targetYear) async {
    int? undergraduateYear;
    int? fallbackStudentYear;
    String? identity;
    try {
      if (_readEnrollmentYear != null) {
        final value = await _readEnrollmentYear();
        if (value != null && value >= 2000 && value <= targetYear) {
          undergraduateYear = value;
          fallbackStudentYear = value;
        }
      } else {
        final account = await AuthService.getCurrentAccount();
        if (account != null) {
          identity = account.identity;
          undergraduateYear = parseUndergraduateEnrollmentYear(
            uid: account.uid,
            identity: account.identity,
            targetYear: targetYear,
          );
          fallbackStudentYear = parseStudentEnrollmentYear(
            uid: account.uid,
            targetYear: targetYear,
          );
        }
      }
    } on Object {
      // Best-effort local profile lookup.
    }

    final portalProfile = await _resolveStudentProfile(targetYear);
    final studentYear = portalProfile?.enrollmentYear ?? fallbackStudentYear;
    if (undergraduateYear == null &&
        identity != null &&
        identity.contains('本科') &&
        portalProfile?.enrollmentYear != null) {
      undergraduateYear = portalProfile!.enrollmentYear;
    }
    return (
      undergraduateYear: undergraduateYear,
      studentYear: studentYear,
      college: portalProfile?.college,
    );
  }

  static bool accepts(Object? raw) => YearlyBridgeRequest.parse(raw) != null;

  static Future<Json> readSource(
    Reader read, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    try {
      return await read().timeout(timeout);
    } on TimeoutException {
      return {'status': 'timeout'};
    } catch (_) {
      return {'status': 'error'};
    }
  }

  static Json records(List<Object?> rows, {bool partial = false}) => {
    'status':
        partial
            ? 'partial'
            : rows.isEmpty
            ? 'empty'
            : 'ok',
    'records': rows,
  };
  bool _allowed(String feature) {
    final decision = FeatureAccessGuard.instance.decide(featureId: feature);
    return decision.canLaunch && decision.isEntryVisible;
  }

  Future<Json> collect(int target) async {
    year = target;
    _check();
    final sources = <String, Json>{};
    const totalSources = 7;
    var doneSources = 0;

    void emit(String source, String status, {String? detail}) {
      if (!_active()) return;
      onProgress?.call(
        YearlyCollectProgress(
          source: source,
          status: status,
          done: doneSources,
          total: totalSources,
          detail: detail,
        ),
      );
    }

    Future<void> run(String key, Reader read, {String? gate}) async {
      _check();
      emit(key, 'loading');
      final result =
          gate != null && !_allowed(gate)
              ? <String, Object?>{'status': 'unavailable'}
              : await readSource(
                read,
                timeout: Duration(
                  seconds:
                      key == 'tronclass'
                          ? 300
                          : key == 'schedule'
                          ? 110
                          : 60,
                ),
              );
      sources[key] = result;
      doneSources++;
      emit(key, (result['status'] as String?) ?? 'error');
      _check();
    }

    // Run independent campus/local services in parallel from t=0.
    // Exams only wait for schedule's Shuwei EAMS HTTP phase (not calendar
    // lookup or schedule expansion), so cached schedules start exams at t=0.
    final eamsScheduleDone = Completer<void>();
    void signalEamsScheduleDone() {
      if (!eamsScheduleDone.isCompleted) eamsScheduleDone.complete();
    }

    late ({int? undergraduateYear, int? studentYear, String? college})
    identitySummary;
    await Future.wait([
      _resolveIdentitySummary(target).then((value) => identitySummary = value),
      run('calendar', _terms, gate: 'feature.academic.calendar'),
      run('notes', _notes),
      run('electricity', _electricity, gate: dormElectricityFeatureId),
      run(
        'tronclass',
        () => TronclassService().yearlyRecords(
          year,
          _active,
          progress: (done, total) {
            progress?.call(done, total);
            emit('tronclass', 'loading', detail: '畅课 $done / $total 门');
          },
        ),
        gate: 'feature.tronclass.portal',
      ),
      () async {
        try {
          await run(
            'schedule',
            () => _schedule(onEamsDone: signalEamsScheduleDone),
            gate: 'feature.academic.calendar',
          );
        } finally {
          signalEamsScheduleDone();
        }
        if (sources['schedule']?['status'] == 'ok' ||
            sources['schedule']?['status'] == 'partial') {
          await run('friends', _friends);
          if (sources['schedule']?['status'] == 'partial' &&
              sources['friends']?['status'] == 'ok') {
            sources['friends']!['status'] = 'partial';
          }
        } else {
          sources['friends'] = {
            'status': 'unavailable',
            'reason': 'schedule_unavailable',
          };
          doneSources++;
          emit('friends', 'unavailable');
        }
      }(),
      () async {
        await eamsScheduleDone.future;
        await run('exams', _exams, gate: 'feature.academic.exams');
      }(),
    ]);

    final enrollmentYear = identitySummary.undergraduateYear;
    final studentEnrollmentYear = identitySummary.studentYear;
    final college = identitySummary.college;
    sources['friends']!['scope'] = 'device';
    sources['electricity']!['scope'] = 'device';
    sources['campusCard'] = {
      'status': 'unsupported',
      'reason': 'transaction_history_unavailable',
    };
    _check();
    return {
      'schemaVersion': 1,
      'year': year,
      'generatedAt': DateTime.now().toUtc().toIso8601String(),
      if (enrollmentYear != null) 'enrollmentYear': enrollmentYear,
      if (studentEnrollmentYear != null)
        'studentEnrollmentYear': studentEnrollmentYear,
      if (college != null) 'college': college,
      'sources': sources,
      'cardOptions': cardOptions(sources),
    };
  }

  /// An unavailable source must never turn into a zero on a share card.
  static Json cardOptions(Map<String, Json> sources) {
    final options = <String, Object?>{};
    final schedule = sources['schedule'];
    final summary = schedule?['summary'];
    if (schedule?['status'] == 'ok' && summary is Json) {
      for (final key in [
        'days',
        'courses',
        'sessions',
        'morningDays',
        'eveningDays',
        'minutes',
      ]) {
        if (summary[key] is int) options[key] = summary[key];
      }
    }
    for (final key in ['exams', 'notes']) {
      final source = sources[key];
      final records = source?['records'];
      if (source?['status'] == 'ok' && records is List && records.isNotEmpty) {
        options[key] = records.length;
      }
    }
    final tron = sources['tronclass'];
    final kinds = tron?['completeKinds'];
    final activities = tron?['summary'];
    if (kinds is List && activities is Json) {
      for (final (kind, key) in [
        ('rollcalls', 'rollcalls'),
        ('homework_activities', 'homework'),
        ('exams', 'quizzes'),
      ]) {
        final stats = activities[kind];
        if (kinds.contains(kind) && stats is Json && stats['count'] is int) {
          options[key] = stats['count'];
        }
      }
    }
    return options;
  }

  static bool overlapsYear(String label, int year) =>
      !RegExp('$year[-/]${year + 1}.*第?2学期').hasMatch(label) &&
      RegExp('(?:^|[^0-9])$year(?:[^0-9]|\$)').hasMatch(label);
  Future<Json> _terms() async {
    final clock = Stopwatch()..start();
    final terms = await _calendar.fetchTerms();
    final targetTerms = terms
        .where((t) => overlapsYear(t.label, year))
        .toList(growable: false);
    var partial = false;
    final rows = await Future.wait(
      targetTerms.map((term) async {
        final row = <String, Object?>{
          'term': term.label,
          'start': term.startDate == null ? null : day(term.startDate!),
        };
        if (!_active() || clock.elapsed >= const Duration(seconds: 55)) {
          partial = true;
          return row;
        }
        try {
          final calendar = await _calendar.fetchCalendar(term);
          row['events'] = [
            for (final e in calendar.events)
              if (e.date.year == year)
                {'date': day(e.date), 'title': e.title, 'kind': e.kind.name},
          ];
          row['weeks'] = [
            for (final w in calendar.weeks)
              if (w.startDate.year == year || w.endDate.year == year)
                {
                  'week': w.week,
                  'start': day(w.startDate),
                  'end': day(w.endDate),
                  'holiday': w.isHoliday,
                },
          ];
        } catch (_) {
          partial = true;
        }
        return row;
      }),
    );
    return records(rows, partial: partial);
  }

  static String day(DateTime date) => date.toIso8601String().split('T').first;
  static DateTime occurrence(DateTime start, int week, int weekday) =>
      DateTime.utc(
        start.year,
        start.month,
        start.day + (week - 1) * 7 + weekday - start.weekday,
      );
  Future<Json> _schedule({void Function()? onEamsDone}) async {
    final clock = Stopwatch()..start();
    bool canFetch() => _active() && clock.elapsed < const Duration(seconds: 74);
    final bell = teachingScheduleFor(
      await campusSettingsService.scheduleModeFor(),
    );
    final store = AcademicScheduleStore();
    final catalog = await store.readCachedSemesterCatalog(_owner);
    final current = await store.readCachedCurrentSchedule(_owner);
    _check();
    Future<AcademicScheduleFetchResult> fetch(String? id) async {
      final backend = await AcademicAffairsBackendResolver.resolveCurrent();
      _check();
      return backend == AcademicAffairsBackend.graduate
          ? _academic.fetchGraduateSchedule(id)
          : ShuweiScheduleImporter().importSemester(id);
    }

    final data = <Json>[];
    final seen = <(String, String, String, int, int)>{};
    var duplicates = 0;
    final coverage = <String>[];
    final missing = <String>[];
    var partial = false;
    final fetchedSchedules = <AcademicPersonalSchedule>[];
    late Set<String> ids;

    try {
      AcademicScheduleFetchResult? fallback;
      if (current == null || catalog == null || catalog.semesters.isEmpty) {
        try {
          fallback = await fetch(null);
        } catch (_) {
          if (current == null && catalog == null) rethrow;
        }
      }
      final terms =
          fallback?.semesters ??
          catalog?.semesters ??
          const <AcademicSemesterOption>[];
      final cached = {
        for (final s in [current, fallback?.schedule])
          if (s != null) s.semesterId: s,
      };
      ids = {
        for (final s in cached.values)
          if (overlapsYear(s.semesterLabel, year)) s.semesterId,
        for (final t in terms)
          if (overlapsYear(t.label, year)) t.id,
      };
      for (final id in ids) {
        if (!canFetch()) {
          partial = true;
          break;
        }
        _check();
        try {
          AcademicPersonalSchedule? saved = cached[id];
          if (saved == null) {
            try {
              saved = await store.readCachedSchedule(_owner, id);
            } catch (_) {
              _check();
            }
          }
          _check();
          AcademicPersonalSchedule schedule;
          if (saved != null) {
            schedule = saved;
          } else {
            try {
              schedule = (await fetch(id)).schedule;
            } catch (_) {
              if (!canFetch()) rethrow;
              await Future<void>.delayed(const Duration(milliseconds: 500));
              _check();
              schedule = (await fetch(id)).schedule;
            }
          }
          if (schedule.semesterId != id) {
            missing.add("semester_mismatch");
            partial = true;
            continue;
          }
          fetchedSchedules.add(schedule);
        } catch (e) {
          missing.add(
            e is AcademicAffairsException
                ? e.failureReason.name
                : e.runtimeType.toString(),
          );
          partial = true;
        }
      }
    } finally {
      // All Shuwei EAMS schedule requests (if any) are finished; unblock exams.
      onEamsDone?.call();
    }

    final startDates = await Future.wait(
      fetchedSchedules.map((schedule) async {
        try {
          return await _calendar.ensureTermStartDateForSemester(
            schedule.semesterLabel,
          );
        } catch (_) {
          return null;
        }
      }),
    );
    _check();

    for (var idx = 0; idx < fetchedSchedules.length; idx++) {
      final schedule = fetchedSchedules[idx];
      final start = startDates[idx];
      if (start == null) {
        missing.add("calendar");
        partial = true;
        continue;
      }
      coverage.add(schedule.semesterLabel);
      for (final entry in schedule.entries) {
        final time = bell.range(entry.startPeriod, entry.endPeriod);
        if (time == null) {
          missing.add("period");
          partial = true;
          continue;
        }
        for (var week = 1; week <= schedule.maxWeek; week++) {
          if (!entry.isVisibleInWeek(week)) continue;
          final date = occurrence(start, week, entry.weekday);
          if (date.year != year) continue;
          final key = day(date);
          if (!seen.add((
            key,
            entry.courseName,
            entry.location,
            entry.startPeriod,
            entry.endPeriod,
          ))) {
            duplicates++;
            continue;
          }
          _slots.putIfAbsent(key, () => {}).addAll([
            for (int i = entry.startPeriod; i <= entry.endPeriod; i++) i,
          ]);
          data.add({
            'date': key,
            'name': entry.courseName,
            'location': entry.location,
            'startPeriod': entry.startPeriod,
            'endPeriod': entry.endPeriod,
            'term': schedule.semesterLabel,
            'startTime': time.startText,
            'endTime': time.endText,
            'minutes': [
              for (int i = entry.startPeriod; i <= entry.endPeriod; i++)
                bell.period(i)!,
            ].fold<int>(0, (n, p) => n + p.endMinute - p.startMinute),
          });
        }
      }
    }
    return {
      'missing': missing.toSet().toList(),
      ...records(data, partial: partial),
      'termsConsidered': ids.length,
      'duplicatesRemoved': duplicates,
      if (data.isNotEmpty) 'summary': scheduleSummary(data, bell),
      'termsRead': coverage,
      'basis': 'teaching_weeks',
    };
  }

  static Json scheduleSummary(List<Json> data, TeachingSchedule bell) {
    final byDay = <String, Set<int>>{};
    final locations = <String, int>{};
    for (final row in data) {
      final slots = byDay.putIfAbsent(row['date'] as String, () => {});
      for (
        var i = row['startPeriod'] as int;
        i <= (row['endPeriod'] as int);
        i++
      ) {
        slots.add(i);
      }
      final location = (row['location'] as String).trim();
      if (location.isNotEmpty) {
        locations.update(location, (v) => v + 1, ifAbsent: () => 1);
      }
    }
    final periods = byDay.values.expand((v) => v);
    return {
      'sessions': data.length,
      'courses': data.map((r) => r['name']).toSet().length,
      'days': byDay.length,
      'morningDays': byDay.values.where((v) => v.contains(1)).length,
      'eveningDays': byDay.values.where((v) => v.any((i) => i >= 9)).length,
      'periodsByDay': {for (final d in byDay.entries) d.key: d.value.length},
      'minutes': periods.fold<int>(0, (total, i) {
        final period = bell.period(i)!;
        return total + period.endMinute - period.startMinute;
      }),
      'sessionsByLocation': locations,
    };
  }

  /// Whether an academic semester's exams have safely concluded relative to
  /// [now], making its exam list immutable and safe to cache across reloads.
  static bool isPastExamSemester(String label, DateTime now) {
    final match = RegExp(
      r'(\d{4})[-/](\d{4}).*?第?\s*([12])\s*学期',
    ).firstMatch(label);
    if (match == null) return false;
    final endYear = int.tryParse(match.group(2)!);
    final termNo = int.tryParse(match.group(3)!);
    if (endYear == null || termNo == null) return false;
    final cutoff =
        termNo == 1 ? DateTime.utc(endYear, 3, 1) : DateTime.utc(endYear, 9, 1);
    return !now.isBefore(cutoff);
  }

  Future<Json> _exams() async {
    final clock = Stopwatch()..start();
    final now = east8Now();
    final terms = await _academic.fetchExamSemesters();
    final targetTerms = terms
        .where((t) => overlapsYear(t.label, year))
        .toList(growable: false);
    final rows = <Object>[];
    final nextJanRows = <Object>[];
    final nextJanPrefix = '${year + 1}-01-';
    final datePattern = RegExp(r'\b(\d{4}-\d{2}-\d{2})\b');
    var partial = false;
    var fetchedNetworkTerms = 0;
    // Fetch exam semesters sequentially with a short gap and one retry:
    // Shuwei EAMS rate-limits concurrent requests on the same session with an
    // HTTP 200 "点击过快" page, which would otherwise drop later semesters.
    for (var i = 0; i < targetTerms.length; i++) {
      final term = targetTerms[i];
      if (!_active() || clock.elapsed >= const Duration(seconds: 55)) {
        partial = true;
        break;
      }
      _check();
      final isPast = isPastExamSemester(term.label, now);
      if (isPast) {
        final cached = await _cache.readTermExams(_owner, year, term.id);
        if (cached != null) {
          rows.addAll(cached.rows);
          nextJanRows.addAll(cached.nextJanRows);
          continue;
        }
      }
      if (fetchedNetworkTerms > 0) {
        await Future<void>.delayed(const Duration(milliseconds: 350));
        if (!_active() || clock.elapsed >= const Duration(seconds: 55)) {
          partial = true;
          break;
        }
        _check();
      }
      fetchedNetworkTerms++;
      List<AcademicExam>? exams;
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          exams = await _academic.fetchAllExams(term.id, false, true);
          break;
        } on Object {
          if (attempt == 0 &&
              _active() &&
              clock.elapsed < const Duration(seconds: 50)) {
            await Future<void>.delayed(const Duration(milliseconds: 900));
            continue;
          }
          partial = true;
        }
      }
      if (exams == null) continue;
      final termRows = <Map<String, Object?>>[];
      final termNextJanRows = <Map<String, Object?>>[];
      for (final e in exams) {
        final match = datePattern.firstMatch(e.examDate);
        final normalized = match?.group(1);
        if (normalized != null && normalized.startsWith('$year-')) {
          termRows.add({
            'name': e.courseName,
            'date': normalized,
            'type': e.examType,
          });
        } else if (normalized != null && normalized.startsWith(nextJanPrefix)) {
          termNextJanRows.add({
            'name': e.courseName,
            'date': normalized,
            'type': e.examType,
          });
        } else if (normalized == null && e.examDate.contains('$year')) {
          termRows.add({
            'name': e.courseName,
            'date': e.examDate,
            'type': e.examType,
          });
        }
      }
      rows.addAll(termRows);
      nextJanRows.addAll(termNextJanRows);
      if (isPast) {
        try {
          await _cache.writeTermExams(
            _owner,
            year,
            term.id,
            rows: termRows,
            nextJanRows: termNextJanRows,
          );
        } on Object {
          // Best-effort exam cache write.
        }
      }
    }
    return {
      ...records(rows, partial: partial),
      if (nextJanRows.isNotEmpty) 'nextJanRecords': nextJanRows,
    };
  }

  Future<Json> _notes() async {
    final notes = await CourseRecordStore().forCurrentIdentity().all();
    return records([
      for (final n in notes)
        if (east8WallClock(n.createdAt).year == year)
          {
            'date': day(east8WallClock(n.createdAt)),
            'characters': n.text.runes.length,
          },
    ]);
  }

  Future<Json> _friends() async {
    final store = FriendScheduleStore();
    final friends = await store.listFriends();
    final rows = <Object>[];
    for (final friend in friends) {
      final dates = <String, int>{};
      for (final semester in friend.semesters) {
        _check();
        final snapshot = await store.readSnapshot(
          friend.friendId,
          semester.semesterKey,
        );
        if (snapshot == null) continue;
        final doc = snapshot.document;
        for (final c in doc.courses) {
          for (var week = 1; week <= doc.calendar.maxWeek; week++) {
            if (!c.occursInWeek(week)) continue;
            final date = occurrence(
              doc.calendar.firstWeekMonday,
              week,
              c.weekday,
            );
            if (date.year != year) continue;
            final key = day(date);
            if (_slots[key]?.any(
                  (i) => i >= c.startPeriod && i <= c.endPeriod,
                ) ==
                true) {
              dates.update(key, (n) => n + 1, ifAbsent: () => 1);
            }
          }
        }
      }
      rows.add({'overlapByDay': dates});
    }
    return records(rows, partial: friends.isNotEmpty && _slots.isEmpty);
  }

  Future<Json> _electricity() async {
    final repo = ElectricityRepository();
    try {
      await repo.restore();
      if (repo.record == null) return {'status': 'unavailable'};
      _check();
      await repo.loadPeriod(
        ElectricityPeriod(ElectricityScale.year, DateTime(year)),
      );
      return records([
        for (final month in repo.billingByMonth.entries)
          for (final state in month.value.values)
            if (state.bill != null)
              {'month': month.key, 'kwh': state.bill!.kwh},
      ], partial: repo.billingStates.any((b) => b.billError != null));
    } finally {
      repo.dispose();
    }
  }
}
