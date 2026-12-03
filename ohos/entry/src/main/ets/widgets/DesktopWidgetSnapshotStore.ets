import fs from '@ohos.file.fs';
import { formBindingData } from '@kit.FormKit';

export const TODAY_SCHEDULE_FORM = 'today_schedule';
export const UPCOMING_SCHEDULE_FORM = 'upcoming_schedule';
export const WEEK_SCHEDULE_FORM = 'week_schedule';
export const SCHEDULE_TARGET_ID = 'feature.academic.schedule';
export const SETTINGS_TODAY_TARGET_ID = 'settings.desktop_widgets.today';
export const SETTINGS_UPCOMING_TARGET_ID = 'settings.desktop_widgets.upcoming';
export const SETTINGS_WEEK_TARGET_ID = 'settings.desktop_widgets.week';

const SNAPSHOT_FILE = 'desktop_widget_snapshot_v1.json';
const FORMS_FILE = 'desktop_widget_forms_v1.json';
const MAX_SNAPSHOT_BYTES = 2 * 1024 * 1024;
const EAST8_OFFSET_MS = 8 * 60 * 60 * 1000;

export interface DesktopWidgetStyle {
  palette: string;
  showWeekend: boolean;
  showTomorrowWhenDone: boolean;
  backgroundOpacity: number;
}

export interface DesktopWidgetPeriodTime {
  period: number;
  startTime: string;
  endTime: string;
}

export interface DesktopWidgetOccurrence {
  endAt?: string;
  startAt?: string;
  id: string;
  date: string;
  courseName: string;
  location: string;
  startPeriod: number;
  endPeriod: number;
  periodLabel: string;
  startTime: string | null;
  endTime: string | null;
}

export interface DesktopWidgetSchedule {
  status: string;
  firstWeekStartDate: string | null;
  maxWeek: number | null;
  occurrences: Array<DesktopWidgetOccurrence>;
  periodTimes: Array<DesktopWidgetPeriodTime>;
}

export interface DesktopWidgetSnapshot {
  schedule: DesktopWidgetSchedule;
  recentSchedule: DesktopWidgetRecentSchedule | null;
  style: DesktopWidgetStyle;
}

export interface DesktopWidgetRecentSchedule {
  startDate: string;
  endDate: string;
  fetchedAt: string;
  fresh: boolean;
  occurrences: Array<DesktopWidgetOccurrence>;
}

export interface DesktopWidgetFormRegistration {
  formId: string;
  formName: string;
  dimension: number;
}

const DEFAULT_STYLE: DesktopWidgetStyle = {
  palette: 'classic',
  showWeekend: true,
  showTomorrowWhenDone: true,
  backgroundOpacity: 1,
};

function utf8ByteLength(value: string): number {
  let size = 0;
  for (let index = 0; index < value.length; index++) {
    const code = value.charCodeAt(index);
    if (code <= 0x7f) {
      size++;
    } else if (code <= 0x7ff) {
      size += 2;
    } else if (
      code >= 0xd800 && code <= 0xdbff && index + 1 < value.length &&
      value.charCodeAt(index + 1) >= 0xdc00 &&
      value.charCodeAt(index + 1) <= 0xdfff
    ) {
      size += 4;
      index++;
    } else {
      size += 3;
    }
    if (size > MAX_SNAPSHOT_BYTES) return size;
  }
  return size;
}

function asRecord(value: Object | undefined): Record<string, Object> | null {
  if (value === undefined || value === null || typeof value !== 'object' ||
    Array.isArray(value)) {
    return null;
  }
  return value as Record<string, Object>;
}

function isOptionalString(value: Object | undefined): boolean {
  return value === null || value === undefined || typeof value === 'string';
}

function isIsoDate(value: string): boolean {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(value)) return false;
  const parsed = new Date(`${value}T00:00:00Z`);
  return !isNaN(parsed.getTime()) && parsed.toISOString().slice(0, 10) === value;
}

function parseStyle(value: Object | undefined): DesktopWidgetStyle {
  const raw = asRecord(value);
  if (raw === null) return DEFAULT_STYLE;
  const rawPalette = raw['palette'];
  const palette = typeof rawPalette === 'string' &&
    (rawPalette === 'classic' || rawPalette === 'ocean' || rawPalette === 'sunset')
    ? rawPalette
    : 'classic';
  const showWeekend = raw['showWeekend'];
  const showTomorrowWhenDone = raw['showTomorrowWhenDone'];
  const rawOpacity = raw['backgroundOpacity'];
  const backgroundOpacity = typeof rawOpacity === 'number' && isFinite(rawOpacity)
    ? Math.max(0, Math.min(1, rawOpacity))
    : 1;
  return {
    palette: palette,
    showWeekend: typeof showWeekend === 'boolean' ? showWeekend : true,
    showTomorrowWhenDone: typeof showTomorrowWhenDone === 'boolean' ? showTomorrowWhenDone : true,
    backgroundOpacity: backgroundOpacity,
  };
}

export function parseDesktopWidgetSnapshot(
  source: string,
): DesktopWidgetSnapshot | null {
  if (utf8ByteLength(source) > MAX_SNAPSHOT_BYTES) return null;
  try {
    const root = asRecord(JSON.parse(source) as Object);
    if (root === null || root['schemaVersion'] !== 1 ||
      root['timezoneOffsetMinutes'] !== 480) {
      return null;
    }
    const schedule = asRecord(root['schedule']);
    if (schedule === null) {
      return null;
    }

    const statusValue = schedule['status'];
    const semesterValue = schedule['semesterId'];
    const firstWeekValue = schedule['firstWeekStartDate'];
    const maxWeekValue = schedule['maxWeek'];
    const rawOccurrences = schedule['occurrences'];
    if (typeof statusValue !== 'string' || !Array.isArray(rawOccurrences) ||
      !['signedOut', 'noSchedule', 'calendarUnavailable', 'ready']
        .includes(statusValue)) {
      return null;
    }
    if (statusValue !== 'ready' && rawOccurrences.length > 0) return null;
    if (statusValue === 'ready' &&
      (typeof semesterValue !== 'string' || semesterValue.trim().length === 0)) return null;

    const firstWeekPresent = firstWeekValue !== undefined && firstWeekValue !== null;
    const maxWeekPresent = maxWeekValue !== undefined && maxWeekValue !== null;
    if (firstWeekPresent !== maxWeekPresent) return null;
    if (firstWeekPresent) {
      if (statusValue !== 'ready' || typeof firstWeekValue !== 'string' ||
        !isIsoDate(firstWeekValue) || typeof maxWeekValue !== 'number' ||
        !Number.isInteger(maxWeekValue) || maxWeekValue < 1) return null;
      if (new Date(`${firstWeekValue}T00:00:00Z`).getUTCDay() !== 1) return null;
    }

    const occurrences: Array<DesktopWidgetOccurrence> = [];
    const occurrenceValues = rawOccurrences as Array<Object>;
    for (const raw of occurrenceValues) {
      const item = asRecord(raw);
      if (item === null) return null;
      const id = item['id'];
      const date = item['date'];
      const courseName = item['courseName'];
      const location = item['location'];
      const periodLabel = item['periodLabel'];
      const startTime = item['startTime'];
      const endTime = item['endTime'];
      const startPeriod = item['startPeriod'];
      const endPeriod = item['endPeriod'];
      if (typeof id !== 'string' || id.length === 0 ||
        typeof date !== 'string' || !isIsoDate(date) ||
        typeof courseName !== 'string' || courseName.length === 0 ||
        typeof location !== 'string' || typeof periodLabel !== 'string' ||
        typeof startPeriod !== 'number' || typeof endPeriod !== 'number' ||
        startPeriod < 1 || endPeriod < startPeriod ||
        !isOptionalString(startTime) || !isOptionalString(endTime)) {
        return null;
      }
      const startTimeText = typeof startTime === 'string' ? startTime : null;
      const endTimeText = typeof endTime === 'string' ? endTime : null;
      occurrences.push({
        id: id,
        date: date,
        courseName: courseName,
        location: location,
        startPeriod: startPeriod,
        endPeriod: endPeriod,
        periodLabel: periodLabel,
        startTime: startTimeText,
        endTime: endTimeText,
        startAt: startTimeText !== null && /^\d{2}:\d{2}$/.test(startTimeText)
          ? `${date}T${startTimeText}:00+08:00`
          : undefined,
        endAt: endTimeText !== null && /^\d{2}:\d{2}$/.test(endTimeText)
          ? `${date}T${endTimeText}:00+08:00`
          : undefined,
      });
    }

    const periodTimes: Array<DesktopWidgetPeriodTime> = [];
    const rawPeriodTimes = schedule['periodTimes'];
    if (Array.isArray(rawPeriodTimes)) {
      for (const rawPeriod of rawPeriodTimes as Array<Object>) {
        const entry = asRecord(rawPeriod);
        if (entry === null) continue;
        const periodNum = entry['period'];
        const startT = entry['startTime'];
        const endT = entry['endTime'];
        if (typeof periodNum === 'number' && Number.isInteger(periodNum) &&
          periodNum >= 1 && periodNum <= 11 &&
          typeof startT === 'string' && /^\d{2}:\d{2}$/.test(startT) &&
          typeof endT === 'string' && /^\d{2}:\d{2}$/.test(endT)) {
          periodTimes.push({ period: periodNum, startTime: startT, endTime: endT });
        }
      }
      periodTimes.sort((a: DesktopWidgetPeriodTime, b: DesktopWidgetPeriodTime) => a.period - b.period);
    }

    const recent = parseRecentSchedule(root['recentSchedule']);
    return {
      recentSchedule: recent,
      style: parseStyle(root['style']),
      schedule: {
        status: statusValue,
        firstWeekStartDate: typeof firstWeekValue === 'string' ? firstWeekValue : null,
        maxWeek: typeof maxWeekValue === 'number' ? maxWeekValue : null,
        occurrences: occurrences,
        periodTimes: periodTimes,
      },
    };
  } catch (_) {
    return null;
  }
}

function parseRecentSchedule(value: Object | undefined): DesktopWidgetRecentSchedule | null {
  const raw = asRecord(value);
  if (raw === null) return null;
  const first = raw['startDate'];
  const last = raw['endDate'];
  const fetched = raw['fetchedAt'];
  const items = raw['courses'];
  if (typeof first !== 'string' || typeof last !== 'string' ||
    typeof fetched !== 'string' || !Array.isArray(items) ||
    !isIsoDate(first) || !isIsoDate(last) ||
    Date.parse(last) - Date.parse(first) !== 6 * 86400000 || isNaN(Date.parse(fetched))) return null;
  const occurrences: Array<DesktopWidgetOccurrence> = [];
  for (const entry of items as Array<Object>) {
    const item = asRecord(entry);
    if (item === null) return null;
    const id = item['id'];
    const name = item['name'];
    const location = item['location'];
    const start = item['start'];
    const end = item['end'];
    if (typeof id !== 'string' || id.length === 0 || typeof name !== 'string' || name.length === 0 ||
      typeof location !== 'string' || typeof start !== 'string' || typeof end !== 'string' ||
      isNaN(Date.parse(start)) || isNaN(Date.parse(end)) || Date.parse(end) <= Date.parse(start)) return null;
    const startText = new Date(Date.parse(start) + EAST8_OFFSET_MS).toISOString();
    const endText = new Date(Date.parse(end) + EAST8_OFFSET_MS).toISOString();
    const date = startText.slice(0, 10);
    if (date < first || date > last) return null;
    const startPeriod = typeof item['startPeriod'] === 'number' ? item['startPeriod'] as number : 0;
    const endPeriod = typeof item['endPeriod'] === 'number' ? item['endPeriod'] as number : 0;
    const periodLabel = startPeriod > 0 && endPeriod >= startPeriod
      ? (startPeriod === endPeriod ? `第${startPeriod}节` : `第${startPeriod}–${endPeriod}节`)
      : '';
    occurrences.push({
      id: id,
      date: date,
      courseName: name,
      location: location,
      startPeriod: startPeriod,
      endPeriod: endPeriod,
      periodLabel: periodLabel,
      startTime: startText.slice(11, 16),
      endTime: endText.slice(11, 16),
      startAt: start,
      endAt: end,
    });
  }
  occurrences.sort((a: DesktopWidgetOccurrence, b: DesktopWidgetOccurrence) =>
    a.date.localeCompare(b.date) || (a.startTime ?? '').localeCompare(b.startTime ?? ''));
  return { startDate: first, endDate: last, fetchedAt: fetched, fresh: raw['fresh'] === true, occurrences: occurrences };
}

function atomicWrite(path: string, source: string): void {
  const temporaryPath = `${path}.tmp`;
  const file = fs.openSync(
    temporaryPath,
    fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.TRUNC,
  );
  try {
    fs.writeSync(file.fd, source);
  } finally {
    fs.closeSync(file);
  }
  fs.renameSync(temporaryPath, path);
}

export function writeDesktopWidgetSnapshot(
  filesDir: string,
  source: string,
  onError?: (error: Error) => void,
): boolean {
  if (parseDesktopWidgetSnapshot(source) === null) return false;
  try {
    atomicWrite(`${filesDir}/${SNAPSHOT_FILE}`, source);
    return true;
  } catch (error) {
    onError?.(error as Error);
    return false;
  }
}

export function readDesktopWidgetSnapshot(
  filesDir: string,
): DesktopWidgetSnapshot | null {
  try {
    const source = fs.readTextSync(`${filesDir}/${SNAPSHOT_FILE}`);
    return parseDesktopWidgetSnapshot(source);
  } catch (_) {
    return null;
  }
}

function isKnownFormName(value: string): boolean {
  return value === TODAY_SCHEDULE_FORM ||
    value === UPCOMING_SCHEDULE_FORM ||
    value === WEEK_SCHEDULE_FORM;
}

function readRegistrations(filesDir: string): Array<DesktopWidgetFormRegistration> {
  try {
    const raw = JSON.parse(fs.readTextSync(`${filesDir}/${FORMS_FILE}`)) as Object;
    if (!Array.isArray(raw)) return [];
    const result: Array<DesktopWidgetFormRegistration> = [];
    const registrationValues = raw as Array<Object>;
    for (const itemValue of registrationValues) {
      const item = asRecord(itemValue);
      if (item === null) continue;
      const formId = item['formId'];
      const formName = item['formName'];
      const dimension = item['dimension'];
      if (typeof formId !== 'string' || formId.length === 0 ||
        typeof formName !== 'string' || !isKnownFormName(formName) ||
        typeof dimension !== 'number') {
        continue;
      }
      result.push({ formId: formId, formName: formName, dimension: dimension });
    }
    return result;
  } catch (_) {
    return [];
  }
}

export function getDesktopWidgetFormRegistration(
  filesDir: string,
  formId: string,
): DesktopWidgetFormRegistration | null {
  const registration = readRegistrations(filesDir).find(
    (item) => item.formId === formId,
  );
  return registration ?? null;
}

export function getDesktopWidgetFormRegistrations(
  filesDir: string,
): Array<DesktopWidgetFormRegistration> {
  return readRegistrations(filesDir);
}

export function registerDesktopWidgetForm(
  filesDir: string,
  registration: DesktopWidgetFormRegistration,
): void {
  const registrations = readRegistrations(filesDir).filter(
    (item) => item.formId !== registration.formId,
  );
  registrations.push(registration);
  atomicWrite(`${filesDir}/${FORMS_FILE}`, JSON.stringify(registrations));
}

export function removeDesktopWidgetForm(filesDir: string, formId: string): void {
  const registrations = readRegistrations(filesDir).filter(
    (item) => item.formId !== formId,
  );
  atomicWrite(`${filesDir}/${FORMS_FILE}`, JSON.stringify(registrations));
}

export function createDesktopWidgetFormData(
  filesDir: string,
  formName: string,
  dimension: number,
): formBindingData.FormBindingData {
  let source = '';
  try {
    source = fs.readTextSync(`${filesDir}/${SNAPSHOT_FILE}`);
  } catch (_) {
    // A newly added card renders an empty state until the host publishes V1.
  }
  const snapshot = parseDesktopWidgetSnapshot(source);
  return formBindingData.createFormBindingData({
    formName: formName,
    renderedAt: Date.now(),
    snapshot: snapshot === null ? '' : source,
    snapshotAvailable: snapshot !== null,
    formDimension: dimension,
  });
}
