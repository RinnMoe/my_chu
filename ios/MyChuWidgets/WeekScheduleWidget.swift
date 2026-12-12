import SwiftUI
import WidgetKit

/// 周课表小组件。布局对照 Android `WeekScheduleWidget.kt`：
/// 标题行（周课表 + 第N周）、日期范围行、7 列课程网格（左侧节次列、
/// 当日列高亮、重叠课程块显示"＋N"）。
struct WeekEntry: TimelineEntry {
  let date: Date
  let data: WeekWidgetData
}

struct WeekProvider: TimelineProvider {
  func placeholder(in context: Context) -> WeekEntry {
    WeekEntry(date: Date(), data: WeekWidgetParser.placeholderWeek)
  }

  func getSnapshot(in context: Context, completion: @escaping (WeekEntry) -> Void) {
    completion(WeekEntry(date: Date(), data: WeekWidgetParser.readWeek()))
  }

  func getTimeline(in context: Context, completion: @escaping (Timeline<WeekEntry>) -> Void) {
    let now = Date()
    let data = WeekWidgetParser.readWeek(now: now)
    // 复刻 Android 调度：每日零点刷新（out-of-term 时不排，仅剩次日零点兜底）。
    let nextMidnight = East8.calendar.startOfDay(for: now.addingTimeInterval(86_400))
    let entries = [WeekEntry(date: now, data: data), WeekEntry(date: nextMidnight, data: WeekWidgetParser.readWeek(now: nextMidnight))]
    completion(Timeline(entries: entries, policy: .atEnd))
  }
}

enum WeekWidgetParser {
  static let placeholderWeek = WeekWidgetData(
    businessDate: WidgetSnapshotParser.businessDate(),
    weekStart: WidgetSnapshotParser.businessDate(),
    status: .ready, currentWeek: 9,
    days: [
      [WeekCourseBlock(startPeriod: 1, endPeriod: 2, courses: [placeholderCourse])],
      [], [], [], [], [], [],
    ])

  private static let placeholderCourse = WidgetCourse(
    courseName: "高等数学", location: "明远 1201", displayTime: "",
    startPeriod: 1, endPeriod: 2, startAt: nil, endAt: nil)

  static func readWeek(now: Date? = nil) -> WeekWidgetData {
    let moment = now ?? Date()
    guard let source = WidgetSnapshotStore.read() else {
      return WidgetSnapshotParser.unavailableWeek(moment)
    }
    return (try? WidgetSnapshotParser.parseWeek(source, now: moment))
      ?? WidgetSnapshotParser.unavailableWeek(moment)
  }
}

struct WeekScheduleWidget: Widget {
  var body: some WidgetConfiguration {
    StaticConfiguration(kind: "WeekScheduleWidget", provider: WeekProvider()) { entry in
      WeekEntryView(data: entry.data)
        .widgetURL(AppLaunchRouter.scheduleURL)
    }
    .configurationDisplayName("周课表")
    .description("查看本周完整课程安排")
    .supportedFamilies([.systemLarge])
  }
}

/// 课程块配色，与 Android `widget_course_0..5` 一致（浅色/深色两套）。
enum WidgetPalette {
  static let lightBackground: [String] = [
    "#FFDAD6", "#D3E4FF", "#D6E8CF", "#EADDFF", "#FFE0B2", "#BCEBE5",
  ]
  static let darkBackground: [String] = [
    "#73342F", "#284777", "#355032", "#51416D", "#684A26", "#235650",
  ]
  static let lightText = "#202124"
  static let darkText = "#F5F5F5"

  static func background(_ colorScheme: ColorScheme, index: Int) -> Color {
    Color(hex: (colorScheme == .dark ? darkBackground : lightBackground)[index % 6])
  }

  static func text(_ colorScheme: ColorScheme) -> Color {
    Color(hex: colorScheme == .dark ? darkText : lightText)
  }
}

struct WeekEntryView: View {
  @Environment(\.colorScheme) private var colorScheme
  let data: WeekWidgetData

  var body: some View {
    Group {
      switch data.status {
      case .ready:
        WeekGrid(data: data)
      case .signedOut:
        WidgetStatusView(title: "登录后显示今日课表")
      case .noSchedule:
        WidgetStatusView(title: "暂无课表，打开 MyCHU 获取")
      case .calendarUnavailable:
        WidgetStatusView(title: "课表日期信息暂不可用")
      case .outsideTerm:
        WidgetStatusView(title: "当前不在教学周")
      case .unavailable:
        WidgetStatusView(title: "打开 MyCHU 同步今日课表")
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .widgetBackground()
  }
}

private struct WeekGrid: View {
  @Environment(\.colorScheme) private var colorScheme
  let data: WeekWidgetData

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .firstTextBaseline) {
        Text("周课表")
          .font(.system(size: 16, weight: .bold))
          .foregroundColor(.primary)
        Spacer(minLength: 8)
        if let week = data.currentWeek {
          Text("第\(week)周")
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(.secondary)
        }
      }
      Text(dateRange)
        .font(.system(size: 11))
        .foregroundColor(.secondary)
      GeometryReader { proxy in
        let columns = gridGeometry(height: proxy.size.height)
        HStack(alignment: .top, spacing: 3) {
          periodColumn(height: proxy.size.height, rowHeight: columns.rowHeight)
          ForEach(0..<7, id: \.self) { index in
            dayColumn(index: index, rowHeight: columns.rowHeight, gapAfter: columns.gaps)
          }
        }
      }
    }
  }

  private var dateRange: String {
    let formatter = { (date: Date) -> String in
      let components = East8.calendar.dateComponents([.month, .day], from: date)
      return "\(components.month ?? 0)/\(components.day ?? 0)"
    }
    let end = East8.calendar.date(byAdding: .day, value: 6, to: data.weekStart) ?? data.weekStart
    return "\(formatter(data.weekStart))—\(formatter(end))"
  }

  /// 11 行节次网格：行高由剩余高度均分（下限 12），第 4/8 节后留空隙。
  private func gridGeometry(height: CGFloat) -> (rowHeight: CGFloat, gaps: [Int]) {
    let usable = max(height - 12, 0)
    let rowHeight = max(usable / 11, 12)
    return (rowHeight, [4, 8])
  }

  private func periodColumn(height: CGFloat, rowHeight: CGFloat) -> some View {
    VStack(spacing: 0) {
      ForEach(1...11, id: \.self) { period in
        Text("\(period)")
          .font(.system(size: 9))
          .foregroundColor(.secondary)
          .frame(width: 14, height: rowHeight)
        if period == 4 || period == 8 {
          Spacer(minLength: 4)
        }
      }
    }
    .frame(height: height, alignment: .top)
  }

  private func dayColumn(index: Int, rowHeight: CGFloat, gapAfter: [Int]) -> some View {
    let day = East8.calendar.date(byAdding: .day, value: index, to: data.weekStart) ?? data.weekStart
    let components = East8.calendar.dateComponents([.day], from: day)
    let isToday = data.businessDate == East8.calendar.startOfDay(for: day)
    return VStack(spacing: 3) {
      Text("\(weekdayName(index)) \(components.day ?? 0)号")
        .font(.system(size: 9, weight: isToday ? .bold : .regular))
        .foregroundColor(isToday ? .primary : .secondary)
        .frame(maxWidth: .infinity)
      ZStack(alignment: .topLeading) {
        ForEach(data.days[index]) { block in
          WeekCourseBlockView(
            block: block, rowHeight: rowHeight,
            topOffset: CGFloat(block.startPeriod - 1) * rowHeight
              + CGFloat(gapAfter.filter { $0 < block.startPeriod }.count) * 4)
        }
      }
      .frame(maxWidth: .infinity, alignment: .topLeading)
    }
  }

  private func weekdayName(_ index: Int) -> String {
    ["周一", "周二", "周三", "周四", "周五", "周六", "周日"][index]
  }
}

private struct WeekCourseBlockView: View {
  @Environment(\.colorScheme) private var colorScheme
  let block: WeekCourseBlock
  let rowHeight: CGFloat
  let topOffset: CGFloat

  var body: some View {
    let height = CGFloat(block.endPeriod - block.startPeriod + 1) * rowHeight
      + CGFloat(max(block.endPeriod - block.startPeriod, 0) / 4) * 4
      - 3
    VStack(alignment: .leading, spacing: 2) {
      Text(block.courses.first?.courseName ?? "")
        .font(.system(size: 9, weight: .semibold))
        .lineLimit(2)
        .foregroundColor(WidgetPalette.text(colorScheme))
      if block.courses.count > 1 {
        Text("＋\(block.courses.count - 1)")
          .font(.system(size: 8))
          .foregroundColor(WidgetPalette.text(colorScheme).opacity(0.8))
      }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 3)
    .padding(.vertical, 2)
    .frame(maxWidth: .infinity, minHeight: max(height, 12), alignment: .topLeading)
    .background(
      RoundedRectangle(cornerRadius: 4)
        .fill(WidgetPalette.background(colorScheme, index: WidgetSnapshotParser.colorIndex(of: block.courses.first?.courseName ?? ""))))
    .offset(y: topOffset)
  }
}
