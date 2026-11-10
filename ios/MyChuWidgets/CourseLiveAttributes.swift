import ActivityKit
import Foundation

/// Attributes for the pre-class / ongoing course Live Activity. Compiled into
/// both the Runner app (which requests, updates and ends the activity) and
/// the MyChuWidgets extension (which renders it).
@available(iOS 16.1, *)
struct CourseLiveAttributes: ActivityAttributes {
  struct ContentState: Codable, Hashable {
    var courseName: String
    var location: String
    /// Absolute instants. The UI derives the stage from real time, so a
    /// delayed content update never shows a stale stage (mirrors the Android
    /// principle: the native layer re-derives everything from real time).
    var startAt: Date
    var endAt: Date
    /// Advisory stage label ("即将上课" / "上课中"); corrected opportunistically
    /// by content updates, never trusted for timing.
    var phaseLabel: String
  }

  let eventId: String
}
