import Foundation
import OttoModels

// MARK: - Proactive surface notifications & payload

extension Notification.Name {
  /// High-priority proactive signal (`interruptScore >= 0.75`) routed to `NotchIslandOverlay`.
  /// `userInfo["payload"]` contains a `ProactiveSurfacePayload`.
  public static let ottoProactiveInterrupt = Notification.Name("otto.proactive.interrupt")

  /// Medium-priority proactive signal (`0.45 ..< 0.75`) routed to `SideAgentDockOverlay`.
  /// `userInfo["payload"]` contains a `ProactiveSurfacePayload`.
  public static let ottoProactiveAmbient = Notification.Name("otto.proactive.ambient")
}

/// Payload delivered in `Notification.userInfo["payload"]` for `ottoProactiveInterrupt` and
/// `ottoProactiveAmbient` notifications.
public struct ProactiveSurfacePayload: Sendable, Equatable, Identifiable {
  public static let userInfoKey = "payload"

  public var id: UUID
  public var suggestionID: UUID?
  public var reviewID: UUID?
  public var title: String
  public var summary: String
  public var source: String
  public var urgency: ProactiveUrgency
  public var interruptScore: Double
  public var agentName: String?
  public var profileID: UUID?
  public var projectID: UUID?
  public var projectName: String?
  public var createdAt: Date

  public init(
    id: UUID = UUID(),
    suggestionID: UUID? = nil,
    reviewID: UUID? = nil,
    title: String,
    summary: String,
    source: String,
    urgency: ProactiveUrgency,
    interruptScore: Double,
    agentName: String? = nil,
    profileID: UUID? = nil,
    projectID: UUID? = nil,
    projectName: String? = nil,
    createdAt: Date = .now
  ) {
    self.id = id
    self.suggestionID = suggestionID
    self.reviewID = reviewID
    self.title = title
    self.summary = summary
    self.source = source
    self.urgency = urgency
    self.interruptScore = interruptScore
    self.agentName = agentName
    self.profileID = profileID
    self.projectID = projectID
    self.projectName = projectName
    self.createdAt = createdAt
  }
}

// MARK: - Interruption Router

public enum ProactiveSurfaceDestination: String, Sendable, Equatable, Codable {
  /// `< 0.45` or quiet hours: batched silently into HomeBrief.
  case homeBrief
  /// `0.45 ..< 0.75`: posted to `Notification.Name.ottoProactiveAmbient` for SideAgentDockOverlay.
  case ambientDock
  /// `>= 0.75`: posted to `Notification.Name.ottoProactiveInterrupt` for NotchIslandOverlay.
  case notchInterrupt
}

public enum ProactiveFocusState: Sendable, Equatable {
  case normal
  case deepFocus
  case idle
  case custom(Double)

  public var multiplier: Double {
    switch self {
    case .normal: 1.0
    case .deepFocus: 0.5
    case .idle: 1.15
    case .custom(let value): min(max(value, 0.0), 1.5)
    }
  }
}

public struct ProactiveRoutingDecision: Sendable, Equatable {
  public var destination: ProactiveSurfaceDestination
  public var interruptScore: Double
  public var payload: ProactiveSurfacePayload

  public init(
    destination: ProactiveSurfaceDestination,
    interruptScore: Double,
    payload: ProactiveSurfacePayload
  ) {
    self.destination = destination
    self.interruptScore = interruptScore
    self.payload = payload
  }
}

/// Computes `interruptScore = urgency * confidence * focusMultiplier` and routes proactive
/// suggestions to HomeBrief, SideAgentDockOverlay, or NotchIslandOverlay.
public actor ProactiveInterruptionRouter {
  public static let ambientThreshold: Double = 0.45
  public static let interruptThreshold: Double = 0.75

  public typealias BriefSink = @Sendable (ProactiveSurfacePayload) async -> Void
  public typealias NotificationPoster =
    @Sendable (Notification.Name, ProactiveSurfacePayload) -> Void

  private var focusState: ProactiveFocusState
  private var briefSink: BriefSink?
  private let poster: NotificationPoster
  public private(set) var recentDecisions: [ProactiveRoutingDecision] = []

  public init(
    focusState: ProactiveFocusState = .normal,
    briefSink: BriefSink? = nil,
    poster: NotificationPoster? = nil
  ) {
    self.focusState = focusState
    self.briefSink = briefSink
    self.poster =
      poster ?? { name, payload in
        NotificationCenter.default.post(
          name: name,
          object: nil,
          userInfo: [ProactiveSurfacePayload.userInfoKey: payload]
        )
      }
  }

  public func setFocusState(_ state: ProactiveFocusState) {
    focusState = state
  }

  public func currentFocusState() -> ProactiveFocusState {
    focusState
  }

  public func setBriefSink(_ sink: BriefSink?) {
    briefSink = sink
  }

  /// Numeric weight for urgency in `[0, 1]`.
  public static func urgencyWeight(for urgency: ProactiveUrgency) -> Double {
    switch urgency {
    case .low: 0.45
    case .normal: 0.75
    case .urgent: 1.0
    }
  }

  /// Computes `interruptScore = urgencyWeight * confidence * focusMultiplier`, clamped to `[0, 1]`.
  public static func computeScore(
    urgency: ProactiveUrgency,
    confidence: Double?,
    focusMultiplier: Double
  ) -> Double {
    let clampedConfidence = min(max(confidence ?? 0.65, 0.0), 1.0)
    let raw = urgencyWeight(for: urgency) * clampedConfidence * max(focusMultiplier, 0.0)
    return min(max(raw, 0.0), 1.0)
  }

  /// Evaluates destination without dispatching side effects.
  public static func decideDestination(
    score: Double,
    urgency: ProactiveUrgency,
    quietHours: QuietHoursPolicy,
    now: Date,
    calendar: Calendar = .current
  ) -> ProactiveSurfaceDestination {
    if quietHours.isQuiet(at: now, calendar: calendar) {
      let bypass = urgency == .urgent && quietHours.allowUrgentBypass
      if !bypass { return .homeBrief }
    }
    if score >= interruptThreshold {
      return .notchInterrupt
    }
    if score >= ambientThreshold {
      return .ambientDock
    }
    return .homeBrief
  }

  /// Scores and routes a `ProactiveSuggestion`, posting the corresponding notification or
  /// batching to `HomeBrief`.
  @discardableResult
  public func route(
    suggestion: ProactiveSuggestion,
    reviewID: UUID? = nil,
    agentName: String? = nil,
    profileID: UUID? = nil,
    quietHours: QuietHoursPolicy = .proactiveDefault,
    now: Date = .now,
    calendar: Calendar = .current
  ) async -> ProactiveRoutingDecision {
    let score = Self.computeScore(
      urgency: suggestion.urgency,
      confidence: suggestion.confidenceScore,
      focusMultiplier: focusState.multiplier
    )
    let destination = Self.decideDestination(
      score: score,
      urgency: suggestion.urgency,
      quietHours: quietHours,
      now: now,
      calendar: calendar
    )
    let resolvedAgent: String?
    if let agentName {
      resolvedAgent = agentName
    } else if case .runPrompt(let agent, _) = suggestion.proposedAction {
      resolvedAgent = agent
    } else {
      resolvedAgent = nil
    }
    let payload = ProactiveSurfacePayload(
      id: suggestion.id,
      suggestionID: suggestion.id,
      reviewID: reviewID,
      title: suggestion.title,
      summary: suggestion.reason,
      source: suggestion.source,
      urgency: suggestion.urgency,
      interruptScore: score,
      agentName: resolvedAgent,
      profileID: profileID,
      projectID: suggestion.projectID,
      projectName: suggestion.projectName,
      createdAt: suggestion.createdAt
    )
    switch destination {
    case .homeBrief:
      await briefSink?(payload)
    case .ambientDock:
      poster(.ottoProactiveAmbient, payload)
    case .notchInterrupt:
      poster(.ottoProactiveInterrupt, payload)
    }
    let decision = ProactiveRoutingDecision(
      destination: destination,
      interruptScore: score,
      payload: payload
    )
    recentDecisions.append(decision)
    if recentDecisions.count > 100 {
      recentDecisions.removeFirst(recentDecisions.count - 100)
    }
    return decision
  }
}
