import {
  DesktopWidgetOccurrence,
  DesktopWidgetPeriodTime,
  DesktopWidgetSnapshot,
  DesktopWidgetStyle,
} from './DesktopWidgetSnapshotStore';
import { resolveTermPhase, TermPhaseInfo } from './TodayScheduleWidgetData';

export interface WeekCourseSlot {
  startPeriod: number;
  endPeriod: number;
  courses: Array<DesktopWidgetOccurrence>;
}

export interface WeekScheduleData {
  today: string;
  weekStart: string;
  currentWeek: number | null;
  status: string;
  days: Array<Array<WeekCourseSlot>>;
  style: DesktopWidgetStyle;
  termPhase: TermPhaseInfo;
  showWeekend: boolean;
  periodTimes: Array<DesktopWidgetPeriodTime>;
}

const DAY_MS = 24 * 60 * 60 * 1000;
const DEFAULT_STYLE: DesktopWidgetStyle = {
  palette: 'classic',
  showWeekend: true,
  showTomorrowWhenDone: true,
  backgroundOpacity: 1,
};

export function weekDateAt(weekStart: string, offset: number): string {
  return new Date(Date.parse(`${weekStart}T00:00:00Z`) + offset * DAY_MS).toISOString().slice(0, 10);
}

export function projectWidgetWeek(
  snapshot: DesktopWidgetSnapshot | null,
  now: number = Date.now(),
): WeekScheduleData {
  const east8 = new Date(now + 8 * 60 * 60 * 1000);
  const today = east8.toISOString().slice(0, 10);
  const mondayOffset = (east8.getUTCDay() + 6) % 7;
  const weekStart = weekDateAt(today, -mondayOffset);
  const result: WeekScheduleData = {
    today: today,
    weekStart: weekStart,
    currentWeek: null,
    status: snapshot?.schedule.status ?? 'unavailable',
    days: [],
    style: snapshot?.style ?? DEFAULT_STYLE,
    termPhase: { kind: 'unknown', value: 0 },
    showWeekend: true,
    periodTimes: snapshot?.schedule.periodTimes ?? [],
  };
  if (snapshot === null || snapshot.schedule.status !== 'ready') return result;
  const firstWeek = snapshot.schedule.firstWeekStartDate;
  const maxWeek = snapshot.schedule.maxWeek;
  if (firstWeek === null || maxWeek === null) {
    result.status = 'unavailable';
    return result;
  }
  result.termPhase = resolveTermPhase(firstWeek, maxWeek, today);
  const daysToMonday = (Date.parse(`${weekStart}T00:00:00Z`) - Date.parse(`${firstWeek}T00:00:00Z`)) / DAY_MS;
  const targetWeek = Math.floor(daysToMonday / 7) + 1;
  if (daysToMonday < 0 || targetWeek > maxWeek) {
    result.status = 'outsideTerm';
    return result;
  }
  result.currentWeek = targetWeek;

  const weekDates: Array<string> = [];
  const buckets: Array<Array<DesktopWidgetOccurrence>> = [[], [], [], [], [], [], []];
  for (let day = 0; day < 7; day++) {
    weekDates.push(weekDateAt(weekStart, day));
  }
  for (const course of snapshot.schedule.occurrences) {
    const dayIndex = weekDates.indexOf(course.date);
    if (dayIndex === -1) continue;
    if (course.endPeriod > 11) {
      result.status = 'unavailable';
      result.days = [];
      return result;
    }
    buckets[dayIndex].push(course);
  }

  for (let day = 0; day < 7; day++) {
    const courses = buckets[day].sort((a: DesktopWidgetOccurrence, b: DesktopWidgetOccurrence) =>
      a.startPeriod - b.startPeriod || a.endPeriod - b.endPeriod || a.courseName.localeCompare(b.courseName));
    const blocks: Array<WeekCourseSlot> = [];
    for (const course of courses) {
      const previous = blocks.length > 0 ? blocks[blocks.length - 1] : null;
      if (previous !== null && course.startPeriod <= previous.endPeriod) {
        previous.endPeriod = Math.max(previous.endPeriod, course.endPeriod);
        previous.courses.push(course);
      } else {
        blocks.push({ startPeriod: course.startPeriod, endPeriod: course.endPeriod, courses: [course] });
      }
    }
    const slots: Array<WeekCourseSlot> = [];
    let period = 1;
    for (const block of blocks) {
      while (period < block.startPeriod) {
        slots.push({ startPeriod: period, endPeriod: period, courses: [] });
        period++;
      }
      slots.push(block);
      period = block.endPeriod + 1;
    }
    while (period <= 11) {
      slots.push({ startPeriod: period, endPeriod: period, courses: [] });
      period++;
    }
    result.days.push(slots);
  }

  result.showWeekend = result.style.showWeekend;
  return result;
}

export function formatWeekCellText(
  raw: string,
  maxUnitsPerLine: number = 6,
  maxLines: number = 2,
): string {
  const normalized = raw.trim().replace(/\s+/g, ' ');
  if (normalized.length === 0 || maxUnitsPerLine <= 0 || maxLines <= 0) {
    return '';
  }
  const cps = Array.from(normalized);
  const unitsOf = (ch: string): number => ((ch.codePointAt(0) ?? 0) <= 0x7f ? 1 : 2);
  const lines: Array<string> = [];
  let index = 0;

  for (let lineIndex = 0; lineIndex < maxLines; lineIndex++) {
    while (index < cps.length && cps[index] === ' ') {
      index++;
    }
    if (index >= cps.length) break;

    const isLast = lineIndex === maxLines - 1;
    if (isLast) {
      let remainingUnits = 0;
      for (let j = index; j < cps.length; j++) {
        remainingUnits += unitsOf(cps[j]);
      }
      if (remainingUnits <= maxUnitsPerLine) {
        lines.push(cps.slice(index).join('').trimEnd());
        index = cps.length;
        break;
      }
      const limit = Math.max(1, maxUnitsPerLine - 1);
      let line = '';
      let used = 0;
      while (index < cps.length) {
        const w = unitsOf(cps[index]);
        if (used > 0 && used + w > limit) break;
        line += cps[index];
        used += w;
        index++;
      }
      lines.push(`${line.trimEnd()}…`);
      break;
    }

    let line = '';
    let used = 0;
    while (index < cps.length) {
      const w = unitsOf(cps[index]);
      if (used > 0 && used + w > maxUnitsPerLine) break;
      line += cps[index];
      used += w;
      index++;
    }
    lines.push(line.trimEnd());
    if (index >= cps.length) break;
  }

  return lines.join('\n');
}
