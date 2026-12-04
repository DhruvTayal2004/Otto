import Foundation
import OttoModels

/// "Otto noticed…" suggestions and the suppression rules the user taught by marking them
/// "Not useful". Persisted to `.otto/proactive/suggestions.json` in the workspace.
public actor ProactiveSuggestionStore {
  private struct State: Codable {
    var schemaVersion = 1
    var suggestions: [ProactiveSuggestion] = []
    var suppressionRules: [ProactiveSuppressionRule] = []
    /// v2: recent watcher signals, so a project digest can fold in later signals after a
    /// restart. Optional so v1 files still load.
    var signals: [ProactiveSignal]?
  }

  public enum Outcome: Sendable, Equatable {
    case admitted(ProactiveSuggestion)
    /// The same signal or title was raised within the cooldown window.
    case duplicate(existingID: UUID)
    /// A "Not useful" rule matched.
    case suppressed(ruleID: UUID)
    /// v2: it replaced a pending digest for the same project, folding the old one's signals in.
    case merged(ProactiveSuggestion, replacedID: UUID)
  }

  public enum StoreError: Error, LocalizedError, Equatable {
    case emptyTitle
    case unknownSuggestion
    case notPending
    case unavailable(String)

    public var errorDescription: String? {
      switch self {
      case .emptyTitle: "Give the suggestion a title."
      case .unknownSuggestion: "That suggestion no longer exists."
      case .notPending: "That suggestion has already been handled."
      case .unavailable(let reason): "Suggestions could not be saved: \(reason)"
      }
    }
  }

  /// How long a signal or title stays "already raised" after it was proposed.
  public let cooldown: TimeInterval
  /// Resolved and expired suggestions older than this are dropped on prune.
  public let retention: TimeInterval
  public static let maximumSuggestions = 500
  public static let maximumSignals = 300

  private var state = State()
  public private(set) var persistenceError: String?
  private let fileURL: URL

  /// Raw activity (resolved suggestions and recorded signals) is ephemeral: kept 7 days.
  public static let activityTTL: TimeInterval = 7 * 24 * 60 * 60

  public init(
    workspacePath: String, cooldown: TimeInterval = 24 * 60 * 60,
    retention: TimeInterval = ProactiveSuggestionStore.activityTTL
  ) {
    fileURL = Self.fileURL(workspacePath: workspacePath)
    self.cooldown = cooldown
    self.retention = retention
    // A damaged file is set aside and the last good copy (with the person's "Not useful"
    // rules) used instead; suggestions never stop for good.
    if let saved = WorkspaceJSONFile.loadRecovering(
      State.self, from: fileURL, fileManager: .default)
    {
      state = saved
    }
  }

  public static func fileURL(workspacePath: String) -> URL {
    URL(fileURLWithPath: workspacePath).appending(path: ".otto/proactive/suggestions.json")
  }

  public var suggestions: [ProactiveSuggestion] { state.suggestions }
  public var suppressionRules: [ProactiveSuppressionRule] { state.suppressionRules }

  public func suggestion(id: UUID) -> ProactiveSuggestion? {
    state.suggestions.first { $0.id == id }
  }

  /// Admits a suggestion unless a "Not useful" rule matches it or the same thing was raised
  /// within the cooldown window.
  @discardableResult
  public func propose(_ suggestion: ProactiveSuggestion, now: Date = .now) throws -> Outcome {
    var candidate = suggestion
    candidate.title = String(
      suggestion.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
    candidate.reason = String(
      suggestion.reason.trimmingCharacters(in: .whitespacesAndNewlines).prefix(600))
    guard !candidate.title.isEmpty else { throw StoreError.emptyTitle }
    if let rule = state.suppressionRules.first(where: { $0.matches(candidate) }) {
      return .suppressed(ruleID: rule.id)
    }
    if let existing = recentDuplicate(of: candidate, now: now) {
      return .duplicate(existingID: existing.id)
    }
    candidate.status = .pending
    candidate.resolvedAt = nil
    var next = state
    next.suggestions.append(candidate)
    if next.suggestions.count > Self.maximumSuggestions {
      next.suggestions.removeFirst(next.suggestions.count - Self.maximumSuggestions)
    }
    try persist(next)
    return .admitted(candidate)
  }

  /// Pending, unexpired suggestions: most urgent first, then the most confident (what the
  /// person has found useful), then newest.
  public func pendingSuggestions(now: Date = .now) -> [ProactiveSuggestion] {
    state.suggestions
      .filter { $0.status == .pending && !$0.isExpired(at: now) }
      .sorted(by: Self.ranksBefore)
  }

  public static func ranksBefore(_ lhs: ProactiveSuggestion, _ rhs: ProactiveSuggestion) -> Bool {
    if lhs.urgency != rhs.urgency { return lhs.urgency > rhs.urgency }
    let left = lhs.confidenceScore ?? 0.5
    let right = rhs.confidenceScore ?? 0.5
    if abs(left - right) > 0.0001 { return left > right }
    return lhs.createdAt > rhs.createdAt
  }

  // MARK: v2 project digests

  /// Remembers signals so later ones can be read together with them.
  public func recordSignals(_ signals: [ProactiveSignal], now: Date = .now) throws {
    guard !signals.isEmpty else { return }
    var next = state
    var kept = (next.signals ?? []).filter { now.timeIntervalSince($0.detectedAt) < retention }
    let known = Set(kept.map(\.id))
    kept += signals.filter { !known.contains($0.id) }
    if kept.count > Self.maximumSignals { kept.removeFirst(kept.count - Self.maximumSignals) }
    next.signals = kept
    try persist(next)
  }

  public func signals(ids: [UUID]) -> [ProactiveSignal] {
    let wanted = Set(ids)
    return (state.signals ?? []).filter { wanted.contains($0.id) }
  }

  /// The pending digest for `projectID` raised within the cooldown, if any.
  public func pendingProjectDigest(projectID: UUID, now: Date = .now) -> ProactiveSuggestion? {
    state.suggestions.last {
      $0.projectID == projectID && $0.isProjectDigest && $0.status == .pending
        && !$0.isExpired(at: now) && now.timeIntervalSince($0.createdAt) < cooldown
    }
  }

  /// Replaces a pending digest with one that also covers newer signals. The old one is marked
  /// expired so it leaves Home without counting as the person's answer.
  @discardableResult
  public func supersede(id: UUID, with replacement: ProactiveSuggestion, now: Date = .now) throws
    -> Outcome
  {
    guard let index = state.suggestions.firstIndex(where: { $0.id == id }),
      state.suggestions[index].status == .pending
    else { return try propose(replacement, now: now) }
    var candidate = replacement
    candidate.title = String(
      candidate.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
    candidate.reason = String(
      candidate.reason.trimmingCharacters(in: .whitespacesAndNewlines).prefix(600))
    guard !candidate.title.isEmpty else { throw StoreError.emptyTitle }
    if let rule = state.suppressionRules.first(where: { $0.matches(candidate) }) {
      return .suppressed(ruleID: rule.id)
    }
    candidate.status = .pending
    candidate.resolvedAt = nil
    var next = state
    next.suggestions[index].status = .expired
    next.suggestions[index].resolvedAt = now
    next.suggestions.append(candidate)
    if next.suggestions.count > Self.maximumSuggestions {
      next.suggestions.removeFirst(next.suggestions.count - Self.maximumSuggestions)
    }
    try persist(next)
    return .merged(candidate, replacedID: id)
  }

  /// Updates a suggestion's confidence (the learning loop re-scores it).
  public func setConfidence(id: UUID, _ score: Double) throws {
    guard let index = state.suggestions.firstIndex(where: { $0.id == id }) else { return }
    var next = state
    next.suggestions[index].confidenceScore = min(max(score, 0), 1)
    try persist(next)
  }

  /// Pending suggestions that may be pushed right now under `policy`.
  public func pushableSuggestions(
    policy: QuietHoursPolicy, now: Date = .now, calendar: Calendar = .current
  ) -> [ProactiveSuggestion] {
    pendingSuggestions(now: now).filter {
      Self.shouldDeliverPushNow(urgency: $0.urgency, policy: policy, now: now, calendar: calendar)
    }
  }

  @discardableResult
  public func accept(id: UUID, now: Date = .now) throws -> ProactiveSuggestion {
    try resolve(id: id, as: .accepted, now: now)
  }

  /// Dismisses a suggestion. With `suppressSimilar` ("Not useful") Otto writes a rule so that
  /// matching suggestions from the same source and watcher kind are not raised again.
  @discardableResult
  public func dismiss(
    id: UUID, suppressSimilar: Bool, keyword: String? = nil, now: Date = .now
  ) throws -> ProactiveSuppressionRule? {
    guard let index = state.suggestions.firstIndex(where: { $0.id == id }) else {
      throw StoreError.unknownSuggestion
    }
    var next = state
    let suggestion = next.suggestions[index]
    next.suggestions[index].status = .dismissed
    next.suggestions[index].resolvedAt = now
    var rule: ProactiveSuppressionRule?
    if suppressSimilar {
      let cleanKeyword = keyword?.trimmingCharacters(in: .whitespacesAndNewlines)
      let hasKeyword = !(cleanKeyword?.isEmpty ?? true)
      let candidate = ProactiveSuppressionRule(
        source: suggestion.source.isEmpty ? nil : suggestion.source,
        watcherKind: suggestion.watcherKind,
        containsKeyword: hasKeyword ? cleanKeyword : nil, createdAt: now,
        reason: "Not useful: \(suggestion.title)")
      // An agent's ad-hoc suggestion with no source falls back to its exact title.
      let made =
        candidate.isEmpty
        ? ProactiveSuppressionRule(
          containsKeyword: suggestion.normalizedTitle, createdAt: now, reason: candidate.reason)
        : candidate
      if !next.suppressionRules.contains(where: {
        $0.source == made.source && $0.watcherKind == made.watcherKind
          && $0.containsKeyword == made.containsKeyword
      }) {
        next.suppressionRules.append(made)
      }
      rule = made
    }
    try persist(next)
    return rule
  }

  public func removeSuppressionRule(id: UUID) throws {
    var next = state
    next.suppressionRules.removeAll { $0.id == id }
    try persist(next)
  }

  /// Marks the suggestion promoted and returns what the routine editor needs to schedule it.
  public func promoteToRoutineBlueprint(id: UUID, now: Date = .now) throws
    -> ProactiveRoutineBlueprint
  {
    let suggestion = try resolve(id: id, as: .promoted, now: now)
    switch suggestion.proposedAction {
    case .createRoutine(let name, let cron, let prompt):
      let schedule = CronExpression(cron) == nil ? ProactiveRoutineBlueprint.defaultCron : cron
      return ProactiveRoutineBlueprint(
        name: name, cron: schedule, prompt: prompt, sourceSuggestionID: id)
    case .runPrompt(let agent, let prompt):
      return ProactiveRoutineBlueprint(
        name: suggestion.title, cron: ProactiveRoutineBlueprint.defaultCron, prompt: prompt,
        agent: agent, sourceSuggestionID: id)
    case .openURL(let url):
      return ProactiveRoutineBlueprint(
        name: suggestion.title, cron: ProactiveRoutineBlueprint.defaultCron,
        prompt: "Check \(url) and tell me only what changed since the last run.",
        sourceSuggestionID: id)
    }
  }

  /// Expires overdue pending suggestions and drops resolved ones past retention.
  @discardableResult
  public func pruneExpired(now: Date = .now) throws -> Int {
    var next = state
    var changed = 0
    for index in next.suggestions.indices
    where next.suggestions[index].status == .pending && next.suggestions[index].isExpired(at: now) {
      next.suggestions[index].status = .expired
      next.suggestions[index].resolvedAt = now
      changed += 1
    }
    let before = next.suggestions.count
    next.suggestions.removeAll {
      $0.status != .pending
        && now.timeIntervalSince($0.resolvedAt ?? $0.createdAt) > retention
    }
    changed += before - next.suggestions.count
    // Raw signals past the TTL go too; only the Brain keeps anything longer, and only what
    // passed its gate.
    if let signals = next.signals {
      let kept = signals.filter { now.timeIntervalSince($0.detectedAt) < retention }
      if kept.count != signals.count {
        next.signals = kept
        changed += signals.count - kept.count
      }
    }
    if changed > 0 { try persist(next) }
    return changed
  }

  public static func shouldDeliverPushNow(
    urgency: ProactiveUrgency, policy: QuietHoursPolicy, now: Date,
    calendar: Calendar = .current
  ) -> Bool {
    policy.shouldDeliverPushNow(urgency: urgency, now: now, calendar: calendar)
  }

  private func recentDuplicate(of candidate: ProactiveSuggestion, now: Date)
    -> ProactiveSuggestion?
  {
    let title = candidate.normalizedTitle
    return state.suggestions.last { existing in
      guard now.timeIntervalSince(existing.createdAt) < cooldown else { return false }
      if let fingerprint = candidate.signalFingerprint,
        fingerprint == existing.signalFingerprint
      {
        return true
      }
      // Digest titles are generic ("Otto: 3 related updates"), so only their signals count.
      if candidate.isProjectDigest { return false }
      return existing.normalizedTitle == title
    }
  }

  private func resolve(id: UUID, as status: ProactiveSuggestionStatus, now: Date) throws
    -> ProactiveSuggestion
  {
    guard let index = state.suggestions.firstIndex(where: { $0.id == id }) else {
      throw StoreError.unknownSuggestion
    }
    guard state.suggestions[index].status == .pending else { throw StoreError.notPending }
    var next = state
    next.suggestions[index].status = status
    next.suggestions[index].resolvedAt = now
    try persist(next)
    return next.suggestions[index]
  }

  private func persist(_ next: State) throws {
    do {
      try WorkspaceJSONFile.saveKeepingBackup(next, to: fileURL, fileManager: .default)
      state = next
      persistenceError = nil
    } catch {
      persistenceError = error.localizedDescription
      throw StoreError.unavailable(error.localizedDescription)
    }
  }
}
