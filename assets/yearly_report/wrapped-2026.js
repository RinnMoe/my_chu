'use strict';
const $ = (s) => document.querySelector(s),
  view = $('article'),
  modal = $('dialog');
const arrow = '<svg viewBox="0 0 24 24"><path d="M12 3v18M4 13l8 8 8-8"/></svg>';
const spark =
  '<svg class="spark" viewBox="0 0 100 100"><path d="M50 0Q55 44 100 50Q55 56 50 100Q45 56 0 50Q45 44 50 0"/></svg>';
const escapeText = (t) => String(t ?? '').replace(/[&<>"']/g, (c) => '&#' + c.charCodeAt(0) + ';');
const repeatHtml = (html, count) => html.repeat(Math.max(0, Math.floor(Number(count) || 0)));
let nickname = 'CHUer',
  joined = false,
  pkStatus = 'not_started',
  pkSubmitting = false,
  pkError = '',
  showName = true,
  current = 0;
const pages = [],
  chapters = [];
const pad = (n) => String(n).padStart(2, '0');
const bridge = window.MyCHUYearlyBridge || null;
const inApp = Boolean(bridge);
let inAppDebug = false;
let activeSample = null,
  sampleReport = null,
  sampleState = null;
const FONT_MODES = [
  {
    id: 'hybrid',
    label: '推荐搭配',
    note: '标题得意黑，其余思源黑体。封面「2026 长大年鉴」、MyCHU Wrapped 与卡片底部同名字标用思源黑体，其余标题和大号数字用得意黑（仅 Regular 字重）。',
    title: '"MyCHU Smiley", "Smiley Sans", "MyCHU Noto Sans SC", "Noto Sans SC", sans-serif',
    text: '"MyCHU Noto Sans SC", "Noto Sans SC", sans-serif',
  },
  {
    id: 'text',
    label: '全思源黑体',
    note: '标题也改用思源黑体，用于对比。',
    title: '"MyCHU Noto Sans SC", "Noto Sans SC", sans-serif',
    text: '"MyCHU Noto Sans SC", "Noto Sans SC", sans-serif',
  },
  {
    id: 'display',
    label: '全得意黑',
    note: '正文也改用得意黑，用于对比。',
    title: '"MyCHU Smiley", "Smiley Sans", "MyCHU Noto Sans SC", "Noto Sans SC", sans-serif',
    text: '"MyCHU Smiley", "Smiley Sans", "MyCHU Noto Sans SC", "Noto Sans SC", sans-serif',
  },
  {
    id: 'system',
    label: '系统默认',
    note: '标题与其余都使用当前系统字体，用于和上面的内嵌字体对照。',
    title: '"PingFang SC", "Microsoft YaHei", sans-serif',
    text: '"PingFang SC", "Microsoft YaHei", sans-serif',
  },
];
// Offline QR matrix for https://mychu.rinn.moe (Version 2, ECC M).
const MYCHU_QR_ROWS = [
  '1111111000011100101111111',
  '1000001001011111001000001',
  '1011101010001000101011101',
  '1011101011110100001011101',
  '1011101010000100101011101',
  '1000001010100111101000001',
  '1111111010101010101111111',
  '0000000010011001000000000',
  '1011111000010110001111100',
  '1000010001010100110100010',
  '0100011001110011000101011',
  '0011110010000010011110001',
  '1111111111100111111010111',
  '1011100111001100100101010',
  '1011101111000111001111011',
  '1000110000101010110110001',
  '1000101100001110111110100',
  '0000000010100001100011000',
  '1111111000011010101010111',
  '1000001010110011100011000',
  '1011101011110001111110111',
  '1011101010101100011011111',
  '1011101011000110000001101',
  '1000001001101100100111001',
  '1111111011001010001111111',
];
const appIconImg = new Image();
let appIconReadyPromise = null;
function ensureAppIcon() {
  if (appIconImg.complete && appIconImg.naturalWidth > 0) return Promise.resolve(appIconImg);
  if (!appIconReadyPromise) {
    appIconReadyPromise = new Promise((resolve) => {
      const done = () => resolve(appIconImg.complete && appIconImg.naturalWidth > 0 ? appIconImg : null);
      appIconImg.onload = done;
      appIconImg.onerror = () => resolve(null);
      appIconImg.src = '../icon/app_icon.png';
      setTimeout(done, 1200);
    });
  }
  return appIconReadyPromise;
}
ensureAppIcon();
let activeFontMode = 'hybrid';
const fontMode = (id = activeFontMode) => FONT_MODES.find((mode) => mode.id === id) || FONT_MODES[0];
function preloadFonts() {
  if (!document.fonts) return Promise.resolve();
  const sample = '2026 长大年鉴 MyCHU Wrapped 0123456789';
  return Promise.all([
    document.fonts.load('400 16px "MyCHU Noto Sans SC"', sample),
    document.fonts.load('800 16px "MyCHU Noto Sans SC"', sample),
    document.fonts.load('400 16px "MyCHU Smiley"', sample),
    document.fonts.load('italic 400 16px "MyCHU Smiley"', sample),
  ]).catch(() => {});
}
function applyFontMode(id) {
  const mode = fontMode(id);
  activeFontMode = mode.id;
  document.documentElement.dataset.font = activeFontMode;
  const smileyTitle = activeFontMode === 'hybrid' || activeFontMode === 'display';
  const smileyAll = activeFontMode === 'display';
  for (const el of [document.documentElement, $('main'), $('dialog')]) {
    el?.classList.toggle('smiley-title', smileyTitle);
    el?.classList.toggle('smiley-all', smileyAll);
  }
  const refreshPoster = () => {
    if ($('#poster')) poster();
  };
  preloadFonts().then(refreshPoster);
  return activeFontMode;
}
let reqSeq = 0;
const pendingCalls = new Map();
let hostProgress = {};
let hostLastSource = '';
let hostLastDetail = '';
let hostCachedReport = null;
let hostPrefetchedReport = null;
let hostLatestReport = null;
let hostPartialNotice = [];
let hostForceRefresh = false;
let exporting = false;
let shareDataUrl = '';
let hostCollecting = false;
let inFlightCollect = null;
let collectSeq = 0;
let hostInitDone = false;
let hostInitPromise = null;
let hostYear = 2026;
if (inApp) {
  document.body.classList.add('in-app');
  bridge.onmessage = (event) => {
    let msg;
    try {
      msg = JSON.parse(event.data);
    } catch (_) {
      return;
    }
    if (!msg || typeof msg !== 'object') return;
    if (msg.event === 'yearly.progress') {
      onHostProgress(msg);
      return;
    }
    if (msg.event === 'yearly.pk.status') {
      if (typeof msg.status === 'string') pkStatus = msg.status;
      if (!activeSample && typeof msg.joined === 'boolean') joined = joined || msg.joined;
      if (!loading && current === pk && pk >= 0) show(pk, true);
      return;
    }
    const entry = pendingCalls.get(msg.id);
    if (!entry) return;
    pendingCalls.delete(msg.id);
    if (msg.error) entry.reject(new Error(String(msg.error)));
    else entry.resolve(msg.result);
  };
}
function bridgeCall(method, params) {
  if (!bridge) return Promise.reject(new Error('no_bridge'));
  return new Promise((resolve, reject) => {
    const id = 'r' + ++reqSeq;
    pendingCalls.set(id, { resolve, reject });
    const payload = params === undefined ? { id, method } : { id, method, params };
    try {
      bridge.postMessage(JSON.stringify(payload));
    } catch (err) {
      pendingCalls.delete(id);
      reject(err);
    }
  });
}
// Material HCT chroma/tone targets. Large figures can be brighter than button fills.
// 57/44, 20/15, 28/90, 10/97, 60/62, 47/76, 43/81, 64/52.
const roles = ['primary', 'on-surface', 'primary-container', 'surface', 'tertiary', 'tertiary-container', 'chapter-surface', 'figure'];
const themes = {
  iris:   ['#5e5bc6', '#24233c', '#e2dfff', '#f9f5ff', '#ed6b88', '#ffa1b1', '#c6c4ff', '#706cec'],
  sky:    ['#006caf', '#14273a', '#d0e4ff', '#f3f7ff', '#ce8700', '#f4ae47', '#a0cdff', '#0081cf'],
  berry:  ['#ab4275', '#391d29', '#ffd9e5', '#fff4f6', '#4fa949', '#89cc7e', '#ffb4d1', '#cc4e8b'],
  mint:   ['#00774e', '#0e2b1d', '#bbeecf', '#edfaef', '#a681f8', '#c8aeff', '#82dbac', '#008e5e'],
  coral:  ['#af481f', '#3b1e13', '#ffdbcf', '#fff4f1', '#00a98c', '#54cfb2', '#ffb9a1', '#d05625'],
  honey:  ['#925c00', '#362206', '#ffddb7', '#fff5ed', '#00a2d2', '#5ec7f6', '#ffbd68', '#ad6e00'],
  violet: ['#884db3', '#2e2038', '#f3daff', '#fef3ff', '#c18d00', '#e9b341', '#e3b9ff', '#a25cd6'],
  lake:   ['#00718e', '#082934', '#b9eaff', '#edf8ff', '#ca8900', '#f1af45', '#76d5f9', '#0087a8'],
  teal:   ['#007571', '#032b29', '#b2eeea', '#ebf9f8', '#df6eb9', '#fb9ed7', '#6adbd6', '#008b87'],
};
const motifs = [
  '<path class="base" d="M50 17C70-10 98 18 81 39C114 50 92 83 72 76C68 108 29 101 31 74C0 88-8 45 19 41C-2 18 33-9 50 17"/>'
    + '<circle class="pop" cx="50" cy="50" r="15"/>',
  '<path class="base" d="M7 75V53a43 43 0 0 1 86 0v22Z"/>'
    + '<path class="stroke" d="M19 75V53a31 31 0 0 1 62 0v22M31 75V53a19 19 0 0 1 38 0v22"/>'
    + '<circle class="pop" cx="23" cy="77" r="12"/>',
  '<g transform="rotate(-27 50 50)"><rect class="base" x="5" y="16" width="90" height="22" rx="11"/>'
    + '<rect class="pop" x="21" y="42" width="77" height="22" rx="11"/>'
    + '<rect class="base" x="8" y="68" width="80" height="22" rx="11"/></g>',
  '<circle class="base" cx="54" cy="50" r="43"/>'
    + '<path class="pop" d="M27 24Q30 50 54 51Q30 54 27 78Q24 54 0 51Q24 50 27 24"/>'
    + '<path class="stroke" d="M53 19Q87 39 72 71"/>',
].map(shape => '<svg viewBox="0 0 100 100">' + shape + '</svg>');
function paintPage(p) {
  const theme = p.chapter.theme;
  const art = stage.querySelector('.art');
  const decorated = p.kind !== 'cover' && p.kind !== 'title';
  roles.forEach((role, i) => stage.style.setProperty('--' + role, themes[theme][i]));
  stage.style.background = p.background || 'var(--surface)';
  // Keep the backdrop still as the text slides between pages in the same episode.
  const k = { iris: 1, sky: 2, berry: 0, mint: 1, coral: 3, honey: 0, violet: 2, lake: 3, teal: 1 }[theme];
  art.innerHTML = decorated && !p.background ? motifs[k] + motifs[(k + 2) % motifs.length] : '';
}
function chapter(name, title, theme = 'iris') {
  chapters.push({ name, title, theme, start: pages.length });
}
function page(render, background = '', kind = '') {
  pages.push({ render, background, kind, chapter: chapters.at(-1) });
}
function episode(n, title, sub) {
  chapter('第' + n + '话', title, ['sky', 'berry', 'mint', 'coral', 'honey', 'violet', 'lake'][n - 1]);
  page(
    () =>
      '<div class="ep" data-episode="' +
      n +
      '">' +
      pad(+pages[current].chapter.name.slice(1, -1)) +
      spark +
      '</div><h2>' +
      title +
      '</h2>' + (sub ? '<p>' + sub + '</p>' : ''),
    'var(--chapter-surface)',
    'title',
  );
}
const button = (label, action = 'next', cls = 'cta') =>
  '<button class="' + cls + '" data-do="' + action + '">' + label + '</button>';
const num = (n, u = '') => '<div class="num">' + n + '<span>' + u + '</span></div>';
const row = (a, b) => '<div class="item">' + a + '<b>' + b + '</b></div>';
const list = (items) => '<div class="list">' + items.map((x) => row(...x)).join('') + '</div>';
const prompt = (title, body) => '<h2>' + title + '</h2><p>' + body + '</p>';
const choices = (items) =>
  '<div class="choice">' +
  items.map((x, i) => button(x, 'pick' + i, '')).join('') +
  '</div><div class="result" role="status"></div>';
const bars = (values, selected) =>
  '<div class="bars">' +
  values
    .map(
      (v, i) =>
        '<button data-do="month' +
        i +
        '" aria-label="' +
        (i + 1) +
        '月" aria-pressed="' +
        (i === selected) +
        '"><i style="height:' +
        (v / Math.max(1, ...values)) * 80 +
        '%"></i>' +
        (i + 1) +
        '</button>',
    )
    .join('') +
  '</div>';

const previewMode = new URLSearchParams(location.search).get('preview') || 'default';
const noFriend = previewMode === 'noFriend';
const originalPages = [], originalChapters = [], originalNames = [];
let real = null, freshman = false, days = [], peak = null, subjects = [], mornings = [], nights = [], times = [], week = [];
let selectedDay = 0, powerMonth = 6, power = [], building = 0, guesses = [], rate = () => '—';
let periods = 0, calls = 0;
const crew = ['企划-Rinn', '制作-GPT-6.3 Astra'];
// Independent fixture: no courses or totals are taken from the user's annual snapshot.
function freshmanPreview() {
  const slots = [['08:30',1,2], ['10:25',3,4], ['14:00',5,6], ['15:55',7,8], ['19:00',9,11]];
  const courses = ['高等数学Ⅰ','大学英语','大学体育','工程制图','计算机基础','大学语文','线性代数'];
  const rooms = ['WX3204','WM2301','体育场','WX1102','计算机房','WH1202','WM2301'];
  const week = [[0,1,3,null,4], [null,6,2], [0,null,5,3], [null,1,4], [6,0]];
  const rows = [];
  for (let i = 0; i < 16 * 7; i++) {
    const date = new Date(Date.UTC(2026,8,7+i)).toISOString().slice(5,10);
    if (date >= '10-01' && date <= '10-07') continue;
    week[i % 7]?.forEach((id, slot) => {
      if (id != null) rows.push([date, ...slots[slot], courses[id], rooms[id]]);
    });
  }
  return {
    enrollmentYear: 2026, rows, exams: [['2027-01-06', courses[0]]],
    autumnActivity: {
      firstDeadline: ['09-13', '23:59', courses[0]], firstRollcall: ['09-07', courses[1]],
      homework_activities: { byCourse: {
        [courses[0]]: {closed:14,submitted:14}, [courses[1]]: {closed:9,submitted:8},
        [courses[3]]: {closed:6,submitted:6},
      }},
      rollcalls: {count:32,leave:0,methods:{qr:20,number:12},byCourse:{
        [courses[1]]: {count:20,present:20,absent:0,methods:{qr:20,number:0}},
        [courses[4]]: {count:12,present:11,absent:1,methods:{number:12,qr:0}},
      }},
      exams: {count:12,submittedTotal:11,closed:12,open:0,noDeadline:0,byCourse:{
        [courses[0]]: {closed:8,submitted:8}, [courses[4]]: {closed:4,submitted:3},
      }},
    },
  };
}
// Debug-only sample reports. These never read or write the real account cache.
const SAMPLE_WEEK_TIMES = [
  ['08:00', 1, 2],
  ['10:05', 3, 4],
  ['14:00', 5, 6],
  ['16:05', 7, 8],
  ['19:00', 9, 10],
];
function sampleScheduleRows(courses, slotsPerDay, weekdays = [1, 2, 3, 4, 5]) {
  const rows = [];
  for (let m = 0; m < 12; m++) {
    const lastDay = new Date(2026, m + 1, 0).getDate();
    for (let d = 1; d <= lastDay; d++) {
      if (!weekdays.includes(new Date(2026, m, d).getDay())) continue;
      if (
        m === 1 ||
        m === 7 ||
        (m === 0 && d > 11) ||
        (m === 6 && d > 4) ||
        (m === 11 && d > 25) ||
        (m === 8 && d < 7) ||
        (m === 4 && d < 6)
      )
        continue;
      const count = slotsPerDay(m, d);
      const chosen = [];
      for (let k = 0; k < count; k++) {
        const slot = (d * 2 + m + k * 2) % SAMPLE_WEEK_TIMES.length;
        if (!chosen.includes(slot)) chosen.push(slot);
      }
      chosen.sort((a, b) => a - b);
      for (const slot of chosen) {
        const [time, start, end] = SAMPLE_WEEK_TIMES[slot];
        const [name, room] = courses[(m * 11 + d * 7 + slot * 3) % courses.length];
        rows.push([
          String(m + 1).padStart(2, '0') + '-' + String(d).padStart(2, '0'),
          time,
          start,
          end,
          name,
          room,
        ]);
      }
    }
  }
  return rows;
}
function sampleMinutes(rows) {
  let minutes = 0;
  for (const row of rows) minutes += (row[3] - row[2] + 1) * 45;
  return minutes;
}
function sampleStatuses(overrides = {}) {
  return {
    schedule: 'ok',
    calendar: 'ok',
    exams: 'ok',
    tronclass: 'ok',
    electricity: 'ok',
    notes: 'ok',
    friends: 'unavailable',
    ...overrides,
  };
}
const SAMPLE_FULL_COURSES = [
  ['高等数学Ⅰ', 'WM2201'],
  ['大学英语', 'WX2103'],
  ['数据结构与算法', 'WX3204'],
  ['操作系统原理', 'WX1302'],
  ['计算机网络与实验', 'WM3401'],
  ['软件工程导论', 'WM2205'],
  ['数据库系统', 'WX1102'],
  ['大学物理', 'WM3301'],
  ['线性代数', 'WX2405'],
  ['大学体育', '体育场'],
  ['马克思主义基本原理', 'WX1201'],
  ['计算机组成原理', 'WX3204'],
];
const SAMPLE_SPARSE_COURSES = [
  ['高等数学Ⅰ', 'WM2201'],
  ['大学英语', 'WX2103'],
  ['大学体育', '体育场'],
  ['线性代数', 'WX2405'],
];
function fullSampleReport() {
  const rows = sampleScheduleRows(SAMPLE_FULL_COURSES, (m, d) => 2 + ((m * 5 + d * 3) % 3));
  return {
    schemaVersion: 1,
    year: 2026,
    generatedAt: '2026-12-24T12:00:00.000Z',
    asOf: '12 月 24 日',
    enrollmentYear: 2023,
    rows,
    minutes: sampleMinutes(rows),
    exams: [
      ['2026-06-18', '高等数学Ⅰ'],
      ['2026-06-22', '大学英语'],
      ['2026-12-26', '数据结构与算法'],
      ['2026-12-28', '操作系统原理'],
    ],
    deadline: ['23:59', 12],
    activity: {
      homework_activities: {
        count: 32,
        submittedTotal: 27,
        closed: 30,
        submitted: 27,
        unsubmitted: 3,
        open: 2,
        excluded: 2,
        noDeadline: 0,
        byCourse: {
          '高等数学Ⅰ': { closed: 10, submitted: 9, unsubmitted: 1 },
          '大学英语': { closed: 8, submitted: 8, unsubmitted: 0 },
          '数据结构与算法': { closed: 8, submitted: 6, unsubmitted: 2 },
          '操作系统原理': { closed: 4, submitted: 4, unsubmitted: 0 },
        },
      },
      rollcalls: {
        count: 18,
        present: 16,
        absent: 1,
        leave: 1,
        unknown: 0,
        methods: { number: 5, radar: 3, qr: 10 },
        byCourse: {
          '数据结构与算法': { count: 8, present: 7, absent: 1, leave: 0, unknown: 0, methods: { number: 2, radar: 0, qr: 6 } },
          '大学英语': { count: 5, present: 5, absent: 0, leave: 0, unknown: 0, methods: { number: 2, radar: 1, qr: 2 } },
          '软件工程导论': { count: 4, present: 3, absent: 0, leave: 1, unknown: 0, methods: { number: 1, radar: 2, qr: 1 } },
          '操作系统原理': { count: 1, present: 1, absent: 0, leave: 0, unknown: 0, methods: { number: 0, radar: 0, qr: 1 } },
        },
      },
      exams: {
        count: 10,
        submittedTotal: 9,
        closed: 10,
        submitted: 9,
        unsubmitted: 1,
        open: 0,
        excluded: 0,
        noDeadline: 0,
        byCourse: {
          '大学英语': { closed: 5, submitted: 5, unsubmitted: 0 },
          '数据库系统': { closed: 5, submitted: 4, unsubmitted: 1 },
        },
      },
    },
    completeKinds: ['homework_activities', 'rollcalls', 'exams'],
    sourceStatuses: sampleStatuses(),
    electricity: [62, 48, 39, 45, 88, 126, 174, 112, 93, 70, 58, 66],
    notes: { count: 28, characters: 8640 },
  };
}
function scheduleOnlySampleReport() {
  const report = fullSampleReport();
  report.activity = {};
  report.completeKinds = [];
  report.sourceStatuses = sampleStatuses({ tronclass: 'error', electricity: 'unavailable', notes: 'unavailable' });
  delete report.deadline;
  delete report.electricity;
  delete report.notes;
  return report;
}
function sparseSampleReport() {
  const rows = sampleScheduleRows(SAMPLE_SPARSE_COURSES, (m, d) => 1 + ((m + d) % 2), [2, 4]);
  return {
    schemaVersion: 1,
    year: 2026,
    generatedAt: '2026-12-24T12:00:00.000Z',
    asOf: '12 月 24 日',
    enrollmentYear: 2023,
    rows,
    minutes: sampleMinutes(rows),
    exams: [],
    activity: {
      homework_activities: {
        count: 4,
        submittedTotal: 2,
        closed: 4,
        submitted: 2,
        unsubmitted: 2,
        open: 0,
        excluded: 0,
        noDeadline: 0,
        byCourse: { '高等数学Ⅰ': { closed: 4, submitted: 2, unsubmitted: 2 } },
      },
      rollcalls: {
        count: 2,
        present: 1,
        absent: 1,
        leave: 0,
        unknown: 0,
        methods: { number: 2, radar: 0, qr: 0 },
        byCourse: {
          '大学英语': { count: 2, present: 1, absent: 1, leave: 0, unknown: 0, methods: { number: 2, radar: 0, qr: 0 } },
        },
      },
    },
    completeKinds: ['homework_activities', 'rollcalls'],
    sourceStatuses: sampleStatuses({ exams: 'empty', electricity: 'unavailable', notes: 'unavailable' }),
  };
}
function unknownMethodSampleReport() {
  const report = fullSampleReport();
  delete report.activity.rollcalls.methods;
  for (const stats of Object.values(report.activity.rollcalls.byCourse)) delete stats.methods;
  return report;
}
const SAMPLE_SCENARIOS = [
  {
    id: 'freshman',
    label: '大一新生',
    detail: '2026 秋季课表：第一次早八、DDL、点名与明年一月考试预告',
    nickname: '林同学',
    build: () => {
      const base = freshmanPreview();
      return {
        schemaVersion: 1,
        year: 2026,
        generatedAt: '2026-12-24T12:00:00.000Z',
        asOf: '12 月 24 日',
        enrollmentYear: 2026,
        ...base,
        minutes: sampleMinutes(base.rows),
        completeKinds: ['homework_activities', 'rollcalls', 'exams'],
        sourceStatuses: sampleStatuses({ electricity: 'unavailable', notes: 'unavailable' }),
      };
    },
  },
  {
    id: 'full',
    label: '年度齐全',
    detail: '全年课表、完整畅课、用电与笔记（无好友课表）',
    nickname: '陈同学',
    build: fullSampleReport,
  },
  {
    id: 'scheduleonly',
    label: '仅教务课表',
    detail: '有课表和考试，缺畅课、用电、笔记；目录自动跳过无数据章节',
    nickname: '周同学',
    build: scheduleOnlySampleReport,
  },
  {
    id: 'sparse',
    label: '记录较少',
    detail: '少量课程与活动；测验无记录、无用电与笔记',
    nickname: '赵同学',
    build: sparseSampleReport,
  },
  {
    id: 'unknownmethod',
    label: '签到方式未知',
    detail: '有签到记录，但无法识别签到方式，隐藏方式页',
    nickname: '孙同学',
    build: unknownMethodSampleReport,
  },
];
let pk = -1, ed = -1, shellPages = false, episodeCount = 7, cardData = {}, omitted = new Set(), available = [], selection = [];
let dateInfo = () => '', calendar = () => '', chooseDay = () => {}, annualHighlights = () => '';
let overview = () => [], editOverview = () => {}, poster = () => {}, setupCard = () => {};
let review = [];

function buildExperience(sourceData, { shellOnly = false } = {}) {
  shellPages = shellOnly;
  const appLike = inApp || Boolean(activeSample);
  chapters.length = 0;
  pages.length = 0;
  const source = shellOnly ? { enrollmentYear: 0, rows: [], exams: [], activity: {}, sourceStatuses: {}, completeKinds: [] } : sourceData;
  // Missing spring records alone do not establish the year of entry.
  freshman = Number(source?.enrollmentYear) === 2026;
  real = source && { ...source };
  if (freshman) {
    real.rows = (source.rows || []).filter(([date]) => date >= '09-01' && date <= '12-31')
      .sort((a,b) => a[0].localeCompare(b[0]) || a[1].localeCompare(b[1]));
    const exams = (source.exams || []).filter(([date]) => date >= '2026-09-01' && date < '2027-02-01')
      .sort((a,b) => a[0].localeCompare(b[0]));
    real.firstExam = exams[0];
    real.exams = exams.filter(([date]) => date < '2027-01-01');
    // Annual activity aggregates have no dates and cannot be prorated.
    real.activity = source.autumnActivity || {};
  } else if (real) {
    real.activity = source.activity || {};
  }
  // Keep debug variants separate from the imported snapshot.
  if (!inApp && real && !freshman && ['empty', 'favorite', 'unknown'].includes(previewMode)) {
    const activity = real.activity = structuredClone(real.activity);
    const calls = activity.rollcalls;
    if (previewMode === 'empty') {
      for (const entry of Object.values(activity)) Object.assign(entry, { count: 0, byCourse: {} });
    } else if (previewMode === 'favorite') {
      calls.methods = { number: 0, qr: 0, radar: 0 };
      for (const [index, row] of Object.values(calls.byCourse).entries()) {
        const method = ['qr', 'number', 'radar'][index % 3];
        row.methods = { number: 0, qr: 0, radar: 0, [method]: row.count };
        calls.methods[method] += row.count;
      }
    }
    if (previewMode !== 'favorite') delete calls.methods;
  }
  function exampleSchedule() {
    const days = [];
    for (let m = 0; m < 12; m++)
      for (let d = 1; d <= new Date(2026, m + 1, 0).getDate(); d++) {
        const w = new Date(2026, m, d).getDay();
        if (
          w === 0 ||
          w === 6 ||
          m === 1 ||
          m === 7 ||
          (m === 0 && d > 11) ||
          (m === 6 && d > 4) ||
          (m === 11 && d > 25) ||
          (m === 9 && d < 8) ||
          (m === 4 && d < 6)
        )
          continue;
        days.push({ m, d, w, n: 1 });
      }
    const peak = days.find((d) => d.m === 9 && d.d === 14);
    peak.n = 5;
    const ordered = days
      .filter((d) => d !== peak)
      .sort((a, b) => ((a.d * 31 + a.m * 7) % 97) - ((b.d * 31 + b.m * 7) % 97));
    for (let j = 0; j < 348 - days.length - 4; j++) ordered[j % ordered.length].n++;
    const subjects = [
      '计算机网络与实验',
      '操作系统原理',
      '软件工程导论',
      '数据结构与算法',
      '大学英语',
      '数据库系统',
      '编译原理',
      '概率论与数理统计',
      '计算机组成原理',
      '线性代数',
      '大学体育',
      'Java 程序设计',
      '算法设计',
      '微机原理',
      '计算机图形学',
      '离散数学',
      '数字逻辑',
      '人工智能导论',
      '工程实践',
    ];
    const times = ['08:00', '10:05', '14:00', '16:05', '19:00'];
    const mornings = [peak, ...ordered.slice(0, 63)],
      nights = [peak, ...ordered.slice(63, 104)];
    const week = Array.from({ length: 5 }, () => Array(5).fill(0));
    for (let [j, a] of days.entries()) {
      const slots =
        a === peak
          ? [0, 1, 2, 3, 4]
          : [
              ...(mornings.includes(a) ? [0] : []),
              ...(nights.includes(a) ? [4] : []),
              1 + (j % 3),
              1 + ((j + 1) % 3),
              1 + ((j + 2) % 3),
            ]
              .slice(0, a.n)
              .sort();
      a.lessons = slots.map((slot, i) => {
        week[slot][a.w - 1]++;
        return [times[slot], subjects[(j + i * 3) % subjects.length]];
      });
    }
    return { days, peak, subjects, mornings, nights, times, week };
  }
  function annualSchedule(rows) {
    const reportYear = source?.year || hostYear || 2026;
    const dates = new Map();
    const times = [...new Set(rows.map(r => r[1]))].sort();
    const week = times.map(() => Array(7).fill(0));
    for (const [date, time, start, end, name] of rows) {
      const [month, d] = date.split('-').map(Number), m = month - 1;
      const w = new Date(reportYear, m, d).getDay();
      if (!dates.has(date)) dates.set(date, { m, d, w, n: 0, lessons: [], slots: new Set() });
      const day = dates.get(date);
      week[times.indexOf(time)][(w + 6) % 7]++;
      day.lessons.push([escapeText(time), escapeText(name)]);
      for (let i = start; i <= end; i++) day.slots.add(i);
    }
    const days = [...dates.values()];
    return { days, times, week, subjects: [...new Set(rows.map(r => r[4]))],
      mornings: days.filter(d => d.slots.has(1)), nights: days.filter(d => [...d.slots].some(i => i >= 9)),
      peak: days.find(d => d.slots.size === 11 && d.lessons.length === 5) || days.length && days.reduce((a,b) => a.slots.size >= b.slots.size ? a : b) };
  }
  const sched = real ? annualSchedule(real.rows || []) : exampleSchedule();
  days = sched.days;
  peak = sched.peak;
  subjects = sched.subjects;
  mornings = sched.mornings;
  nights = sched.nights;
  times = sched.times;
  week = sched.week;
  const maxDayPeriods = Math.max(1, ...days.map(d => d.slots ? d.slots.size : d.lessons.length * 2));
  // Count each occupied period once, including double lessons and overlapping entries.
  for (const day of days) {
    day.n = day.slots ? day.slots.size : day.lessons.length * 2;
  }
  periods = days.reduce((sum, day) => sum + day.n, 0);
  const sessions = days.reduce((sum, day) => sum + day.lessons.length, 0);
  const dateLabel = day => (day.m + 1) + ' 月 ' + day.d + ' 日　星期' + '日一二三四五六'[day.w];
  const both = mornings.filter(day => nights.includes(day)).length;
  const shades = ['#dee9fa', '#a0cdff', '#69adf0', '#3f88c8', '#0967a5', '#004572'];
  const dates = Array.from({ length: 12 }, (_, m) =>
    Array.from(
      { length: new Date(2026, m + 1, 0).getDate() },
      (_, i) => days.find((x) => x.m === m && x.d === i + 1) || { m, d: i + 1, n: 0, lessons: [] },
    ),
  ).flat().filter(day => !freshman || day.m >= 8);
  selectedDay = Math.max(0, dates.indexOf((freshman ? days[0] : peak) || dates[0]));
  dateInfo = function dateInfo() {
    const { m, d, n, lessons } = dates[selectedDay];
    const weekday = '日一二三四五六'[new Date(2026, m, d).getDay()];
    return (
      `<div class="row">
      <button data-do="earlier" class="round" aria-label="前一天" ${selectedDay ? '' : 'disabled'}>←</button>
      <b>${m + 1} 月 ${d} 日　周${weekday}　${n ? n + ' 节课' : '无课'}</b>
      <button data-do="later" class="round" aria-label="后一天" ${selectedDay === dates.length - 1 ? 'disabled' : ''}>→</button>
    </div>` + lessons.map(([t, subject]) => `<div><time>${t}</time>${subject}</div>`).join('')
    );
  }
  calendar = function calendar() {
    // 上下半年分别按周排列，周一在第一行，跨半年那周按日期拆开。
    let html = freshman ? '<h3>第一个秋天的课表</h3>' : '<h3>课表上的一年</h3>';
    for (const start of freshman ? [8] : [0, 6]) {
      const offset = (new Date(2026, start, 1).getDay() + 6) % 7;
      let pos = offset;
      html += freshman ? '<div class="heat autumn">' : '<div class="heat">';
      dates.forEach(({ m, d, n }, i) => {
        if (m < start || m >= start + 6) return;
        const col = Math.floor(pos / 7) + 1;
        if (d === 1) html += `<span style="grid-area:1 / ${col} / 2 / span 3">${m + 1}月</span>`;
        html += `<button data-do="day${i}" aria-label="${m + 1}月${d}日，${n}节课"
          aria-pressed="${i === selectedDay}" tabindex="${i === selectedDay ? 0 : -1}"
          style="grid-area:${(pos % 7) + 2} / ${col};--day:${i};--tile:${shades[Math.min(5, Math.ceil(n * 5 / (real ? maxDayPeriods : 10)))]}"></button>`;
        pos++;
      });
      html += '</div>';
    }
    return (
      html +
      '<div class="scale">无课' +
      shades.map((c) => `<i style="--tile:${c}"></i>`).join('') +
      (real ? maxDayPeriods + ' 节' : '10 节') + '</div><div id="dayInfo" aria-live="polite">' +
      dateInfo() +
      '</div>'
    );
  }
  chooseDay = function chooseDay(index, focus = false) {
    if (!dates[index]) return;
    const old = $('.heat [aria-pressed="true"]');
    if (old) {
      old.tabIndex = -1;
      old.setAttribute('aria-pressed', 'false');
    }
    selectedDay = index;
    const tile = $('.heat [data-do="day' + index + '"]');
    if (tile) {
      tile.tabIndex = 0;
      tile.setAttribute('aria-pressed', 'true');
    }
    const dayInfoEl = $('#dayInfo');
    if (dayInfoEl) dayInfoEl.innerHTML = dateInfo();
    if (focus && tile) tile.focus({ preventScroll: true });
  }
  powerMonth = Array.isArray(real?.electricity) && real.electricity.length === 12 ? real.electricity.reduce((best, v, i, arr) => Number(v) > Number(arr[best]) ? i : best, 0) : 6;
  power = Array.isArray(real?.electricity) && real.electricity.length === 12 ? real.electricity.map(v => Math.round(Number(v) || 0)) : [42, 21, 112, 103, 158, 208, 268, 102, 123, 118, 114, 115];
  const hasRealPower = appLike && Array.isArray(real?.electricity) && real.electricity.length === 12 && power.some(v => v > 0);
  function ranking(index) {
    const counts = new Map();
    for (const row of real.rows) counts.set(row[index], (counts.get(row[index]) || 0) + 1);
    return [...counts].sort((a,b) => b[1] - a[1]);
  }
  const locations = real ? ranking(5).filter(([loc]) => String(loc || '').trim().length > 0).slice(0,5).map(([loc, n]) => {
    const visits = real.rows.filter(r => r[5] === loc);
    return [escapeText(loc), n, '第一次排在 ' + visits[0][0].replace('-', ' 月 ') + ' 日，最后一次是 ' +
      visits.at(-1)[0].replace('-', ' 月 ') + ' 日。'];
  }) : [
    ['WX3204', 44, '你在 WX3204 上了 44 次课。'],
    ['WM3401', 36, '星期二，是 WM3401 最常出现的一天。'],
    ['WX2103', 28, '有 12 次，上一节还在 WX3204。'],
    ['WM2205', 24, '实验课的常驻取景地。'],
    ['WX1302', 16, '在这里的最后一节课排在十二月。'],
  ];
  building = 0;
  review = freshman ? ['第一季就有 ' + days.length + ' 天有课。', '开学时还找不着北的教室，现在闭着眼也能走到。'] : real ? [mornings.length + ' 天早八。闹钟辛苦了。', both + ' 天从早八上到晚课。'] : ['64 次早八。闹钟辛苦了。', (locations[0]?.[0] || '教学楼') + '这个地方，你去得最多。'];
  const title = freshman ? '初次见面，长大。' : '闹钟也有戏份';
  const firstRoom = freshman && real?.rows?.length ? escapeText(real.rows[0][5] || '教学楼') : '';
  chapter('OP', freshman ? title : '在长大的这一年', freshman ? 'honey' : 'iris');
  page(
    () =>
      '<div class="hero">' + (freshman ? '<span class="premiere">NEW　/　AUTUMN 2026</span>' : '') + '<div class="year">2026</div><h1>长大年鉴</h1><span class="logo">MyCHU Wrapped</span>' +
      spark +
      '<svg class="slash" viewBox="0 0 150 35"><path d="M3 23Q67 3 146 6L56 27Q84 21 124 25"/></svg></div>' +
      button('开始放送<i class="play-mark" aria-hidden="true"></i>') +
      '<p class="note"><span class="onAir">On Air</span></p>',
    'var(--surface)',
    'cover',
  );
  page(
    () =>
      '<h2>Hi，<br>怎么称呼你？</h2><input id="nickname" aria-label="昵称" autocomplete="off" maxlength="16" placeholder="CHUer" value="' +
      (nickname === 'CHUer' ? '' : escapeText(nickname)) +
      '">' +
      button('确定，继续') +
      button('跳过，用「CHUer」', 'skipName', 'sub'),
  );
  const staff = (hidden = false) =>
    '<div class="staff">' +
    crew.map((line) => '<div aria-hidden="' + hidden + '">' + line + '</div>').join('') +
    '</div>';
  page(
    () =>
      (freshman ? '<h2>《' + title + '》</h2><b class="series">2026 秋季校园新番　·　长安大学</b>'
        : '<h2>《在长大的这一年。》</h2><b class="series">2026 年度校园日常番　·　长安大学</b>') +
      '<div class="director"><div class="eyebrow">主演</div><h3>' +
      escapeText(nickname) +
      '</h3></div>' +
      staff(loading) +
      (loading
        ? '<div class="loadStatus"><div class="row"><b id="phase"></b><output>0%</output></div>' +
          '<progress max="100" value="0" aria-label="加载进度"></progress><div id="recovery" aria-live="polite"><p class="note">加载中......建议通过校园网访问</p></div></div>'
        : '<b>全 ' + episodeCount + ' 话</b>'),
    'var(--primary-container)',
    'production',
  );
  if (shellOnly) {
    chapters.forEach((ch) => (ch.start = pages.findIndex((p) => p.chapter === ch)));
    originalChapters.length = 0; originalChapters.push(...chapters);
    originalPages.length = 0; originalPages.push(...pages);
    originalNames.length = 0; originalNames.push(...chapters.map((ch) => ch.name));
    return;
  }
  if (freshman && days.length) {
    chapter('序章', '秋季新番', 'honey');
    page(() => '<div class="eyebrow">2026.09　/　SEASON 01</div>' +
      '<h2>这个秋天，<br>你来到了长大。</h2><p>大一上学期，正式开始。</p>', 'var(--chapter-surface)');
    episode(1, '大学第一课', '第一节课，从这间教室开始。');
    page(() => '<div class="eyebrow">' + dateLabel(days[0]) + '</div><h2>你的大学第一课</h2>' +
      num(days[0].lessons[0][0]) + '<h3>' + days[0].lessons[0][1] + '</h3><p>' + firstRoom + '</p>');
  } else episode(1, '星期一，<br>又见面了', '这一年，你的课表有多满？');
  page(
    () =>
      (freshman ? '<h2>第一个学期，<br>课表上有</h2>' : '<h2>这一年，<br>课表上有</h2>') +
      num(days.length, '天有课') +
      (freshman ? '<p>' + subjects.length + ' 门课，共 ' + periods + ' 节课。</p>' : real ? '<p>' + subjects.length + ' 门课，' + periods + ' 节课。<br>合计 ' + Math.floor(real.minutes / 60) + ' 小时 ' + real.minutes % 60 + ' 分钟。</p><small>按课表统计，重叠时段只计一次。</small>' :
        '<p>19 门课，696 节课。<br>按每节 45 分钟算，一共是 522 小时。</p>') +
      button(freshman ? '翻开秋季课表' : '翻开年度课表'),
  );
  page(calendar);
  page(
    () =>
      peak
        ? '<div class="eyebrow">' + dateLabel(peak) + '</div><h2>最忙的日子</h2>' +
          list(peak.lessons.map(([t, s]) => ['<time>' + t + '</time>', s])) +
          (freshman ? '<p>这一天排了 ' + peak.n + ' 节课。这个学期，有 ' + days.filter(d => d.n === peak.n).length + ' 天这么忙。</p>' :
            real ? '<p>这一天排了 ' + peak.n + ' 节课。这一年，有 ' + days.filter(d => d.n === peak.n).length + ' 天这么忙。</p>' : '<p>这一天，课表上排了整整 10 节课。</p>')
        : '<h2>最忙的日子</h2><p>暂无课表记录。</p>',
  );
  episode(2, '明天一定<br>早睡', '早八和晚课，一个都没少。');
  const rawGuesses = [mornings.length, ...[-12,-6,6,12,18,-18,24,-24].map(d => mornings.length + d)
    .filter(n => n >= 0 && n <= dates.length && n !== mornings.length)];
  guesses = [...new Set(rawGuesses)].slice(0, 4).sort((a,b) => a-b);
  page(
    () =>
      prompt(freshman ? '猜一猜，<br>入学后有几天早八？' : '猜一猜，<br>今年有几天早八？', '选一个最接近你印象的数字。') +
      choices(real ? guesses.map(n => n + ' 天') : ['28 次', '46 次', '64 次', '82 次']),
  );
  page(
    () =>
      '<h2>一周的课，<br>摊开来看。</h2><div style="grid-template-columns:1.5fr repeat(' + (week[0]?.length || (real ? 7 : 5)) + ',1fr);align-items:center" class="grid"><span></span>' +
      [...(real ? '一二三四五六日' : '一二三四五')].map((w) => '<b>' + w + '</b>').join('') +
      week
        .map(
          (counts, i) =>
            '<b>' +
            times[i] +
            '</b>' +
            counts
              .map(
                (n) =>
                  '<span style="padding:10px 0;border-radius:9px;background:color-mix(in srgb,var(--primary) ' +
                  (n > 14 ? Math.min(100, 94 + n - 15) : 6 + n * 2.5) +
                  '%,var(--surface));color:' +
                  (n > 14 ? 'white' : 'inherit') +
                  '">' +
                  n +
                  '</span>',
              )
              .join(''),
        )
        .join('') +
      '</div><p>' + mornings.length + ' 天早八，' + nights.length + ' 天晚课。<br>' + (real ? '其中有 ' + both + ' 天，两头都赶上了。' : '颜色越深，那个时段排的课就越多。') + '</p>',
  );
  if (freshman && mornings.length) page(() => '<div class="eyebrow">' + dateLabel(mornings[0]) +
    '</div><h2>大学第一次早八</h2>' + num(mornings[0].lessons[0][0]) + '<p>' + mornings[0].lessons[0][1] + '</p>');
  if (locations.length) {
    episode(3, '老地方见', '这些教室，你大概都认得了。');
    page(
      () =>
        '<h2>' + locations[0][0] + '<br>是你的年度教室</h2>' +
        num(rate(locations[0][1], sessions), '%') +
        locations
          .map(
            ([l, n], i) =>
              '<button class="rank" data-do="building' +
              i +
              '" aria-pressed="' +
              (building === i) +
              '"><b class="rankLabel">' +
              l +
              '</b><span class="rankTrack"><i style="width:' +
              (n / locations[0][1]) * 100 +
              '%"></i></span><span class="rankCount">' +
              n +
              ' 次</span></button>',
          )
          .join('') +
        '<p>' +
        locations[building][2] +
        '</p><small>点选教室，查看上课记录。</small>',
    );
  }
  // Per course: eligible events and completed events. Count each quiz at most once.
  function activity(rows) {
    rows = rows.filter(([, count]) => count > 0);
    const total = rows.reduce((sum, [, n]) => sum + n, 0);
    const done = rows.reduce((sum, [, , n]) => sum + n, 0);
    return { rows, total, done, missed: total - done };
  }
  function fromCourses(kind) {
    const rows = Object.entries(real.activity[kind]?.byCourse || {}).map(([name, v]) =>
      [escapeText(name), v.closed ?? ((v.present ?? 0) + (v.absent ?? 0)), v.submitted ?? v.present ?? 0, v.count]);
    return activity(rows.sort((a,b) => (b[3] ?? b[1]) - (a[3] ?? a[1])));
  }
  const homework = real ? fromCourses('homework_activities') : activity([
    ['数据结构与算法', 14, 13],
    ['软件工程导论', 9, 9],
    ['操作系统原理', 9, 8],
    ['数据库系统', 8, 8],
    ['大学英语', 7, 7],
    ['编译原理', 6, 5],
  ]);
  const attendance = real ? fromCourses('rollcalls') : activity([
    ['软件工程导论', 12, 11],
    ['大学英语', 8, 8],
    ['操作系统原理', 6, 6],
    ['数据结构与算法', 5, 4],
    ['数据库系统', 4, 4],
    ['大学体育', 3, 3],
  ]);
  const quizzes = real ? fromCourses('exams') : activity([
    ['数据库系统', 7, 7],
    ['编译原理', 6, 5],
    ['大学英语', 5, 4],
  ]);
  calls = real?.activity.rollcalls?.count ?? attendance.total;
  const tests = real?.activity.exams;
  rate = (done, total) => !total ? '—' : String(+(100 * done / total).toFixed(real ? 2 : 1));
  function courseRates(data, heading, summary) {
    if (!data.total) return '<h2>' + heading + '</h2><p>暂无记录。</p>';
    return '<h2>' + heading + '</h2>' + num(rate(data.done, data.total), '%') +
      '<b>' + summary + '</b><div class="courseRates" role="region" aria-label="各课程明细">' +
      data.rows.map(([name, total, done]) => {
        const percent = rate(done, total) + '%';
        return '<div><strong>' + name + '</strong><span>' + done + ' / ' + total +
          '</span><b>' + percent + '</b><i aria-hidden="true" style="--rate:' + percent + '"></i></div>';
      }).join('') + '</div>' +
      '<div class="row rateNav" hidden><button class="round" aria-label="上一组课程">←</button>' +
      '<b aria-live="polite"></b><button class="round" aria-label="下一组课程">→</button></div>';
  }
  episode(4, '请在截止前<br>提交', '作业和它的截止时间。');
  const firstDeadline = real?.activity.firstDeadline;
  if (freshman && firstDeadline) page(() => '<h2>大学第一个 DDL</h2>' +
    num(escapeText(firstDeadline[1])) + '<p>' + escapeText(firstDeadline[0].replace('-', ' 月 ')) +
    ' 日　' + escapeText(firstDeadline[2]) + '</p>');
  if (!freshman && homework.total && (!real || (Array.isArray(real.deadline) && real.deadline.length >= 2))) page(
    () =>
      '<h2>年度DDL时刻</h2>' +
      num(real ? escapeText(real.deadline[0]) : '23:59') +
      '<p>' + homework.total + ' 份作业里，有 ' + (real ? real.deadline[1] : 31) + ' 份把截止时间设在了 ' + (real ? escapeText(real.deadline[0]) : '这最后一分钟') + '。</p>' +
      list([
        ...homework.rows.slice(0, 2).map(([name, n]) => [name, n + ' 份']),
        ['其他课程', homework.rows.slice(2).reduce((sum, [, n]) => sum + n, 0) + ' 份'],
      ]),
  );
  if (!real) page(
    () =>
      '<h2>离明天还剩</h2>' +
      num('6', '分钟') +
      '<h3>23:54　提交成功。</h3><p>这是你今年最晚的一次作业提交。</p>',
  );
  page(() => courseRates(homework, freshman ? '本学期作业提交率' : '全年作业提交率',
    '共 ' + homework.total + ' 份，已提交 ' + homework.done + ' 份，未提交 ' + homework.missed + ' 份。'));
  if (real) episode(5, '签到进行中', '点名的时候，你在不在？');
  const firstRollcall = real?.activity.firstRollcall;
  if (freshman && firstRollcall) page(() => '<h2>第一次课堂点名</h2>' +
    num(escapeText(firstRollcall[0].replace('-', '.'))) + '<p>' + escapeText(firstRollcall[1]) + '</p>');
  page(() => {
    if (!calls) return '<h2>这一年，没有点名记录。</h2>';
    // Include leave in the dot count, even when it is excluded from attendance rates.
    const ranked = real
      ? Object.entries(real.activity.rollcalls?.byCourse || {}).map(([name, v]) => [escapeText(name), v.count || 0])
      : attendance.rows.map(([name, count]) => [name, count]);
    ranked.sort((a, b) => b[1] - a[1]);
    const groups = ranked.slice(0, 5);
    if (ranked.length === 6) groups.push(ranked[5]);
    if (ranked.length > 6) {
      groups.push(['其他课程', ranked.slice(5).reduce((sum, [, count]) => sum + count, 0)]);
    }
    return (freshman ? '<h2>入学以来，点名</h2>' : '<h2>这一年，点名</h2>') + num(calls, '次') +
      '<div class="calls" aria-hidden="true">' +
      groups.map(([, count], i) => repeatHtml('<i class="call' + (i + 1) + '"></i>', count)).join('') +
      '</div>' +
      groups.map(([name, count], i) =>
        '<div class="callKey call' + (i + 1) + '">' + name + '<b>' + count + ' 次</b></div>').join('');
  });
  const rollcalls = real?.activity.rollcalls;
  const methodLabels = {
    number: '数字签到',
    radar: '雷达签到',
    qr: '二维码签到',
    manual: '手动点名',
  };
  const methods = Object.keys(methodLabels)
    .filter(key => rollcalls?.methods?.[key] > 0)
    .sort((a, b) => rollcalls.methods[b] - rollcalls.methods[a]);
  if (methods.length) {
    const known = methods.reduce((sum, key) => sum + rollcalls.methods[key], 0);
    const courses = Object.entries(rollcalls?.byCourse || {}).filter(([, stats]) => stats?.methods);
    const highlights = courses.map(([course, stats]) => {
      const [method] = [...methods].sort((a, b) => (stats.methods[b] || 0) - (stats.methods[a] || 0));
      return { course: escapeText(course), method, count: stats.methods[method] || 0, total: stats.count || 0 };
    }).filter(item => item.count >= 2).sort((a,b) => b.count - a.count);
    const favorite = highlights.find(item => item.count > item.total / 2);
    // If coverage is sparse, describe a verified count instead of inferring a preference.
    const standout = highlights.find(item => item.count > rollcalls.methods[item.method] / 2);
    let story = '';
    if (favorite) {
      story = '《' + favorite.course + '》最爱用' + methodLabels[favorite.method] +
        '。<br>' + favorite.total + ' 次点名里，用了 ' + favorite.count + ' 次。';
    } else if (standout) {
      story = rollcalls.methods[standout.method] + ' 次' + methodLabels[standout.method] +
        '里，有 ' + standout.count + ' 次来自《' + standout.course + '》。';
    }
    page(() => '<h2>点名的时候，<br>你更常怎么签到？</h2>' +
      list(methods.map(key => [methodLabels[key], rollcalls.methods[key] + ' 次'])) +
      (story ? '<p>' + story + '</p>' : '') +
      '<small>按课堂发起次数统计。' + (known < calls ? '另有 ' + (calls - known) + ' 次点名未能识别方式。' : '') + '</small>');
  }
  if (calls) page(() => courseRates(attendance, freshman ? '本学期出勤率' : '全年出勤率',
    '点名 ' + calls + ' 次，出勤 ' + attendance.done + ' 次，缺勤 ' + attendance.missed + ' 次。' +
    (real ? '<br>请假 ' + (real.activity.rollcalls?.leave ?? 0) + ' 次，不计入出勤率。' : '')));
  if (real) {
    episode(6, '测验篇', '线上测验做了多少，交了多少。');
    if (tests?.count) page(() => '<h2>畅课测验</h2>' + num(tests.count, '次') +
      '<p>其中 ' + (tests.submittedTotal ?? 0) + ' 次留下了提交记录。</p>' +
      '<div class="quizStrip" aria-hidden="true">' + repeatHtml('<i></i>', tests.submittedTotal) +
      repeatHtml('<i class="missed"></i>', (tests.count ?? 0) - (tests.submittedTotal ?? 0)) + '</div>' +
      list([['已截止', (tests.closed ?? 0) + ' 次'],['尚未截止', (tests.open ?? 0) + ' 次'],['无截止时间记录', (tests.noDeadline ?? 0) + ' 次']]));
    page(() => courseRates(quizzes, '测验参与率',
      '已截止的 ' + quizzes.total + ' 次测验，参与了 ' + quizzes.done + ' 次。'));
    if (hasRealPower) {
      const elecPeak = power.indexOf(Math.max(...power)) + 1;
      chapter('番外', '宿舍的夏天', 'honey');
      page(
        () =>
          '<h2>宿舍的夏天</h2>' +
          num(power[powerMonth], '度') +
          '<b>' +
          (powerMonth + 1) +
          ' 月宿舍用电</b>' +
          bars(power, powerMonth) +
          '<p>' + elecPeak + ' 月用电最多。点一个月，看看其他月份。</p>',
        'var(--primary-container)',
      );
    }
  } else {
  page(
    () => !quizzes.total ? '<h2>这一年，没有线上测验记录。</h2>' :
      '<h2>测验参与率</h2>' +
      num(rate(quizzes.done, quizzes.total), '%') +
      '<b>全年 ' + quizzes.total + ' 次线上测验，提交了 ' + quizzes.done + ' 次。</b>' +
      '<div class="quizStrip" aria-hidden="true">' +
      repeatHtml('<i></i>', quizzes.done) + repeatHtml('<i class="missed"></i>', quizzes.missed) +
      '</div><small>每次测验只计一次提交。</small>' +
      list(quizzes.rows.map(([name, total, done]) => [name, '提交 ' + done + ' / ' + total + ' 次'])),
  );
  episode(5, '今天吃什么', '校园卡特别篇');
  page(
    () =>
      prompt('猜猜今年<br>最常去的窗口。', '47 个窗口里，有一家你去了 127 次。') +
      choices(['一餐 · 米线', '二餐 · 盖饭', '一餐 · 面馆', '二餐 · 水饺']),
  );
  page(
    () =>
      '<h2>二餐的盖饭，<br>今年也没吃腻。</h2>' +
      num(127, '次') +
      '<p>其中 86 次在中午。<br>你跟这家窗口，已经有了固定的午餐约会。</p>' +
      list([
        ['早餐', '8 次'],
        ['午餐', '86 次'],
        ['晚餐', '33 次'],
      ]),
  );
  chapter('番外', '宿舍的夏天', 'honey');
  page(
    () =>
      '<h2>宿舍的夏天</h2>' +
      num(power[powerMonth], '度') +
      '<b>' +
      (powerMonth + 1) +
      ' 月宿舍用电</b>' +
      bars(power, powerMonth) +
      '<p>7 月用电最多。点一个月，看看其他月份。</p>',
    'var(--primary-container)',
  );
  episode(6, '课表上的同桌');
  page(
    () => noFriend
      ? prompt('还没添加好友的课表', '去好友页添加一下，再回来看。')
      : '<div class="eyebrow">共同出演　/　小林</div><h2>你们的课表<br>重叠了</h2>' +
      num(86, '次') +
      '<p>一起上了 28 次早八。</p>' +
      button('看看什么时候都有空', 'free') +
      '<div class="result"></div>',
  );
  }
  episode(7, '尾声', freshman ? '大一上学期，结束了。' : '2026 就快过完了。');
  const lastLesson = () => page(
    () => {
      const lastDay = days.at(-1);
      const lastClass = lastDay?.lessons?.at(-1);
      if (!lastDay || !lastClass) return '<h2>今年的最后一节课</h2><p>暂无课表记录。</p>';
      return '<div class="eyebrow">' + dateLabel(lastDay) + '</div><h2>今年的最后一节课</h2><p>' +
        lastClass[1] +
        (freshman ? '，这学期的最后一节课。</p>' : '。2026 的最后一节课，就上到这里。</p>');
    },
    'var(--primary-container)',
  );
  const previewExam = freshman && real.firstExam?.[0].startsWith('2027-');
  if (previewExam) lastLesson();
  if (freshman) {
    if (real.firstExam) {
      const [date, subject] = real.firstExam;
      page(() => '<div class="eyebrow">' + (previewExam ? '下集预告　/　2027' : '2026 秋季学期') +
        '</div><h2>第一场考试</h2>' + num(date.slice(5).replace('-', '.')) +
        '<h3>' + escapeText(subject) + '</h3>' + (previewExam ? '<p>下学期见。</p>' : ''));
    }
  } else if (real && Array.isArray(real.exams) && real.exams.length) {
    const [[first]] = real.exams, [last, subject] = real.exams.at(-1);
    page(() => '<h2>今年最后一场考试在</h2>' + num(last.slice(5).replace('-', '.')) +
      '<h3>' + escapeText(subject) + '</h3><p>从 ' + first.slice(5).replace('-', ' 月 ') +
      ' 日起，' + first.slice(0, 4) + ' 年一共考了 ' + real.exams.length + ' 场试。</p>');
  } else if (!real) {
  page(
    () =>
      '<h2>今年最后一场考试在</h2>' +
      num('12.28') +
      '<h3>编译原理</h3><p>从 6 月 18 日起，2026 年一共考了 11 场试。</p>',
  );
  page(
    () =>
      '<h2>你写下的笔记。</h2>' +
      num('12,680', '字') +
      '<p>47 条课程笔记里，有这么一句。</p><p id="quote">“这块回去一定再看一遍。”</p>' +
      button('再翻一条', 'quote', 'link'),
  );
  }
  if (!previewExam) lastLesson();

  chapter('特别企划', '校园年度 PK', 'teal');
  page(
    () => '<div class="ep" data-episode="0">SP' + spark +
      '</div><h2>特别企划</h2><p>校园年度 PK</p>',
    'var(--chapter-surface)',
    'title',
  );
  pk = pages.length;
  episodeCount = 7;
  page(
    () => {
      const effectiveStatus = inApp ? pkStatus : 'active';
      if (effectiveStatus === 'not_started') {
        return (
          '<div class="eyebrow">校园年度 PK</div>' +
          prompt(
            '活动暂未开始',
            '校园年度 PK 数据收集尚未开启，届时再来参与吧。',
          ) +
          button('观看 ED')
        );
      }
      if (effectiveStatus === 'ended') {
        return (
          '<div class="eyebrow">校园年度 PK</div>' +
          prompt(
            '活动已结束',
            joined
              ? '参与成功！结果将在活动结束后揭晓，敬请期待'
              : '本年度校园 PK 数据收集已结束，结果将另行揭晓。',
          ) +
          button('观看 ED')
        );
      }
      if (effectiveStatus === 'disabled') {
        return (
          '<div class="eyebrow">校园年度 PK</div>' +
          prompt(
            '活动暂未开始',
            '当前未开启应用远程服务，仅在本机生成你的年度回顾与卡片。',
          ) +
          button('观看 ED')
        );
      }
      if (effectiveStatus === 'unavailable') {
        return (
          '<div class="eyebrow">校园年度 PK</div>' +
          prompt(
            '暂时无法连接活动服务',
            '你仍可先查看并保存你的年度卡片，稍后再试。',
          ) +
          button('观看 ED')
        );
      }
      return (
        '<div class="eyebrow">校园年度 PK</div>' +
        prompt(
          '哪个学院/年级将<br>获得年度之最？',
          joined
            ? '参与成功！结果将在活动结束后揭晓，敬请期待'
            : activeSample
              ? '当前处于示例审阅模式，不会上传真实数据。'
              : '匿名上传年度汇总数据，参与校园年度 PK。',
        ) +
        (pkError ? '<p class="note" role="status">' + escapeText(pkError) + '</p>' : '') +
        (joined || activeSample
          ? button('观看 ED')
          : button('匿名参与', 'join') +
            button('跳过，直接观看 ED', 'next', 'sub'))
      );
    },
    'var(--primary-container)',
    'invitation',
  );
  chapter('ED', '我的年度卡片', 'iris');
  ed = pages.length;
  const featuredCourse = real ? escapeText(ranking(4)[0]?.[0] || '') : '计算机网络与实验';
  annualHighlights = function annualHighlights() {
    const items = [
      ...(featuredCourse ? [['年度课程', featuredCourse]] : []),
      ...(locations.length ? [['年度教室', locations[0][0]]] : []),
      ['年度课表', subjects.length + ' 门课 · ' + periods + ' 节'],
      ['年度作息', '早八 ' + mornings.length + ' 天 · 晚课 ' + nights.length + ' 天'],
    ];
    if (available.includes('homework') && homework.total)
      items.push(['年度作业', '已交 ' + homework.done + ' / ' + homework.total + ' 份']);
    if (available.includes('calls') && calls)
      items.push(['年度签到', methods.length
        ? methodLabels[methods[0]] + ' ' + rollcalls.methods[methods[0]] + ' 次'
        : '课堂点名 ' + calls + ' 次']);
    if (available.includes('quizzes') && cardData.quizzes?.[1])
      items.push(['年度测验', '已交 ' + cardData.submitted[1] + ' / ' + cardData.quizzes[1] + ' 次']);
    if (!real) {
      if (available.includes('lunch')) items.push(['年度窗口', '二餐盖饭 ' + cardData.lunch[1] + ' 次']);
      if (available.includes('overlap')) items.push(['年度同窗', '与小林课表重合 ' + cardData.overlap[1] + ' 次']);
      if (available.includes('power')) items.push(['年度用电', cardData.power[1] + ' 度']);
    }
    if (available.includes('exams') && cardData.exams) items.push(['年度考试', cardData.exams[1] + ' 场']);
    if (freshman && days.length) {
      items.unshift(['大学第一课', days[0].lessons[0][1]], ['第一间教室', firstRoom]);
      if (mornings.length) items.push(['第一次早八', dateLabel(mornings[0])]);
    }
    return '<dl class="cardCredits">' + items.map(([label, value]) =>
      '<div><dt>' + label + '</dt><dd>' + value + '</dd></div>').join('') + '</dl>';
  }
  page(
    () =>
      '<div class="cardHeading"><h2 id="cardTitle"><bdi></bdi><span>的年度卡片</span></h2>' +
      '<button class="toolChip" data-do="customize" aria-haspopup="dialog">自定义卡片</button></div>' +
      '<div class="cardStage"><div class="tilt">' +
      '<img class="cardImage" id="poster" draggable="false" alt="年度数据卡"><div class="sheen"></div>' +
      '</div></div>' +
      '<div class="row cardActions">' +
      '<button class="cta listCta" data-do="highlights" aria-haspopup="dialog">查看完整清单</button>' +
      button('分享卡片', 'share', 'cta shareCta') +
      '</div><small id="status" role="status"></small>',
    '', 'finale',
  );
  // Stable keys keep each slot tied to its metric when a source is unavailable.
  cardData = {
    days: ['有课天数', days.length, '天', 0],
    classes: [freshman ? '学期课时' : '全年课时', periods, '节', 0],
    early: ['早八', mornings.length, '天', 0],
    homework: ['已交作业', homework.done, '份', 4],
    lunch: ['二餐盖饭', 127, '次', 2],
    notes: ['课程笔记', 47, '条', 1],
    nights: ['晚课', nights.length, '天', 0],
    courses: ['课程', subjects.length, '门', 0],
    building: ['年度教室上课', locations[0]?.[1], '次', 0],
    exams: ['考试安排', real ? real.exams.length : 11, '场', 0],
    overlap: ['好友课表重合', 86, '次', 1],
    words: ['笔记字数', '12,680', '字', 1],
    windows: ['食堂窗口', 47, '个', 2],
    power: ['宿舍用电', Math.round(power.reduce((a, b) => a + b, 0)), '度', 3],
    assignments: ['作业总数', homework.total, '份', 4],
    missed: ['未交作业', homework.missed, '份', 4],
    homeworkRate: ['作业提交率', rate(homework.done, homework.total), '%', 4],
    calls: ['课堂点名', calls, '次', 4],
    absent: ['缺勤', attendance.missed, '次', 4],
    attendanceRate: ['出勤率', rate(attendance.done, attendance.total), '%', 4],
    quizzes: ['线上测验', tests?.count ?? quizzes.total, '次', 4],
    submitted: ['已交测验', tests?.submittedTotal ?? quizzes.done, '次', 4],
    quizRate: ['测验参与率', rate(quizzes.done, quizzes.total), '%', 4],
  };
  if (real) {
    for (const key of ['lunch','overlap','windows']) delete cardData[key];
    if (!hasRealPower || real.sourceStatuses?.electricity !== 'ok') delete cardData.power;
    if (real.notes && real.notes.count > 0) {
      cardData.notes = ['课程笔记', real.notes.count, '条', 1];
      cardData.words = ['笔记字数', Number(real.notes.characters || 0).toLocaleString(), '字', 1];
    } else {
      delete cardData.notes;
      delete cardData.words;
    }
    if (!locations.length) delete cardData.building;
    if (!Array.isArray(real.exams) || !real.exams.length || ['error','timeout','unavailable'].includes(real.sourceStatuses?.exams)) {
      delete cardData.exams;
    }
    cardData.both = ['早晚都有课', both, '天', 0];
    if (appLike && Array.isArray(real.completeKinds)) {
      const complete = new Set(real.completeKinds);
      if (!complete.has('homework_activities')) {
        for (const k of ['homework','assignments','missed','homeworkRate']) delete cardData[k];
      }
      if (!complete.has('rollcalls')) {
        for (const k of ['calls','absent','attendanceRate']) delete cardData[k];
      }
      if (!complete.has('exams')) {
        for (const k of ['quizzes','submitted','quizRate']) delete cardData[k];
      }
    }
  }
  omitted = new Set();
  if (!locations.length) omitted.add('第3话');
  if (appLike && real?.sourceStatuses) {
    const tronStatus = real.sourceStatuses.tronclass;
    if (['error','timeout','unavailable'].includes(tronStatus)) {
      omitted.add('第4话'); omitted.add('第5话'); omitted.add('第6话');
    }
  }
  if (freshman) {
    if (!real.exams.length) delete cardData.exams;
    for (const [chapterName, count, keys] of [
      ['第4话', homework.total, ['homework','assignments','missed','homeworkRate']],
      ['第5话', calls, ['calls','absent','attendanceRate']],
      ['第6话', tests?.count, ['quizzes','submitted','quizRate']],
    ]) {
      if (count) continue;
      omitted.add(chapterName);
      for (const key of keys) delete cardData[key];
    }
  }
  if (noFriend) delete cardData.overlap;
  const defaults = [
    'days',
    'classes',
    'early',
    'homework',
    ...(real ? ['calls', 'quizzes'] : ['lunch', 'notes']),
  ];
  if (real && previewMode === 'empty') {
    for (const key of Object.keys(cardData)) if (cardData[key][3] === 4) delete cardData[key];
  }
  available = Object.keys(cardData);
  selection = defaults.filter(k => available.includes(k)).slice(0, 4);
  if (!selection.length) selection = available.slice(0, 4);
  overview = function overview(keys) {
    const target = Math.min(4, available.length);
    const chosen = [];
    for (const key of keys) {
      if (available.includes(key) && !chosen.includes(key)) chosen.push(key);
    }
    const pool = [...new Set([...defaults, ...available])].filter(key => available.includes(key) && !chosen.includes(key));
    while (chosen.length < target && pool.length) chosen.push(pool.shift());
    return chosen.slice(0, target);
  };
  editOverview = function editOverview(focusName = false) {
    let draft = overview(selection);
    let draftShowName = showName;
    let draftNickname = nickname || 'CHUer';
    const options = available.map(key => {
      const [label, value, unit] = cardData[key];
      return '<option value="' + key + '">' + label + '　' + value + unit + '</option>';
    }).join('');
    dialog('自定义卡片',
      '<div id="cardEditor"><canvas aria-label="卡片预览"></canvas>' +
      '<div class="nameEditor">' +
      '<label class="nameToggle"><input id="showName" type="checkbox" ' + (draftShowName ? 'checked' : '') + '>显示昵称</label>' +
      '<label class="nicknameField"><span>昵称</span><input id="nickname" maxlength="16" autocomplete="off" aria-label="昵称" placeholder="CHUer" value="' + escapeText(draftNickname) + '"></label>' +
      '</div>' +
      draft.map((_, i) => '<label>' + (i === 0 ? '主01' : '次0' + i) + '<select>' + options + '</select></label>').join('') +
      '<div class="row"><button class="link" id="restoreCard">恢复默认</button>' +
      '<button class="cta" id="applyCard">应用</button></div></div>');
    const fields = [...modal.querySelectorAll('#cardEditor select')];
    const showField = $('#showName');
    const nickField = $('#nickname');
    function preview() {
      fields.forEach((field, i) => field.value = draft[i]);
      poster(draft, $('#cardEditor canvas'), { showName: draftShowName, nickname: draftNickname });
    }
    showField.onchange = () => {
      draftShowName = showField.checked;
      preview();
    };
    nickField.oninput = nickField.onchange = () => {
      draftNickname = nickField.value.trim() || 'CHUer';
      preview();
    };
    fields.forEach((field, i) => {
      field.onchange = () => {
        const other = draft.indexOf(field.value);
        if (other !== -1) draft[other] = draft[i];
        draft[i] = field.value;
        preview();
      };
    });
    $('#restoreCard').onclick = () => {
      draft = overview(defaults);
      preview();
    };
    $('#applyCard').onclick = () => {
      selection = draft;
      showName = showField.checked;
      nickname = nickField.value.trim() || 'CHUer';
      modal.close();
      show(current, true);
    };
    preview();
    if (focusName) nickField.focus();
  }
  poster = function poster(keys = overview(selection), preview = null, options = {}) {
    const withStub = options.withStub === true;
    const c = preview || document.createElement('canvas'),
      g = c.getContext('2d');
    const scale = withStub ? 2 : preview ? 1 : 2;
    c.width = (withStub ? 800 : 720) * scale;
    c.height = (withStub ? 898 : 684) * scale;
    g.scale(scale, scale);
    g.lineJoin = g.lineCap = 'round';
    const displayName = (options.showName === undefined ? showName : options.showName)
      ? (options.nickname === undefined ? nickname : options.nickname) || 'CHUer'
      : 'CHUer';
    if (!preview) $('#cardTitle bdi').textContent = displayName;
    const titleFace = fontMode().title;
    const textFace = fontMode().text;
    function traceRoundRect(target, x, y, w, h, r = 0) {
      if (typeof target.roundRect === 'function') {
        target.roundRect(x, y, w, h, r);
        return;
      }
      const radius = Math.max(0, Math.min(r, w / 2, h / 2));
      target.moveTo(x + radius, y);
      target.lineTo(x + w - radius, y);
      target.arcTo(x + w, y, x + w, y + radius, radius);
      target.lineTo(x + w, y + h - radius);
      target.arcTo(x + w, y + h, x + w - radius, y + h, radius);
      target.lineTo(x + radius, y + h);
      target.arcTo(x, y + h, x, y + h - radius, radius);
      target.lineTo(x, y + radius);
      target.arcTo(x, y, x + radius, y, radius);
      target.closePath();
    }
    function box(x, y, w, h, color, r = 0, stroke = '', width = 2) {
      g.beginPath();
      traceRoundRect(g, x, y, w, h, r);
      g.fillStyle = color;
      g.fill();
      if (stroke) {
        g.strokeStyle = stroke;
        g.lineWidth = width;
        g.stroke();
      }
    }
    function circle(cx, cy, r, color) {
      g.beginPath();
      g.arc(cx, cy, r, 0, Math.PI * 2);
      g.fillStyle = color;
      g.fill();
    }
    function fontOf(face, weight, size, italic = false) {
      const faceWeight = face.startsWith('"MyCHU Smiley"') ? 400 : weight;
      return (italic ? 'italic ' : '') + faceWeight + ' ' + size + 'px ' + face;
    }
    function text(s, x, y, size, color, align = 'left', weight = 800, max = 900, italic = false, display = false) {
      const face = display ? titleFace : textFace;
      g.fillStyle = color;
      g.textAlign = align;
      g.font = fontOf(face, weight, size, italic);
      g.fillText(s, x, y, max);
    }
    function measure(s, size, weight, face) {
      g.textAlign = 'left';
      g.font = fontOf(face, weight, size);
      const metrics = g.measureText(s);
      return Math.max(metrics.width, metrics.actualBoundingBoxRight || 0);
    }
    function fitNumberText(valStr, baseSize, maxW, face, weight = 900, minSize = 42) {
      const faceWeight = face.startsWith('"MyCHU Smiley"') ? 400 : weight;
      let size = baseSize,
        width = 0;
      g.textAlign = 'left';
      for (let attempt = 0; attempt < 8; attempt++) {
        g.font = faceWeight + ' ' + size + 'px ' + face;
        const metrics = g.measureText(valStr);
        width = Math.max(metrics.width, metrics.actualBoundingBoxRight || 0);
        if (width <= maxW || size <= minSize) break;
        size = Math.max(minSize, (size * maxW) / width);
      }
      g.font = faceWeight + ' ' + size + 'px ' + face;
      const metrics = g.measureText(valStr);
      width = Math.max(metrics.width, metrics.actualBoundingBoxRight || 0);
      return { size, width, weight: faceWeight };
    }
    function drawNumber(value, baseSize, maxW, x, y, weight, minSize, unit, unitSize, gap, color) {
      const valStr = String(value);
      const fitted = fitNumberText(valStr, baseSize, maxW, titleFace, weight, minSize);
      g.fillStyle = color;
      g.textAlign = 'left';
      g.font = fitted.weight + ' ' + fitted.size + 'px ' + titleFace;
      g.fillText(valStr, x, y);
      text(unit, x + fitted.width + gap, y, unitSize, color, 'left', 700);
      return fitted;
    }
    function drawQr(x, y, moduleSize, color = '#24233C') {
      g.fillStyle = color;
      for (let row = 0; row < MYCHU_QR_ROWS.length; row++) {
        for (let column = 0; column < MYCHU_QR_ROWS[row].length; column++) {
          if (MYCHU_QR_ROWS[row][column] === '1')
            g.fillRect(x + column * moduleSize, y + row * moduleSize, moduleSize, moduleSize);
        }
      }
    }
    const card = new Path2D();
    traceRoundRect(card, 0, 0, 720, 684, 36);
    const ticket = new Path2D();
    ticket.moveTo(36, 0);
    ticket.lineTo(684, 0);
    ticket.arcTo(720, 0, 720, 36, 36);
    ticket.lineTo(720, 664);
    ticket.arc(720, 680, 16, Math.PI * 1.5, Math.PI * 0.5, true);
    ticket.lineTo(720, 782);
    ticket.arcTo(720, 818, 684, 818, 36);
    ticket.lineTo(36, 818);
    ticket.arcTo(0, 818, 0, 782, 36);
    ticket.lineTo(0, 696);
    ticket.arc(0, 680, 16, Math.PI * 0.5, -Math.PI * 0.5, true);
    ticket.lineTo(0, 36);
    ticket.arcTo(0, 0, 36, 0, 36);
    ticket.closePath();

    if (withStub) {
      g.fillStyle = '#F0ECFF';
      g.fillRect(0, 0, 800, 898);
      g.save();
      g.translate(40, 40);
      g.shadowColor = 'rgba(46, 40, 118, .15)';
      g.shadowBlur = 44;
      g.shadowOffsetY = 16;
      g.fillStyle = '#FFFFFF';
      g.fill(ticket);
      g.restore();
    }
    g.save();
    if (withStub) g.translate(40, 40);
    const shape = withStub ? ticket : card;
    g.fillStyle = '#FFFFFF';
    g.fill(shape);
    g.strokeStyle = '#DDD8FA';
    g.lineWidth = 2;
    g.stroke(shape);

    text('2026长大年鉴', 48, 86, 28, '#5E5BC6', 'left', 800);
    const mainTitle = displayName + ' 的 2026';
    const mainFit = fitNumberText(mainTitle, 64, 552, titleFace, 900, 40);
    g.fillStyle = '#24233C';
    g.textAlign = 'left';
    g.font = mainFit.weight + ' ' + mainFit.size + 'px ' + titleFace;
    g.fillText(mainTitle, 48, 174);
    g.save();
    g.translate(642, 134);
    g.scale(22 / 50, 22 / 50);
    g.translate(-50, -50);
    g.fillStyle = '#ED6B88';
    g.fill(new Path2D('M50 0Q55 44 100 50Q55 56 50 100Q45 56 0 50Q45 44 50 0'));
    g.restore();

    const stats = keys.slice(0, 4).map(key => cardData[key]).filter(Boolean);
    if (stats.length) {
      const [label, value, unit] = stats[0];
      box(48, 220, 624, 224, '#F2F0FF', 28, '#E6E2FF', 1.5);
      box(80, 258, 6, 26, '#ED6B88', 3);
      text(label, 98, 280, 28, '#24233C', 'left', 700);
      drawNumber(value, 116, 450, 80, 398, 1000, 64, unit, 38, 16, '#5E5BC6');
    }
    const n = Math.max(1, stats.length - 1);
    const secondaryWidth = (624 - 18 * (n - 1)) / n;
    stats.slice(1).forEach(([label, value, unit], index) => {
      const x = 48 + index * (secondaryWidth + 18);
      box(x, 464, secondaryWidth, 172, '#F6F4FF', 24, '#EAE7FF', 1);
      text(label, x + 20, 512, 22, '#24233C', 'left', 650, secondaryWidth - 40);
      drawNumber(value, 54, secondaryWidth - 72, x + 20, 594, 800, 32, unit, 22, 6, '#5E5BC6');
    });

    if (withStub) {
      g.save();
      g.beginPath();
      g.moveTo(32, 680);
      g.lineTo(688, 680);
      g.setLineDash([10, 8]);
      g.strokeStyle = '#D6D0F6';
      g.lineWidth = 1.5;
      g.stroke();
      g.setLineDash([]);
      g.restore();

      const hasIcon = appIconImg.complete && appIconImg.naturalWidth > 0;
      const textX = hasIcon ? 128 : 48;
      const textMaxW = hasIcon ? 404 : 484;
      if (hasIcon) {
        const ix = 48, iy = 717, isize = 64, ir = 15;
        g.save();
        g.beginPath();
        traceRoundRect(g, ix, iy, isize, isize, ir);
        g.clip();
        g.fillStyle = '#FFFFFF';
        g.fillRect(ix, iy, isize, isize);
        g.drawImage(appIconImg, ix, iy, isize, isize);
        g.restore();
        box(ix, iy, isize, isize, 'transparent', ir, '#E6E2FF', 1.5);
      }
      text('MyCHU', textX, 745, 30, '#24233C', 'left', 900, 180, false, true);
      text('在MyCHU查看你的长大年鉴', textX, 776, 19, '#555669', 'left', 500, textMaxW);
      g.fillStyle = '#FFFFFF';
      g.fillRect(556, 691, 116, 116);
      drawQr(564, 699, 4, '#24233C');
    }

    const description = [
      '2026长大年鉴',
      '主演 ' + displayName,
      ...stats.map(([label, value, unit]) => label + value + unit),
      ...(withStub ? ['在MyCHU查看你的长大年鉴'] : []),
    ];
    if (freshman) description.push('第一季，2026 年 9 至 12 月');
    const alt = description.join('，');
    g.restore();
    if (withStub) return c.toDataURL('image/png');
    if (preview) {
      preview.setAttribute('aria-label', alt);
      return c;
    }
    $('#poster').src = c.toDataURL('image/png');
    $('#poster').alt = alt;
    return c;
  }
  setupCard = function setupCard() {
    poster();
    const card = $('.cardStage');
    function reset() {
      card.classList.remove('drag');
      for (const s of ['--rx', '--ry', '--sx', '--sy']) card.style.removeProperty(s);
    }
    function move(e) {
      if (
        reducedMotion.matches ||
        (e.pointerType === 'touch' && !card.hasPointerCapture(e.pointerId))
      )
        return;
      const b = card.getBoundingClientRect(),
        x = Math.min(1, Math.max(0, (e.clientX - b.left) / b.width)),
        y = Math.min(1, Math.max(0, (e.clientY - b.top) / b.height));
      card.classList.add('drag');
      const vals = {
        '--rx': (0.5 - y) * 18 + 'deg',
        '--ry': (x - 0.5) * 26 + 'deg',
        '--x': 100 * x + '%',
        '--y': 100 * y + '%',
        '--sx': (0.5 - x) * 16 + 'px',
        '--sy': 20 - 12 * y + 'px',
      };
      for (const [k, v] of Object.entries(vals)) card.style.setProperty(k, v);
    }
    card.onpointerdown = (e) => {
      if (e.isPrimary) {
        card.setPointerCapture(e.pointerId);
        move(e);
      }
    };
    card.onpointermove = move;
    card.onpointerleave = reset;
    card.onlostpointercapture = reset;
    card.onpointercancel = reset;
  }
  originalChapters.length = 0; originalChapters.push(...chapters);
  originalPages.length = 0; originalPages.push(...pages);
  originalNames.length = 0; originalNames.push(...chapters.map((ch) => ch.name));
}
function enterFinale() {
  if (reducedMotion.matches || !view.animate) return;
  const reveal = (el, delay) => el.animate([
    { clipPath: 'inset(0 0 100%)', transform: 'translateY(12px)' },
    { clipPath: 'inset(0)', transform: 'translateY(0)' },
  ], { delay, duration: 340, easing: 'cubic-bezier(.2,.8,.2,1)', fill: 'backwards' });
  reveal($('.cardHeading'), 100);
  const card = $('.cardStage');
  card.animate([
    { transform: 'perspective(850px) translateY(52px) rotateY(-72deg) rotateZ(-9deg) scale(.68)', opacity: 0 },
    { transform: 'perspective(850px) translateY(0) rotateY(7deg) rotateZ(2deg) scale(1.025)', opacity: 1, offset: .68 },
    { transform: 'perspective(850px) rotateY(0) rotateZ(0) scale(1)' },
  ], { delay: 250, duration: 760, easing: 'cubic-bezier(.23,.65,.3,1)', fill: 'backwards' });
  const foil = document.createElement('span');
  foil.className = 'foil';
  foil.append(document.createElement('i'));
  card.querySelector('.tilt').append(foil);
  foil.firstChild.animate([{ transform: 'translateX(-100%)' }, { transform: 'translateX(100%)' }],
    { delay: 660, duration: 740, easing: 'ease-in-out', fill: 'backwards' }).onfinish = () => foil.remove();
  view.querySelectorAll('.cardMetaLinks, .cardActions')
    .forEach((el, i) => reveal(el, 690 + i * 75));
}
modal.onclose = () => {
  if (modal.open) return;
  shareDataUrl = '';
  $('#body').replaceChildren();
};
// 原型以独立计时任务模拟数据源。只有结束的任务计入进度。
const scenes = [
  '正常加载',
  '快速完成',
  '畅课响应慢',
  '部分失败',
  '畅课登录失效',
  '全部失败',
  '已有缓存',
];
const sourceLabels = {
  schedule: '教务课表',
  calendar: '校历',
  notes: '课程笔记',
  exams: '考试安排',
  electricity: '宿舍用电',
  tronclass: '畅课记录',
  friends: '好友课表',
};
const getSources = () => real ? ['教务课表','校历','考试安排','教学地点','畅课记录'] : ['教务课表与校历', '笔记与好友课表', '校园卡', '宿舍用电', '畅课记录'];
let loading = false,
  prepared = false,
  jobs = [],
  ticker,
  scenario = 0;
function applySources(missing) {
  available = Object.keys(cardData).filter(key => !missing.includes(cardData[key][3]));
  let count = 0;
  chapters.length = 0;
  originalChapters.forEach((ch, i) => {
    const name = originalNames[i];
    if (omitted.has(name)) return;
    if (((real ? ['第4话','第5话','第6话'] : ['第4话']).includes(name) && missing.includes(4)) || (name === '番外' && missing.includes(3)))
      return;
    ch.name = name.startsWith('第') ? '第' + ++count + '话' : name;
    chapters.push(ch);
  });
  pages.length = 0;
  pages.push(...originalPages.filter((p) => chapters.includes(p.chapter)));
  chapters.forEach((ch) => (ch.start = pages.findIndex((p) => p.chapter === ch)));
  pk = pages.findIndex(p => p.kind === 'invitation');
  ed = chapters.find((ch) => ch.name === 'ED').start;
  episodeCount = count;
}
function startJobs(mode) {
  scenario = mode;
  prepared = false;
  const now = Date.now();
  jobs = [1300, 650, 2150, 3050, 4900].map((duration, i) => ({
    until:
      now + (mode === 1 ? 0 : mode === 2 && i === 4 ? 16000 : mode >= 3 ? duration / 2 : duration),
    error:
      mode === 5 || (mode === 3 && i >= (real ? 4 : 3))
        ? '暂时无法连接'
        : mode === 4 && i === 4
          ? '登录已失效'
          : '',
  }));
}
function stopLoading() {
  clearInterval(ticker);
  loading = false;
  $('main').classList.remove('preparing');
  $('#menu').style.display = '';
}
function finishLoading(missing = []) {
  stopLoading();
  applySources(missing);
  prepared = true;
  show(chapters[1].start);
}
function debugPageName(p) {
  if (p.kind === 'cover') return '封面';
  if (p.kind === 'production') return '制作名单';
  if (p.kind === 'title') return p.chapter.title.replaceAll('<br>', '');
  if (p.chapter.name === 'ED') return '年度卡片';
  if (p.kind === 'invitation') return '匿名参与';
  const template = document.createElement('template');
  template.innerHTML = p.render();
  return template.content.querySelector('h2,h3')?.textContent || p.chapter.title;
}
function fontPreviewControls() {
  return (
    '<h4>界面字体 · 实时预览</h4><div class="fontChoices" role="group" aria-label="界面字体预览">' +
    FONT_MODES.map((mode) =>
      '<button type="button" data-do="debugFont' + mode.id.charAt(0).toUpperCase() + mode.id.slice(1) +
      '" aria-pressed="' + (mode.id === activeFontMode) + '">' + mode.label + '</button>',
    ).join('') +
    '</div><small id="fontNote" role="status">' + escapeText(fontMode().note) + '</small>' +
    '<p class="fontSample" aria-hidden="true"><strong>2026 长大年鉴</strong>' +
    '<em>早八和晚课，一个都没少。</em>' +
    '<span>MyCHU Wrapped · 其余文字与数字 0123456789</span></p>'
  );
}
function sampleControls() {
  const active = SAMPLE_SCENARIOS.find((scenario) => scenario.id === activeSample);
  return (
    '<h4>示例数据 · 审阅不同用户</h4><div class="sampleChoices" role="group" aria-label="示例数据">' +
    SAMPLE_SCENARIOS.map((scenario) =>
      '<button type="button" data-do="debugSample' +
      scenario.id.charAt(0).toUpperCase() + scenario.id.slice(1) +
      '" aria-pressed="' + (scenario.id === activeSample) + '" title="' +
      escapeText(scenario.detail) + '">' + scenario.label + '</button>',
    ).join('') +
    '</div><small id="sampleNote" role="status">' +
    (active
      ? '当前示例：' + escapeText(active.label) + ' · ' + escapeText(active.detail)
      : '仅在本机填充示例，不读取或写入真实账号数据。选择后从首章开始审阅。') +
    '</small>' +
    (active ? button('退出示例 · 恢复真实数据', 'debugSampleExit', 'reset') : '')
  );
}
function applySampleExperience(id) {
  const scenario = SAMPLE_SCENARIOS.find((item) => item.id === id);
  if (!scenario) return;
  stopLoading();
  if (!sampleState) sampleState = { nickname, joined, showName };
  activeSample = scenario.id;
  nickname = scenario.nickname || 'CHUer';
  joined = false;
  showName = true;
  sampleReport = scenario.build();
  buildExperience(sampleReport);
  applySources([]);
  prepared = true;
  show(chapters[1]?.start ?? 0, true);
}
function exitSampleExperience() {
  if (sampleState) {
    nickname = sampleState.nickname;
    joined = sampleState.joined;
    showName = sampleState.showName;
    sampleState = null;
  }
  activeSample = null;
  sampleReport = null;
  if (!inApp) {
    location.reload();
    return;
  }
  const report = [hostLatestReport, hostCachedReport].find(
    (item) => item && Array.isArray(item.rows) && item.rows.length,
  );
  if (report) {
    buildExperience(report);
    applySources([]);
    prepared = true;
  } else {
    buildExperience(null, { shellOnly: true });
    prepared = false;
  }
  show(0, true);
}
function hostDebugPanel() {
  if (inApp && !inAppDebug) return;
  const statusMap = (activeSample ? sampleReport : hostLatestReport || hostCachedReport)?.sourceStatuses || {};
  const statusRows = Object.entries(sourceLabels).map(([id, label]) => {
    const s = statusMap[id] || '未读取';
    return row(label, escapeText(String(s)));
  }).join('');
  const pageOptions = pages.map((p, i) =>
    '<option value="' + i + '"' + (i === current ? ' selected' : '') + '>' + pad(i + 1) +
    ' · ' + p.chapter.name + ' · ' + escapeText(debugPageName(p)) + '</option>').join('');
  dialog('调试面板',
    '<div class="tools">' + sampleControls() + fontPreviewControls() + '<h4>' +
    (activeSample ? '示例数据源状态' : '数据源状态') + '</h4>' + statusRows +
    (prepared ? '<h4>逐页查看 · 共 ' + pages.length + ' 页</h4><div class="goPage">' +
      '<select id="debugPage" aria-label="选择页面">' + pageOptions + '</select>' +
      button('跳转', 'debugGo', '') + '</div>' : '') +
    '<h4>操作</h4><div>' +
    button('强制重新采集', 'debugRecollect', '') +
    button('导出快照 JSON', 'debugExport', '') +
    (prepared ? button('自定义卡片', 'debugEdit', '') : '') +
    '</div>' + button('返回封面', 'debugReset', 'reset') +
    '<small id="debugStatus" role="status"></small></div>');
  modal.scrollTop = 0;
}
function debugPanel() {
  if (inApp && !inAppDebug) return;
  if (inApp) return hostDebugPanel();
  const group = (start, end) => scenes.slice(start, end)
    .map((name, i) => button(name, 'scene' + (start + i), '')).join('');
  const modes = [
    ['default', window.wrappedPreview?.anonymous ? '年度数据 · 脱敏' : '年度数据'],
    ['freshman', '大一新生 · 秋季新番'],
    ['extra', '扩展剧情 · 食堂、用电、好友、笔记'],
    ['noFriend', '扩展剧情 · 未添加好友课表'],
    ['empty', '畅课无记录 · 作业、签到、测验'],
    ['unknown', '签到方式未知 · 隐藏方式页'],
    ['favorite', '签到偏好明确 · 课程最爱'],
  ];
  const modeOptions = modes.filter(([id]) => window.wrappedPreview || id === 'freshman' || id === 'extra' || id === 'noFriend')
    .map(([id, label]) => '<option value="' + id + '"' + (previewMode === id ? ' selected' : '') +
      '>' + label + '</option>').join('');
  const pageOptions = pages.map((p, i) =>
    '<option value="' + i + '"' + (i === current ? ' selected' : '') + '>' + pad(i + 1) +
    ' · ' + p.chapter.name + ' · ' + escapeText(debugPageName(p)) + '</option>').join('');
  dialog('调试面板',
    '<div class="tools">' + sampleControls() + fontPreviewControls() + '<h4>数据情景</h4><select id="debugMode" aria-label="数据情景">' +
    modeOptions + '</select><small>切换情景会重新开始，不会写入原始数据。</small>' +
    '<h4>逐页查看 · 共 ' + pages.length + ' 页</h4><div class="goPage">' +
    '<select id="debugPage" aria-label="选择页面">' + pageOptions + '</select>' +
    button('跳转', 'debugGo', '') + '</div>' +
    '<h4>数据加载</h4><div>' + group(0, 7) +
    (omitted.size === 3 ? '' : button(chapters.length === originalChapters.length - omitted.size ? '跳过畅课' : '恢复完整目录', 'debugCoverage', '')) +
    '</div><h4>校园年度 PK</h4><div>' +
    button('未参与', 'debugPK', '') + button('已参与', 'debugJoined', '') +
    button('跳过看卡片', 'debugSkip', '') +
    '</div><h4>弹窗与卡片</h4><div>' +
    button('使用说明', 'debugTerms', '') + button('上传明细', 'debugDetails', '') +
    button('自定义卡片', 'debugEdit', '') + button('隐藏昵称', 'debugHide', '') +
    button('长昵称', 'debugLong', '') +
    '</div>' + button('重置本次体验', 'debugReset', 'reset') + '</div>');
  modal.scrollTop = 0;
}
function setPreviewMode(mode) {
  const url = new URL(location.href);
  url.searchParams.delete('preview');
  if (mode !== 'default') url.searchParams.set('preview', mode);
  url.hash = mode === 'default' ? '' : 'debug';
  if (url.href === location.href) location.reload();
  else location.replace(url);
}
function debugAction(key) {
  if (inApp && !inAppDebug) return;
  if (key.startsWith('debugFont')) {
    applyFontMode(key.slice('debugFont'.length).toLowerCase());
    if (inApp) hostDebugPanel();
    else debugPanel();
    return;
  }
  if (key === 'debugSampleExit') {
    exitSampleExperience();
    return;
  }
  if (key.startsWith('debugSample')) {
    applySampleExperience(key.slice('debugSample'.length).toLowerCase());
    return;
  }
  if (inApp && key === 'debugReset') {
    stopLoading();
    if (modal.open) modal.close();
    return show(0, true);
  }
  if (inApp && key === 'debugRecollect') {
    if (activeSample) exitSampleExperience();
    else if (modal.open) modal.close();
    hostForceRefresh = true;
    return openHostLoading(0);
  }
  if (inApp && key === 'debugExport') {
    const out = $('#debugStatus');
    if (out) out.textContent = '正在导出…';
    bridgeCall('yearly.debug.export')
      .then(() => { if (out) out.textContent = '已导出至应用私有缓存 yearly-preview.json'; })
      .catch((err) => { if (out) out.textContent = '导出失败：' + err.message; });
    return;
  }
  if (key === 'debugReset') return setPreviewMode('default');
  if (key === 'debugTerms') return action('terms');
  stopLoading();
  if (key === 'debugGo') {
    const index = Number($('#debugPage').value);
    prepared = activeSample ? true : index >= 2;
    jobs = [];
    return show(index, true);
  }
  if (key === 'debugCoverage') {
    applySources(chapters.length === originalChapters.length - omitted.size ? [4] : []);
    prepared = true;
    show(chapters[1].start, true);
    return debugPanel();
  }
  prepared = true;
  joined = ['debugJoined','debugHide','debugLong'].includes(key);
  showName = key !== 'debugHide';
  if (key === 'debugLong') nickname = '今天也要准时赶上第一节课的长大同学'.slice(0, 16);
  show(['debugPK','debugJoined','debugDetails'].includes(key) ? pk : ed, true);
  if (key === 'debugDetails') join(true);
  if (key === 'debugEdit') editOverview();
}
function openLoading(swipe = 0) {
  stopLoading();
  loading = true;
  touch = null;
  show(2, false, swipe);
  stage.classList.add('preparing');
  $('#menu').style.display = 'none';
  const credits = [...view.querySelectorAll('.staff > div')];
  const entered = Date.now();
  let last = '',
    completeAt = 0,
    revealed = 0;
  function update() {
    if (!loading || modal.open) return;
    const now = Date.now();
    const cached = scenario === 6;
    const pending = cached ? [] : jobs.filter((j) => j.until > now);
    const failed = jobs.filter((j) => j.until <= now && j.error);
    const ready = !pending.length;
    const none = failed.length === jobs.length;
    const done = jobs.length - pending.length;
    const percent = Math.round((done / jobs.length) * 100);
    // Reserve the rows up front; stagger credits even if the data was ready before OP.
    const target = [20, 60].filter((threshold) => percent >= threshold).length;
    while (revealed < target && revealed < credits.length && now - entered >= 1100 + revealed * 380) {
      const row = credits[revealed++];
      row.setAttribute('aria-hidden', 'false');
      row.classList.add('reveal');
    }
    if (ready && !failed.length && !cached && revealed === crew.length) {
      if (!completeAt) completeAt = now;
      if (now - completeAt >= 1100) return finishLoading();
    }
    const key = jobs.map((j) => (j.until > now ? 'wait' : j.error || 'ok')).join();
    if (key === last) return;
    last = key;
    const waiting = jobs.flatMap((j, i) => (j.until > now ? [getSources()[i]] : []));
    $('#phase').textContent = cached
      ? '已有年度记录'
      : none
        ? '放送暂时中断'
        : ready
          ? failed.length
            ? '部分记录未能加载'
            : '放送准备完成'
          : '正在读取' + waiting[0];
    $('.production output').textContent = percent + '%';
    $('.production progress').value = percent;
    let html = '';
    if (cached) {
      html =
        '<p class="note">上次生成的年鉴，数据截至 ' + (real?.asOf ?? '12 月 31 日') + '。</p>' +
        button('直接观看', 'cached') +
        button('重新获取数据', 'retryAll', 'sub');
    } else if (none) {
      html = button('重新准备', 'retryAll') + button('返回封面', 'abort', 'sub');
    } else if (failed.length) {
      html = jobs
        .map((j, i) =>
          j.until <= now && j.error
            ? '<div class="row"><span>' +
              getSources()[i] +
              ' · ' +
              j.error +
              '</span>' +
              button(j.error === '登录已失效' ? '重新登录' : '重试', 'retry' + i, 'retry') +
              '</div>'
            : '',
        )
        .join('');
      if (ready)
        html +=
          button('观看已准备好的内容', 'partial') +
          (failed.length > 1 ? button('全部重试', 'retryAll', 'sub') : '');
    } else if (scenario === 2 && pending.length === 1) {
      html = button('先看已准备好的内容', 'partial');
    } else if (ready) {
      html =
        '<p class="note">全 ' +
        originalNames.filter(name => name.startsWith('第') && !omitted.has(name)).length +
        ' 话　·　即将开始</p>';
    }
    $('#recovery').innerHTML = html;
  }
  ticker = setInterval(update, 150);
  update();
}
function renderHostProgress(source = hostLastSource, detail = hostLastDetail) {
  const otherKeys = ['schedule', 'calendar', 'notes', 'exams', 'electricity', 'friends'];
  const otherDone = otherKeys.filter((k) => hostProgress[k] && hostProgress[k].status !== 'loading').length;
  let tronRatio = 0;
  const tronInfo = hostProgress.tronclass;
  if (tronInfo) {
    if (tronInfo.status !== 'loading') {
      tronRatio = 1;
    } else {
      const m = /(\d+)\s*\/\s*(\d+)/.exec(tronInfo.detail || '');
      if (m && Number(m[2]) > 0) tronRatio = Math.min(1, Number(m[1]) / Number(m[2]));
    }
  }
  const weighted = (otherDone / otherKeys.length) * 50 + tronRatio * 50;
  const percent = Math.min(99, Math.max(0, Math.round(weighted)));
  const phase = $('#phase');
  const out = $('.production output');
  const bar = $('.production progress');
  if (out) out.textContent = percent + '%';
  if (bar) bar.value = percent;
  if (phase) {
    const label = sourceLabels[source] || '年度数据';
    phase.textContent = detail || (source ? '正在读取' + label : '正在准备年度数据…');
  }
  const credits = [...view.querySelectorAll('.staff > div')];
  const target = [25, 65].filter((t) => percent >= t).length;
  for (let i = 0; i < target && i < credits.length; i++) {
    credits[i].setAttribute('aria-hidden', 'false');
    credits[i].classList.add('reveal');
  }
}
function onHostProgress(msg) {
  if (msg.source) {
    hostLastSource = msg.source;
    hostLastDetail = msg.detail || '';
    hostProgress[msg.source] = {
      status: msg.status,
      detail: msg.detail || '',
    };
  }
  if (!loading || !inApp || !hostCollecting) return;
  renderHostProgress(msg.source, msg.detail || '');
}
function startHostCollect(force = false) {
  if (!inFlightCollect) {
    hostProgress = {};
    hostLastSource = '';
    hostLastDetail = '';
    inFlightCollect = bridgeCall('yearly.collect', { force })
      .then((report) => {
        if (report && Array.isArray(report.rows) && report.rows.length) {
          hostCachedReport = report;
          hostPrefetchedReport = report;
        }
        return report;
      })
      .finally(() => {
        inFlightCollect = null;
      });
  }
  return inFlightCollect;
}
function finalizeHostReport(report, allowAutoAdvance = true) {
  hostLatestReport = report;
  if (!report || !Array.isArray(report.rows) || !report.rows.length) {
    hostCollecting = false;
    const phase = $('#phase');
    const rec = $('#recovery');
    const schedStatus = report?.sourceStatuses?.schedule;
    if (phase) phase.textContent = schedStatus === 'empty' ? '暂未查到年度课表' : '未能读取年度课表';
    if (rec) {
      rec.innerHTML =
        '<p class="note">请先在应用内同步 ' + hostYear + ' 年课表后再来观看。</p>' +
        button('重新获取', 'retryAll') +
        button('返回封面', 'abort', 'sub');
    }
    return;
  }
  buildExperience(report);
  if (!days.length) {
    buildExperience(null, { shellOnly: true });
    hostCollecting = false;
    const phase = $('#phase');
    const rec = $('#recovery');
    if (phase) phase.textContent = freshman ? '暂未查到秋季课表' : '暂未查到年度课表';
    if (rec) {
      rec.innerHTML =
        '<p class="note">请先在应用内同步 ' + hostYear + ' 年课表后再来观看。</p>' +
        button('重新获取', 'retryAll') +
        button('返回封面', 'abort', 'sub');
    }
    return;
  }
  applySources([]);
  prepared = true;
  const statuses = report.sourceStatuses || {};
  hostPartialNotice = ['calendar', 'exams', 'tronclass', 'electricity'].filter(
    (k) => statuses[k] === 'error' || statuses[k] === 'timeout'
  );
  const credits = [...view.querySelectorAll('.staff > div')];
  credits.forEach((row) => {
    row.setAttribute('aria-hidden', 'false');
    row.classList.add('reveal');
  });
  const out = $('.production output');
  const bar = $('.production progress');
  if (out) out.textContent = '100%';
  if (bar) bar.value = 100;
  hostCollecting = false;
  if (hostPartialNotice.length && allowAutoAdvance) {
    const phase = $('#phase');
    const rec = $('#recovery');
    if (phase) phase.textContent = '部分记录未能加载';
    if (rec) {
      rec.innerHTML =
        hostPartialNotice
          .map((k) => '<div class="row"><span>' + (sourceLabels[k] || k) + ' · ' + (statuses[k] === 'timeout' ? '超时' : '暂时无法读取') + '</span></div>')
          .join('') +
        button('观看已准备好的内容', 'enterPartial') +
        button('重新获取', 'retryAll', 'sub');
    }
    return;
  }
  if (allowAutoAdvance) {
    const phase = $('#phase');
    const rec = $('#recovery');
    if (phase) phase.textContent = '年度数据已就绪';
    if (rec) {
      rec.innerHTML =
        '<p class="note">全 ' + episodeCount + ' 话已准备好。</p>' +
        button('开始观看', 'enterReady');
    }
    return;
  }
  stopLoading();
  show(chapters[1].start);
}
async function openHostLoading(swipe = 0) {
  stopLoading();
  loading = true;
  touch = null;
  show(2, false, swipe);
  stage.classList.add('preparing');
  $('#menu').style.display = 'none';
  if (!hostInitDone && hostInitPromise) {
    await hostInitPromise;
    if (!loading) return;
  }
  if (hostPrefetchedReport && !hostForceRefresh) {
    const prefetched = hostPrefetchedReport;
    hostPrefetchedReport = null;
    return finalizeHostReport(prefetched, true);
  }
  if (hostCachedReport && !hostForceRefresh) {
    hostCollecting = false;
    const phase = $('#phase');
    const rec = $('#recovery');
    const out = $('.production output');
    const bar = $('.production progress');
    if (phase) phase.textContent = '已有年度记录';
    if (out) out.textContent = '100%';
    if (bar) bar.value = 100;
    const credits = [...view.querySelectorAll('.staff > div')];
    credits.forEach((row) => {
      row.setAttribute('aria-hidden', 'false');
      row.classList.add('reveal');
    });
    if (rec) {
      rec.innerHTML =
        '<p class="note">上次生成的年鉴，数据截至 ' + escapeText(hostCachedReport.asOf || '近期') + '。</p>' +
        button('直接观看', 'useCached') +
        button('重新获取数据', 'retryAll', 'sub');
    }
    return;
  }
  const force = hostForceRefresh;
  hostForceRefresh = false;
  hostPrefetchedReport = null;
  hostCollecting = true;
  const seq = ++collectSeq;
  const activeCollect = startHostCollect(force);
  const phase = $('#phase');
  const rec = $('#recovery');
  if (Object.keys(hostProgress).length > 0) {
    renderHostProgress();
  } else if (phase) {
    phase.textContent = '正在准备年度数据…';
  }
  if (rec) rec.innerHTML = '<p class="note">加载中......建议通过校园网访问</p>';
  activeCollect
    .then((report) => {
      if (!loading || seq !== collectSeq) return;
      hostPrefetchedReport = null;
      finalizeHostReport(report, true);
    })
    .catch(() => {
      if (!loading || seq !== collectSeq) return;
      hostCollecting = false;
      const p = $('#phase');
      const r = $('#recovery');
      if (p) p.textContent = '放送暂时中断';
      if (r) {
        r.innerHTML =
          '<p class="note">暂时无法读取年度数据，请检查登录与网络状态后重试。</p>' +
          button('重新获取', 'retryAll') +
          button('返回封面', 'abort', 'sub');
      }
    });
}
function loadingAction(key) {
  if (inApp) {
    if (key === 'retryAll') {
      hostForceRefresh = true;
      hostPrefetchedReport = null;
      return openHostLoading(0);
    }
    if (key === 'useCached' && hostCachedReport) {
      return finalizeHostReport(hostCachedReport, false);
    }
    if (key === 'enterPartial' || key === 'enterReady') {
      stopLoading();
      return show(chapters[1].start);
    }
    if (key === 'abort') {
      collectSeq++;
      hostCollecting = false;
      stopLoading();
      return show(0);
    }
    return;
  }
  if (key.startsWith('scene')) {
    const mode = +key.slice(5);
    stopLoading();
    startJobs(mode);
    return openLoading();
  }
  if (key === 'retryAll') {
    startJobs(0);
    return openLoading();
  }
  if (/^retry[0-9]+$/.test(key)) {
    const job = jobs[+key.slice(5)];
    job.error = '';
    job.until = Date.now() + 1250;
    return;
  }
  if (key === 'cached') return finishLoading();
  if (key === 'partial')
    return finishLoading(jobs.flatMap((j, i) => (j.error || j.until > Date.now() ? [i] : [])));
  if (key === 'abort') {
    stopLoading();
    jobs = [];
    return show(0);
  }
}
function dialog(title, html) {
  $('#heading').textContent = title;
  $('#body').innerHTML = html;
  if (!modal.open) modal.showModal();
}
function menu() {
  if (loading) return;
  dialog(
    '剧集目录',
    '<nav>' +
      chapters
        .map(
          (ch, i) =>
            '<button data-do="jump' +
            i +
            '" aria-current="' +
            (pages[current].chapter === ch) +
            '"><i style="background:' +
            themes[ch.theme][roles.indexOf('chapter-surface')] +
            '"></i>' +
            ch.name +
            '　' +
            ch.title.replace('<br>', '') +
            '</button>',
        )
        .join('') +
      '</nav>',
  );
}
function join(details) {
  const totalSessions = days.reduce((sum, day) => sum + (day.lessons?.length || 0), 0);
  const hwCount = real?.activity?.homework_activities?.count ?? 0;
  const rcCount = real?.activity?.rollcalls?.count ?? 0;
  const quizCount = real?.activity?.exams?.count ?? 0;
  const elecTotal = Array.isArray(real?.electricity) && real.electricity.length === 12
    ? real.electricity.reduce((sum, v) => sum + (Number(v) || 0), 0)
    : 0;
  const summaryRows = [
    ...(real?.college ? [['学院', escapeText(real.college)]] : []),
    ...(real?.studentEnrollmentYear ? [['入学年份', real.studentEnrollmentYear + ' 级']] : freshman ? [['入学年份', '2026 级']] : []),
    ['课表汇总', totalSessions + ' 课次 / ' + days.length + ' 天 / ' + subjects.length + ' 门课'],
    ['早八 / 晚课', mornings.length + ' 天 / ' + nights.length + ' 天'],
    ...(available.includes('exams') && cardData.exams ? [['考试场次', cardData.exams[1] + ' 场']] : []),
    ...(hwCount || rcCount || quizCount
      ? [['畅课汇总', '点名 ' + rcCount + ' · 作业 ' + hwCount + ' · 测验 ' + quizCount]]
      : []),
    ...(elecTotal > 0 ? [['宿舍用电', elecTotal.toFixed(1) + ' 度']] : []),
  ];
  dialog(
    details ? '上传内容' : '参与校园年度 PK',
    '<p>你的年度汇总数据将匿名计入校园年度 PK 统计，活动结束后统一揭晓。</p>' +
      list(summaryRows) +
      '<p class="note">不包含姓名、完整学号、课程笔记与好友课表。</p>' +
      (pkError ? '<p class="note" role="status">' + escapeText(pkError) + '</p>' : '') +
      '<button class="cta" data-do="confirm"' + (pkSubmitting ? ' disabled' : '') + '>' +
      (pkSubmitting ? '正在提交…' : '确认匿名参与') +
      '</button>' +
      button('取消', 'cancel', 'sub'),
  );
}
let quote = 0;
// Keep the outgoing frame isolated so its controls and IDs never enter the live page.
const stage = $('main');
const frame = document.createElement('div');
frame.className = 'outgoing';
frame.inert = true;
frame.setAttribute('aria-hidden', 'true');
const layer = frame.attachShadow({ mode: 'closed' });
layer.append($('style').cloneNode(true));
const reducedMotion = matchMedia('(prefers-reduced-motion: reduce)');
let effects = [];
function clearMotion() {
  for (const animation of effects) {
    animation.onfinish = null;
    animation.cancel();
  }
  effects = [];
  frame.remove();
  while (layer.childElementCount > 1) layer.lastElementChild.remove();
}
reducedMotion.addEventListener('change', clearMotion);
window.addEventListener('resize', clearMotion);

function capturePage() {
  clearMotion();
  if (!view.firstElementChild || reducedMotion.matches || !frame.animate) return null;
  const old = stage.cloneNode(true);
  layer.append(old);
  stage.append(frame);
  const paper = old.querySelector('article');
  return { old, paper, from: current };
}
function transition(snapshot, to, swipe) {
  if (!snapshot || !frame.isConnected) return;
  const { old, paper, from } = snapshot;
  const direction = swipe || (to < from && !(from === pages.length - 1 && to === 0) ? -1 : 1);
  const back = direction < 0;
  const { left, top, width: w, height: h } = stage.getBoundingClientRect();
  const play = (el, frames, duration, delay = 0, easing = 'cubic-bezier(.32,0,.16,1)') => {
    const motion = el.animate(frames, { duration, delay, easing, fill: 'both' });
    effects.push(motion);
    return motion;
  };
  const move = (el, start, end, duration) =>
    play(
      el,
      [{ transform: 'translateY(' + start + '%)' }, { transform: 'translateY(' + end + '%)' }],
      duration,
    );

  // The play head pulls a seam across the cover. Both halves then leave the viewport.
  function enterCover(mark, reverse) {
    const rect = mark.getBoundingClientRect();
    const x = rect.left - left;
    const y = rect.top - top + rect.height / 2;
    let upper = old;
    if (reverse) {
      frame.remove();
      upper = stage.cloneNode(true);
      stage.append(frame);
      layer.append(upper);
    }
    const lower = upper.cloneNode(true);
    const head = mark.cloneNode();
    layer.append(lower, head);
    for (const part of [upper, lower]) {
      Object.assign(part.style, { position: 'absolute', inset: '0' });
      part.querySelector('.play-mark').style.visibility = 'hidden';
    }
    head.style.cssText =
      'position:absolute;left:' +
      x +
      'px;top:' +
      (y - rect.height / 2) +
      'px;width:' +
      rect.width +
      'px;height:' +
      rect.height +
      'px';
    const run = w - x + rect.width * 3;
    const zip = (el, frames) => {
      const animation = play(el, frames, 760, 0, 'linear');
      if (reverse) animation.effect.updateTiming({ direction: 'reverse' });
    };
    // Keep the two edges joined ahead of the moving tip.
    const steps = [
      // time, horizontal travel, opening at left, opening at right, exit
      [0, 0, 0, 0, 0],
      [0.1, -0.025, 0, 0, 0],
      [0.22, 0.12, 0.018, 0, 0],
      [0.38, 0.58, 0.105, 0, 0],
      [0.48, 0.88, 0.19, 0.015, 0],
      [0.55, 1, 0.26, 0.07, 0],
      [0.72, 1, 0.32, 0.19, 0.42],
      [1, 1, 0.32, 0.19, 1],
    ];
    for (const [part, sign] of [
      [upper, -1],
      [lower, 1],
    ]) {
      const seamLine = document.createElement('div');
      seamLine.style.cssText = 'position:absolute;inset:0;background:var(--highlight)';
      layer.insertBefore(seamLine, head);
      zip(
        seamLine,
        steps.map(([offset, travel, gap, tail, exit]) => {
          const tip = Math.min(w, x + run * travel);
          const start = travel <= 0 ? Math.min(x, tip) : 0;
          const a = y + sign * gap * h,
            b = y + sign * tail * h;
          const width = travel <= 0 ? 0 : 3;
          const clipPath =
            'polygon(' +
            start +
            'px ' +
            a +
            'px,' +
            tip +
            'px ' +
            b +
            'px,' +
            tip +
            'px ' +
            (b + sign * width) +
            'px,' +
            start +
            'px ' +
            (a + sign * width) +
            'px)';
          return { offset, clipPath, transform: 'translateY(' + sign * exit * 100 + '%)' };
        }),
      );
      zip(
        part,
        steps.map(([offset, travel, gap, tail, exit]) => {
          const outer = sign < 0 ? '0%' : '100%';
          const tip = Math.min(w, x + run * travel);
          const seam = y + sign * tail * h;
          const clipPath =
            'polygon(0 ' +
            outer +
            ',100% ' +
            outer +
            ',100% ' +
            seam +
            'px,' +
            tip +
            'px ' +
            seam +
            'px,0 ' +
            (y + sign * gap * h) +
            'px)';
          return { offset, clipPath, transform: 'translateY(' + sign * exit * 100 + '%)' };
        }),
      );
    }
    zip(
      head,
      steps.map(([offset, travel]) => ({
        offset,
        transform:
          'translateX(' + run * travel + 'px) scale(' + (1 + Math.max(0, travel) * 2.2) + ')',
        color: offset < 0.22 ? '#fff' : 'var(--highlight)',
      })),
    );
  }

  // Episode identities survive renumbering when an unavailable source is skipped.
  function episodeCut(mark, reverse) {
    const id = Number(mark.closest('.ep').dataset.episode);
    const cut = (paths, ms = 480, easing = 'cubic-bezier(.45,0,.3,1)') => {
      const motion = play(
        frame,
        paths.map((clipPath) => ({ clipPath })),
        ms,
        0,
        easing,
      );
      if (reverse) motion.effect.updateTiming({ direction: 'reverse' });
    };
    const hole = (points) =>
      'polygon(' +
      (reverse ? '' : 'evenodd,0 0,100% 0,100% 100%,0 100%,0 0,') +
      points +
      (reverse ? '' : ',0 0') +
      ')';
    if (id === 1) {
      // Five weekday strips slide up in sequence.
      const strips = (t) =>
        Array.from({ length: 5 }, (_, i) => {
          const x = i * 20,
            y = Math.min(100, Math.max(0, t * 156 - i * 14));
          return (
            x +
            '% 100%,' +
            x +
            '% ' +
            (100 - y) +
            '%,' +
            (x + 20) +
            '% ' +
            (100 - y) +
            '%,' +
            (x + 20) +
            '% 100%'
          );
        }).join(',');
      cut(
        Array.from({ length: 9 }, (_, i) => hole(strips(i / 8) + ',0% 100%')),
        530,
      );
    } else if (id === 2) {
      // A clockwise sweep from twelve o'clock.
      const steps = 40;
      const sweep = (end) => {
        const points = ['50% 50%'];
        for (let i = 0; i <= steps; i++) {
          const a = (Math.min(i, end) * Math.PI * 2) / steps;
          points.push(50 + 85 * Math.sin(a) + '% ' + (50 - 85 * Math.cos(a)) + '%');
        }
        return hole(points.join(',') + ',50% 50%');
      };
      cut(
        Array.from({ length: steps + 1 }, (_, i) => sweep(i)),
        560,
      );
    } else if (id === 3) {
      const rect = mark.getBoundingClientRect();
      const x = rect.left - left + rect.width / 2,
        y = rect.top - top + rect.height / 2;
      const star = (r) =>
        hole(
          [
            [0, -1],
            [0.23, -0.23],
            [1, 0],
            [0.23, 0.23],
            [0, 1],
            [-0.23, 0.23],
            [-1, 0],
            [-0.23, -0.23],
            [0, -1],
          ]
            .map(([a, b]) => x + a * r + 'px ' + (y + b * r) + 'px')
            .join(','),
        );
      cut([star(0), star(Math.max(w, h) * 2.6)], 500, 'cubic-bezier(.65,0,.77,.54)');
    } else if (id === 4) {
      const scan = (t) => hole('0 100%,100% 100%,100% ' + (100-t) + '%,0 ' + (100-t) + '%,0 100%');
      cut([scan(0), scan(100)], 410);
    } else if (id === 5) {
      const circle = (r) =>
        hole(
          Array.from({ length: 49 }, (_, i) => {
            const a = (i * Math.PI) / 24;
            return w / 2 + r * Math.sin(a) + 'px ' + (h / 2 + r * Math.cos(a)) + 'px';
          }).join(','),
        );
      cut([circle(0), circle(Math.hypot(w, h) / 2 + 2)]);
    } else if (id === 6) {
      const split = (t) =>
        hole(
          50 -
            t +
            '% 0,' +
            (50 + t) +
            '% 0,' +
            (50 + t) +
            '% 100%,' +
            (50 - t) +
            '% 100%,' +
            (50 - t) +
            '% 0',
        );
      cut([split(0), split(50)]);
    } else {
      const corner = (t) =>
        hole('100% 100%,' + (100 - t) + '% 100%,100% ' + (100 - t) + '%,100% 100%');
      cut([corner(0), corner(202)], 530);
    }
  }

  const cover = from === 0 && to === 1 && old.querySelector('.play-mark');
  const rewind = from === 1 && to === 0 && view.querySelector('.play-mark');
  const star = old.querySelector('.ep .spark');
  const targetStar = view.querySelector('.ep .spark');
  // On vertical gestures the reveal edge and both sheets travel together.
  // Keep the radial and split-screen cuts for taps, where there is no drag direction.
  const episode = (star || targetStar)?.closest('.ep').dataset.episode;
  const verticalCut = swipe && (cover || rewind || star || targetStar || to === ed);
  if (verticalCut) {
    const profile = {
      1: [0, 3, 6, 9, 12],
      2: [12, 4, 0, 4, 12],
      3: [0, 4, -9, 4, 0],
      4: [0, 0, 0, 0, 0],
      5: [0, -6, -8, -6, 0],
      6: [0, -6, -12, -6, 0],
      7: [16, 12, 8, 4, 0],
    }[episode] || [0, 0, 0, 0, 0];
    const edge = (y) => {
      const fixed = back ? 100 : 0;
      const points = profile.map((offset, i) => i * 25 + '% ' + (y + offset) + '%');
      return {clipPath: 'polygon(0 ' + fixed + '%,' + points.join(',') + ',100% ' + fixed + '%)'};
    };
    const frames = [edge(112), edge(-16)];
    play(frame, back ? frames.reverse() : frames, 420);
    move(paper, 0, -direction * 26, 420);
    move(view.firstElementChild, direction * 26, 0, 420);
  } else if (cover || rewind) {
    enterCover(cover || rewind, !!rewind);
  } else if (star && !back && !targetStar) {
    episodeCut(star, false);
  } else if (targetStar && back && !star) {
    episodeCut(targetStar, true);
  } else if (to === ed && from === pk) {
    // Lift the invitation away before the card takes the stage.
    play(frame, [{ clipPath: 'inset(0 0 0 0)' }, { clipPath: 'inset(0 0 100% 0)' }], 430);
  } else if (
    targetStar ||
    star ||
    to === pk ||
    from === pk ||
    from === ed ||
    pages[from]?.chapter !== pages[to].chapter ||
    old.style.background !== stage.style.background
  ) {
    const full = 'polygon(0 0,100% -16%,100% 100%,0 116%)';
    const cut = 'polygon(0 0,100% -16%,100% -16%,0 0)';
    const slide = [full, back ? 'polygon(0 116%,100% 100%,100% 100%,0 116%)' : cut];
    play(
      frame,
      slide.map((clipPath) => ({ clipPath })),
      450,
    );
    move(paper, 0, -direction * 15, 450);
    move(view.firstElementChild, direction * 21, 0, 500);
  } else {
    // In one episode only the reading area moves. Both pages share the same easing.
    old.style.background = 'transparent';
    for (const child of old.children) if (child !== paper) child.style.visibility = 'hidden';
    paper.style.overflow = 'hidden';
    const before = paper.firstElementChild,
      after = view.firstElementChild;
    const space = view.getBoundingClientRect();
    const upper = back ? after : before,
      lower = back ? before : after;
    const bottom = upper.lastElementChild.getBoundingClientRect().bottom;
    const top = lower.firstElementChild.getBoundingClientRect().top;
    // Keep both ends offscreen at rest, even for a very short page.
    const distance = direction * Math.max(bottom - space.top, space.bottom - top, bottom - top + 48);
    play(before, [{ translate: '0 0' }, { translate: '0 ' + -distance + 'px' }], 390);
    play(after, [{ translate: '0 ' + distance + 'px' }, { translate: '0 0' }], 390);
  }
  const longest = effects.reduce((a, b) =>
    a.effect.getComputedTiming().endTime > b.effect.getComputedTiming().endTime ? a : b,
  );
  longest.onfinish = clearMotion;
}

// Each group fits the measured space, including wrapped course names.
function groupCourses(list, section) {
  const rows = [...list.children];
  const nav = list.nextElementSibling;
  nav.hidden = false;
  const gap = parseFloat(getComputedStyle(list).rowGap);
  const limit = view.clientHeight - (section.offsetHeight - list.offsetHeight) - 2;
  const starts = [0];
  let used = 0;
  rows.forEach((row, i) => {
    const height = row.offsetHeight;
    if (used && used + height > limit) {
      starts.push(i);
      used = 0;
    }
    used += height + gap;
  });
  starts.push(rows.length);
  const [prev, label, next] = nav.children;
  function display(index) {
    const start = starts[index], end = starts[index + 1];
    rows.forEach((row, i) => row.hidden = i < start || i >= end);
    label.textContent = '课程 ' + (start + 1) + '–' + end + ' / ' + rows.length;
    prev.disabled = !index;
    next.disabled = end === rows.length;
    list.dataset.start = start;
    prev.onclick = () => display(index - 1);
    next.onclick = () => display(index + 1);
  }
  const found = starts.findIndex((n) => n > Number(list.dataset.start || 0));
  const maxIndex = Math.max(0, starts.length - 2);
  display(Math.max(0, Math.min(maxIndex, found === -1 ? maxIndex : found - 1)));
}
function fitPage() {
  const section = view.firstElementChild;
  if (!section || !view.clientHeight) return;
  const rates = section.querySelector('.courseRates');
  section.style.zoom = '';
  section.style.maxWidth = '';
  section.classList.remove('compact');
  if (rates) {
    rates.nextElementSibling.hidden = true;
    for (const row of rates.children) row.hidden = false;
  }
  if (section.offsetHeight > view.clientHeight) section.classList.add('compact');
  if (rates && section.offsetHeight > view.clientHeight) groupCourses(rates, section);
  // Last resort for short screens, large text or multi-line labels.
  if (section.offsetHeight > view.clientHeight) {
    const scale = (view.clientHeight - 6) / section.offsetHeight;
    section.style.maxWidth = view.clientWidth + 'px';
    section.style.zoom = scale;
  }
}
new ResizeObserver(fitPage).observe(view);
new MutationObserver(changes => {
  if (changes.some(c => c.target.matches('#dayInfo, .result, #quote, #recovery, #status, #cardTitle bdi')))
    fitPage();
}).observe(view, { childList: true, subtree: true });

function syncAgreement() {
  const blocked = !$('#agree').checked && !!view.querySelector('.cover');
  for (const control of document.querySelectorAll('.cover .cta, #next, #hint, #menu, #debugBall'))
    control.disabled = blocked;
}
function show(n, refresh = false, swipe = 0) {
  const enteringED = n === ed && current !== ed;
  const snapshot = !refresh && current !== n ? capturePage() : null;
  if (modal.open) modal.close();
  if (view.querySelector('#nickname'))
    nickname = view.querySelector('#nickname').value.trim() || 'CHUer';
  current = Math.max(0, Math.min(pages.length - 1, n));
  const p = pages[current];
  paintPage(p);
  $('#tag').textContent = p.chapter.name + (p.chapter.name === 'OP' ? '　我的长大年鉴' : '');
  $('#progress').innerHTML = pages
    .map((_, i) => '<i class="' + (i <= current ? 'on' : '') + '"></i>')
    .join('');
  $('#index').textContent = shellPages ? '' : pad(current + 1) + ' / ' + pages.length;
  $('#progress').style.display = shellPages ? 'none' : '';
  $('#prev').style.visibility = current ? 'visible' : 'hidden';
  $('#menu').style.display = current === 0 || loading ? 'none' : '';
  $('#hint').textContent =
    current === pages.length - 1
      ? '从头再看'
      : current === pk && current > 0 && !joined
        ? '跳过，观看 ED'
        : '上滑继续';
  $('#next').innerHTML = current === pages.length - 1 ? '↻' : arrow;
  $('#next').setAttribute('aria-label', current === pages.length - 1 ? '从头再看' : '下一页');
  view.innerHTML = '<section class="' + p.kind + '">' + p.render() + '</section>';
  view.setAttribute('aria-label', p.chapter.name + '，第' + (current + 1) + '页');
  syncAgreement();
  if ($('#poster')) {
    setupCard();
  }
  fitPage();
  if (enteringED) enterFinale();
  if (!refresh) view.focus({ preventScroll: true });
  transition(snapshot, current, swipe);
  if (snapshot && view.querySelector('.calls')) {
    view.querySelectorAll('.calls i').forEach((mark, i) => {
      mark.animate([{ scale: 0 }, { scale: 1 }], {
        delay: 240 + i * (calls > 100 ? 3 : 10),
        duration: 290,
        easing: 'cubic-bezier(.25, 1.55, .45, 1)',
        fill: 'backwards',
      });
    });
  }
  if (p.kind === 'production' && !refresh && !reducedMotion.matches && view.animate) {
    const reveal = (selector, delay) =>
      view.querySelector(selector).animate([{ opacity: 0 }, { opacity: 1 }], {
        delay,
        duration: 380,
        fill: 'backwards',
      });
    reveal('.director', 650);
    if (!loading) reveal('.staff', 1100);
  }
}
function advance(dir = 1, gesture = false) {
  if (prepared && freshman && !days.length) return;
  if (loading || (dir > 0 && current === pages.length - 1)) return;
  if (!current && !$('#agree').checked) return;
  if (dir > 0 && !prepared) {
    if (inApp) {
      if (current === 1) return openHostLoading(gesture ? dir : 0);
    } else {
      if (current === 0 || !jobs.length) startJobs(0);
      if (current === 1) return openLoading(gesture ? dir : 0);
    }
  }
  if (dir < 0 && !current) return;
  show(current + dir, false, gesture ? dir : 0);
}
async function openSharePreview() {
  const posterEl = $('#poster');
  if (!posterEl || !posterEl.src) return;
  await ensureAppIcon();
  const dataUrl = poster(undefined, null, { withStub: true });
  if (typeof dataUrl !== 'string' || !dataUrl) return;
  shareDataUrl = dataUrl;
  dialog(
    '分享年度卡片',
    '<div id="sharePreview">' +
      '<img class="sharePreviewImg" width="1600" height="1796" alt="年度卡片分享预览" src="' + dataUrl + '">' +
      '<div class="row">' +
        '<button class="cta saveCta" id="shareModalSave" data-do="shareModalSave">保存图片</button>' +
        '<button class="cta shareCta" id="shareModalConfirm" data-do="shareModalConfirm">立即分享</button>' +
      '</div>' +
      '</div>',
  );
}
async function exportImage(share, presetSource = '') {
  const posterEl = $('#poster');
  const status = $('#status');
  if (!posterEl || !posterEl.src) return;
  if (inApp && exporting) return;
  if (!presetSource) await ensureAppIcon();
  const rendered = presetSource || poster(undefined, null, { withStub: true });
  const src = typeof rendered === 'string' ? rendered : rendered?.toDataURL('image/png');
  if (!src) return;
  const name = 'MyCHU-Wrapped-' + hostYear + '.png';
  if (inApp) {
    exporting = true;
    if (status) status.textContent = share ? '正在打开分享…' : '正在保存图片…';
    try {
      const base64 = src.split(',')[1];
      await bridgeCall(share ? 'yearly.card.share' : 'yearly.card.save', { pngBase64: base64 });
      if (status) status.textContent = share ? '已打开系统分享' : '已保存到系统下载目录 Download/MyCHU';
    } catch (_) {
      if (status) status.textContent = share ? '分享失败，请重试' : '保存失败，请重试';
    } finally {
      exporting = false;
    }
    return;
  }
  if (share && navigator.share) {
    if (status) status.textContent = '正在打开分享…';
    try {
      const data = Uint8Array.from(atob(src.split(',')[1]), (x) => x.charCodeAt(0));
      const file = new File([data], name, { type: 'image/png' });
      if (navigator.canShare?.({ files: [file] })) {
        await navigator.share({ files: [file] });
        if (status) status.textContent = '已打开系统分享';
        return;
      }
    } catch (e) {
      if (e.name === 'AbortError') return;
    }
  }
  const a = document.createElement('a');
  a.href = src;
  a.download = name;
  a.click();
  if (status) status.textContent = share ? '此处无法直接分享，已尝试下载图片' : '若未开始下载，可长按图片保存';
}
function action(key, b) {
  if (key === 'terms') {
    return dialog(
      '使用说明',
      '<div id="terms" tabindex="0">' +
        '<p>一、性质与免责声明<br>「长大年鉴」为 MyCHU 提供的校园年度回顾功能，仅供个人娱乐与纪念使用，与长安大学官方无任何关联。</p>' +
        '<p>二、数据来源与准确性<br>年鉴内容基于你本机已登录校园服务及本地缓存即时汇总生成。受接口变动、网络环境、统计口径及缓存范围等因素影响，不保证数据的准确性、及时性与完整性，请勿将其作为学业、考勤、电费结算或任何正式依据。</p>' +
        '<p>三、本机处理与隐私边界<br>默认情况下，所有年度数据仅在你的设备本机计算与缓存，不会向服务器上传姓名、完整学号、完整课表明细、课程笔记或好友课表。</p>' +
        '<p>四、校园年度 PK 匿名参与说明<br>参与「校园年度 PK」完全自愿。确认参与后，仅会匿名上传脱敏后的学院、入学年份（学号前 4 位）及课表、考试、畅课、电费等汇总数量用于整体统计。由于全程采用匿名去重机制且服务端不关联个人身份，数据一旦上传即无法定位到个人，因此无法支持事后要求撤回或单独删除（活动期间如在本机重新获取数据，系统会自动覆盖更新你的本次匿名统计）。</p>' +
        '<p>五、卡片分享与内容自查<br>你可以自由保存或分享生成的年度卡片，公开发布前请自行核对画面信息，确认适合对外展示。</p>' +
        '<p>六、最终解释权<br>本功能、相关活动及本使用说明的最终解释权归 Rinn 所有。</p>' +
        '</div>',
    );
  }
  if (key.startsWith('debug')) return debugAction(key);
  if (/^(scene|retry|partial|cached|abort|useCached|enterPartial|enterReady)/.test(key)) return loadingAction(key);
  if (key.startsWith('jump')) return show(chapters[+key.slice(4)].start);
  if (key.startsWith('building')) {
    building = +key.slice(8);
    return show(current, true);
  }
  if (key.startsWith('day')) return chooseDay(+key.slice(3));
  if (key.startsWith('month')) {
    powerMonth = +key.slice(5);
    return show(current, true);
  }
  if (key.startsWith('pick')) {
    const q = pages[current].chapter.name === '第2话',
      answer = q ? (real ? guesses.indexOf(mornings.length) : 2) : 1,
      right = +key.slice(4) === answer;
    view.querySelectorAll('.choice button').forEach((el, i) => {
      el.setAttribute('aria-pressed', el === b);
      el.classList.toggle('correct', !right && i === answer);
    });
    $('.result').textContent =
      (right ? '猜对了！' : '揭晓答案。') + (q ? (freshman ? '入学以来有 ' : '这一年有 ') + mornings.length + ' 天早八。' : '二餐的盖饭，127 次。');
    return;
  }
  switch (key) {
    case 'next':
      return advance();
    case 'skipName':
      $('#nickname').value = '';
      return advance();
    case 'edit':
      return editOverview(true);
    case 'rename':
      nickname = $('#nickname').value.trim() || 'CHUer';
      return show(current);
    case 'earlier':
    case 'later':
      return chooseDay(selectedDay + (key === 'later' ? 1 : -1), true);
    case 'free':
      $('.result').textContent = '星期四下午。你们的课表常常一起留白。';
      return;
    case 'quote':
      $('#quote').textContent = [
        '“这块回去一定再看一遍。”',
        '“别忘了，实验报告周五交。”',
        '“原来递归也可以这样想！”',
      ][++quote % 3];
      return;
    case 'join':
      pkError = '';
      return join(false);
    case 'cancel':
      return modal.close();
    case 'confirm':
      if (inApp && !activeSample) {
        if (pkSubmitting) return;
        pkSubmitting = true;
        pkError = '';
        join(false);
        bridgeCall('yearly.pk.submit')
          .then((res) => {
            pkSubmitting = false;
            if (res?.ok) {
              joined = true;
              pkStatus = 'active';
              pkError = '';
              if (modal.open) modal.close();
              show(pk >= 0 ? pk : current, true);
              return;
            }
            if (res?.code === 'campaign_not_started') {
              pkStatus = 'not_started';
              if (modal.open) modal.close();
              show(pk >= 0 ? pk : current, true);
              return;
            }
            if (res?.status === 'disabled' || res?.code === 'remote_disabled') {
              pkStatus = 'disabled';
              if (modal.open) modal.close();
              show(pk >= 0 ? pk : current, true);
              return;
            }
            if (res?.code === 'campaign_ended') {
              pkStatus = 'ended';
              if (modal.open) modal.close();
              show(pk >= 0 ? pk : current, true);
              return;
            }
            pkError = res?.code === 'rate_limited' ? '提交过于频繁，请稍后再试' : '提交未成功，请稍后重试';
            if (modal.open) join(false);
            else show(pk >= 0 ? pk : current, true);
          })
          .catch(() => {
            pkSubmitting = false;
            pkError = '提交未成功，请检查网络后重试';
            if (modal.open) join(false);
            else show(pk >= 0 ? pk : current, true);
          });
        return;
      }
      joined = true;
      if (modal.open) modal.close();
      return show(pk >= 0 ? pk : current, true);
    case 'highlights':
      return dialog('年度汇总', annualHighlights());
    case 'customize':
      return editOverview();
    case 'save':
      return exportImage(false);
    case 'share':
      return openSharePreview();
    case 'shareModalSave': {
      const src = shareDataUrl;
      if (!src) return;
      modal.close();
      return exportImage(false, src);
    }
    case 'shareModalConfirm': {
      const src = shareDataUrl;
      if (!src) return;
      modal.close();
      return exportImage(true, src);
    }
  }
}
document.addEventListener('click', (e) => {
  const b = e.target.closest('[data-do]');
  if (b) action(b.dataset.do, b);
});
document.onchange = (e) => {
  if (e.target.id === 'debugMode') return setPreviewMode(e.target.value);
  if (e.target.id === 'agree') return syncAgreement();
  if (e.target.id === 'showName') {
    if (e.target.closest('#cardEditor')) return;
    showName = e.target.checked;
    poster();
  }
};
// Keep the launcher outside the page snapshots and exported poster.
const ball = $('#debugBall');
let drag,
  dragged = false,
  side = 'right',
  ballY;
function positionBall() {
  const box = stage.getBoundingClientRect();
  const size = ball.offsetWidth;
  const gap = innerWidth - box.right >= size + 16 ? 8 : -size - 6;
  ball.style.left = (side === 'right' ? box.right + gap : box.left - gap - size) + 'px';
  const min = $('header').getBoundingClientRect().bottom + 4;
  ballY = Math.max(min, Math.min(ballY ?? min, box.bottom - size - 84));
  ball.style.top = ballY + 'px';
}
ball.onpointerdown = (e) => {
  if (!e.isPrimary || e.button !== 0) return;
  dragged = false;
  drag = { id: e.pointerId, x: e.clientX, y: e.clientY, left: ball.offsetLeft, top: ball.offsetTop };
  ball.setPointerCapture(e.pointerId);
};
ball.onpointermove = (e) => {
  if (drag?.id !== e.pointerId) return;
  const dx = e.clientX - drag.x,
    dy = e.clientY - drag.y;
  if (!dragged && Math.hypot(dx, dy) < 6) return;
  dragged = true;
  ball.style.left = Math.max(0, Math.min(innerWidth - ball.offsetWidth, drag.left + dx)) + 'px';
  ball.style.top = Math.max(0, Math.min(innerHeight - ball.offsetHeight, drag.top + dy)) + 'px';
};
ball.onlostpointercapture = (e) => {
  if (drag?.id !== e.pointerId) return;
  drag = null;
  if (!dragged) return;
  side = ball.offsetLeft + ball.offsetWidth / 2 < innerWidth / 2 ? 'left' : 'right';
  ballY = ball.offsetTop;
  positionBall();
};
ball.onclick = (e) => {
  if (!dragged || e.detail === 0) debugPanel();
  dragged = false;
};
window.addEventListener('resize', positionBall);
positionBall();
$('#menu').onclick = menu;
$('#close').onclick = () => modal.close();
modal.addEventListener('click', (e) => {
  if (e.target === modal) modal.close();
});
$('#prev').innerHTML = arrow;
$('#prev').onclick = () => advance(-1);
$('#next').onclick = $('#hint').onclick = () => current === pages.length - 1 ? show(0) : advance();
document.onkeydown = (e) => {
  if (e.isComposing) return;
  if (e.key === 'Enter' && e.target.id === 'nickname') {
    e.preventDefault();
    if (!modal.open) return advance();
    if (document.getElementById('applyCard')) return document.getElementById('applyCard').click();
    return action('rename');
  }
  if (modal.open || e.target.closest('input')) return;
  if (e.target.closest('.heat')) {
    const shift = { ArrowUp: -1, ArrowDown: 1, ArrowLeft: -7, ArrowRight: 7 }[e.key];
    if (shift) {
      e.preventDefault();
      return chooseDay(selectedDay + shift, true);
    }
  }
  if (['ArrowRight', 'ArrowDown', 'PageDown', 'ArrowUp', 'ArrowLeft', 'PageUp'].includes(e.key)) {
    e.preventDefault();
    advance(['ArrowRight', 'ArrowDown', 'PageDown'].includes(e.key) ? 1 : -1);
  }
};
let touch,
  lock = 0;
view.addEventListener('touchcancel', () => (touch = null));
view.addEventListener(
  'touchstart',
  (e) => {
    touch = e.touches.length === 1 && !e.target.closest('input') ? e.touches[0] : null;
  },
  { passive: true },
);
view.addEventListener(
  'touchend',
  (e) => {
    if (!touch) return;
    const t = e.changedTouches[0],
      dy = touch.clientY - t.clientY,
      dx = touch.clientX - t.clientX;
    if (Math.abs(dy) > 48 && Math.abs(dy) > Math.abs(dx) * 1.25)
      advance(Math.sign(dy), true);
    touch = null;
  },
  { passive: true },
);
view.addEventListener(
  'wheel',
  (e) => {
    const now = performance.now(),
      dir = Math.sign(e.deltaY);
    if (!dir || e.ctrlKey) return;
    if (now > lock && Math.abs(e.deltaY) > 9) advance(dir, true);
    lock = now + 380;
  },
  { passive: true },
);
if (inApp) {
  const backBtn = $('#backBtn');
  if (backBtn) {
    backBtn.hidden = false;
    backBtn.onclick = () => {
      bridgeCall('yearly.close').catch(() => {});
    };
  }
  ball.hidden = true;
  buildExperience(null, { shellOnly: true });
  show(0);
  hostInitPromise = bridgeCall('yearly.init')
    .then((init) => {
      hostInitDone = true;
      if (!init) return;
      if (init.year) hostYear = init.year;
      if (init.debug) {
        inAppDebug = true;
        ball.hidden = false;
        positionBall();
      }
      if (init.cached) {
        hostCachedReport = init.cached;
      } else if (!inFlightCollect) {
        // Prefetch while the user views the cover and enters a nickname.
        startHostCollect(false).catch(() => {});
      }
      if (init.pk) {
        if (typeof init.pk.status === 'string') pkStatus = init.pk.status;
        if (typeof init.pk.joined === 'boolean') joined = init.pk.joined;
      }
    })
    .catch(() => {
      hostInitDone = true;
    });
} else {
  const browserSource = previewMode === 'freshman' ? freshmanPreview()
    : previewMode === 'extra' || noFriend ? null : window.wrappedPreview;
  buildExperience(browserSource);
  if (freshman && !days.length) {
    $('main').replaceChildren(view);
    view.innerHTML = '<section><h2>还没找到秋季课表</h2><p>同步课表后，再来看看你的第一季。</p>' +
      button('重新加载', 'reload') + '</section>';
    view.querySelector('button').onclick = () => location.reload();
    ball.hidden = true;
  } else {
    ball.hidden = false;
    positionBall();
    if (freshman) applySources([]);
    show(0);
    if (location.hash === '#debug') debugPanel();
  }
}
// Defer remote webfont preloading until after initial load so CDN fonts
// never delay WebView first paint or onLoadStop.
const kickFontPreload = () => {
  setTimeout(() => {
    preloadFonts().then(() => {
      if ($('#poster')) poster();
    });
  }, 0);
};
if (document.readyState === 'complete') kickFontPreload();
else window.addEventListener('load', kickFontPreload, { once: true });
