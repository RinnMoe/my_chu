import Foundation

// Pure model and coordination state machine for the pre-class / ongoing
// course activity. Ported 1:1 from the Android implementation
// (android/app/src/main/kotlin/moe/rinn/mychu/courselive/) so both platforms
// derive the same stage from the same persisted plan. No UIKit, no ActivityKit:
// this file stays unit-testable in isolation.
//
// Times are absolute epoch milliseconds, matching the shared Dart contract
// (CourseLivePlanCourse.toPayload uses DateTime.millisecondsSinceEpoch).

// MARK: - Phases

enum CourseLivePhase: Equatable {
  case idle
  case pre
  case ongoing
  case ended
}

// MARK: - Codec helpers

/// Platform-channel and JSON values arrive as NSObject-based types; the parse
/// helpers below mirror Kotlin's optString/optLong semantics (lenient reads,
/// strict business validation afterwards).
enum CourseLiveCodec {
  static func trimmedString(_ value: Any?) -> String {
    guard let string = value as? String else { return "" }
    return string.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func int64(_ value: Any?, fallback: Int64) -> Int64 {
    if let number = value as? NSNumber { return number.int64Value }
    if let int = value as? Int { return Int64(int) }
    return fallback
  }

  static func bool(_ value: Any?, fallback: Bool) -> Bool {
    guard let bool = value as? Bool else { return fallback }
    return bool
  }

  private static let ownerRegex = try! NSRegularExpression(pattern: "^[a-f0-9]{48}$")

  /// 48 hex characters; Dart generates the owner with Random.secure().
  static func isOwner(_ value: String?) -> Bool {
    guard let value else { return false }
    let range = NSRange(value.startIndex..., in: value)
    return ownerRegex.firstMatch(in: value, range: range) != nil
  }
}

// MARK: - Plan model

/// One course block inside the persisted plan.
///
/// Display eligibility is derived from real time, never stored, so a delayed
/// or missed wake-up can always recover by recomputing from the current clock.
struct CourseLiveBlock: Equatable {
  let eventId: String
  let name: String
  let location: String
  let startAt: Int64
  let endAt: Int64
  let windowStart: Int64

  func phaseAt(_ now: Int64) -> CourseLivePhase {
    if now < windowStart { return .idle }
    if now < startAt { return .pre }
    if now < endAt { return .ongoing }
    return .ended
  }

  /// Returns nil for any block that cannot be displayed safely.
  static func parse(_ raw: [String: Any]?) -> CourseLiveBlock? {
    guard let raw else { return nil }
    let eventId = CourseLiveCodec.trimmedString(raw["eventId"])
    let name = CourseLiveCodec.trimmedString(raw["name"])
    guard !eventId.isEmpty, !name.isEmpty else { return nil }
    let startAt = CourseLiveCodec.int64(raw["startAt"], fallback: -1)
    let endAt = CourseLiveCodec.int64(raw["endAt"], fallback: -1)
    let windowStart = CourseLiveCodec.int64(raw["windowStart"], fallback: startAt)
    let windowEnd = CourseLiveCodec.int64(raw["windowEnd"], fallback: startAt)
    guard startAt > 0, endAt > startAt else { return nil }
    guard windowStart <= startAt else { return nil }
    // Accept both pre-only and whole-course v1 windows; execution uses the
    // authoritative start/end fields without changing ownership.
    guard windowEnd >= startAt, windowEnd == startAt || windowEnd >= endAt else {
      return nil
    }
    return CourseLiveBlock(
      eventId: eventId,
      name: name,
      location: CourseLiveCodec.trimmedString(raw["location"]),
      startAt: startAt,
      endAt: endAt,
      windowStart: windowStart)
  }
}

/// Persisted plan plus the account-generation fence. The store keeps the plan
/// minimal: no account, no credential, no full timetable.
struct CourseLivePlan: Equatable {
  static let version = 1

  let owner: String
  let generation: Int64
  let blocks: [CourseLiveBlock]

  /// A plan is accepted only when every course is usable. Dropping a malformed
  /// course would silently revoke or move an activity, so an unusable payload
  /// keeps whatever plan the device already has.
  static func parse(_ raw: [String: Any]?) -> CourseLivePlan? {
    guard let raw else { return nil }
    guard CourseLiveCodec.int64(raw["version"], fallback: 0) == Int64(version) else {
      return nil
    }
    let owner = CourseLiveCodec.trimmedString(raw["owner"])
    guard CourseLiveCodec.isOwner(owner) else { return nil }
    let generation = CourseLiveCodec.int64(raw["generation"], fallback: -1)
    guard generation >= 0 else { return nil }
    guard let courses = raw["courses"] as? [[String: Any]], !courses.isEmpty else {
      return nil
    }
    var blocks: [CourseLiveBlock] = []
    var seen = Set<String>()
    for course in courses {
      guard let block = CourseLiveBlock.parse(course) else { return nil }
      // distinctBy eventId keeps the first occurrence, like Kotlin.
      guard seen.insert(block.eventId).inserted else { continue }
      blocks.append(block)
    }
    return CourseLivePlan(owner: owner, generation: generation, blocks: blocks)
  }
}

// MARK: - Pure scheduling arithmetic

enum CourseLiveSchedule {
  /// Exact stage boundaries; progress checkpoints use a separate slot.
  static func nextChangeAt(_ block: CourseLiveBlock, now: Int64) -> Int64? {
    switch block.phaseAt(now) {
    case .idle: return block.windowStart
    case .pre: return block.startAt
    case .ongoing: return block.endAt
    case .ended: return nil
    }
  }

  static func selectBlock(
    _ blocks: [CourseLiveBlock],
    now: Int64,
    dismissed: (CourseLiveBlock) -> Bool
  ) -> CourseLiveBlock? {
    let displayable = blocks.filter { block in
      let phase = block.phaseAt(now)
      return (phase == .pre || phase == .ongoing) && !dismissed(block)
    }
    return displayable.min { a, b in
      let aOngoing = a.phaseAt(now) == .ongoing
      let bOngoing = b.phaseAt(now) == .ongoing
      if aOngoing != bOngoing { return aOngoing }
      if a.startAt != b.startAt { return a.startAt < b.startAt }
      if a.endAt != b.endAt { return a.endAt < b.endAt }
      return a.eventId < b.eventId
    }
  }
}

// MARK: - Display decision

/// One render of the current pre-class or ongoing course. The native layer
/// re-derives everything from real time, so a delayed wake-up never shows a
/// stale stage.
struct CourseLiveDisplay: Equatable {
  let eventId: String
  let name: String
  let location: String
  let startAt: Int64
  let endAt: Int64
  let phase: CourseLivePhase
  let progress: Int?
}

enum CourseLiveDecision: Equatable {
  case post(CourseLiveDisplay)
  case cancel
}

enum CourseLiveDisplayResolver {
  /// Pure display decision: which course, if any, belongs on the lock screen
  /// right now.
  ///
  /// A block only ever appears inside its own window. Once the window closes
  /// the content is cancelled, so late or repeated wake-ups can neither
  /// resurrect a finished course nor change what a dismissed one shows.
  static func decide(
    _ blocks: [CourseLiveBlock],
    now: Int64,
    dismissed: Set<String>
  ) -> CourseLiveDecision {
    guard
      let displayable = CourseLiveSchedule.selectBlock(
        blocks, now: now, dismissed: { dismissed.contains($0.eventId) })
    else { return .cancel }
    let phase = displayable.phaseAt(now)
    let progress: Int?
    if now >= displayable.startAt {
      let ratio =
        (Double(now - displayable.startAt)
        / Double(displayable.endAt - displayable.startAt)) * 100
      progress = min(100, max(0, Int(ratio)))
    } else {
      progress = nil
    }
    return .post(
      CourseLiveDisplay(
        eventId: displayable.eventId,
        name: displayable.name,
        location: displayable.location,
        startAt: displayable.startAt,
        endAt: displayable.endAt,
        phase: phase,
        progress: progress))
  }

  /// Exact wake-up for the next opening, start or end transition.
  static func nextBoundaryAt(
    _ blocks: [CourseLiveBlock],
    now: Int64,
    dismissed: Set<String>
  ) -> Int64? {
    blocks
      .filter { !dismissed.contains($0.eventId) }
      .compactMap { CourseLiveSchedule.nextChangeAt($0, now: now) }
      .min()
  }
}

// MARK: - Coordination state machine

/// Input snapshot of one coordination pass.
struct CourseLiveSession {
  var owner: String?
  var generation: Int64
  var blocks: [CourseLiveBlock]
  var dismissedUntil: [String: Int64]
  var shownEventId: String?
}

/// One render handed to the display layer.
struct CourseLiveRender: Equatable {
  let owner: String
  let generation: Int64
  let eventId: String
  let name: String
  let location: String
  /// Absolute epoch milliseconds the course starts.
  let startAt: Int64
  let phase: CourseLivePhase
  let progress: Int?
}

/// Everything the device layer must do after one coordination pass.
struct CourseLiveEffect: Equatable {
  /// An occurrence was dismissed in a previous pass; persisted ledger only.
  var prunedDismissals = false
  /// Render this course now.
  var post: CourseLiveRender?
  /// End the current instance before switching to a different course.
  var endFirst = false
  /// Remove any rendered instance.
  var cancelDisplay = false
  /// Forget the remembered occurrence (cancelled or ended).
  var forgetDisplay = false
  /// Next opening, start or end transition, held on a background wake-up.
  var nextBoundaryAt: Int64?
  /// A separate, non-exact progress refresh slot. iOS keeps the progress bar
  /// exact with system timer views and never arms this slot; the field is
  /// kept so the state machine stays byte-compatible with Android.
  var nextCheckpointAt: Int64?
}

enum CourseLiveCoordinator {
  /// Non-exact progress refresh grid (5 minutes), matching Android.
  static let progressGridMillis: Int64 = 5 * 60 * 1000
  /// After a manual end the occurrence stays dismissed for this window.
  static let dismissMillis: Int64 = 24 * 60 * 60 * 1000

  static func dismissUntil(_ now: Int64) -> Int64 {
    now + dismissMillis
  }

  static func coordinate(
    session: CourseLiveSession,
    now: Int64,
    canPost: Bool
  ) -> CourseLiveEffect {
    let activeDismissals = session.dismissedUntil.filter { $0.value > now }
    let pruned = activeDismissals.count != session.dismissedUntil.count
    guard let owner = session.owner, canPost else {
      // Nothing can be shown right now; the pass only removes leftovers.
      return CourseLiveEffect(
        prunedDismissals: pruned,
        cancelDisplay: true,
        forgetDisplay: true)
    }
    let dismissed = Set(activeDismissals.keys)
    let nextBoundary = CourseLiveDisplayResolver.nextBoundaryAt(
      session.blocks, now: now, dismissed: dismissed)
    switch CourseLiveDisplayResolver.decide(session.blocks, now: now, dismissed: dismissed) {
    case .post(let display):
      var checkpoint: Int64?
      if display.phase == .ongoing {
        let slot = (now / progressGridMillis + 1) * progressGridMillis
        if slot < display.endAt { checkpoint = slot }
      }
      return CourseLiveEffect(
        prunedDismissals: pruned,
        post: CourseLiveRender(
          owner: owner,
          generation: session.generation,
          eventId: display.eventId,
          name: display.name,
          location: display.location,
          startAt: display.startAt,
          phase: display.phase,
          progress: display.progress),
        // Another occurrence was on screen: the single instance must be
        // ended before the replacement is rendered.
        endFirst: session.shownEventId != nil && session.shownEventId != display.eventId,
        nextBoundaryAt: nextBoundary,
        nextCheckpointAt: checkpoint)
    case .cancel:
      return CourseLiveEffect(
        prunedDismissals: pruned,
        cancelDisplay: session.shownEventId != nil,
        forgetDisplay: session.shownEventId != nil,
        nextBoundaryAt: nextBoundary)
    }
  }
}
