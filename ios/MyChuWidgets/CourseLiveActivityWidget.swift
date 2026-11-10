import ActivityKit
import SwiftUI
import WidgetKit

/// Live Activity UI for the pre-class / ongoing course. Port of the
/// Android ongoing notification: one stage at a time, stage and progress
/// derived from real time by system timer views, so content never goes stale.
@available(iOS 16.1, *)
struct CourseLiveActivityWidget: Widget {
  /// Tapping the activity opens the schedule feature (Android opens
  /// feature.academic.schedule through the launch payload; iOS uses the
  /// deep link the app's URL router already understands).
  private static let tapURL = URL(string: "mychu://app/feature.academic.schedule")!

  var body: some WidgetConfiguration {
    ActivityConfiguration(for: CourseLiveAttributes.self) { context in
      // Lock screen / notch presentation.
      LockScreenView(context: context)
        .widgetURL(Self.tapURL)
    } dynamicIsland: { context in
      DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          Image(systemName: context.state.phaseLabel == "上课中"
            ? "book.fill" : "clock.badge.checkmark")
            .font(.system(size: 22, weight: .semibold))
            .foregroundStyle(.tint)
        }
        DynamicIslandExpandedRegion(.trailing) {
          TimeRangeText(
            start: context.state.startAt, end: context.state.endAt,
            isOngoing: context.state.phaseLabel == "上课中")
            .font(.caption2)
            .monospacedDigit()
            .multilineTextAlignment(.trailing)
        }
        DynamicIslandExpandedRegion(.center) {
          Text(context.state.courseName)
            .font(.headline)
            .lineLimit(1)
        }
        DynamicIslandExpandedRegion(.bottom) {
          CourseProgressView(context: context)
        }
      } compactLeading: {
        Image(systemName: context.state.phaseLabel == "上课中"
          ? "book.fill" : "clock.badge.checkmark")
          .foregroundStyle(.tint)
      } compactTrailing: {
        if context.state.phaseLabel == "上课中" {
          // Countdown to the end of the ongoing course.
          Text(context.state.endAt, style: .timer)
            .font(.caption2)
            .monospacedDigit()
            .frame(maxWidth: 44)
        } else {
          // Countdown to the start of the upcoming course.
          Text(context.state.startAt, style: .timer)
            .font(.caption2)
            .monospacedDigit()
            .frame(maxWidth: 44)
        }
      } minimal: {
        Image(systemName: "book.fill").foregroundStyle(.tint)
      }
      .widgetURL(Self.tapURL)
    }
  }
}

@available(iOS 16.1, *)
private struct LockScreenView: View {
  let context: ActivityViewContext<CourseLiveAttributes>

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        Image(systemName: context.state.phaseLabel == "上课中"
          ? "book.fill" : "clock.badge.checkmark")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(.tint)
        Text(context.state.phaseLabel)
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        Spacer()
        Text(context.state.location)
          .font(.caption.weight(.medium))
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      Text(context.state.courseName)
        .font(.headline)
        .lineLimit(1)
      CourseProgressView(context: context)
    }
    .padding()
  }
}

/// Progress with a system timer view: exact even when the app process is
/// gone (the Android notification re-derives progress from real time; on
/// iOS the system does it).
@available(iOS 16.1, *)
private struct CourseProgressView: View {
  let context: ActivityViewContext<CourseLiveAttributes>

  var body: some View {
    if context.state.phaseLabel == "上课中"
      && context.state.endAt > context.state.startAt
    {
      VStack(alignment: .leading, spacing: 2) {
        // The bar itself is driven by the system from real time, so it stays
        // exact even when the app process is gone (Android re-derives the
        // same way).
        ProgressView(
          timerInterval: context.state.startAt...context.state.endAt,
          countsDown: false
        )
        .progressViewStyle(.linear)
        .tint(.accentColor)
        HStack(spacing: 6) {
          Text("上课中")
          Spacer()
          Text(context.state.endAt, style: .timer)
            .monospacedDigit()
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
      }
    } else {
      HStack(spacing: 4) {
        Image(systemName: "clock")
          .font(.caption2)
        TimeRangeText(
          start: context.state.startAt, end: context.state.endAt,
          isOngoing: false)
          .font(.caption2)
          .monospacedDigit()
      }
      .foregroundStyle(.secondary)
    }
  }
}

@available(iOS 16.1, *)
private struct TimeRangeText: View {
  let start: Date
  let end: Date
  let isOngoing: Bool

  var body: some View {
    // "即将上课 · 14:00" before class, "14:00 – 15:40" while ongoing.
    if isOngoing {
      Text("\(start.formatted(.dateTime.hour().minute())) – \(end.formatted(.dateTime.hour().minute()))")
    } else {
      Text("即将上课 · \(start.formatted(.dateTime.hour().minute()))")
    }
  }
}
