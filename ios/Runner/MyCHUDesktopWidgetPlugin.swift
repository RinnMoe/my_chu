import Flutter
import UIKit
import WidgetKit

/// 桌面课表小组件的宿主侧桥：接收 Dart 的 V1 快照并落入 App Group。
/// 与 Android `MainActivity.publishSnapshot` 行为对齐（同一校验、同一错误码）。
@objc class MyCHUDesktopWidgetPlugin: NSObject, FlutterPlugin {
  static let appGroupId = "group.moe.rinn.mychu"
  static let snapshotFileName = "desktop_widget_snapshot_v1.json"
  static let maxBytes = 2 * 1024 * 1024

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "mychu/desktop_widgets", binaryMessenger: registrar.messenger())
    let instance = MyCHUDesktopWidgetPlugin()
    registrar.addMethodCallDelegate(instance, channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "publishSnapshot" else {
      result(FlutterMethodNotImplemented)
      return
    }
    let arguments = call.arguments as? [String: Any]
    let snapshot = arguments?["snapshot"] as? String
    guard let snapshot, !snapshot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      result(FlutterError(code: "INVALID_SNAPSHOT", message: nil, details: nil))
      return
    }
    guard snapshot.utf8.count <= Self.maxBytes else {
      result(FlutterError(code: "INVALID_SNAPSHOT", message: nil, details: nil))
      return
    }
    // 与 Android 相同：写入前先校验今日视图能解析，坏快照不落盘。
    do {
      _ = try WidgetSnapshotParser.parseToday(snapshot, now: nil)
    } catch {
      result(FlutterError(code: "INVALID_SNAPSHOT", message: nil, details: nil))
      return
    }
    guard let container = FileManager.default.containerURL(
      forSecurityApplicationGroupIdentifier: Self.appGroupId)
    else {
      result(FlutterError(code: "WIDGET_UPDATE_FAILED", message: nil, details: nil))
      return
    }
    do {
      let url = container.appendingPathComponent(Self.snapshotFileName)
      try snapshot.data(using: .utf8)!.write(to: url, options: [.atomic])
      if #available(iOS 14.0, *) {
        WidgetCenter.shared.reloadAllTimelines()
      }
      result(nil)
    } catch {
      result(FlutterError(code: "WIDGET_UPDATE_FAILED", message: nil, details: nil))
    }
  }
}
