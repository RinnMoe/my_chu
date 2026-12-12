import SwiftUI
import UIKit
import WidgetKit

/// 小组件与主 App 之间的共享约定。
enum AppLaunchRouter {
  /// 与 Android `ACTION_OPEN_WIDGET_TARGET` 等价：直接打开课表页。
  /// 由 SceneDelegate → MyCHUAppLaunchPlugin → AppLaunchService 消费。
  static let scheduleURL = URL(string: "mychu://app/feature.academic.schedule")!
}

/// App Group 快照读取（只读；写入方是主 App 的 MyCHUDesktopWidgetPlugin）。
enum WidgetSnapshotStore {
  static let appGroupId = "group.moe.rinn.mychu"
  static let maxBytes = 2 * 1024 * 1024

  static func read() -> String? {
    guard let container = FileManager.default.containerURL(
      forSecurityApplicationGroupIdentifier: appGroupId)
    else { return nil }
    let url = container.appendingPathComponent("desktop_widget_snapshot_v1.json")
    guard let data = try? Data(contentsOf: url), data.count <= maxBytes else { return nil }
    return String(data: data, encoding: .utf8)
  }
}

extension Color {
  /// `#RRGGBB` 解析（快照配色常量与 Android 资源同源）。
  init(hex: String) {
    var value: UInt64 = 0
    var text = hex
    if text.hasPrefix("#") { text.removeFirst() }
    Scanner(string: text).scanHexInt64(&value)
    self.init(
      red: Double((value >> 16) & 0xFF) / 255,
      green: Double((value >> 8) & 0xFF) / 255,
      blue: Double(value & 0xFF) / 255)
  }
}

/// 今日课程行左侧的强调色条（Android 用 Material 主色）。
enum WidgetAccent {
  static let color = Color(hex: "#6750A4")
}

extension View {
  /// iOS 17 要求小组件提供 containerBackground；沿用系统材质并保证深浅色适配。
  /// iOS 16 无此要求，退回普通 background（扩展部署目标 16.0）。
  @ViewBuilder
  func widgetBackground() -> some View {
    if #available(iOS 17.0, *) {
      containerBackground(for: .widget) {
        Color(uiColor: .systemBackground)
      }
    } else {
      background(Color(uiColor: .systemBackground))
    }
  }
}

@main
struct MyChuWidgetsBundle: WidgetBundle {
  var body: some Widget {
    TodayScheduleWidget()
    WeekScheduleWidget()
    // 课程实况依赖 ActivityKit（iOS 16.1+），16.0 仅有桌面小组件。
    if #available(iOS 16.1, *) {
      CourseLiveActivityWidget()
    }
  }
}
