import Foundation

/// 桌面课表小组件的数据层。
///
/// 与 Dart `DesktopWidgetSnapshotV1`、Android
/// `TodayScheduleSnapshotParser`/`WeekScheduleSnapshotParser` 严格对齐：
/// 固定 UTC+8 业务日、recentSchedule 优先于周课表、结束课程不再展示、
/// 周视图逐日解析并合并重叠节次、课程名哈希取色（复现 Kotlin `hashCode`）。
/// 本扩展不发起任何网络请求。
enum East8 {
  /// 业务时区：固定 UTC+8，不随设备时区变化。
  static let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
    return calendar
  }()
}

/// 与 Dart `DesktopWidgetScheduleStatus.name` 一致。
enum WidgetScheduleStatus: String {
  case signedOut
  case noSchedule
  case calendarUnavailable
  case ready
}

/// 今日小组件的展示状态（`unavailable` 表示快照缺失或损坏）。
enum TodayWidgetStatus: Equatable {
  case signedOut
  case noSchedule
  case calendarUnavailable
  case ready
  case unavailable
}

/// 一条课程展示行，对应 Android `TodayScheduleCourse`。
struct WidgetCourse: Identifiable, Equatable {
  let courseName: String
  let location: String
  let displayTime: String
  let startPeriod: Int
  let endPeriod: Int
  let startAt: Date?
  let endAt: Date?

  /// 与 Android 的 itemId 同源的稳定标识。
  var id: String {
    [courseName, location, String(startPeriod), String(endPeriod)].joined(separator: "|")
  }
}

struct TodayWidgetData: Equatable {
  /// 业务日零点（UTC+8）。
  let businessDate: Date
  let status: TodayWidgetStatus
  var courses: [WidgetCourse] = []
  var currentWeek: Int?
  /// 非 fresh 的 recentSchedule / 调休提示角标。
  var sourceLabel: String?
}

/// 周视图一格：同一时段的重叠课程合并后的块。
struct WeekCourseBlock: Identifiable, Equatable {
  let startPeriod: Int
  let endPeriod: Int
  let courses: [WidgetCourse]

  var id: String { courses.map(\.id).joined(separator: "+") }
}

enum WeekWidgetStatus: Equatable {
  case signedOut
  case noSchedule
  case calendarUnavailable
  case ready
  case unavailable
  case outsideTerm
}

struct WeekWidgetData: Equatable {
  let businessDate: Date
  let weekStart: Date
  let status: WeekWidgetStatus
  var currentWeek: Int?
  var days: [[WeekCourseBlock]] = Array(repeating: [], count: 7)
}

enum WidgetSnapshotError: Error {
  case unsupported
  case malformed
}

/// V1 快照解析器。任何字段不合法都抛错，由调用方回退到 unavailable。
enum WidgetSnapshotParser {
  static func businessDate(_ now: Date = Date()) -> Date {
    East8.calendar.startOfDay(for: now)
  }

  /// 今日视图。`academicOnly` 跳过 recentSchedule（周视图复用同一校验）；
  /// `now == nil` 保留已结束课程（周视图用法）。
  static func parseToday(
    _ source: String,
    now: Date? = Date(),
    academicOnly: Bool = false
  ) throws -> TodayWidgetData {
    guard let root = parseJSONObject(source) else { throw WidgetSnapshotError.malformed }
    let today = businessDate(now ?? Date())
    return try parseToday(root, businessDate: today, now: now, academicOnly: academicOnly)
  }

  /// 周视图：与 Android `WeekScheduleSnapshotParser.parse` 对齐。
  /// `now` 仅用于确定当前教学周与业务日。
  static func parseWeek(_ source: String, now: Date = Date()) throws -> WeekWidgetData {
    guard let root = parseJSONObject(source) else { return unavailableWeek(now) }
    guard let schedule = root["schedule"] as? [String: Any] else {
      return unavailableWeek(now)
    }
    let today = businessDate(now)
    let weekStart = East8.calendar.date(
      byAdding: .day, value: -(weekdayIndex(today) - 1), to: today)!
    func initial(_ status: WeekWidgetStatus) -> WeekWidgetData {
      WeekWidgetData(businessDate: today, weekStart: weekStart, status: status)
    }

    let rawStatus = schedule["status"] as? String ?? ""
    let status: WeekWidgetStatus = switch WidgetScheduleStatus(rawValue: rawStatus) {
    case .signedOut: .signedOut
    case .noSchedule: .noSchedule
    case .calendarUnavailable: .calendarUnavailable
    case .ready: .ready
    case nil: .unavailable
    }
    guard status == .ready else { return initial(status) }

    guard let semesterId = schedule["semesterId"] as? String, !semesterId.isBlank,
      let firstText = schedule["firstWeekStartDate"] as? String,
      let firstWeek = parseDay(firstText),
      let maxWeek = schedule["maxWeek"] as? Int, maxWeek >= 1
    else { return unavailableWeek(now) }
    guard weekdayIndex(firstWeek) == 1 else { throw WidgetSnapshotError.malformed }

    guard let daysSinceStart = East8.calendar.dateComponents(
      [.day], from: firstWeek, to: today
    ).day else { return unavailableWeek(now) }
    guard daysSinceStart >= 0, daysSinceStart < maxWeek * 7 else {
      return initial(.outsideTerm)
    }
    guard let occurrences = schedule["occurrences"] as? [[String: Any]] else {
      return unavailableWeek(now)
    }

    let weekEnd = East8.calendar.date(byAdding: .day, value: 6, to: weekStart)!
    var byDay: [Date: [WidgetCourse]] = [:]
    for occurrence in occurrences {
      guard let date = parseDay(occurrence["date"] as? String ?? "") else {
        throw WidgetSnapshotError.malformed
      }
      guard date >= weekStart, date <= weekEnd else { continue }
      // 逐日解析：completed 课程保留（now == nil）。
      if let course = try course(from: occurrence, businessDate: date, now: nil) {
        byDay[date, default: []].append(course)
      }
    }
    var result = initial(.ready)
    result.currentWeek = daysSinceStart / 7 + 1
    result.days = try (0..<7).map { offset in
      let day = East8.calendar.date(byAdding: .day, value: offset, to: weekStart)!
      let courses = byDay[day] ?? []
      let sorted = courses.sorted {
        if $0.startPeriod != $1.startPeriod { return $0.startPeriod < $1.startPeriod }
        if $0.endPeriod != $1.endPeriod { return $0.endPeriod < $1.endPeriod }
        return $0.courseName < $1.courseName
      }
      if sorted.contains(where: { $0.endPeriod > 11 }) {
        // 与 Android 一致：超出节次上限按解析失败处理（→ unavailable）。
        throw WidgetSnapshotError.malformed
      }
      return mergeOverlapping(sorted)
    }
    return result
  }

  /// 与 Android `mergeOverlapping` 一致：按节次合并重叠课程块。
  static func mergeOverlapping(_ courses: [WidgetCourse]) -> [WeekCourseBlock] {
    var result: [WeekCourseBlock] = []
    let sorted = courses.sorted {
      if $0.startPeriod != $1.startPeriod { return $0.startPeriod < $1.startPeriod }
      if $0.endPeriod != $1.endPeriod { return $0.endPeriod < $1.endPeriod }
      return $0.courseName < $1.courseName
    }
    for course in sorted {
      if let previous = result.last, course.startPeriod <= previous.endPeriod {
        result[result.count - 1] = WeekCourseBlock(
          startPeriod: previous.startPeriod,
          endPeriod: max(previous.endPeriod, course.endPeriod),
          courses: previous.courses + [course])
      } else {
        result.append(WeekCourseBlock(
          startPeriod: course.startPeriod,
          endPeriod: course.endPeriod,
          courses: [course]))
      }
    }
    return result
  }

  /// 复现 Kotlin `String.hashCode()`（UTF-16 逐单元 31 进制），保证两平台同色。
  static func colorIndex(of name: String) -> Int {
    var hash: Int32 = 0
    for unit in name.utf16 {
      hash = hash &* 31 &+ Int32(bitPattern: UInt32(unit))
    }
    return Int(hash & Int32.max) % 6
  }

  // MARK: - Today parsing

  private static func parseToday(
    _ root: [String: Any], businessDate today: Date,
    now: Date?, academicOnly: Bool
  ) throws -> TodayWidgetData {
    guard root["schemaVersion"] as? Int == 1,
      root["timezoneOffsetMinutes"] as? Int == 480
    else { throw WidgetSnapshotError.unsupported }
    guard let schedule = root["schedule"] as? [String: Any] else {
      throw WidgetSnapshotError.malformed
    }

    if !academicOnly, schedule["status"] as? String != WidgetScheduleStatus.signedOut.rawValue,
      root["recentSchedule"] != nil
    {
      if let recent = try parseRecent(root, today: today, now: now) {
        return recent
      }
      // recentSchedule 存在但不覆盖今天：回退周课表并给出调休提示。
    }

    guard let rawStatus = schedule["status"] as? String,
      let status = WidgetScheduleStatus(rawValue: rawStatus)
    else { throw WidgetSnapshotError.malformed }

    let mapped: TodayWidgetStatus = switch status {
    case .signedOut: .signedOut
    case .noSchedule: .noSchedule
    case .calendarUnavailable: .calendarUnavailable
    case .ready: .ready
    }
    guard mapped == .ready else {
      return TodayWidgetData(businessDate: today, status: mapped)
    }

    guard let semesterId = schedule["semesterId"] as? String, !semesterId.isBlank else {
      throw WidgetSnapshotError.malformed
    }
    var currentWeek: Int?
    if schedule["currentWeek"] != nil, !(schedule["currentWeek"] is NSNull) {
      guard let week = schedule["currentWeek"] as? Int, week > 0 else {
        throw WidgetSnapshotError.malformed
      }
      currentWeek = week
    }
    guard let occurrences = schedule["occurrences"] as? [[String: Any]] else {
      throw WidgetSnapshotError.malformed
    }

    var courses: [WidgetCourse] = []
    for occurrence in occurrences {
      guard let dateText = occurrence["date"] as? String,
        let date = parseDay(dateText)
      else { throw WidgetSnapshotError.malformed }
      guard date == today else { continue }
      if let course = try course(from: occurrence, businessDate: date, now: now) {
        courses.append(course)
      }
    }
    courses.sort {
      if $0.startPeriod != $1.startPeriod { return $0.startPeriod < $1.startPeriod }
      if $0.endPeriod != $1.endPeriod { return $0.endPeriod < $1.endPeriod }
      return $0.courseName < $1.courseName
    }
    let sourceLabel: String? =
      (!academicOnly && root["recentSchedule"] != nil)
      ? "课程可能未反映调休，打开更新" : nil
    return TodayWidgetData(
      businessDate: today, status: .ready, courses: courses,
      currentWeek: currentWeek, sourceLabel: sourceLabel)
  }

  /// 单条 occurrence → 展示行；nil 表示已结束被过滤。`now == nil` 保留全部。
  private static func course(
    from occurrence: [String: Any], businessDate date: Date, now: Date?
  ) throws -> WidgetCourse? {
    guard let name = (occurrence["courseName"] as? String)?.trimmed, !name.isEmpty,
      let startPeriod = occurrence["startPeriod"] as? Int,
      let endPeriod = occurrence["endPeriod"] as? Int,
      startPeriod >= 1, endPeriod >= startPeriod
    else { throw WidgetSnapshotError.malformed }

    let startTime = parseClock(occurrence["startTime"])
    let endTime = parseClock(occurrence["endTime"])
    // 结束时刻按业务日 + 时钟时间合成（UTC+8 固定偏移）。
    let endInstant: Date? = endTime.map { composeInstant(day: date, clock: $0) }
    if let now, let endInstant, endInstant <= now { return nil }

    let fallbackLabel: String = {
      let raw = (occurrence["periodLabel"] as? String)?.trimmed ?? ""
      return raw.isEmpty ? periodLabel(startPeriod, endPeriod) : raw
    }()
    return WidgetCourse(
      courseName: name,
      location: (occurrence["location"] as? String)?.trimmed ?? "",
      displayTime: startTime != nil && endTime != nil
        ? "\(startTime!)–\(endTime!)"
        : fallbackLabel,
      startPeriod: startPeriod,
      endPeriod: endPeriod,
      startAt: nil,
      endAt: endInstant)
  }

  /// recentSchedule（近 7 天精确时间窗）优先路径。
  /// 返回 nil 表示窗口不覆盖今天（调用方回退周课表）；字段不合法抛错。
  private static func parseRecent(
    _ root: [String: Any], today: Date, now: Date?
  ) throws -> TodayWidgetData? {
    guard let recent = root["recentSchedule"] as? [String: Any],
      let firstText = recent["startDate"] as? String,
      let lastText = recent["endDate"] as? String,
      let first = parseDay(firstText),
      let last = parseDay(lastText)
    else { throw WidgetSnapshotError.malformed }
    guard last == East8.calendar.date(byAdding: .day, value: 6, to: first) else {
      throw WidgetSnapshotError.malformed
    }
    guard today >= first, today <= last else { return nil }
    guard let fetchedText = recent["fetchedAt"] as? String,
      let fetched = parseInstant(fetchedText)
    else { throw WidgetSnapshotError.malformed }
    guard let rawCourses = recent["courses"] as? [[String: Any]] else {
      throw WidgetSnapshotError.malformed
    }
    var courses: [WidgetCourse] = []
    for item in rawCourses {
      guard let startText = item["start"] as? String, let start = parseInstant(startText),
        let endText = item["end"] as? String, let end = parseInstant(endText)
      else { throw WidgetSnapshotError.malformed }
      guard end > start else { throw WidgetSnapshotError.malformed }
      let day = East8.calendar.startOfDay(for: start)
      guard day >= first, day <= last else { throw WidgetSnapshotError.malformed }
      guard let name = (item["name"] as? String)?.trimmed, !name.isEmpty,
        let id = item["id"] as? String, !id.isBlank
      else { throw WidgetSnapshotError.malformed }
      guard day == today, now == nil || end > now! else { continue }
      courses.append(
        WidgetCourse(
          courseName: name,
          location: (item["location"] as? String)?.trimmed ?? "",
          // 有意偏差：iOS 用零填充 HH:mm（Kotlin LocalTime.toString().take(5)
          // 在上午会输出 "9:00"）。
          displayTime: "\(clockText(start))–\(clockText(end))",
          startPeriod: item["startPeriod"] as? Int ?? 0,
          endPeriod: item["endPeriod"] as? Int ?? 0,
          startAt: start,
          endAt: end
        ))
    }
    courses.sort { ($0.startAt ?? .distantPast) < ($1.startAt ?? .distantPast) }
    let fetchedDay = East8.calendar.startOfDay(for: fetched)
    let fresh = (recent["fresh"] as? Bool ?? false) && fetchedDay == today
    return TodayWidgetData(
      businessDate: today, status: .ready, courses: courses,
      sourceLabel: fresh ? nil : "课程待更新 · 打开更新")
  }

  // MARK: - Helpers

  static func unavailableToday(_ today: Date) -> TodayWidgetData {
    TodayWidgetData(businessDate: today, status: .unavailable)
  }

  static func unavailableWeek(_ now: Date = Date()) -> WeekWidgetData {
    let today = businessDate(now)
    let weekStart = East8.calendar.date(
      byAdding: .day, value: -(weekdayIndex(today) - 1), to: today)!
    return WeekWidgetData(businessDate: today, weekStart: weekStart, status: .unavailable)
  }

  /// 1 = 周一 ... 7 = 周日，与 java.time DayOfWeek 一致。
  private static func weekdayIndex(_ date: Date) -> Int {
    let weekday = East8.calendar.component(.weekday, from: date)
    return weekday == 1 ? 7 : weekday - 1
  }

  private static func parseJSONObject(_ source: String) -> [String: Any]? {
    guard let data = source.data(using: .utf8),
      let object = try? JSONSerialization.jsonObject(with: data),
      let dictionary = object as? [String: Any]
    else { return nil }
    return dictionary
  }

  private static func parseDay(_ text: String) -> Date? {
    let parts = text.split(separator: "-")
    guard parts.count == 3,
      let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2])
    else { return nil }
    return East8.calendar.date(from: DateComponents(year: year, month: month, day: day))
  }

  /// `HH:mm` 严格校验（与 Kotlin `timePattern` 一致）。
  private static func parseClock(_ value: Any?) -> String? {
    guard let text = value as? String, text.count == 5, text.matchesHHmm() else { return nil }
    return text
  }

  /// 业务日 + HH:mm（UTC+8）合成绝对时刻。
  private static func composeInstant(day: Date, clock: String) -> Date {
    let parts = clock.split(separator: ":")
    let hour = Int(parts.first ?? "0") ?? 0
    let minute = Int(parts.count > 1 ? parts[1] : "0") ?? 0
    return East8.calendar.date(byAdding: DateComponents(hour: hour, minute: minute), to: day)!
  }

  private static func parseInstant(_ text: String) -> Date? {
    if let date = InstantFormatter.fractional.date(from: text) { return date }
    return InstantFormatter.plain.date(from: text)
  }

  private static func clockText(_ date: Date) -> String {
    let components = East8.calendar.dateComponents([.hour, .minute], from: date)
    return String(format: "%02d:%02d", components.hour ?? 0, components.minute ?? 0)
  }

  private static func periodLabel(_ start: Int, _ end: Int) -> String {
    start == end ? "第\(start)节" : "第\(start)–\(end)节"
  }
}

private extension String {
  var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
  func matchesHHmm() -> Bool {
    guard count == 5 else { return false }
    let characters = Array(self)
    guard characters[2] == ":" else { return false }
    return [0, 1, 3, 4].allSatisfy { characters[$0].isNumber }
  }
}

/// Dart `toUtc().toIso8601String()` 带毫秒；两种格式都接受。
private enum InstantFormatter {
  static let fractional: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
  }()
  static let plain = ISO8601DateFormatter()
}
