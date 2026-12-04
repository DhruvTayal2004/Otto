import Foundation

// Proactive Engine v1: deterministic watchers notice something, Otto turns it into an
// "Otto noticed…" suggestion, and "Not useful" teaches it what to stop raising.

public enum ProactiveUrgency: String, Codable, Sendable, CaseIterable, Comparable {
  case low
  case normal
  case urgent

  private var rank: Int {
    switch self {
    case .low: 0
    case .normal: 1
    case .urgent: 2
    }
  }

  public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }
}

public enum ProactiveWatcherKind: String, Codable, Sendable, CaseIterable {
  /// New open issues or pull requests on a GitHub repository, read with `gh`.
  case githubRepo
  /// Uncommitted or unpushed work piling up in a local Git checkout.
  case gitWorkspace
  /// A Home card's numbers moving sharply, or the card going stale.
  case homeCardDelta
  /// The Mac waking or the user returning after a long time away.
  case macWake
  /// A meeting starting soon. Reserved; v1 has no checker for it.
  case calendarUpcoming
  /// New items from a connected integration, read with a read-only tool and diffed by hash.
  case connectorPoll
}

/// When Otto may push (notify) rather than only list a suggestion. Hours are local and the
/// window may wrap midnight, e.g. 22 → 7.
public struct QuietHoursPolicy: Codable, Sendable, Equatable {
  public var enabled: Bool
  public var startHour: Int
  public var endHour: Int
  public var allowUrgentBypass: Bool

  public init(
    enabled: Bool = true, startHour: Int = 22, endHour: Int = 7, allowUrgentBypass: Bool = true
  ) {
    self.enabled = enabled
    self.startHour = min(max(startHour, 0), 23)
    self.endHour = min(max(endHour, 0), 23)
    self.allowUrgentBypass = allowUrgentBypass
  }

  public static let `default` = QuietHoursPolicy()
  public static let off = QuietHoursPolicy(enabled: false)
  /// Proactive pushes respect quiet hours fully: an urgent suggestion waits on Home overnight.
  public static let proactiveDefault = QuietHoursPolicy(allowUrgentBypass: false)

  public func isQuiet(at date: Date, calendar: Calendar = .current) -> Bool {
    guard enabled, startHour != endHour else { return false }
    let hour = calendar.component(.hour, from: date)
    return startHour < endHour
      ? hour >= startHour && hour < endHour
      : hour >= startHour || hour < endHour
  }

  /// Non-urgent pushes wait out quiet hours; urgent ones go through when the policy allows it.
  public func shouldDeliverPushNow(
    urgency: ProactiveUrgency, now: Date, calendar: Calendar = .current
  ) -> Bool {
    guard isQuiet(at: now, calendar: calendar) else { return true }
    return urgency == .urgent && allowUrgentBypass
  }
}

/// Per-kind settings. Every field is optional so one shape serves all watcher kinds.
public struct ProactiveWatcherConfig: Codable, Sendable, Equatable {
  /// `owner/repo` for GitHub, a folder path for Git, a card id or title for Home cards.
  public var target: String?
  /// Home card metrics: the change, in percent, that counts as worth mentioning.
  public var thresholdPercent: Double?
  /// Home cards: hours without an update before the card counts as stale.
  public var staleAfterHours: Double?
  /// Git: uncommitted files that count as "a lot".
  public var dirtyFileThreshold: Int?
  /// Git: commits not yet pushed that count as worth a nudge.
  public var unpushedCommitThreshold: Int?
  /// Wake: minutes away before a "Welcome back" catch-up is offered.
  public var minAwayMinutes: Double?
  /// Connector polls: which connection to read, e.g. `gmail:<account id>`.
  public var connectorID: String?
  /// Connector polls: the read-only tool to call, e.g. `gmail.search`.
  public var toolName: String?
  /// Connector polls: the tool's arguments, plain strings only.
  public var toolArguments: [String: String]?
  /// Set on watchers Auto-Tap created: the source they watch, e.g. `git:/path` or
  /// `connector:gmail:<id>`. Reconciling matches on it, so it never creates a second one.
  public var sourceKey: String?
  /// MCP polls: only items matching this count as new.
  public var itemFilter: ProactiveMCPItemFilter?
  /// MCP polls (v2.2): list containers (channels, teams…) first, then read each one.
  public var containerStep: ProactiveMCPContainerStep?

  public init(
    target: String? = nil, thresholdPercent: Double? = nil, staleAfterHours: Double? = nil,
    dirtyFileThreshold: Int? = nil, unpushedCommitThreshold: Int? = nil,
    minAwayMinutes: Double? = nil, connectorID: String? = nil, toolName: String? = nil,
    toolArguments: [String: String]? = nil, sourceKey: String? = nil,
    itemFilter: ProactiveMCPItemFilter? = nil, containerStep: ProactiveMCPContainerStep? = nil
  ) {
    self.itemFilter = itemFilter
    self.containerStep = containerStep
    self.target = target
    self.thresholdPercent = thresholdPercent
    self.staleAfterHours = staleAfterHours
    self.dirtyFileThreshold = dirtyFileThreshold
    self.unpushedCommitThreshold = unpushedCommitThreshold
    self.minAwayMinutes = minAwayMinutes
    self.connectorID = connectorID
    self.toolName = toolName
    self.toolArguments = toolArguments
    self.sourceKey = sourceKey
  }
}

public struct ProactiveWatcher: Codable, Sendable, Equatable, Identifiable {
  public var id: UUID
  public var name: String
  public var kind: ProactiveWatcherKind
  public var enabled: Bool
  public var intervalSeconds: TimeInterval
  public var config: ProactiveWatcherConfig
  public var quietHoursPolicy: QuietHoursPolicy
  public var lastCheckedAt: Date?
  /// Digest of the signals active at the last check; equal digests mean nothing changed.
  public var lastSignalFingerprint: String?
  /// Fingerprints of the signals active at the last check, so a condition that persists is
  /// raised once and a cleared one can be raised again later.
  public var activeFingerprints: [String]
  /// What the checker needs to remember between polls, e.g. the highest issue number seen.
  public var checkpoint: [String: String]
  public var lastError: String?
  public var consecutiveErrors: Int
  public var createdAt: Date
  /// The project this watcher belongs to; every signal it raises carries it.
  public var projectID: UUID?
  public var projectName: String?
  /// The connected integration it reads, e.g. "Gmail", for connector polls.
  public var sourceConnector: String?

  public init(
    id: UUID = UUID(), name: String, kind: ProactiveWatcherKind, enabled: Bool = true,
    intervalSeconds: TimeInterval = 15 * 60, config: ProactiveWatcherConfig = .init(),
    quietHoursPolicy: QuietHoursPolicy = .default, lastCheckedAt: Date? = nil,
    lastSignalFingerprint: String? = nil, activeFingerprints: [String] = [],
    checkpoint: [String: String] = [:], lastError: String? = nil, consecutiveErrors: Int = 0,
    createdAt: Date = .now, projectID: UUID? = nil, projectName: String? = nil,
    sourceConnector: String? = nil
  ) {
    self.projectID = projectID
    self.projectName = projectName
    self.sourceConnector = sourceConnector
    self.id = id
    self.name = name
    self.kind = kind
    self.enabled = enabled
    self.intervalSeconds = max(intervalSeconds, 60)
    self.config = config
    self.quietHoursPolicy = quietHoursPolicy
    self.lastCheckedAt = lastCheckedAt
    self.lastSignalFingerprint = lastSignalFingerprint
    self.activeFingerprints = activeFingerprints
    self.checkpoint = checkpoint
    self.lastError = lastError
    self.consecutiveErrors = consecutiveErrors
    self.createdAt = createdAt
  }

  /// Due once its interval has passed, backing off (up to 32×) after repeated errors.
  public func isDue(at now: Date) -> Bool {
    guard enabled else { return false }
    guard let lastCheckedAt else { return true }
    let backoff = pow(2, Double(min(consecutiveErrors, 5)))
    return now.timeIntervalSince(lastCheckedAt) >= intervalSeconds * backoff
  }
}

/// Something a watcher noticed. Signals cost nothing; only suggestions reach the user.
public struct ProactiveSignal: Codable, Sendable, Equatable, Identifiable {
  public var id: UUID
  public var watcherID: UUID
  public var kind: ProactiveWatcherKind
  public var title: String
  public var summary: String
  public var urgency: ProactiveUrgency
  /// Stable identity of the condition, e.g. `github:acme/api:issue:42`, used for dedupe.
  public var fingerprint: String
  public var detectedAt: Date
  /// Free-form detail. `prompt` is the suggested follow-up an agent could run.
  public var metadata: [String: String]
  public var url: String?
  /// Project the signal belongs to, from its watcher or matched afterwards.
  public var projectID: UUID?
  public var projectName: String?
  /// Connected integration it came from. Anything with one is external, untrusted data.
  public var sourceConnector: String?
  /// How sure the checker is that this matters, 0…1. Nil means no opinion.
  public var confidenceScore: Double?

  public init(
    id: UUID = UUID(), watcherID: UUID, kind: ProactiveWatcherKind, title: String,
    summary: String, urgency: ProactiveUrgency = .normal, fingerprint: String,
    detectedAt: Date = .now, metadata: [String: String] = [:], url: String? = nil,
    projectID: UUID? = nil, projectName: String? = nil, sourceConnector: String? = nil,
    confidenceScore: Double? = nil
  ) {
    self.confidenceScore = confidenceScore
    self.projectID = projectID
    self.projectName = projectName
    self.sourceConnector = sourceConnector
    self.id = id
    self.watcherID = watcherID
    self.kind = kind
    self.title = title
    self.summary = summary
    self.urgency = urgency
    self.fingerprint = fingerprint
    self.detectedAt = detectedAt
    self.metadata = metadata
    self.url = url
  }

  public static let promptKey = "prompt"
  /// Set to "true" on signals whose text came from outside Otto (email, chat, issues).
  public static let untrustedKey = "untrusted"

  /// Whether any of its text came from outside the Mac: a connector, GitHub or an explicit flag.
  public var isExternal: Bool {
    sourceConnector != nil || kind == .connectorPoll || kind == .githubRepo
      || metadata[Self.untrustedKey] == "true"
  }
}

public enum ProactiveSuggestionStatus: String, Codable, Sendable, CaseIterable {
  case pending
  case accepted
  case dismissed
  case promoted
  case expired
}

public enum ProactiveAction: Codable, Sendable, Equatable {
  case runPrompt(agent: String?, prompt: String)
  case openURL(String)
  case createRoutine(name: String, cron: String, prompt: String)
}

/// An "Otto noticed…" card: what Otto saw, why it matters, and the one thing it offers to do.
public struct ProactiveSuggestion: Codable, Sendable, Equatable, Identifiable {
  public var id: UUID
  public var title: String
  public var reason: String
  /// Where it came from, e.g. "GitHub · acme/api" or the agent that proposed it.
  public var source: String
  public var watcherID: UUID?
  public var watcherKind: ProactiveWatcherKind?
  public var signalFingerprint: String?
  public var urgency: ProactiveUrgency
  public var proposedAction: ProactiveAction
  public var status: ProactiveSuggestionStatus
  public var createdAt: Date
  public var expiresAt: Date?
  public var resolvedAt: Date?
  /// The project it is about, when Otto could tell.
  public var projectID: UUID?
  public var projectName: String?
  /// The connected integration it came from, when there was exactly one.
  public var sourceConnector: String?
  /// Every signal folded into it. A project digest has several.
  public var relatedSignalIDs: [UUID]
  /// One line per signal, external text fenced as untrusted. Shown as "Why Otto thinks so".
  public var evidence: [String]
  /// 0…1: how corroborated it is, blended with what the person found useful before.
  public var confidenceScore: Double?

  public init(
    id: UUID = UUID(), title: String, reason: String, source: String, watcherID: UUID? = nil,
    watcherKind: ProactiveWatcherKind? = nil, signalFingerprint: String? = nil,
    urgency: ProactiveUrgency = .normal, proposedAction: ProactiveAction,
    status: ProactiveSuggestionStatus = .pending, createdAt: Date = .now, expiresAt: Date? = nil,
    resolvedAt: Date? = nil, projectID: UUID? = nil, projectName: String? = nil,
    sourceConnector: String? = nil, relatedSignalIDs: [UUID] = [], evidence: [String] = [],
    confidenceScore: Double? = nil
  ) {
    self.projectID = projectID
    self.projectName = projectName
    self.sourceConnector = sourceConnector
    self.relatedSignalIDs = relatedSignalIDs
    self.evidence = evidence
    self.confidenceScore = confidenceScore
    self.id = id
    self.title = title
    self.reason = reason
    self.source = source
    self.watcherID = watcherID
    self.watcherKind = watcherKind
    self.signalFingerprint = signalFingerprint
    self.urgency = urgency
    self.proposedAction = proposedAction
    self.status = status
    self.createdAt = createdAt
    self.expiresAt = expiresAt
    self.resolvedAt = resolvedAt
  }

  /// The suggestion a watcher signal becomes: open its link if it has one, otherwise offer the
  /// follow-up prompt the checker wrote.
  public init(signal: ProactiveSignal, source: String, expiresIn: TimeInterval? = 3 * 24 * 60 * 60)
  {
    let action: ProactiveAction
    if let prompt = signal.metadata[ProactiveSignal.promptKey], !prompt.isEmpty {
      action = .runPrompt(agent: nil, prompt: prompt)
    } else if let url = signal.url {
      action = .openURL(url)
    } else {
      action = .runPrompt(agent: nil, prompt: signal.summary)
    }
    self.init(
      title: signal.title, reason: signal.summary, source: source, watcherID: signal.watcherID,
      watcherKind: signal.kind, signalFingerprint: signal.fingerprint, urgency: signal.urgency,
      proposedAction: action, createdAt: signal.detectedAt,
      expiresAt: expiresIn.map { signal.detectedAt.addingTimeInterval($0) },
      projectID: signal.projectID, projectName: signal.projectName,
      sourceConnector: signal.sourceConnector, confidenceScore: signal.confidenceScore)
  }

  private enum CodingKeys: String, CodingKey {
    case id, title, reason, source, watcherID, watcherKind, signalFingerprint, urgency
    case proposedAction, status, createdAt, expiresAt, resolvedAt, projectID, projectName
    case sourceConnector, relatedSignalIDs, evidence, confidenceScore
  }

  /// Decodes v1 files too: every v2 field is optional or defaults to empty.
  public init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    id = try values.decode(UUID.self, forKey: .id)
    title = try values.decode(String.self, forKey: .title)
    reason = try values.decode(String.self, forKey: .reason)
    source = try values.decode(String.self, forKey: .source)
    watcherID = try values.decodeIfPresent(UUID.self, forKey: .watcherID)
    watcherKind = try? values.decodeIfPresent(ProactiveWatcherKind.self, forKey: .watcherKind)
    signalFingerprint = try values.decodeIfPresent(String.self, forKey: .signalFingerprint)
    urgency = try values.decodeIfPresent(ProactiveUrgency.self, forKey: .urgency) ?? .normal
    proposedAction = try values.decode(ProactiveAction.self, forKey: .proposedAction)
    status = try values.decodeIfPresent(ProactiveSuggestionStatus.self, forKey: .status) ?? .pending
    createdAt = try values.decode(Date.self, forKey: .createdAt)
    expiresAt = try values.decodeIfPresent(Date.self, forKey: .expiresAt)
    resolvedAt = try values.decodeIfPresent(Date.self, forKey: .resolvedAt)
    projectID = try values.decodeIfPresent(UUID.self, forKey: .projectID)
    projectName = try values.decodeIfPresent(String.self, forKey: .projectName)
    sourceConnector = try values.decodeIfPresent(String.self, forKey: .sourceConnector)
    relatedSignalIDs = try values.decodeIfPresent([UUID].self, forKey: .relatedSignalIDs) ?? []
    evidence = try values.decodeIfPresent([String].self, forKey: .evidence) ?? []
    confidenceScore = try values.decodeIfPresent(Double.self, forKey: .confidenceScore)
  }

  public func isExpired(at now: Date) -> Bool { expiresAt.map { $0 <= now } ?? false }

  /// Built from watcher signals about one project (v2), as opposed to an agent's proposal.
  public var isProjectDigest: Bool { projectID != nil && !relatedSignalIDs.isEmpty }

  /// Lowercased, whitespace-collapsed title used to spot repeats.
  public var normalizedTitle: String { Self.normalize(title) }

  public static func normalize(_ text: String) -> String {
    text.lowercased().split(whereSeparator: { $0.isWhitespace || $0.isPunctuation })
      .joined(separator: " ")
  }
}

/// Written when the user marks a suggestion "Not useful". Every field that is set must match;
/// a rule with nothing set matches nothing.
public struct ProactiveSuppressionRule: Codable, Sendable, Equatable, Identifiable {
  public var id: UUID
  public var source: String?
  public var watcherKind: ProactiveWatcherKind?
  public var containsKeyword: String?
  public var createdAt: Date
  public var reason: String

  public init(
    id: UUID = UUID(), source: String? = nil, watcherKind: ProactiveWatcherKind? = nil,
    containsKeyword: String? = nil, createdAt: Date = .now, reason: String = "Not useful"
  ) {
    self.id = id
    self.source = source
    self.watcherKind = watcherKind
    self.containsKeyword = containsKeyword
    self.createdAt = createdAt
    self.reason = reason
  }

  public var isEmpty: Bool {
    source == nil && watcherKind == nil
      && (containsKeyword?.trimmingCharacters(in: .whitespaces).isEmpty ?? true)
  }

  public func matches(_ suggestion: ProactiveSuggestion) -> Bool {
    guard !isEmpty else { return false }
    if let source, source.caseInsensitiveCompare(suggestion.source) != .orderedSame {
      return false
    }
    if let watcherKind, watcherKind != suggestion.watcherKind { return false }
    if let keyword = containsKeyword.map(ProactiveSuggestion.normalize), !keyword.isEmpty {
      let haystack = ProactiveSuggestion.normalize(suggestion.title + " " + suggestion.reason)
      if !haystack.contains(keyword) { return false }
    }
    return true
  }
}

/// What "Make this a routine" hands to the routine editor.
public struct ProactiveRoutineBlueprint: Codable, Sendable, Equatable {
  public var name: String
  public var cron: String
  public var prompt: String
  public var agent: String?
  public var sourceSuggestionID: UUID

  public init(
    name: String, cron: String, prompt: String, agent: String? = nil, sourceSuggestionID: UUID
  ) {
    self.name = name
    self.cron = cron
    self.prompt = prompt
    self.agent = agent
    self.sourceSuggestionID = sourceSuggestionID
  }

  /// Weekdays at 9:00 unless the suggestion named its own schedule.
  public static let defaultCron = "0 9 * * 1-5"
}

// MARK: - Watch policy (v2)

/// What Otto may watch on its own, persisted to `.otto/proactive/policy.json`. A source the
/// person turns off stays off: Auto-Tap never re-enables it, only the person can.
///
/// v2.1: local sources (Git, Home cards, return-from-away) are watched by default. A global
/// switch and a snooze stop every watcher. Nothing in here is a credential.
///
/// v2.2: external feed sources (Gmail, Calendar, and MCP servers Otto recognises as feeds) are
/// watched by default too, unless the person turned them off. Turning one off is permanent:
/// only the person can turn it back on.
public struct ProactiveWatchPolicy: Codable, Sendable, Equatable {
  public var schemaVersion: Int
  /// Auto-Tap creates watchers for projects and connections without being asked.
  public var autoTapEnabled: Bool
  /// Sources the person turned on explicitly, honoured even with Auto-Tap off.
  public var enabledSources: [String]
  /// Sources the person turned off. Wins over everything else.
  public var disabledSources: [String]
  public var quietHours: QuietHoursPolicy
  /// Urgent pushes per day; the rest wait on Home.
  public var maxDailyPushes: Int
  /// The global switch: off means no watcher runs at all.
  public var proactiveEnabled: Bool
  /// Snooze: no watcher runs before this moment.
  public var pausedUntil: Date?
  /// What counts as noise, dropped before Home or the Brain sees it.
  public var noise: ProactiveNoisePolicy
  /// How each opted-in MCP server is read, keyed by source key (`mcp:<server>`). Tool names
  /// and plain arguments only: the server's command, URL and credentials are never stored.
  public var mcpRecipes: [String: ProactiveMCPPollRecipe]
  /// v2.2: external feed sources are watched without an explicit opt-in. A source the person
  /// turned off stays off whatever this says.
  public var feedSourcesOnByDefault: Bool

  public init(
    autoTapEnabled: Bool = true, enabledSources: [String] = [], disabledSources: [String] = [],
    quietHours: QuietHoursPolicy = .proactiveDefault, maxDailyPushes: Int = 5,
    proactiveEnabled: Bool = true, pausedUntil: Date? = nil,
    noise: ProactiveNoisePolicy = .default, mcpRecipes: [String: ProactiveMCPPollRecipe] = [:],
    feedSourcesOnByDefault: Bool = true
  ) {
    schemaVersion = 3
    self.feedSourcesOnByDefault = feedSourcesOnByDefault
    self.autoTapEnabled = autoTapEnabled
    self.enabledSources = enabledSources
    self.disabledSources = disabledSources
    self.quietHours = quietHours
    self.maxDailyPushes = max(maxDailyPushes, 0)
    self.proactiveEnabled = proactiveEnabled
    self.pausedUntil = pausedUntil
    self.noise = noise
    self.mcpRecipes = mcpRecipes
  }

  private enum CodingKeys: String, CodingKey {
    case schemaVersion, autoTapEnabled, enabledSources, disabledSources, quietHours
    case maxDailyPushes, proactiveEnabled, pausedUntil, noise, mcpRecipes, feedSourcesOnByDefault
  }

  public init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    schemaVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
    autoTapEnabled = try values.decodeIfPresent(Bool.self, forKey: .autoTapEnabled) ?? true
    enabledSources = try values.decodeIfPresent([String].self, forKey: .enabledSources) ?? []
    disabledSources = try values.decodeIfPresent([String].self, forKey: .disabledSources) ?? []
    quietHours =
      try values.decodeIfPresent(QuietHoursPolicy.self, forKey: .quietHours) ?? .proactiveDefault
    maxDailyPushes = max(try values.decodeIfPresent(Int.self, forKey: .maxDailyPushes) ?? 5, 0)
    proactiveEnabled = try values.decodeIfPresent(Bool.self, forKey: .proactiveEnabled) ?? true
    pausedUntil = try values.decodeIfPresent(Date.self, forKey: .pausedUntil)
    noise = try values.decodeIfPresent(ProactiveNoisePolicy.self, forKey: .noise) ?? .default
    mcpRecipes =
      try values.decodeIfPresent([String: ProactiveMCPPollRecipe].self, forKey: .mcpRecipes) ?? [:]
    feedSourcesOnByDefault =
      try values.decodeIfPresent(Bool.self, forKey: .feedSourcesOnByDefault) ?? true
  }

  /// Whether watchers may run at `date`: the global switch is on and no snooze is active.
  public func isActive(at date: Date) -> Bool {
    guard proactiveEnabled else { return false }
    if let pausedUntil, pausedUntil > date { return false }
    return true
  }

  /// False when the person turned off any of `keys` (a source, its project or its connector).
  public func isWatching(_ keys: [String]) -> Bool {
    !keys.contains { disabledSources.contains($0) }
  }

  /// Whether the person turned on any of `keys` themselves.
  public func isExplicitlyEnabled(_ keys: [String]) -> Bool {
    keys.contains { enabledSources.contains($0) }
  }

  /// Whether Auto-Tap may create a watcher for `keys` that does not exist yet. An opt-in
  /// (external) source needs the person's explicit yes; Auto-Tap alone is never enough.
  public func mayAutoTap(_ keys: [String], optIn: Bool = false) -> Bool {
    guard isWatching(keys) else { return false }
    if optIn { return isExplicitlyEnabled(keys) }
    return autoTapEnabled || isExplicitlyEnabled(keys)
  }

  /// Whether an external source (mail, calendar, an MCP feed) may be read: the person turned
  /// it on, or feeds are on by default and Auto-Tap is on. Never true for a source the person
  /// turned off; check `isWatching` too.
  public func allowsExternal(_ ownKeys: [String]) -> Bool {
    isExplicitlyEnabled(ownKeys) || (feedSourcesOnByDefault && autoTapEnabled)
  }

  public mutating func setWatching(_ key: String, _ watching: Bool) {
    let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !key.isEmpty else { return }
    disabledSources.removeAll { $0 == key }
    enabledSources.removeAll { $0 == key }
    if watching { enabledSources.append(key) } else { disabledSources.append(key) }
  }

  public static let `default` = ProactiveWatchPolicy()
}

// MARK: - Noise (v2.1)

/// What Otto drops before it reaches Home or the Project Brain. Built-in rules (no-reply
/// senders, bots, newsletters, "ok"/"thanks"/emoji-only chatter) always apply; these lists add
/// to them.
public struct ProactiveNoisePolicy: Codable, Sendable, Equatable {
  /// Addresses, names or fragments, e.g. `alerts@acme.com` or `standup-bot`.
  public var ignoredSenders: [String]
  /// Channel names or ids, with or without `#`.
  public var ignoredChannels: [String]
  /// Words or phrases; any item containing one is dropped.
  public var ignoredKeywords: [String]
  public var dropBotMessages: Bool
  public var dropNewsletters: Bool

  public init(
    ignoredSenders: [String] = [], ignoredChannels: [String] = [], ignoredKeywords: [String] = [],
    dropBotMessages: Bool = true, dropNewsletters: Bool = true
  ) {
    self.ignoredSenders = ignoredSenders
    self.ignoredChannels = ignoredChannels
    self.ignoredKeywords = ignoredKeywords
    self.dropBotMessages = dropBotMessages
    self.dropNewsletters = dropNewsletters
  }

  private enum CodingKeys: String, CodingKey {
    case ignoredSenders, ignoredChannels, ignoredKeywords, dropBotMessages, dropNewsletters
  }

  public init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    ignoredSenders = try values.decodeIfPresent([String].self, forKey: .ignoredSenders) ?? []
    ignoredChannels = try values.decodeIfPresent([String].self, forKey: .ignoredChannels) ?? []
    ignoredKeywords = try values.decodeIfPresent([String].self, forKey: .ignoredKeywords) ?? []
    dropBotMessages = try values.decodeIfPresent(Bool.self, forKey: .dropBotMessages) ?? true
    dropNewsletters = try values.decodeIfPresent(Bool.self, forKey: .dropNewsletters) ?? true
  }

  public static let `default` = ProactiveNoisePolicy()
}

// MARK: - MCP poll recipes (v2.1)

/// Narrows what an MCP poll counts as new, e.g. one channel.
public struct ProactiveMCPItemFilter: Codable, Sendable, Equatable {
  public var channel: String?
  public var containsText: String?

  public init(channel: String? = nil, containsText: String? = nil) {
    self.channel = channel
    self.containsText = containsText
  }
}

/// How Otto reads one MCP server: which read-only tool, with which plain arguments. The
/// server's transport (and any credential in it) is resolved from the person's own
/// configuration at poll time and is never part of a recipe.
public struct ProactiveMCPPollRecipe: Codable, Sendable, Equatable {
  /// The server's name as configured, e.g. `discord`.
  public var serverName: String
  public var toolName: String
  public var arguments: [String: String]
  public var filter: ProactiveMCPItemFilter?
  /// Seconds between polls; nil uses ten minutes.
  public var intervalSeconds: TimeInterval?
  /// v2.2: a read-only listing of containers (channels, teams…) to read the feed tool in.
  public var container: ProactiveMCPContainerStep?

  public init(
    serverName: String, toolName: String, arguments: [String: String] = [:],
    filter: ProactiveMCPItemFilter? = nil, intervalSeconds: TimeInterval? = nil,
    container: ProactiveMCPContainerStep? = nil
  ) {
    self.container = container
    self.serverName = serverName
    self.toolName = toolName
    self.arguments = arguments
    self.filter = filter
    self.intervalSeconds = intervalSeconds
  }

  public var sourceKey: String { ProactiveSourceKey.mcp(serverName) }
}

/// The first step of a two-step poll (v2.2): a read-only tool that lists containers, such as
/// Slack channels or Linear teams. Otto reads the feed tool once in each of the first few
/// active, non-archived containers, filling `idArgument` with the container's id.
public struct ProactiveMCPContainerStep: Codable, Sendable, Equatable {
  public var toolName: String
  public var arguments: [String: String]
  /// The feed tool's argument that takes the container id, e.g. `channel_id`.
  public var idArgument: String
  /// How many containers to read per poll; nil uses the default (4).
  public var maxContainers: Int?

  public init(
    toolName: String, arguments: [String: String] = [:], idArgument: String,
    maxContainers: Int? = nil
  ) {
    self.toolName = toolName
    self.arguments = arguments
    self.idArgument = idArgument
    self.maxContainers = maxContainers
  }
}

// MARK: - Source status (v2.1)

public enum ProactiveSourceCategory: String, Codable, Sendable, CaseIterable {
  /// On this Mac: Git checkouts, Home cards, returning from away. Watched by default.
  case local
  /// A project's GitHub repository, read with the person's own `gh`.
  case project
  /// Mail, calendar and MCP servers. Feeds are watched by default (v2.2) until turned off.
  case external
}

public enum ProactiveSourceState: String, Codable, Sendable, CaseIterable {
  case enabled
  /// External and not turned on yet; one tap away.
  case availableForOptIn
  /// The person turned it off. Otto never turns it back on by itself.
  case disabledByUser
  /// Otto cannot read it (no transport, unsupported, restricted to bots).
  case unavailable
  /// v2.2: a tool rather than a feed (a code runner, a docs search…): nothing to watch.
  case notAFeed
}

/// One row of "What Otto watches": safe to show and to log (no addresses or credentials).
public struct ProactiveSourceStatus: Codable, Sendable, Equatable, Identifiable {
  public var sourceKey: String
  public var name: String
  /// git, github, home, wake, gmail, calendar, mcp, token…
  public var kind: String
  public var category: ProactiveSourceCategory
  public var state: ProactiveSourceState
  /// For MCP servers: where the configuration came from (otto, claudeCode, codex, cursor).
  public var origin: String?
  /// For MCP servers: the tool Otto reads with, once chosen.
  public var toolName: String?
  public var lastCheckedAt: Date?
  public var lastError: String?
  public var note: String?

  public var id: String { sourceKey }

  public init(
    sourceKey: String, name: String, kind: String, category: ProactiveSourceCategory,
    state: ProactiveSourceState, origin: String? = nil, toolName: String? = nil,
    lastCheckedAt: Date? = nil, lastError: String? = nil, note: String? = nil
  ) {
    self.sourceKey = sourceKey
    self.name = name
    self.kind = kind
    self.category = category
    self.state = state
    self.origin = origin
    self.toolName = toolName
    self.lastCheckedAt = lastCheckedAt
    self.lastError = lastError
    self.note = note
  }
}

/// Source identities shared by the policy, Auto-Tap and the tools.
public enum ProactiveSourceKey {
  public static let wake = "wake"
  public static func project(_ id: UUID) -> String { "project:\(id.uuidString.lowercased())" }
  public static func git(_ path: String) -> String {
    "git:" + URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
  }
  public static func github(_ slug: String) -> String { "github:\(slug.lowercased())" }
  public static func home(_ cardID: UUID) -> String { "home:\(cardID.uuidString.lowercased())" }
  public static func connector(_ id: String) -> String { "connector:\(id)" }
  /// An MCP server, by its configured name: `mcp:discord`.
  public static func mcp(_ serverName: String) -> String {
    "mcp:" + normalizedServerName(serverName)
  }

  /// Lowercased, with anything but letters, digits, `-` and `_` turned into `-`.
  public static func normalizedServerName(_ name: String) -> String {
    let lowered = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    var output = ""
    for character in lowered.prefix(80) {
      output.append(
        character.isASCII
          && (character.isLetter || character.isNumber || character == "-" || character == "_")
          ? character : "-")
    }
    return output
  }

  /// External sources (mail, calendar, MCP servers). Only the person can turn one back on
  /// after turning it off, and agents can never force one on.
  public static func requiresOptIn(_ key: String) -> Bool {
    key.hasPrefix("connector:") || key.hasPrefix("mcp:")
  }

  public static func category(of key: String) -> ProactiveSourceCategory {
    if requiresOptIn(key) { return .external }
    if key.hasPrefix("github:") { return .project }
    return .local
  }

  /// Every key that can switch `watcher` off: its own source, its project and its connector.
  public static func keys(for watcher: ProactiveWatcher) -> [String] {
    var keys: [String] = []
    if let key = watcher.config.sourceKey { keys.append(key) }
    if let projectID = watcher.projectID { keys.append(project(projectID)) }
    if let connectorID = watcher.config.connectorID {
      keys.append(connector(connectorID))
      if connectorID.hasPrefix("mcp:"), !keys.contains(connectorID) { keys.append(connectorID) }
    }
    if watcher.kind == .macWake { keys.append(wake) }
    return keys
  }
}
