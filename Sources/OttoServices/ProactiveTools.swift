import Foundation
import OttoApplicationTools
import OttoModels
import OttoTools

// MCP tools for the Proactive Engine. They sit next to DailyBriefTools and HomeCardTools in
// OttoServices because the stores they drive live here.

public struct ProactiveProposeInput: Codable, Sendable {
  public var title: String
  public var reason: String
  public var source: String?
  public var urgency: String?
  public var actionPrompt: String?
  public var agent: String?
  public var url: String?
  public var expiresInHours: Double?
  public init(
    title: String, reason: String, source: String? = nil, urgency: String? = nil,
    actionPrompt: String? = nil, agent: String? = nil, url: String? = nil,
    expiresInHours: Double? = nil
  ) {
    self.title = title
    self.reason = reason
    self.source = source
    self.urgency = urgency
    self.actionPrompt = actionPrompt
    self.agent = agent
    self.url = url
    self.expiresInHours = expiresInHours
  }
}

public struct ProactiveProposeOutput: Codable, Sendable, Equatable {
  /// added, duplicate or suppressed.
  public var status: String
  public var id: UUID?
  public var note: String
}

public struct ProactiveListSuggestionsInput: Codable, Sendable {
  public var includeDismissed: Bool?
  public init(includeDismissed: Bool? = nil) { self.includeDismissed = includeDismissed }
}

public struct ProactiveListSuggestionsOutput: Codable, Sendable, Equatable {
  public var suggestions: [ProactiveSuggestion]
}

public struct ProactiveListWatchersInput: Codable, Sendable {
  public init() {}
}

public struct ProactiveListWatchersOutput: Codable, Sendable, Equatable {
  public var watchers: [ProactiveWatcher]
}

public struct ProactiveCreateWatcherInput: Codable, Sendable {
  public var name: String
  public var kind: String
  public var target: String?
  public var intervalMinutes: Double?
  public var thresholdPercent: Double?
  public init(
    name: String, kind: String, target: String? = nil, intervalMinutes: Double? = nil,
    thresholdPercent: Double? = nil
  ) {
    self.name = name
    self.kind = kind
    self.target = target
    self.intervalMinutes = intervalMinutes
    self.thresholdPercent = thresholdPercent
  }
}

public struct ProactiveCreateWatcherOutput: Codable, Sendable, Equatable {
  public var watcher: ProactiveWatcher
  public var note: String
}

public struct ProactiveProposeSuggestionTool: OttoTool {
  public static let definition = ToolDefinition(
    name: "proactive.propose_suggestion",
    description:
      "Offers the user an \"Otto noticed…\" suggestion: something you saw that is worth acting on, with one concrete follow-up. Only propose things with real value; Otto drops repeats and anything the user has marked Not useful.",
    inputSchema: .objectSchema(
      properties: [
        "title": .stringSchema(description: "Short headline of what you noticed"),
        "reason": .stringSchema(description: "One or two sentences on why it matters now"),
        "source": .stringSchema(description: "Where it came from, e.g. GitHub · acme/api"),
        "urgency": .stringSchema(description: "low, normal or urgent. Default normal"),
        "actionPrompt": .stringSchema(
          description: "The prompt Otto should run if the user accepts"),
        "agent": .stringSchema(description: "Optional agent name to run actionPrompt"),
        "url": .stringSchema(description: "Optional https link to open instead of a prompt"),
        "expiresInHours": .numberSchema(description: "Hours until it lapses. Default 72"),
      ], required: ["title", "reason"]),
    outputSchema: .objectSchema(), requiredScopes: [.canvasWrite], riskLevel: .reversible)
  private let handler:
    @Sendable (ProactiveProposeInput, ToolContext) async throws -> ProactiveProposeOutput
  public init(
    handler:
      @escaping @Sendable (ProactiveProposeInput, ToolContext) async throws ->
      ProactiveProposeOutput
  ) { self.handler = handler }
  public func call(_ input: ProactiveProposeInput, context: ToolContext) async throws
    -> ProactiveProposeOutput
  { try await handler(input, context) }
}

public struct ProactiveListSuggestionsTool: OttoTool {
  public static let definition = ToolDefinition(
    name: "proactive.list_suggestions",
    description:
      "Lists Otto's pending suggestions, or every recent one with includeDismissed, so you can avoid proposing duplicates.",
    inputSchema: .objectSchema(
      properties: ["includeDismissed": .booleanSchema(description: "Include handled ones")]),
    outputSchema: .objectSchema(), requiredScopes: [.agentRead], riskLevel: .read)
  private let handler:
    @Sendable (ProactiveListSuggestionsInput) async throws -> ProactiveListSuggestionsOutput
  public init(
    handler:
      @escaping @Sendable (ProactiveListSuggestionsInput) async throws ->
      ProactiveListSuggestionsOutput
  ) { self.handler = handler }
  public func call(_ input: ProactiveListSuggestionsInput, context: ToolContext) async throws
    -> ProactiveListSuggestionsOutput
  { try await handler(input) }
}

public struct ProactiveListWatchersTool: OttoTool {
  public static let definition = ToolDefinition(
    name: "proactive.list_watchers",
    description:
      "Lists the deterministic watchers Otto runs (GitHub repos, Git checkouts, Home card metrics, wake) with their last check and error.",
    inputSchema: .objectSchema(), outputSchema: .objectSchema(), requiredScopes: [.agentRead],
    riskLevel: .read)
  private let handler: @Sendable () async throws -> ProactiveListWatchersOutput
  public init(handler: @escaping @Sendable () async throws -> ProactiveListWatchersOutput) {
    self.handler = handler
  }
  public func call(_ input: ProactiveListWatchersInput, context: ToolContext) async throws
    -> ProactiveListWatchersOutput
  { try await handler() }
}

public struct ProactiveCreateWatcherTool: OttoTool {
  public static let definition = ToolDefinition(
    name: "proactive.create_watcher",
    description:
      "Creates a watcher that checks something on a schedule without using a model and raises a suggestion only when it changes. Kinds: githubRepo (target owner/name: new issues and PRs), gitWorkspace (target folder: uncommitted or unpushed work), homeCardDelta (target Home card title: metrics moving by thresholdPercent), macWake (no target: catch-up after 30+ minutes away).",
    inputSchema: .objectSchema(
      properties: [
        "name": .stringSchema(description: "Short name, e.g. Otto issues"),
        "kind": .stringSchema(description: "githubRepo, gitWorkspace, homeCardDelta or macWake"),
        "target": .stringSchema(description: "owner/name, a folder path or a Home card title"),
        "intervalMinutes": .numberSchema(description: "How often to check. Default 15"),
        "thresholdPercent": .numberSchema(
          description: "homeCardDelta only: change that counts. Default 20"),
      ], required: ["name", "kind"]),
    outputSchema: .objectSchema(), requiredScopes: [.canvasWrite], riskLevel: .reversible)
  private let handler:
    @Sendable (ProactiveCreateWatcherInput) async throws -> ProactiveCreateWatcherOutput
  public init(
    handler:
      @escaping @Sendable (ProactiveCreateWatcherInput) async throws ->
      ProactiveCreateWatcherOutput
  ) { self.handler = handler }
  public func call(_ input: ProactiveCreateWatcherInput, context: ToolContext) async throws
    -> ProactiveCreateWatcherOutput
  { try await handler(input) }
}

// MARK: v2 tools

public struct ProactiveAutoTapStatusInput: Codable, Sendable {
  public init() {}
}

public struct ProactiveAutoTapStatusOutput: Codable, Sendable, Equatable {
  public struct WatcherLine: Codable, Sendable, Equatable {
    public var name: String
    public var kind: String
    public var enabled: Bool
    public var source: String?
    public var project: String?
    public var connector: String?
    public var lastCheckedAt: Date?
    public var lastError: String?
  }

  public struct ProjectLine: Codable, Sendable, Equatable {
    public var id: UUID
    public var name: String
    public var watchers: Int
    public var watching: Bool
  }

  public struct LearningLine: Codable, Sendable, Equatable {
    public var key: String
    public var accepted: Int
    public var dismissed: Int
    public var promoted: Int
    public var relevance: Double
  }

  public var policy: ProactiveWatchPolicy
  public var backgroundRunning: Bool
  public var watchers: [WatcherLine]
  public var connectors: [ProactiveConnectorDescriptor]
  public var projects: [ProjectLine]
  public var learning: [LearningLine]
  public var pendingSuggestions: Int
  public var lastCycle: ProactiveCycleReport?
  public var lastAutoTap: ProactiveAutoTapReport?
}

public struct ProactiveSetSourceWatchingInput: Codable, Sendable {
  public var source: String
  public var watching: Bool
  public init(source: String, watching: Bool) {
    self.source = source
    self.watching = watching
  }
}

public struct ProactiveSetSourceWatchingOutput: Codable, Sendable, Equatable {
  public var source: String
  public var watching: Bool
  public var affectedWatchers: Int
  public var note: String
}

public struct ProactiveRunCycleInput: Codable, Sendable {
  public var reconcile: Bool?
  public init(reconcile: Bool? = nil) { self.reconcile = reconcile }
}

public struct ProactiveRunCycleOutput: Codable, Sendable, Equatable {
  public var cycle: ProactiveCycleReport
  public var autoTap: ProactiveAutoTapReport?
  public var pendingSuggestions: Int
}

public struct ProactiveAutoTapStatusTool: OttoTool {
  public static let definition = ToolDefinition(
    name: "proactive.auto_tap_status",
    description:
      "Shows what Otto watches on its own: the watch policy (Auto-Tap, sources turned off, quiet hours, daily push cap), every watcher with its project and connection, the connections it can and cannot read, and what it has learned from Do it / Not useful / Make routine. Names and counts only, never addresses or tokens.",
    inputSchema: .objectSchema(), outputSchema: .objectSchema(), requiredScopes: [.agentRead],
    riskLevel: .read)
  private let handler: @Sendable () async throws -> ProactiveAutoTapStatusOutput
  public init(handler: @escaping @Sendable () async throws -> ProactiveAutoTapStatusOutput) {
    self.handler = handler
  }
  public func call(_ input: ProactiveAutoTapStatusInput, context: ToolContext) async throws
    -> ProactiveAutoTapStatusOutput
  { try await handler() }
}

public struct ProactiveSetSourceWatchingTool: OttoTool {
  public static let definition = ToolDefinition(
    name: "proactive.set_source_watching",
    description:
      "Turns Otto's watching of one source on or off, and remembers it: a source turned off is never turned back on automatically. source is a project name, a connection name (e.g. Gmail), or a key from proactive.auto_tap_status such as project:<id>, connector:gmail:<id>, github:owner/name, git:/path, home:<card id> or wake.",
    inputSchema: .objectSchema(
      properties: [
        "source": .stringSchema(description: "Project or connection name, or a source key"),
        "watching": .booleanSchema(description: "true to watch, false to stop watching"),
      ], required: ["source", "watching"]),
    outputSchema: .objectSchema(), requiredScopes: [.canvasWrite], riskLevel: .reversible)
  private let handler:
    @Sendable (ProactiveSetSourceWatchingInput) async throws -> ProactiveSetSourceWatchingOutput
  public init(
    handler:
      @escaping @Sendable (ProactiveSetSourceWatchingInput) async throws ->
      ProactiveSetSourceWatchingOutput
  ) { self.handler = handler }
  public func call(_ input: ProactiveSetSourceWatchingInput, context: ToolContext) async throws
    -> ProactiveSetSourceWatchingOutput
  { try await handler(input) }
}

public struct ProactiveRunCycleTool: OttoTool {
  public static let definition = ToolDefinition(
    name: "proactive.run_cycle",
    description:
      "Runs Otto's watchers that are due now, reads related signals together into project suggestions, updates what it has learned, and pushes anything urgent outside quiet hours. Set reconcile to also refresh Auto-Tap watchers first. Watchers only read; nothing is sent or changed.",
    inputSchema: .objectSchema(
      properties: [
        "reconcile": .booleanSchema(description: "Refresh Auto-Tap watchers first. Default false")
      ]),
    outputSchema: .objectSchema(), requiredScopes: [.agentRead], riskLevel: .reversible)
  private let handler: @Sendable (ProactiveRunCycleInput) async throws -> ProactiveRunCycleOutput
  public init(
    handler: @escaping @Sendable (ProactiveRunCycleInput) async throws -> ProactiveRunCycleOutput
  ) { self.handler = handler }
  public func call(_ input: ProactiveRunCycleInput, context: ToolContext) async throws
    -> ProactiveRunCycleOutput
  { try await handler(input) }
}

/// Validation shared by the tools and any future UI, kept free of ApplicationServices so it can
/// be tested on its own.
public enum ProactiveToolSupport {
  public static func urgency(_ raw: String?) throws -> ProactiveUrgency {
    guard let raw = raw?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty else {
      return .normal
    }
    guard let urgency = ProactiveUrgency(rawValue: raw) else {
      throw ToolRegistryError.invalidInput("Use urgency low, normal or urgent")
    }
    return urgency
  }

  public static func kind(_ raw: String) throws -> ProactiveWatcherKind {
    let key = raw.trimmingCharacters(in: .whitespaces).lowercased()
      .replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "")
    switch key {
    case "githubrepo", "github": return .githubRepo
    case "gitworkspace", "git": return .gitWorkspace
    case "homecarddelta", "homecard", "home": return .homeCardDelta
    case "macwake", "wake": return .macWake
    case "connectorpoll", "connector":
      throw ToolRegistryError.invalidInput(
        "Connector watchers are created by Auto-Tap; turn a connection on with proactive.set_source_watching"
      )
    case "calendarupcoming", "calendar":
      throw ToolRegistryError.invalidInput("Calendar watchers are not available yet")
    default:
      throw ToolRegistryError.invalidInput(
        "Use kind githubRepo, gitWorkspace, homeCardDelta or macWake")
    }
  }

  public static func suggestion(from input: ProactiveProposeInput, defaultSource: String, now: Date)
    throws -> ProactiveSuggestion
  {
    let title = input.title.trimmingCharacters(in: .whitespacesAndNewlines)
    let reason = input.reason.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !title.isEmpty, !reason.isEmpty else {
      throw ToolRegistryError.invalidInput("Give the suggestion a title and a reason")
    }
    let action: ProactiveAction
    if let prompt = input.actionPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
      !prompt.isEmpty
    {
      let agent = input.agent?.trimmingCharacters(in: .whitespaces)
      action = .runPrompt(
        agent: agent?.isEmpty == false ? agent : nil, prompt: String(prompt.prefix(4000)))
    } else if let url = input.url?.trimmingCharacters(in: .whitespaces), url.hasPrefix("https://") {
      action = .openURL(url)
    } else {
      throw ToolRegistryError.invalidInput("Give an actionPrompt or an https url")
    }
    let hours = min(max(input.expiresInHours ?? 72, 1), 24 * 30)
    let source = input.source?.trimmingCharacters(in: .whitespacesAndNewlines)
    return ProactiveSuggestion(
      title: title, reason: reason,
      source: source?.isEmpty == false ? source! : defaultSource,
      urgency: try urgency(input.urgency), proposedAction: action, createdAt: now,
      expiresAt: now.addingTimeInterval(hours * 3600))
  }

  public static func watcher(from input: ProactiveCreateWatcherInput, now: Date) throws
    -> ProactiveWatcher
  {
    let kind = try kind(input.kind)
    let target = input.target?.trimmingCharacters(in: .whitespacesAndNewlines)
    switch kind {
    case .githubRepo:
      guard let target, GitHubRepoWatcherChecker.isValidRepository(target) else {
        throw ToolRegistryError.invalidInput("Set target to the repository as owner/name")
      }
    case .gitWorkspace:
      var isDirectory: ObjCBool = false
      guard let target,
        FileManager.default.fileExists(
          atPath: (target as NSString).expandingTildeInPath, isDirectory: &isDirectory),
        isDirectory.boolValue
      else { throw ToolRegistryError.invalidInput("Set target to an existing folder") }
    case .homeCardDelta:
      guard let target, !target.isEmpty else {
        throw ToolRegistryError.invalidInput("Set target to the Home card title")
      }
    case .macWake, .calendarUpcoming, .connectorPoll:
      break
    }
    // GitHub is polled no more than every 5 minutes to stay well inside API limits.
    let floor: Double = kind == .githubRepo ? 5 : 1
    let minutes = min(max(input.intervalMinutes ?? 15, floor), 24 * 60)
    return ProactiveWatcher(
      name: input.name, kind: kind, intervalSeconds: minutes * 60,
      config: ProactiveWatcherConfig(
        target: kind == .macWake ? nil : target,
        thresholdPercent: kind == .homeCardDelta ? input.thresholdPercent : nil),
      createdAt: now)
  }
}

extension ApplicationServices {
  func registerProactiveTools() async throws {
    try await registry.register(
      ProactiveProposeSuggestionTool { [weak self] input, context in
        guard let self else { throw ToolRegistryError.invalidInput("Otto unavailable") }
        return try await self.proposeProactiveSuggestion(input, context: context)
      })
    try await registry.register(
      ProactiveListSuggestionsTool { [weak self] input in
        guard let self else { throw ToolRegistryError.invalidInput("Otto unavailable") }
        let store = await self.proactiveSuggestions
        let suggestions =
          input.includeDismissed == true
          ? Array(await store.suggestions.sorted { $0.createdAt > $1.createdAt }.prefix(50))
          : await store.pendingSuggestions()
        return ProactiveListSuggestionsOutput(suggestions: suggestions)
      })
    try await registry.register(
      ProactiveListWatchersTool { [weak self] in
        guard let self else { throw ToolRegistryError.invalidInput("Otto unavailable") }
        return ProactiveListWatchersOutput(watchers: await self.proactiveWatchers.watchers)
      })
    try await registry.register(
      ProactiveCreateWatcherTool { [weak self] input in
        guard let self else { throw ToolRegistryError.invalidInput("Otto unavailable") }
        return try await self.createProactiveWatcher(input)
      })
    try await registry.register(
      ProactiveAutoTapStatusTool { [weak self] in
        guard let self else { throw ToolRegistryError.invalidInput("Otto unavailable") }
        return await self.proactiveAutoTapStatus()
      })
    try await registry.register(
      ProactiveSetSourceWatchingTool { [weak self] input in
        guard let self else { throw ToolRegistryError.invalidInput("Otto unavailable") }
        return try await self.setProactiveSourceWatching(input)
      })
    try await registry.register(
      ProactiveRunCycleTool { [weak self] input in
        guard let self else { throw ToolRegistryError.invalidInput("Otto unavailable") }
        let runtime = await self.proactive
        let autoTap = input.reconcile == true ? await runtime.reconcileAutoTap() : nil
        let cycle = await runtime.runCycle()
        let pending = await self.proactiveSuggestions.pendingSuggestions().count
        return ProactiveRunCycleOutput(cycle: cycle, autoTap: autoTap, pendingSuggestions: pending)
      })
  }

  func proactiveAutoTapStatus() async -> ProactiveAutoTapStatusOutput {
    let runtime = proactive
    let policy = await runtime.policy.policy
    let watchers = await proactiveWatchers.watchers
    let connectors = await runtime.connectorReader.connectors()
    var learning: [ProactiveAutoTapStatusOutput.LearningLine] = []
    for (key, tally) in await runtime.learning.tallies.sorted(by: { $0.key < $1.key }) {
      learning.append(
        .init(
          key: key, accepted: tally.accepted, dismissed: tally.dismissed,
          promoted: tally.promoted, relevance: await runtime.learning.relevance([key])))
    }
    return ProactiveAutoTapStatusOutput(
      policy: policy, backgroundRunning: runtime.isBackgroundRunning,
      watchers: watchers.map {
        .init(
          name: $0.name, kind: $0.kind.rawValue, enabled: $0.enabled, source: $0.config.sourceKey,
          project: $0.projectName, connector: $0.sourceConnector, lastCheckedAt: $0.lastCheckedAt,
          lastError: $0.lastError.map { ProactiveSanitizer.clean($0, limit: 200) })
      },
      connectors: connectors,
      projects: conversationProjects.projects.map { project in
        .init(
          id: project.id, name: project.name,
          watchers: watchers.filter { $0.projectID == project.id }.count,
          watching: policy.isWatching([ProactiveSourceKey.project(project.id)]))
      },
      learning: learning,
      pendingSuggestions: await proactiveSuggestions.pendingSuggestions().count,
      lastCycle: runtime.lastCycle, lastAutoTap: runtime.lastAutoTap)
  }

  /// Resolves a project or connection name to its source key; known keys pass through.
  func proactiveSourceKey(_ raw: String) async throws -> String {
    let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { throw ToolRegistryError.invalidInput("Name the source") }
    let prefixes = ["project:", "connector:", "github:", "git:", "home:", "mcp:"]
    if value == ProactiveSourceKey.wake || prefixes.contains(where: value.hasPrefix) {
      if value.hasPrefix("project:"), let id = UUID(uuidString: String(value.dropFirst(8))) {
        return ProactiveSourceKey.project(id)
      }
      return value
    }
    if let project = conversationProjects.projects.first(where: {
      $0.name.caseInsensitiveCompare(value) == .orderedSame
    }) {
      return ProactiveSourceKey.project(project.id)
    }
    let connectors = await proactive.connectorReader.connectors()
    if let connector = connectors.first(where: {
      $0.name.caseInsensitiveCompare(value) == .orderedSame
    }) {
      return connector.kind == "mcp" ? connector.id : ProactiveSourceKey.connector(connector.id)
    }
    throw ToolRegistryError.invalidInput(
      "No project or connection is called \(ProactiveSanitizer.clean(value, limit: 60)). Use proactive.auto_tap_status to see the sources."
    )
  }

  func setProactiveSourceWatching(_ input: ProactiveSetSourceWatchingInput) async throws
    -> ProactiveSetSourceWatchingOutput
  {
    let key = try await proactiveSourceKey(input.source)
    // Opting in to someone's mail, calendar or chat is the person's decision, never an agent's.
    if input.watching, ProactiveSourceKey.requiresOptIn(key) {
      throw ToolRegistryError.invalidInput(
        "Only the person can turn on watching an external source. Ask them to turn it on in Otto.")
    }
    _ = try await proactive.setSourceWatching(key, watching: input.watching)
    let affected = await proactiveWatchers.watchers.filter {
      ProactiveSourceKey.keys(for: $0).contains(key)
    }.count
    return ProactiveSetSourceWatchingOutput(
      source: key, watching: input.watching, affectedWatchers: affected,
      note: input.watching
        ? "Otto watches this again."
        : "Otto stopped watching this and will not turn it back on unless you ask.")
  }

  private func proposeProactiveSuggestion(
    _ input: ProactiveProposeInput, context: ToolContext
  ) async throws -> ProactiveProposeOutput {
    let suggestion = try ProactiveToolSupport.suggestion(
      from: input, defaultSource: context.actorID, now: .now)
    switch try await proactiveSuggestions.propose(suggestion) {
    case .admitted(let added):
      return ProactiveProposeOutput(
        status: "added", id: added.id, note: "Otto will show this as a suggestion.")
    case .duplicate(let existing):
      return ProactiveProposeOutput(
        status: "duplicate", id: existing, note: "Otto already raised this recently.")
    case .suppressed:
      return ProactiveProposeOutput(
        status: "suppressed", id: nil,
        note: "The user marked suggestions like this Not useful, so Otto dropped it.")
    case .merged(let merged, _):
      return ProactiveProposeOutput(
        status: "added", id: merged.id, note: "Otto will show this as a suggestion.")
    }
  }

  private func createProactiveWatcher(_ input: ProactiveCreateWatcherInput) async throws
    -> ProactiveCreateWatcherOutput
  {
    let watcher = try ProactiveToolSupport.watcher(from: input, now: .now)
    if watcher.kind == .homeCardDelta, let target = watcher.config.target,
      homeCards.card(named: target) == nil,
      UUID(uuidString: target).flatMap(homeCards.card(id:)) == nil
    {
      throw ToolRegistryError.invalidInput("No Home card is called \(target)")
    }
    let saved = try await proactiveWatchers.add(watcher)
    return ProactiveCreateWatcherOutput(
      watcher: saved, note: "Otto will check this and raise a suggestion only when it changes.")
  }

  /// The engine with Otto's real checkers. It only reports signals; `ProactiveRuntime` turns
  /// each cycle's batch into suggestions, so related signals can be read together.
  public func makeProactiveWatcherEngine(
    runner: any ProactiveCommandRunning = ProcessCommandRunner(),
    connectorReader: (any ProactiveConnectorReader)? = nil,
    policy: ProactivePolicyStore? = nil
  ) -> ProactiveWatcherEngine {
    let reader = connectorReader ?? LiveProactiveConnectorReader(services: self)
    var gate: ProactiveWatcherEngine.ActivityGate?
    if let policy {
      gate = { @Sendable now in await policy.policy.isActive(at: now) }
    }
    let noise: ConnectorPollWatcherChecker.NoiseProvider = {
      guard let policy else { return .default }
      return await policy.policy.noise
    }
    return ProactiveWatcherEngine(
      store: proactiveWatchers,
      checkers: [
        GitHubRepoWatcherChecker(runner: runner),
        GitWorkspaceWatcherChecker(runner: runner),
        HomeCardDeltaWatcherChecker { [weak self] reference in
          await MainActor.run {
            guard let self else { return nil }
            return self.homeCards.card(named: reference)
              ?? UUID(uuidString: reference).flatMap(self.homeCards.card(id:))
          }
        },
        MacWakeWatcherChecker(),
        ConnectorPollWatcherChecker(reader: reader, noise: noise),
      ], activityGate: gate)
  }
}
