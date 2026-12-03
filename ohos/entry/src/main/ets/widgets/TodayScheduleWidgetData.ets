import { DesktopWidgetOccurrence, DesktopWidgetSnapshot, DesktopWidgetStyle } from './DesktopWidgetSnapshotStore';

export interface TermPhaseInfo {
  kind: 'beforeTerm' | 'inTerm' | 'afterTerm' | 'unknown';
  value: number;
}

export interface TodayScheduleWidgetData {
  status: string;
  businessDate: string;
  tomorrowDate: string;
  sourceLabel: string;
  tomorrowSourceLabel: string;
  courses: Array<DesktopWidgetOccurrence>;
  allEndedToday: boolean;
  tomorrowCourses: Array<DesktopWidgetOccurrence>;
  termPhase: TermPhaseInfo;
  style: DesktopWidgetStyle;
}

export interface UpcomingScheduleWidgetData {
  todayStatus: string;
  tomorrowStatus: string;
  businessDate: string;
  tomorrowDate: string;
  sourceLabel: string;
  todayCourses: Array<DesktopWidgetOccurrence>;
  allEndedToday: boolean;
  tomorrowCourses: Array<DesktopWidgetOccurrence>;
  termPhase: TermPhaseInfo;
  style: DesktopWidgetStyle;
}

const DAY_MS = 24 * 60 * 60 * 1000;
const DEFAULT_STYLE: DesktopWidgetStyle = {
  palette: 'classic',
  showWeekend: true,
  showTomorrowWhenDone: true,
  backgroundOpacity: 1,
};

function east8DateString(ms: number): string {
  return new Date(ms + 8 * 3600000).toISOString().slice(0, 10);
}

function addDays(dateStr: string, offset: number): string {
  return new Date(Date.parse(`${dateStr}T00:00:00Z`) + offset * DAY_MS).toISOString().slice(0, 10);
}

export function resolveTermPhase(
  firstWeekStartDate: string | null,
  maxWeek: number | null,
  todayDate: string,
): TermPhaseInfo {
  if (firstWeekStartDate === null || maxWeek === null) {
    return { kind: 'unknown', value: 0 };
  }
  const daysSinceStart = Math.floor(
    (Date.parse(`${todayDate}T00:00:00Z`) - Date.parse(`${firstWeekStartDate}T00:00:00Z`)) / DAY_MS,
  );
  if (daysSinceStart < 0) {
    return { kind: 'beforeTerm', value: -daysSinceStart };
  }
  if (daysSinceStart >= maxWeek * 7) {
    return { kind: 'afterTerm', value: 0 };
  }
  return { kind: 'inTerm', value: Math.floor(daysSinceStart / 7) + 1 };
}

function sortOccurrences(list: Array<DesktopWidgetOccurrence>): Array<DesktopWidgetOccurrence> {
  return list.sort((a: DesktopWidgetOccurrence, b: DesktopWidgetOccurrence) =>
    (a.startTime ?? '').localeCompare(b.startTime ?? '') ||
    a.startPeriod - b.startPeriod ||
    a.endPeriod - b.endPeriod ||
    a.courseName.localeCompare(b.courseName));
}

export function isCourseOngoing(course: DesktopWidgetOccurrence, now: number): boolean {
  const start = course.startAt ?? (course.startTime === null ? '' : `${course.date}T${course.startTime}:00+08:00`);
  const end = course.endAt ?? (course.endTime === null ? '' : `${course.date}T${course.endTime}:00+08:00`);
  if (start === '' || end === '') return false;
  const startMs = Date.parse(start);
  const endMs = Date.parse(end);
  return !isNaN(startMs) && !isNaN(endMs) && now >= startMs && endMs > now;
}

export function projectWidgetToday(snapshot: DesktopWidgetSnapshot | null, now: number = Date.now()): TodayScheduleWidgetData {
  const today = east8DateString(now);
  const tomorrow = addDays(today, 1);
  if (snapshot === null) {
    return {
      status: 'unavailable',
      businessDate: today,
      tomorrowDate: tomorrow,
      sourceLabel: '',
      tomorrowSourceLabel: '',
      courses: [],
      allEndedToday: false,
      tomorrowCourses: [],
      termPhase: { kind: 'unknown', value: 0 },
      style: DEFAULT_STYLE,
    };
  }
  const recent = snapshot.recentSchedule;
  const scheduleStatus = snapshot.schedule.status;
  const coveredToday = scheduleStatus !== 'signedOut' && recent !== null &&
    today >= recent.startDate && today <= recent.endDate;
  const coveredTomorrow = scheduleStatus !== 'signedOut' && recent !== null &&
    tomorrow >= recent.startDate && tomorrow <= recent.endDate;
  const fetchedDay = recent === null ? '' : east8DateString(Date.parse(recent.fetchedAt));

  const status = coveredToday ? 'ready' : scheduleStatus;
  const todaySource = coveredToday && recent !== null ? recent.occurrences : snapshot.schedule.occurrences;
  const todayRaw = status !== 'ready'
    ? []
    : sortOccurrences(todaySource.filter((course: DesktopWidgetOccurrence) => course.date === today));
  const activeToday = todayRaw.filter((course: DesktopWidgetOccurrence) => {
    const end = course.endAt ?? (course.endTime === null ? '' : `${course.date}T${course.endTime}:00+08:00`);
    return end === '' || isNaN(Date.parse(end)) || Date.parse(end) > now;
  });

  const tomorrowSource = coveredTomorrow && recent !== null ? recent.occurrences : snapshot.schedule.occurrences;
  const tomorrowReady = coveredTomorrow || scheduleStatus === 'ready';
  const tomorrowCourses = !tomorrowReady
    ? []
    : sortOccurrences(tomorrowSource.filter((course: DesktopWidgetOccurrence) => course.date === tomorrow));

  const termPhase = scheduleStatus === 'ready'
    ? resolveTermPhase(snapshot.schedule.firstWeekStartDate, snapshot.schedule.maxWeek, today)
    : { kind: 'unknown', value: 0 } as TermPhaseInfo;

  return {
    status: status,
    businessDate: today,
    tomorrowDate: tomorrow,
    sourceLabel: coveredToday
      ? (recent?.fresh && fetchedDay === today ? '' : '待更新')
      : status === 'ready' && recent !== null ? '静态课表' : '',
    tomorrowSourceLabel: coveredTomorrow
      ? (recent?.fresh && fetchedDay === today ? '' : '待更新')
      : scheduleStatus === 'ready' && recent !== null ? '静态课表' : '',
    courses: activeToday,
    allEndedToday: status === 'ready' && todayRaw.length > 0 && activeToday.length === 0,
    tomorrowCourses: tomorrowCourses,
    termPhase: termPhase,
    style: snapshot.style,
  };
}

export function formatTomorrowPreview(course: DesktopWidgetOccurrence): string {
  const hourText = course.startTime !== null ? course.startTime.split(':')[0] : '';
  const hour = hourText.length > 0 ? Number(hourText) : NaN;
  const time = course.startTime ?? course.periodLabel;
  const prefix = !isNaN(hour) && hour < 12 ? '明早' : '明天';
  return time.length > 0 ? `${prefix} ${time} ${course.courseName}` : `明天 ${course.courseName}`;
}

export function projectWidgetUpcoming(
  snapshot: DesktopWidgetSnapshot | null,
  now: number = Date.now(),
): UpcomingScheduleWidgetData {
  const todayData = projectWidgetToday(snapshot, now);
  if (snapshot === null) {
    return {
      todayStatus: 'unavailable',
      tomorrowStatus: 'unavailable',
      businessDate: todayData.businessDate,
      tomorrowDate: todayData.tomorrowDate,
      sourceLabel: '',
      todayCourses: [],
      allEndedToday: false,
      tomorrowCourses: [],
      termPhase: todayData.termPhase,
      style: DEFAULT_STYLE,
    };
  }
  const recent = snapshot.recentSchedule;
  const scheduleStatus = snapshot.schedule.status;
  const coveredTomorrow = scheduleStatus !== 'signedOut' && recent !== null &&
    todayData.tomorrowDate >= recent.startDate && todayData.tomorrowDate <= recent.endDate;
  const tomorrowStatus = coveredTomorrow ? 'ready' : scheduleStatus;
  return {
    todayStatus: todayData.status,
    tomorrowStatus: tomorrowStatus,
    businessDate: todayData.businessDate,
    tomorrowDate: todayData.tomorrowDate,
    sourceLabel: todayData.sourceLabel.length > 0 ? todayData.sourceLabel : todayData.tomorrowSourceLabel,
    todayCourses: todayData.courses,
    allEndedToday: todayData.allEndedToday,
    tomorrowCourses: tomorrowStatus === 'ready' ? todayData.tomorrowCourses : [],
    termPhase: todayData.termPhase,
    style: todayData.style,
  };
}
