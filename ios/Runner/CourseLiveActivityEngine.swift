import ActivityKit
import BackgroundTasks
import Foundation
import UIKit
import UserNotifications

/// Native coordinator for the pre-class and ongoing course activity on iOS.
///
/// Port of CourseLiveStore.kt + CourseLiveEngine.kt. It persists a minimal
/// plan, derives the visible stage from real time, shows at most one Live
/// Activity and arms a background wake-up for the next phase boundary. It
/// never starts a Flutter engine, never touches the campus network and never
/// holds an account or a credential.
///
/// Threading: every public method is main-thread confined. The platform-channel
/// handler already runs on the main thread; the background task handler hops
/// to main before re-coordinating. Store access stays behind `NSLock` anyway
/// so query helpers stay safe if a future caller slips off main. Internal
/// `_locked` variants expect the caller to hold the lock.
final class CourseLiveActivityEngine {
  static let shared = CourseLiveActivityEngine()

  /// Opportunistic boundary wake-up. iOS has no exact alarms for third-party
  /// apps; the Live Activity UI keeps stage and progress exact with system
  /// timer views, and this task only re-coordinates at the next opportunity.
  static let boundaryTaskIdentifier = "moe.rinn.mychu.courseLive.boundary"

  // Store keys (Android SharedPreferences live in a dedicated file; iOS
  // namespaces them inside the standard defaults instead).
  private static let keyOwner = "course_live.owner"
  private static let keyGeneration = "course_live.generation"
  private static let keyPlan = "course_live.plan"
  private static let keyLedger = "course_live.dismissed"
  private static let keyDisplayed = "course_live.displayed_event"
  private static let keyDisplayedAt = "course_live.displayed_at"

  private static let lock = NSLock()
  private let defaults: UserDefaults

  private init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
  }

  private static func currentTime() -> Int64 {
    Int64(Date().timeIntervalSince1970 * 1000)
  }

  private static func date(fromMillis millis: Int64) -> Date {
    Date(timeIntervalSince1970: Double(millis) / 1000)
  }

  private static func assertMainThread() {
    assert(Thread.isMainThread, "CourseLiveActivityEngine must run on the main thread")
  }

  // MARK: - Store (CourseLiveStore.kt port)

  private struct Bound {
    let owner: String
    let generation: Int64
  }

  private func boundLocked() -> Bound? {
    guard let owner = defaults.string(forKey: Self.keyOwner),
      CourseLiveCodec.isOwner(owner)
    else { return nil }
    return Bound(owner: owner, generation: Int64(defaults.integer(forKey: Self.keyGeneration)))
  }

  private func matchesLocked(owner: String?, generation: Int64) -> Bool {
    guard let owner, owner == defaults.string(forKey: Self.keyOwner) else { return false }
    return generation == Int64(defaults.integer(forKey: Self.keyGeneration))
  }

  /// Rebinding to a different owner clears every previous record; re-attaching
  /// the same owner keeps the persisted plan and the dismissal ledger, so an
  /// offline start or a reopened app neither drops a pending reservation nor
  /// resurrects a course the user already ended.
  private func activateStoreLocked(owner: String) -> Int64 {
    let previous = defaults.string(forKey: Self.keyOwner)
    let generation = Int64(defaults.integer(forKey: Self.keyGeneration)) + 1
    defaults.set(owner, forKey: Self.keyOwner)
    defaults.set(generation, forKey: Self.keyGeneration)
    if previous != owner {
      defaults.removeObject(forKey: Self.keyPlan)
      defaults.removeObject(forKey: Self.keyLedger)
    }
    return generation
  }

  /// Invalidates the current generation, then drops plan, ledger and posted
  /// state. Only the monotonic generation survives.
  private func deactivateStoreLocked() {
    let generation = Int64(defaults.integer(forKey: Self.keyGeneration)) + 1
    for key in [Self.keyOwner, Self.keyPlan, Self.keyLedger, Self.keyDisplayed, Self.keyDisplayedAt] {
      defaults.removeObject(forKey: key)
    }
    defaults.set(generation, forKey: Self.keyGeneration)
  }

  private func writePlanLocked(_ payload: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: payload),
      let json = String(data: data, encoding: .utf8)
    else { return }
    defaults.set(json, forKey: Self.keyPlan)
  }

  private func clearPlanStoreLocked() {
    defaults.removeObject(forKey: Self.keyPlan)
  }

  private func readPlanLocked() -> CourseLivePlan? {
    guard let raw = defaults.string(forKey: Self.keyPlan),
      let data = raw.data(using: .utf8),
      let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    else { return nil }
    return CourseLivePlan.parse(json)
  }

  /// The persisted plan exactly as it was stored, as a JSON string. Native
  /// persistence is JSON text rather than codec values, mirroring Android.
  private func rawPlanLocked() -> String? {
    defaults.string(forKey: Self.keyPlan)
  }

  private func ledgerLocked() -> [String: Int64] {
    guard let raw = defaults.string(forKey: Self.keyLedger),
      let data = raw.data(using: .utf8),
      let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: NSNumber]
    else { return [:] }
    var ledger: [String: Int64] = [:]
    for (key, value) in json {
      ledger[key] = value.int64Value
    }
    return ledger
  }

  private func dismissLocked(_ eventId: String, until: Int64) {
    var ledger = ledgerLocked()
    ledger[eventId] = until
    persistLedgerLocked(ledger)
  }

  private func persistLedgerLocked(_ ledger: [String: Int64]) {
    guard let data = try? JSONSerialization.data(withJSONObject: ledger),
      let json = String(data: data, encoding: .utf8)
    else { return }
    defaults.set(json, forKey: Self.keyLedger)
  }

  /// Ledger entries expire with the occurrence they de-duplicate.
  private func pruneLedgerLocked(_ now: Int64) {
    persistLedgerLocked(ledgerLocked().filter { $0.value > now })
  }

  private struct RememberedDisplay {
    let eventId: String
    let at: Int64
  }

  /// Last displayed occurrence, for dismissal reconciliation and diagnostics.
  private func rememberedDisplayLocked() -> RememberedDisplay? {
    guard let eventId = defaults.string(forKey: Self.keyDisplayed), !eventId.isEmpty
    else { return nil }
    return RememberedDisplay(
      eventId: eventId, at: Int64(defaults.integer(forKey: Self.keyDisplayedAt)))
  }

  private func rememberDisplayLocked(_ eventId: String, at: Int64) {
    defaults.set(eventId, forKey: Self.keyDisplayed)
    defaults.set(at, forKey: Self.keyDisplayedAt)
  }

  private func forgetDisplayLocked() {
    defaults.removeObject(forKey: Self.keyDisplayed)
    defaults.removeObject(forKey: Self.keyDisplayedAt)
  }

  // MARK: - Engine memory

  private var memoryOwner: String?
  private var memoryGeneration: Int64 = 0
  private var memoryBlocks: [CourseLiveBlock] = []
  private var memoryDismissals: [String: Int64] = [:]
  private var memoryShown: String?

  // MARK: - Queries

  /// Owner currently bound in native storage, or null.
  func activatedOwner() -> String? {
    Self.lock.lock()
    defer { Self.lock.unlock() }
    return boundLocked()?.owner
  }

  func plannedPayload() -> String? {
    Self.lock.lock()
    defer { Self.lock.unlock() }
    return rawPlanLocked()
  }

  func validateLaunch(owner: String?, generation: Int64, eventId: String?) -> Bool {
    guard let owner, let eventId, !eventId.isEmpty else { return false }
    Self.lock.lock()
    defer { Self.lock.unlock() }
    guard matchesLocked(owner: owner, generation: generation) else { return false }
    guard let plan = readPlanLocked() else { return false }
    guard let block = plan.blocks.first(where: { $0.eventId == eventId }) else {
      return false
    }
    let now = Self.currentTime()
    guard now >= block.windowStart, now < block.endAt else { return false }
    return rememberedDisplayLocked()?.eventId == eventId
  }

  /// What the device can actually do, reported per capability.
  ///
  /// - notifications: notification authorization, or the Live Activities
  ///   switch being on — either one lets the course appear somewhere.
  /// - exact: iOS stages boundaries through system-managed background
  ///   wake-ups; there is no user-visible exact-alarm permission to grant.
  /// - promoted: Live Activities are the promoted display tier (lock screen +
  ///   Dynamic Island); unavailable below iOS 16.2 or when the user disabled
  ///   Live Activities for this app.
  func status(completion: @escaping ([String: Any]) -> Void) {
    let promoted = Self.liveActivitiesEnabled()
    UNUserNotificationCenter.current().getNotificationSettings { settings in
      let granted: Bool
      switch settings.authorizationStatus {
      case .authorized, .provisional, .ephemeral:
        granted = true
      default:
        granted = false
      }
      completion([
        "notifications": granted || promoted,
        "exact": true,
        "promoted": promoted,
      ])
    }
  }

  static func liveActivitiesEnabled() -> Bool {
    guard #available(iOS 16.2, *) else { return false }
    return ActivityAuthorizationInfo().areActivitiesEnabled
  }

  static var activityKitAvailable: Bool {
    if #available(iOS 16.2, *) { return true }
    return false
  }

  // MARK: - Plan lifecycle

  /// Binds a new ownership lineage and stores the plan. A different owner or
  /// generation always invalidates whatever was displayed before.
  @discardableResult
  func activate(owner: String) -> Int64 {
    Self.assertMainThread()
    Self.lock.lock()
    defer { Self.lock.unlock() }
    let previous = defaults.string(forKey: Self.keyOwner)
    let generation = activateStoreLocked(owner: owner)
    // The previous lineage's occurrence must never enter the incoming
    // account's dismissal ledger, or the same course would be suppressed
    // for the new account as well.
    endDisplayLocked(dismissOccurrence: false)
    memoryOwner = owner
    memoryGeneration = generation
    memoryBlocks = []
    memoryDismissals = ledgerLocked()
    memoryShown = nil
    if let previous, previous != owner {
      forgetDisplayLocked()
    }
    return generation
  }

  func deactivate() {
    Self.assertMainThread()
    Self.lock.lock()
    defer { Self.lock.unlock() }
    deactivateLocked()
  }

  private func deactivateLocked() {
    clearDisplayLocked()
    cancelBoundaryRequest()
    deactivateStoreLocked()
    memoryOwner = nil
    memoryGeneration = 0
    memoryBlocks = []
    memoryDismissals = [:]
    memoryShown = nil
  }

  func replacePlan(owner: String, generation: Int64, payload: [String: Any]) {
    Self.assertMainThread()
    Self.lock.lock()
    defer { Self.lock.unlock() }
    replacePlanLocked(owner: owner, generation: generation, payload: payload)
  }

  private func replacePlanLocked(owner: String, generation: Int64, payload: [String: Any]) {
    guard matchesLocked(owner: owner, generation: generation) else { return }
    guard let plan = CourseLivePlan.parse(payload),
      plan.owner == owner, plan.generation == generation
    else { return }
    writePlanLocked(payload)
    memoryOwner = owner
    memoryGeneration = generation
    memoryBlocks = plan.blocks
    memoryDismissals = ledgerLocked()
    memoryShown = rememberedDisplayLocked()?.eventId
    // A replacement plan must not leave a previous occurrence on screen.
    if let shown = memoryShown, !plan.blocks.contains(where: { $0.eventId == shown }) {
      endDisplayLocked(dismissOccurrence: true)
      memoryShown = nil
    }
    coordinateLocked(now: Self.currentTime())
  }

  /// Confirmed empty projection. Only this path revokes the plan; an
  /// unavailable or expired source keeps the unexpired native plan.
  func clearPlan(owner: String, generation: Int64) {
    Self.assertMainThread()
    Self.lock.lock()
    defer { Self.lock.unlock() }
    guard matchesLocked(owner: owner, generation: generation) else { return }
    clearPlanStoreLocked()
    memoryBlocks = []
    // Reset the remembered occurrence before ending the display so the removal
    // itself cannot enter the dismissal ledger (Kotlin clears memoryShown
    // first for the same reason).
    memoryShown = nil
    endDisplayLocked(dismissOccurrence: false)
    forgetDisplayLocked()
    cancelBoundaryRequest()
  }

  /// Re-coordinates from persisted state. Used by every local trigger
  /// (background wake-up, foreground refresh, channel reschedule).
  func reschedule() {
    Self.assertMainThread()
    Self.lock.lock()
    defer { Self.lock.unlock() }
    rescheduleLocked()
  }

  private func rescheduleLocked() {
    let now = Self.currentTime()
    guard let bound = boundLocked() else {
      clearDisplayLocked()
      cancelBoundaryRequest()
      memoryOwner = nil
      memoryGeneration = 0
      memoryBlocks = []
      memoryDismissals = [:]
      memoryShown = nil
      return
    }
    let plan = readPlanLocked()
    memoryOwner = bound.owner
    memoryGeneration = bound.generation
    memoryBlocks = plan?.blocks ?? []
    memoryDismissals = ledgerLocked()
    memoryShown = rememberedDisplayLocked()?.eventId
    reconcileDisplayLocked(now: now)
    memoryDismissals = ledgerLocked()
    coordinateLocked(now: now)
  }

  // MARK: - Dismissal reconciliation

  /// Android learns about a user dismissal from the notification delete
  /// intent; Live Activities offer no such callback. Every pass therefore
  /// reconciles the remembered occurrence against the live activity list: a
  /// remembered occurrence that is gone before its end time was removed by
  /// the user (dismissed for 24 hours) — unless the device rebooted in the
  /// meantime, which also removes every Live Activity and must not count as
  /// a dismissal (boot time later than the display moment).
  private func reconcileDisplayLocked(now: Int64) {
    guard #available(iOS 16.2, *) else {
      if memoryShown != nil { forgetDisplayLocked(); memoryShown = nil }
      return
    }
    guard let remembered = rememberedDisplayLocked() else { return }
    let active = Activity<CourseLiveAttributes>.activities
    if active.contains(where: { $0.attributes.eventId == remembered.eventId }) {
      return
    }
    let endAt = memoryBlocks.first(where: { $0.eventId == remembered.eventId })?.endAt
    if let endAt, now < endAt {
      let bootEpochSeconds = Date().timeIntervalSince1970
        - ProcessInfo.processInfo.systemUptime
      if Int64(bootEpochSeconds * 1000) <= remembered.at {
        dismissLocked(
          remembered.eventId, until: CourseLiveCoordinator.dismissUntil(now))
      }
    }
    forgetDisplayLocked()
    memoryShown = nil
  }

  // MARK: - Display

  /// Ends the current display. The dismissal is persisted before the instance
  /// is removed, so a later wake-up cannot bring the same occurrence back.
  private func endDisplayLocked(dismissOccurrence: Bool) {
    let now = Self.currentTime()
    let resolved = memoryShown
    if dismissOccurrence, memoryOwner != nil, let resolved, !resolved.isEmpty {
      dismissLocked(resolved, until: CourseLiveCoordinator.dismissUntil(now))
      memoryDismissals = ledgerLocked()
    }
    endAllActivities()
    memoryShown = nil
    forgetDisplayLocked()
  }

  /// Removes any rendered instance and forgets the remembered occurrence.
  private func clearDisplayLocked() {
    endAllActivities()
    memoryShown = nil
    forgetDisplayLocked()
  }

  private func coordinateLocked(now: Int64) {
    let session = CourseLiveSession(
      owner: memoryOwner,
      generation: memoryGeneration,
      blocks: memoryBlocks,
      dismissedUntil: memoryDismissals,
      shownEventId: memoryShown)
    let canPost = Self.liveActivitiesEnabled()
    let effect = CourseLiveCoordinator.coordinate(
      session: session, now: now, canPost: canPost)
    applyLocked(effect, now: now)
  }

  private func applyLocked(_ effect: CourseLiveEffect, now: Int64) {
    if effect.prunedDismissals {
      pruneLedgerLocked(now)
      memoryDismissals = ledgerLocked()
    }
    if effect.endFirst || effect.cancelDisplay {
      // Remove the rendered instance only; a programmatic cancel is not a
      // user dismissal and must not enter the ledger.
      endAllActivities()
    }
    if let post = effect.post {
      if render(post) {
        rememberDisplayLocked(post.eventId, at: now)
        memoryShown = post.eventId
      } else {
        endAllActivities()
        forgetDisplayLocked()
        memoryShown = nil
      }
    } else if effect.forgetDisplay, memoryShown != nil {
      forgetDisplayLocked()
      memoryShown = nil
    }
    if let boundary = effect.nextBoundaryAt {
      submitBoundaryRequest(after: boundary, now: now)
    } else {
      cancelBoundaryRequest()
    }
  }

  /// Renders or updates the Live Activity for one course occurrence.
  /// Returns false when nothing can be shown (feature disabled, system
  /// refusal), mirroring Android's render() Boolean contract.
  private func render(_ post: CourseLiveRender) -> Bool {
    guard #available(iOS 16.2, *) else { return false }
    guard ActivityAuthorizationInfo().areActivitiesEnabled else { return false }
    // The render payload carries the start; the end comes from the block
    // the coordinator selected (same source Android's timeoutMillis uses).
    guard let endAt = memoryBlocks.first(where: { $0.eventId == post.eventId })?.endAt
    else { return false }
    let state = CourseLiveAttributes.ContentState(
      courseName: post.name,
      location: post.location,
      startAt: Self.date(fromMillis: post.startAt),
      endAt: Self.date(fromMillis: endAt),
      // Advisory stage label, corrected opportunistically by content updates;
      // the timer views keep the stage exact regardless.
      phaseLabel: post.phase == .ongoing ? "上课中" : "即将上课")
    let content = ActivityContent(
      state: state,
      // Expired content never lingers as fresh.
      staleDate: Self.date(fromMillis: endAt))
    do {
      if let existing = Activity<CourseLiveAttributes>.activities.first(
        where: { $0.attributes.eventId == post.eventId })
      {
        Task { await existing.update(content) }
        return true
      }
      _ = try Activity.request(
        attributes: CourseLiveAttributes(eventId: post.eventId),
        content: content,
        pushType: nil)
      return true
    } catch {
      return false
    }
  }

  /// Ends every course Live Activity this app owns.
  private func endAllActivities() {
    guard #available(iOS 16.2, *) else { return }
    for activity in Activity<CourseLiveAttributes>.activities {
      Task { await activity.end(nil, dismissalPolicy: .immediate) }
    }
  }

  // MARK: - Background wake-up (CourseLiveSchedule.kt boundary alarm port)

  /// Must run before the app finishes launching (BGTaskScheduler requirement).
  func registerBoundaryTask() {
    BGTaskScheduler.shared.register(
      forTaskWithIdentifier: Self.boundaryTaskIdentifier,
      using: nil
    ) { task in
      guard let processing = task as? BGProcessingTask else {
        task.setTaskCompleted(success: false)
        return
      }
      CourseLiveActivityEngine.shared.handleBoundaryTask(processing)
    }
  }

  private func handleBoundaryTask(_ task: BGProcessingTask) {
    var finished = false
    let finish: (Bool) -> Void = { success in
      guard !finished else { return }
      finished = true
      task.setTaskCompleted(success: success)
    }
    task.expirationHandler = { finish(false) }
    DispatchQueue.main.async { [weak self] in
      guard let self else {
        finish(true)
        return
      }
      // Re-coordinates and re-arms the next boundary via applyLocked.
      self.reschedule()
      finish(true)
    }
  }

  private func submitBoundaryRequest(after boundary: Int64, now: Int64) {
    guard boundary > now else { return }
    let request = BGProcessingTaskRequest(identifier: Self.boundaryTaskIdentifier)
    request.earliestBeginDate = Self.date(fromMillis: boundary)
    // Submitted on every pass; the system replaces the previous request.
    try? BGTaskScheduler.shared.submit(request)
  }

  private func cancelBoundaryRequest() {
    BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.boundaryTaskIdentifier)
  }

  // MARK: - Debug fixture (CourseLiveDeveloperTest.kt port)

  #if DEBUG
    private static let backupSuite = "mychu_course_live_developer_backup"

    /// Local Debug fixture. The original native session is durably saved
    /// before replacement.
    func startDeveloperTest(delayed: Bool, ongoing: Bool) throws -> [String: Int64] {
      Self.assertMainThread()
      Self.lock.lock()
      defer { Self.lock.unlock() }
      stopDeveloperTestLocked(reschedule: true)
      let backup = UserDefaults(suiteName: Self.backupSuite)
      let snapshot = snapshotLocked()
      if let data = try? JSONSerialization.data(withJSONObject: snapshot),
        let json = String(data: data, encoding: .utf8)
      {
        backup?.set(json, forKey: "snapshot")
      }
      do {
        let owner = String(repeating: "d", count: 48)
        let generation = activateStoreLocked(owner: owner)
        // Mirror activate()'s in-memory reset without re-entering the lock.
        endDisplayLocked(dismissOccurrence: false)
        memoryOwner = owner
        memoryGeneration = generation
        memoryBlocks = []
        memoryDismissals = ledgerLocked()
        memoryShown = nil
        let now = Self.currentTime()
        let starts: Int64
        let opens: Int64
        let ends: Int64
        if ongoing {
          // Start one minute into a three-minute course so progress is
          // immediately visible.
          starts = now - 60_000
          opens = starts - 1_000
          ends = now + 120_000
        } else if delayed {
          starts = now + 180_000
          opens = now + 60_000
          ends = starts + 120_000
        } else {
          starts = now + 120_000
          opens = now - 1_000
          ends = starts + 120_000
        }
        let course: [String: Any] = [
          "eventId": "dev-" + UUID().uuidString,
          "name": "虚拟课程 · 高等数学",
          "location": "测试教室 A101",
          "startAt": starts,
          "endAt": ends,
          "windowStart": opens,
          "windowEnd": starts,
        ]
        let payload: [String: Any] = [
          "version": CourseLivePlan.version,
          "owner": owner,
          "generation": generation,
          "courses": [course],
        ]
        replacePlanLocked(owner: owner, generation: generation, payload: payload)
        return ["windowStart": opens, "startAt": starts]
      } catch {
        stopDeveloperTestLocked(reschedule: false)
        throw error
      }
    }

    /// Also called before real account mutations and when Flutter reconnects.
    func stopDeveloperTest(reschedule: Bool = true) {
      Self.assertMainThread()
      Self.lock.lock()
      defer { Self.lock.unlock() }
      stopDeveloperTestLocked(reschedule: reschedule)
    }

    private func stopDeveloperTestLocked(reschedule: Bool) {
      let backup = UserDefaults(suiteName: Self.backupSuite)
      guard let raw = backup?.string(forKey: "snapshot"),
        let data = raw.data(using: .utf8),
        let snapshot = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
      else { return }
      deactivateLocked()
      for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("course_live.") {
        defaults.removeObject(forKey: key)
      }
      for (key, value) in snapshot {
        if let string = value as? String {
          defaults.set(string, forKey: key)
        } else if let number = value as? NSNumber {
          defaults.set(number.int64Value, forKey: key)
        }
      }
      if reschedule {
        // Deactivate cleared the in-memory state; rebuild it from the
        // restored store.
        rescheduleLocked()
      }
      backup?.removeObject(forKey: "snapshot")
    }

    private func snapshotLocked() -> [String: Any] {
      var snapshot: [String: Any] = [:]
      for (key, value) in defaults.dictionaryRepresentation()
      where key.hasPrefix("course_live.") {
        snapshot[key] = value
      }
      return snapshot
    }
  #endif
}
