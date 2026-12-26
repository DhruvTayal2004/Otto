import Foundation
import OttoTools

// Screen presence: whenever Otto looks at or operates the person's Mac through the desktop
// tools, the app shows it on screen with a Stop button. The desktop tools act headlessly and
// finish in well under a second, so without this a person cannot tell that anything touched
// their Mac. One tracker serves every space, so an agent working in a background space is shown
// too.

/// One thing Otto is doing, or just did, on the person's Mac.
public struct ScreenPresenceActivity: Identifiable, Equatable, Sendable {
  public enum Kind: String, Codable, Sendable {
    /// Clicking, typing, pressing keys, scrolling or opening an app.
    case controlling
    /// Reading the accessibility tree, waiting for something, or taking a screenshot.
    case looking
  }

  public let id: UUID
  public var kind: Kind
  /// What Otto is doing, in the person's words: "Clicking the Archive button in Mail".
  public var summary: String
  /// True when the action sends real mouse or keyboard input instead of an accessibility action.
  public var realInput: Bool
  public var actorID: String
  public var source: ToolInvocationSource
  /// The agent or chat node that asked, when it was one.
  public var sourceNodeID: UUID?
  public var startedAt: Date
  /// Nil while the action is still running.
  public var finishedAt: Date?

  public init(
    id: UUID = UUID(), kind: Kind, summary: String, realInput: Bool, actorID: String,
    source: ToolInvocationSource, sourceNodeID: UUID?, startedAt: Date, finishedAt: Date? = nil
  ) {
    self.id = id
    self.kind = kind
    self.summary = summary
    self.realInput = realInput
    self.actorID = actorID
    self.source = source
    self.sourceNodeID = sourceNodeID
    self.startedAt = startedAt
    self.finishedAt = finishedAt
  }
}

/// What a desktop tool call is about to do, worked out from its input before it runs.
public struct ScreenPresenceAction: Equatable, Sendable {
  public var kind: ScreenPresenceActivity.Kind
  public var summary: String
  public var realInput: Bool

  public init(kind: ScreenPresenceActivity.Kind, summary: String, realInput: Bool = false) {
    self.kind = kind
    self.summary = summary
    self.realInput = realInput
  }
}

/// Who the person's Stop reached, so the app can interrupt the agents and voice behind it.
public struct ScreenPresenceStop: Equatable, Sendable {
  public var actorIDs: Set<String>
  public var sourceNodeIDs: Set<UUID>
  public var stoppedVoice: Bool

  public init(actorIDs: Set<String> = [], sourceNodeIDs: Set<UUID> = [], stoppedVoice: Bool = false)
  {
    self.actorIDs = actorIDs
    self.sourceNodeIDs = sourceNodeIDs
    self.stoppedVoice = stoppedVoice
  }
}

public actor ScreenPresence {
  /// Shared by every space's tools, so the one on-screen indicator covers all of them.
  public static let shared = ScreenPresence()

  /// How long a finished action stays on screen. Each desktop call is a sub-second process, so
  /// without this the indicator would flicker or never paint between the steps of one task.
  public let linger: Duration
  /// How long desktop control stays refused for an actor after the person pressed Stop, unless
  /// the person approves a new action sooner.
  public let haltDuration: Duration
  private let now: @Sendable () -> Date

  private var activities: [UUID: ScreenPresenceActivity] = [:]
  private var cancellers: [UUID: @Sendable () -> Void] = [:]
  private var stoppedActivities: Set<UUID> = []
  private var haltedUntil: [String: Date] = [:]
  private var observers: [UUID: AsyncStream<[ScreenPresenceActivity]>.Continuation] = [:]
  private var expiryTask: Task<Void, Never>?

  public init(
    linger: Duration = .seconds(3), haltDuration: Duration = .seconds(60),
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.linger = linger
    self.haltDuration = haltDuration
    self.now = now
  }

  /// The person pressed Stop on desktop control a moment ago, so this actor may not act.
  public static func haltedMessage() -> String {
    "The person pressed Stop on Otto's on-screen indicator, so desktop control is paused for "
      + "this task. Do not retry or work around it. Tell them what you were doing and ask "
      + "before using their Mac again."
  }

  /// What is on screen now: running actions and those that finished within `linger`, newest
  /// first.
  public func visible() -> [ScreenPresenceActivity] {
    let current = now()
    return
      activities.values
      .filter { activity in
        guard let finished = activity.finishedAt else { return true }
        return current.timeIntervalSince(finished) < linger.timeInterval
      }
      .sorted { $0.startedAt > $1.startedAt }
  }

  /// Every change to what should be on screen, starting with the current state.
  public func updates() -> AsyncStream<[ScreenPresenceActivity]> {
    let (stream, continuation) = AsyncStream<[ScreenPresenceActivity]>.makeStream(
      bufferingPolicy: .bufferingNewest(1))
    let id = UUID()
    observers[id] = continuation
    continuation.yield(visible())
    continuation.onTermination = { [weak self] _ in
      Task { await self?.removeObserver(id) }
    }
    return stream
  }

  /// Records that an action is starting. Throws when the person stopped this actor recently,
  /// unless this call carries their fresh approval.
  public func begin(_ action: ScreenPresenceAction, context: ToolContext) throws -> UUID {
    let current = now()
    if let until = haltedUntil[context.actorID] {
      if context.confirmed || until <= current {
        haltedUntil[context.actorID] = nil
      } else {
        throw ToolRegistryError.invalidInput(Self.haltedMessage())
      }
    }
    let activity = ScreenPresenceActivity(
      kind: action.kind, summary: action.summary, realInput: action.realInput,
      actorID: context.actorID, source: context.source, sourceNodeID: context.sourceNodeID,
      startedAt: current)
    activities[activity.id] = activity
    publish()
    return activity.id
  }

  /// Lets Stop cancel the running action. Called right after `begin`.
  public func setCanceller(_ id: UUID, _ cancel: @escaping @Sendable () -> Void) {
    guard activities[id]?.finishedAt == nil else { return }
    if stoppedActivities.contains(id) {
      cancel()
    } else {
      cancellers[id] = cancel
    }
  }

  /// Records that an action ended. Returns true when it ended because the person pressed Stop.
  @discardableResult
  public func finish(_ id: UUID) -> Bool {
    cancellers[id] = nil
    let wasStopped = stoppedActivities.remove(id) != nil
    if wasStopped {
      activities[id] = nil
    } else {
      activities[id]?.finishedAt = now()
    }
    publish()
    scheduleExpiry()
    return wasStopped
  }

  /// The person pressed Stop: cancel everything running, refuse the same actors for a while,
  /// and clear the indicator. Returns who was acting so the app can interrupt them.
  @discardableResult
  public func stop() -> ScreenPresenceStop {
    let shown = visible()
    let current = now()
    var result = ScreenPresenceStop()
    for activity in shown {
      result.actorIDs.insert(activity.actorID)
      if let node = activity.sourceNodeID { result.sourceNodeIDs.insert(node) }
      if activity.source == .voice { result.stoppedVoice = true }
      haltedUntil[activity.actorID] = current.addingTimeInterval(haltDuration.timeInterval)
    }
    for (id, activity) in activities {
      if activity.finishedAt == nil {
        stoppedActivities.insert(id)
        cancellers.removeValue(forKey: id)?()
      } else {
        activities[id] = nil
      }
    }
    // Running actions leave the screen now; `stoppedActivities` remembers them until their call
    // returns, so `finish` can report that the person stopped them.
    for id in stoppedActivities { activities[id] = nil }
    publish()
    return result
  }

  /// True while the person's Stop still refuses this actor.
  public func isHalted(_ actorID: String) -> Bool {
    guard let until = haltedUntil[actorID] else { return false }
    return until > now()
  }

  private func removeObserver(_ id: UUID) { observers[id] = nil }

  private func publish() {
    let shown = visible()
    for observer in observers.values { observer.yield(shown) }
  }

  /// Re-publishes once the newest finished action has lingered long enough to drop off.
  private func scheduleExpiry() {
    expiryTask?.cancel()
    guard activities.values.contains(where: { $0.finishedAt != nil }) else { return }
    let delay = linger
    expiryTask = Task { [weak self] in
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled else { return }
      await self?.expire()
    }
  }

  private func expire() {
    let current = now()
    activities = activities.filter { _, activity in
      guard let finished = activity.finishedAt else { return true }
      return current.timeIntervalSince(finished) < linger.timeInterval
    }
    publish()
    scheduleExpiry()
  }
}

extension Duration {
  fileprivate var timeInterval: TimeInterval {
    let parts = components
    return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
  }
}

/// Wraps a desktop tool so the on-screen indicator shows what it does while it runs, and so the
/// person's Stop cancels it. The schema, scopes and approval policy stay the wrapped tool's own.
public struct PresenceTrackedTool<T: OttoTool>: OttoTool {
  public typealias Input = T.Input
  public typealias Output = T.Output
  public static var definition: ToolDefinition { T.definition }

  private let tool: T
  private let presence: ScreenPresence
  private let describe: @Sendable (T.Input) -> ScreenPresenceAction

  public init(
    _ tool: T, presence: ScreenPresence,
    describe: @escaping @Sendable (T.Input) -> ScreenPresenceAction
  ) {
    self.tool = tool
    self.presence = presence
    self.describe = describe
  }

  public func call(_ input: Input, context: ToolContext) async throws -> Output {
    let action = describe(input)
    // A real-input action without approval only asks for it; nothing touches the screen yet.
    if action.realInput, !context.confirmed {
      return try await tool.call(input, context: context)
    }
    let id = try await presence.begin(action, context: context)
    let tool = tool
    let work = Task { try await tool.call(input, context: context) }
    await presence.setCanceller(id) { work.cancel() }
    let result = await withTaskCancellationHandler {
      await work.result
    } onCancel: {
      work.cancel()
    }
    let wasStopped = await presence.finish(id)
    if wasStopped { throw ToolRegistryError.invalidInput(ScreenPresence.haltedMessage()) }
    return try result.get()
  }
}
