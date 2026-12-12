import Flutter
import Foundation
import UIKit

/// Platform channel for the course activity. Port of
/// android/.../CourseLiveActivityChannel.kt, including the error-code
/// contract the shared Dart layer depends on:
/// INVALID_OWNER / INVALID_PLAN / COURSE_LIVE_FAILED.
final class MyCHUCourseLivePlugin: NSObject, FlutterPlugin {
  private static let channelName = "mychu/course_live_activity"

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(MyCHUCourseLivePlugin(), channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    // Mirrors the Kotlin try/catch around the whole dispatch.
    do {
      try dispatch(call, result: result)
    } catch {
      result(
        FlutterError(
          code: "COURSE_LIVE_FAILED",
          message: "课程实时动态操作失败",
          details: nil))
    }
  }

  private func dispatch(_ call: FlutterMethodCall, result: @escaping FlutterResult) throws {
    let engine = CourseLiveActivityEngine.shared
    let args = call.arguments as? [String: Any]

    switch call.method {
    case "startDeveloperTest":
      #if DEBUG
        let delayed = args?["delayed"] as? Bool ?? false
        let ongoing = args?["ongoing"] as? Bool ?? false
        result(try engine.startDeveloperTest(delayed: delayed, ongoing: ongoing))
      #else
        result(FlutterMethodNotImplemented)
      #endif
    case "stopDeveloperTest":
      #if DEBUG
        engine.stopDeveloperTest()
        result(nil)
      #else
        result(FlutterMethodNotImplemented)
      #endif
    case "status":
      // The notification-settings callback runs off-main; FlutterResult must
      // be invoked on the platform (main) thread.
      engine.status { payload in
        DispatchQueue.main.async { result(payload) }
      }
    // Lets the shared layer tell a re-attach from a lineage change: the same
    // owner keeps its plan and dismissal ledger across a process restart.
    case "activatedOwner":
      result(engine.activatedOwner())
    // The persisted plan, so a partial projection after a process restart can
    // merge against it instead of replacing it. JSON text, not codec values.
    case "plannedPayload":
      result(engine.plannedPayload())
    case "activate":
      guard let owner = args?["owner"] as? String, !owner.isEmpty else {
        result(
          FlutterError(
            code: "INVALID_OWNER", message: "课程实时动态归属无效", details: nil))
        return
      }
      result(Int(engine.activate(owner: owner)))
    case "deactivate":
      engine.deactivate()
      result(nil)
    case "replacePlan":
      guard let args, let owner = args["owner"] as? String, !owner.isEmpty,
        let generation = Self.int64Arg(args["generation"])
      else {
        result(
          FlutterError(
            code: "INVALID_PLAN", message: "课程实时动态计划无效", details: nil))
        return
      }
      engine.replacePlan(owner: owner, generation: generation, payload: args)
      result(nil)
    case "clearPlan":
      guard let args, let owner = args["owner"] as? String, !owner.isEmpty,
        let generation = Self.int64Arg(args["generation"])
      else {
        result(
          FlutterError(
            code: "INVALID_PLAN", message: "课程实时动态计划无效", details: nil))
        return
      }
      engine.clearPlan(owner: owner, generation: generation)
      result(nil)
    case "reschedule":
      engine.reschedule()
      result(nil)
    case "validateLaunch":
      // Missing or malformed launch payloads are a plain false, never an
      // error, matching the Android channel.
      guard let args else {
        result(false)
        return
      }
      result(
        engine.validateLaunch(
          owner: args["owner"] as? String,
          generation: Self.int64Arg(args["generation"]) ?? -1,
          eventId: args["eventId"] as? String))
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private static func int64Arg(_ value: Any?) -> Int64? {
    if let number = value as? NSNumber { return number.int64Value }
    if let int = value as? Int { return Int64(int) }
    return nil
  }
}
