import SwiftUI
import WidgetKit

/// 今日课表小组件。布局对照 Android `TodayScheduleWidget.kt`：
/// 头部"今天 · M月D日 周X（+ 第N周）"，每行课程含主色条、课程名、地点与时间。
struct TodayEntry: TimelineEntry {
  let date: Date
  let data: TodayWidgetData
}

struct TodayProvider: TimelineProvider {
  private static let snapshotFile = "desktop_widget_snapshot_v1.json"

  func placeholder(in context: Context) -> TodayEntry {
    TodayEntry(date: Date(), data: TodayWidgetParser.placeholderToday)
  }

  func getSnapshot(in context: Context, completion: @escaping (TodayEntry) -> Void) {
    completion(TodayEntry(date: Date(), data: TodayWidgetParser.readToday()))
  }

  func getTimeline(in context: Context, completion: @escaping (Timeline<TodayEntry>) -> Void) {
    let now = Date()
    let data = TodayWidgetParser.readToday(now: now)
    var refreshes: [Date] = [East8.calendar.startOfDay(for: now.addingTimeInterval(86_400))]
    if data.status == .ready {
      // 复刻 Android DesktopWidgetScheduler：下一节未结束课程结束时刷新。
      let upcoming = data.courses.compactMap(\.endAt).filter { $0 > now }
      if let earliest = upcoming.min() { refreshes.append(earliest) }
    }
    let entries = refreshes.map { TodayEntry(date: $0, data: TodayWidgetParser.readToday(now: $0)) }
    completion(Timeline(entries: entries, policy: .atEnd))
  }
}

enum TodayWidgetParser {
  static let placeholderToday = TodayWidgetData(
    businessDate: WidgetSnapshotParser.businessDate(), status: .ready,
    courses: [
      WidgetCourse(
        courseName: "高等数学", location: "明远 1201", displayTime: "08:00–09:40",
        startPeriod: 1, endPeriod: 2, startAt: nil, endAt: nil),
      WidgetCourse(
        courseName: "大学英语", location: "鸿远 2307", displayTime: "10:00–11:40",
        startPeriod: 3, endPeriod: 4, startAt: nil, endAt: nil),
    ], currentWeek: 9)

  static func readToday(now: Date? = nil) -> TodayWidgetData {
    let today = WidgetSnapshotParser.businessDate(now ?? Date())
    guard let source = WidgetSnapshotStore.read() else {
      return TodayWidgetData(businessDate: today, status: .unavailable)
    }
    return (try? WidgetSnapshotParser.parseToday(source, now: now))
      ?? TodayWidgetData(businessDate: today, status: .unavailable)
  }
}

struct TodayScheduleWidget: Widget {
  var body: some WidgetConfiguration {
    StaticConfiguration(kind: "TodayScheduleWidget", provider: TodayProvider()) { entry in
      TodayEntryView(data: entry.data)
        .widgetURL(AppLaunchRouter.scheduleURL)
    }
    .configurationDisplayName("今日课表")
    .description("查看当天的课程安排")
    .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
  }
}

struct TodayEntryView: View {
  let data: TodayWidgetData

  var body: some View {
    content
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .widgetBackground()
  }

  @ViewBuilder
  private var content: some View {
    switch data.status {
    case .ready:
      VStack(alignment: .leading, spacing: 8) {
        TodayHeader(data: data)
        if data.courses.isEmpty {
          Spacer(minLength: 0)
          Text("今天没有课程")
            .font(.system(size: 15, weight: .medium))
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
          Spacer(minLength: 0)
        } else {
          VStack(alignment: .leading, spacing: 6) {
            ForEach(data.courses.prefix(9)) { course in
              TodayCourseRow(course: course)
            }
          }
          if let label = data.sourceLabel {
            Spacer(minLength: 0)
            Text(label)
              .font(.system(size: 10))
              .foregroundColor(.secondary)
              .frame(maxWidth: .infinity, alignment: .trailing)
          } else {
            Spacer(minLength: 0)
          }
        }
      }
    case .signedOut:
      WidgetStatusView(title: "登录后显示今日课表")
    case .noSchedule:
      WidgetStatusView(title: "暂无课表，打开 MyCHU 获取")
    case .calendarUnavailable:
      WidgetStatusView(title: "课表日期信息暂不可用")
    case .unavailable:
      WidgetStatusView(title: "打开 MyCHU 同步今日课表")
    }
  }
}

private struct TodayHeader: View {
  let data: TodayWidgetData

  var body: some View {
    HStack(alignment: .firstTextBaseline) {
      Text(headerDate)
        .font(.system(size: 16, weight: .bold))
        .foregroundColor(.primary)
      Spacer(minLength: 8)
      if let week = data.currentWeek {
        Text("第\(week)周")
          .font(.system(size: 12, weight: .medium))
          .foregroundColor(.secondary)
      }
    }
  }

  private var headerDate: String {
    let components = East8.calendar.dateComponents([.month, .day, .weekday], from: data.businessDate)
    let weekdays = ["", "周日", "周一", "周二", "周三", "周四", "周五", "周六"]
    let weekday = weekdays[components.weekday ?? 1]
    return "今天 · \(components.month ?? 0)月\(components.day ?? 0)日 \(weekday)"
  }
}

private struct TodayCourseRow: View {
  let course: WidgetCourse

  var body: some View {
    HStack(alignment: .top, spacing: 8) {
      RoundedRectangle(cornerRadius: 1.5)
        .fill(WidgetAccent.color)
        .frame(width: 3)
      VStack(alignment: .leading, spacing: 2) {
        Text(course.courseName)
          .font(.system(size: 14, weight: .semibold))
          .foregroundColor(.primary)
          .lineLimit(1)
        VStack(alignment: .leading, spacing: 1) {
          if !course.location.isEmpty {
            Text(course.location)
              .font(.system(size: 11))
              .foregroundColor(.secondary)
              .lineLimit(1)
          }
          Text(course.displayTime)
            .font(.system(size: 11))
            .foregroundColor(.secondary)
            .lineLimit(1)
        }
      }
      Spacer(minLength: 0)
    }
  }
}

struct WidgetStatusView: View {
  let title: String

  var body: some View {
    VStack(spacing: 0) {
      Spacer(minLength: 0)
      Text(title)
        .font(.system(size: 13, weight: .medium))
        .foregroundColor(.secondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
      Spacer(minLength: 0)
    }
  }
}
