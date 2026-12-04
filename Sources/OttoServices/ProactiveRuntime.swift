import Foundation
import OttoModels

// Proactive Engine v2 runtime pieces that do not depend on ApplicationServices: the
// non-overlapping background scheduler and the deduplicating push bridge.

// MARK: - Scheduler

/// Runs `tick` every `interval`, never two at once. A tick still running when the next one is
/// due is skipped, not queued, so a slow `gh` call can never pile up work. Nothing runs until
/// `start()`; tests drive `fire()` directly.
public actor ProactiveScheduler {
  public typealias Tick = @Sendable () async -> Void

  public nonisolated let interval: Duration
  private let tick: Tick
  private var task: Task<Void, Never>?
  private var ticking = false
  public private(set) var completedTicks = 0
  public private(set) var skippedOverlaps = 0

  public init(interval: Duration = .seconds(60), tick: @escaping Tick) {
    self.interval = max(interval, .milliseconds(10))
    self.tick = tick
  }

  public var isRunning: Bool { task != nil }

  public func start() {
    guard task == nil else { return }
    let interval = interval
    task = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: interval)
        guard !Task.isCancelled, let self else { return }
        await self.fire()
      }
    }
  }

  public func stop() {
    task?.cancel()
    task = nil
  }

  /// Runs one tick now unless one is already in flight. Returns whether it ran.
  @discardableResult
  public func fire() async -> Bool {
    guard !ticking else {
      skippedOverlaps += 1
      return false
    }
    ticking = true
    await tick()
    ticking = false
    completedTicks += 1
    return true
  }
}

// MARK: - Push bridge

/// One "Otto noticed…" suggestion that may be pushed to the person's phone or Mac.
public struct ProactivePush: Sendable, Equatable {
  public var suggestionID: UUID
  public var title: String
  public var body: String
  public var urgency: ProactiveUrgency
  /// Identities of the conditions behind it. The push counts as a repeat when every key has
  /// been pushed before, so a project digest that adds a new urgent signal still goes out.
  public var dedupeKeys: [String]

  public init(
    suggestionID: UUID, title: String, body: String, urgency: ProactiveUrgency,
    dedupeKeys: [String]
  ) {
    self.suggestionID = suggestionID
    self.title = title
    self.body = body
    self.urgency = urgency
    self.dedupeKeys = dedupeKeys.isEmpty ? ["suggestion:\(suggestionID.uuidString)"] : dedupeKeys
  }
}

public enum ProactivePushOutcome: String, Sendable, Equatable, Codable {
  /// Delivered through notify.user.
  case pushed
  /// Only urgent suggestions are pushed; this one waits on Home.
  case notUrgent
  /// Quiet hours: it waits silently on Home.
  case quietHours
  /// Already pushed.
  case duplicate
  /// The day's push budget is spent; it waits on Home.
  case dailyCapReached
  /// Every channel refused it.
  case deliveryFailed
}

/// Bridges urgent suggestions into `notify.user` (Telegram, Mac notification, Home). Each
/// condition is pushed at most once (the ledger survives restarts), never during quiet hours
/// and never past the daily cap.
public actor ProactivePushBridge {
  public typealias Deliver = @Sendable (ProactivePush) async -> Bool

  private struct Ledger: Codable {
    var schemaVersion = 1
    /// Dedupe key → when it was pushed.
    var sent: [String: Date] = [:]
    /// Every push, for the daily cap.
    var pushes: [Date] = []
  }

  public static let dedupeWindow: TimeInterval = 7 * 24 * 60 * 60
  private var ledger = Ledger()
  private let fileURL: URL?
  private let deliver: Deliver
  public private(set) var deliveredPushes: [ProactivePush] = []

  public init(workspacePath: String?, deliver: @escaping Deliver) {
    fileURL = workspacePath.map {
      URL(fileURLWithPath: $0).appending(path: ".otto/proactive/push-ledger.json")
    }
    self.deliver = deliver
    if let fileURL,
      let saved = try? WorkspaceJSONFile.load(Ledger.self, from: fileURL, fileManager: .default)
    {
      ledger = saved
    }
  }

  public func pushesSent(on day: Date, calendar: Calendar = .current) -> Int {
    ledger.pushes.filter { calendar.isDate($0, inSameDayAs: day) }.count
  }

  public func wasPushed(_ key: String) -> Bool { ledger.sent[key] != nil }

  public func offer(
    _ push: ProactivePush, quietHours: QuietHoursPolicy, maxDailyPushes: Int, now: Date,
    calendar: Calendar = .current
  ) async -> ProactivePushOutcome {
    guard push.urgency == .urgent else { return .notUrgent }
    prune(now: now)
    if push.dedupeKeys.allSatisfy({ ledger.sent[$0] != nil }) { return .duplicate }
    guard quietHours.shouldDeliverPushNow(urgency: push.urgency, now: now, calendar: calendar)
    else { return .quietHours }
    guard pushesSent(on: now, calendar: calendar) < max(maxDailyPushes, 0) else {
      return .dailyCapReached
    }
    // Claim the keys before the await so a concurrent offer of the same push is a duplicate.
    for key in push.dedupeKeys { ledger.sent[key] = now }
    ledger.pushes.append(now)
    save()
    guard await deliver(push) else {
      for key in push.dedupeKeys { ledger.sent[key] = nil }
      if let index = ledger.pushes.lastIndex(of: now) { ledger.pushes.remove(at: index) }
      save()
      return .deliveryFailed
    }
    deliveredPushes.append(push)
    return .pushed
  }

  private func prune(now: Date) {
    ledger.sent = ledger.sent.filter { now.timeIntervalSince($0.value) < Self.dedupeWindow }
    ledger.pushes.removeAll { now.timeIntervalSince($0) > 2 * 24 * 60 * 60 }
  }

  private func save() {
    guard let fileURL else { return }
    try? WorkspaceJSONFile.save(ledger, to: fileURL, fileManager: .default)
  }
}
