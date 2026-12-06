import Foundation
import OttoModels
import OttoRuntime

/// The tool (and model) a session hands work to, after applying the project's setting to what is
/// actually installed.
struct CodingHandoffRoute: Equatable, Sendable {
  var provider: AgentProvider
  var model: String?
  /// The tool the project asked for when it is not installed and `provider` stands in for it.
  var unavailableChoice: AgentProvider?
  /// The route runs on the person's own local model, so it spends no paid tokens.
  var isLocalModel = false
  /// The route runs on a vendor's free tier through Otto's harness: no cost, but rate-limited.
  var isFreeTier = false

  var isFree: Bool { isLocalModel || isFreeTier }
}

/// What this Mac can route work to right now.
struct CodingHandoffSources: Equatable, Sendable {
  var installed: Set<AgentProvider>
  /// Otto harness model ID of the person's local server (`local/<model>`), if one is set up.
  var localModel: String?
  /// Otto harness model IDs of free-tier vendors the person has saved a key for.
  var freeTierModels: [String] = []
  /// What each tool and model costs and can do, weighed by "Automatic".
  var costs: RoutingCostTable = .defaults
}

/// What a route is for: coding needs ability, small jobs need a low price.
enum CodingHandoffRole {
  case coding, smallJobs

  /// Routes below this ability are skipped unless nothing else is available.
  var minimumAbility: Int { self == .coding ? 3 : 2 }
  /// How much one step of cost counts against one step of ability.
  var costWeight: Double { self == .coding ? 0.75 : 1.5 }
}

enum CodingHandoffRouting {
  /// Order for automatic choice among paid tools. Dedicated coding CLIs come first and Claude Code
  /// last, so a Claude session hands work away from Claude, while a session in any other tool can
  /// still hand coding to Claude Code.
  static let preferenceOrder: [AgentProvider] = [
    .codex, .openCode, .antigravity, .cursor, .grok, .pi, .hermes, .openAI, .claudeCode,
  ]

  /// Vendors with a free API tier, reached through Otto's harness once the person saves a key.
  /// Free tiers are rate-limited, which is why every route carries fallbacks.
  static let freeTierVendors: [OttoHarnessProvider] = [.gemini, .groq]

  /// How many backups the guidance names after the first choice.
  static let fallbackCount = 2

  /// Tools that can take a hand-off: a terminal is not an agent, and parallel Kimi runs in one
  /// folder share a session (see `OrchestrationCreateTool.workerRejection`).
  static func canTakeWork(_ provider: AgentProvider) -> Bool {
    provider != .shell && provider != .kimi
  }

  /// The first choice for coding, or nil when nothing should be handed off.
  static func resolve(
    _ setting: CodingHandoffSetting?, session: AgentProvider, installed: Set<AgentProvider>,
    localModel: String? = nil
  ) -> CodingHandoffRoute? {
    rankedRoutes(
      setting, session: session,
      sources: CodingHandoffSources(installed: installed, localModel: localModel)
    ).first
  }

  /// Coding routes, best first: the chosen tool (when installed), then free routes, then paid
  /// tools. Empty when nothing should be handed off: the setting is off, the session is a
  /// terminal or already the chosen tool, or no other suitable tool is installed.
  static func rankedRoutes(
    _ setting: CodingHandoffSetting?, session: AgentProvider, sources: CodingHandoffSources
  ) -> [CodingHandoffRoute] {
    guard let setting, session != .shell else { return [] }
    let usable = { (provider: AgentProvider) in
      provider != session && canTakeWork(provider) && sources.installed.contains(provider)
    }
    let automatic = bestValue(
      freeRoutes(sources, usable: usable)
        + preferenceOrder.filter(usable).map { CodingHandoffRoute(provider: $0) },
      role: .coding, costs: sources.costs)
    guard let chosen = setting.provider else { return deduplicated(automatic) }
    // A session that already is the chosen tool does its own coding.
    if chosen == session { return [] }
    if usable(chosen) {
      let model = setting.model?.trimmingCharacters(in: .whitespacesAndNewlines)
      let first = CodingHandoffRoute(provider: chosen, model: model?.isEmpty == false ? model : nil)
      return deduplicated([first] + automatic)
    }
    // The model belongs to the missing tool, so the stand-in runs on its own default.
    return deduplicated(automatic).enumerated().map { index, route in
      var route = route
      if index == 0 { route.unavailableChoice = chosen }
      return route
    }
  }

  /// Free routes through Otto's harness: the person's local model, then free-tier vendors.
  private static func freeRoutes(
    _ sources: CodingHandoffSources, usable: (AgentProvider) -> Bool
  ) -> [CodingHandoffRoute] {
    guard usable(.openAI) else { return [] }
    let local = sources.localModel.map {
      CodingHandoffRoute(provider: .openAI, model: $0, isLocalModel: true)
    }
    let freeTier = sources.freeTierModels.map {
      CodingHandoffRoute(provider: .openAI, model: $0, isFreeTier: true)
    }
    return (local.map { [$0] } ?? []) + freeTier
  }

  /// Orders candidates by value for `role`: ability minus weighted cost, from the person's table.
  /// Routes below the role's minimum ability drop out unless nothing else is left. Ties keep the
  /// candidates' order (free routes, then the preference order).
  static func bestValue(
    _ candidates: [CodingHandoffRoute], role: CodingHandoffRole, costs: RoutingCostTable
  ) -> [CodingHandoffRoute] {
    let rated = candidates.enumerated().map { index, route in
      let entry = costs.entry(provider: route.provider, model: route.model)
      let cost = min(max(entry?.cost ?? RoutingCostTable.unlistedCost, 0), 4)
      let ability = min(max(entry?.ability ?? RoutingCostTable.unlistedAbility, 1), 5)
      return (
        route: route, index: index, ability: ability,
        score: Double(ability) - role.costWeight * Double(cost)
      )
    }
    let able = rated.filter { $0.ability >= role.minimumAbility }
    return (able.isEmpty ? rated : able)
      .sorted { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }
      .map(\.route)
  }

  private static func deduplicated(_ routes: [CodingHandoffRoute]) -> [CodingHandoffRoute] {
    var seen: Set<String> = []
    return routes.filter { seen.insert("\($0.provider.rawValue)|\($0.model ?? "")").inserted }
  }

  /// A known cheaper model inside a tool, used when small jobs stay with the session's own tool.
  static let cheapModels: [AgentProvider: String] = [.claudeCode: "haiku"]

  /// The first choice for small jobs, or nil when they stay in the session.
  static func resolveSmallJobs(
    _ setting: CodingHandoffSetting?, session: AgentProvider, installed: Set<AgentProvider>,
    localModel: String? = nil
  ) -> CodingHandoffRoute? {
    rankedSmallJobRoutes(
      setting, session: session,
      sources: CodingHandoffSources(installed: installed, localModel: localModel)
    ).first
  }

  /// Small-job routes, best first. Unlike coding, small jobs may stay in the session's own tool
  /// on a cheaper model, such as Claude Code on Haiku. Automatic tries free routes first, then
  /// the session tool's cheaper model, then other installed tools.
  static func rankedSmallJobRoutes(
    _ setting: CodingHandoffSetting?, session: AgentProvider, sources: CodingHandoffSources
  ) -> [CodingHandoffRoute] {
    guard let setting, session != .shell else { return [] }
    let usable = { (provider: AgentProvider) in
      provider != session && canTakeWork(provider) && sources.installed.contains(provider)
    }
    var candidates = freeRoutes(sources, usable: usable)
    if let cheap = cheapModels[session] {
      candidates.append(CodingHandoffRoute(provider: session, model: cheap))
    }
    candidates += preferenceOrder.filter(usable).map { CodingHandoffRoute(provider: $0) }
    let automatic = bestValue(candidates, role: .smallJobs, costs: sources.costs)
    let model = setting.model?.trimmingCharacters(in: .whitespacesAndNewlines)
    let chosenModel = model?.isEmpty == false ? model : nil
    if let chosen = setting.provider, canTakeWork(chosen),
      sources.installed.contains(chosen) || chosen == session
    {
      // The session's own tool only helps with a different, cheaper model.
      if chosen == session && chosenModel == nil { return [] }
      return deduplicated([CodingHandoffRoute(provider: chosen, model: chosenModel)] + automatic)
    }
    return deduplicated(automatic)
  }

  static func smallJobsGuidance(for route: CodingHandoffRoute) -> String {
    smallJobsGuidance(for: [route])
  }

  static func smallJobsGuidance(for routes: [CodingHandoffRoute]) -> String {
    guard let route = routes.first else { return "" }
    return """
      Small jobs (project setting): send summaries, quick lookups and small repetitive tasks to \
      a cheaper agent instead of doing them in this session: start it with agent.spawn using \
      \(spawnArguments(route)), give it the exact input and the expected output, wait with \
      event.wait, and use its agent.get_result. Keep anything that needs this conversation's \
      judgement here.\(costNote(route))\(fallbackNote(routes))
      """
  }

  /// The per-turn coding guidance. Planning, decisions and review stay in the session;
  /// self-contained coding goes to the route's tool, so one subscription is not spent on every
  /// edit.
  static func guidance(for route: CodingHandoffRoute) -> String {
    guidance(for: [route])
  }

  static func guidance(for routes: [CodingHandoffRoute]) -> String {
    guard let route = routes.first else { return "" }
    let name = route.provider.rawValue
    let standIn =
      route.unavailableChoice.map {
        " \($0.rawValue), the project's chosen coding tool, is not installed, so use \(name)."
      } ?? ""
    return """
      Coding hand-off (project setting): keep planning, design decisions and review in this \
      session. Hand self-contained implementation work, such as writing code, tests or repetitive \
      edits across files, to \(name): start it with agent.spawn using \(spawnArguments(route)), \
      give it the plan and the acceptance criteria, wait with event.wait, then review its work \
      with agent.get_result before reporting. For several independent parts, use \
      orchestration.create and leave each assignment's provider empty: Otto spreads them across \
      the installed tools by cost, ability and current load. Do small edits, answers and anything \
      the user asked you to do yourself directly. If \(name) fails to start, say so and do the \
      work here.\(standIn)\(costNote(route))\(fallbackNote(routes))
      """
  }

  private static func spawnArguments(_ route: CodingHandoffRoute) -> String {
    let name = route.provider.rawValue
    return route.model.map { #"provider "\#(name)" and model "\#($0)""# }
      ?? #"provider "\#(name)""#
  }

  private static func costNote(_ route: CodingHandoffRoute) -> String {
    if route.isLocalModel {
      return " That model runs on the person's own local server, so it spends no paid tokens."
    }
    if route.isFreeTier {
      return " That model runs on a free tier, so it spends no paid tokens but is rate-limited."
    }
    return ""
  }

  /// Names the next routes, so a usage or rate limit on the first never stops the work.
  private static func fallbackNote(_ routes: [CodingHandoffRoute]) -> String {
    let backups = routes.dropFirst().prefix(fallbackCount).map(spawnArguments)
    guard !backups.isEmpty else { return "" }
    return " If it reports a usage or rate limit, start the work again with "
      + backups.joined(separator: ", then with ") + "."
  }
}

/// Which providers are installed, re-checked at most every few minutes. Detection runs every
/// provider's CLI, which is too slow to repeat on each turn.
@MainActor
final class ProviderInstallationCache {
  private var installed: Set<AgentProvider>?
  private var checkedAt: Date?
  private let lifetime: TimeInterval

  init(lifetime: TimeInterval = 300) { self.lifetime = lifetime }

  func providers(
    now: Date = .now, detect: () async -> Set<AgentProvider>
  ) async -> Set<AgentProvider> {
    if let installed, let checkedAt, now.timeIntervalSince(checkedAt) < lifetime {
      return installed
    }
    let fresh = await detect()
    installed = fresh
    checkedAt = now
    return fresh
  }
}

extension ApplicationServices {
  /// Per-turn guidance for a session whose project hands implementation work to another tool.
  /// Nil when the project does not hand off work or no suitable tool is installed.
  func codingHandoffContext(nodeID: UUID) async -> String? {
    guard
      let project = projectChannel(nodeID: nodeID)
        .flatMap({ conversationProjects.project(channelID: $0) }),
      project.codingHandoff != nil || project.smallJobsHandoff != nil,
      let session = store.snapshot.canvases.lazy.flatMap(\.nodes)
        .first(where: { $0.id == nodeID })?.agentDefinition?.provider
    else { return nil }
    let sources = await handoffSources(nodeID: nodeID)
    let codingRoutes = CodingHandoffRouting.rankedRoutes(
      project.codingHandoff, session: session, sources: sources)
    let smallJobRoutes = CodingHandoffRouting.rankedSmallJobRoutes(
      project.smallJobsHandoff, session: session, sources: sources)
    let coding = codingRoutes.isEmpty ? nil : CodingHandoffRouting.guidance(for: codingRoutes)
    let smallJobs =
      smallJobRoutes.isEmpty ? nil : CodingHandoffRouting.smallJobsGuidance(for: smallJobRoutes)
    let parts = [coding, smallJobs].compactMap { $0 }
    return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
  }
}

extension ApplicationServices {
  /// Installed tools, the local model and free-tier keys for a session. A key is looked up only
  /// to see that one is saved; its value is not kept or passed on.
  func handoffSources(nodeID: UUID) async -> CodingHandoffSources {
    let installed = await providerInstallations.providers {
      Set(((try? await providerAvailability()) ?? []).filter(\.installed).map(\.provider))
    }
    let localModel = LocalModelConfiguration.load().map {
      OttoHarnessModelSelection.persistedID(provider: .local, modelID: $0.modelID)
    }
    let accountID = effectiveAccountID(nodeID: nodeID)
    var freeTier: [String] = []
    for vendor in CodingHandoffRouting.freeTierVendors {
      var saved = (try? await secrets.value(for: vendor.credentialKey))?.isEmpty == false
      if !saved, let accountID {
        saved = await providerAccounts.hasHarnessKey(
          accountID: accountID, credentialKey: vendor.credentialKey)
      }
      if saved {
        freeTier.append(
          OttoHarnessModelSelection.persistedID(
            provider: vendor, modelID: OttoHarnessModelSelection.defaultModel(for: vendor)))
      }
    }
    return CodingHandoffSources(
      installed: installed, localModel: localModel, freeTierModels: freeTier,
      costs: RoutingCostTable.load(overridesAt: routingCostTableURL))
  }
}

extension ApplicationServices {
  /// The person's overrides for the routing cost table, next to Otto's other settings.
  public var routingCostTableURL: URL {
    (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory)
      .appending(path: "Otto/routing-costs.json")
  }

  /// Writes the current table (defaults plus any overrides) to the editable file if it does not
  /// exist yet, and returns its location.
  @discardableResult
  public func prepareRoutingCostTableFile() throws -> URL {
    let url = routingCostTableURL
    if !FileManager.default.fileExists(atPath: url.path) {
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      try encoder.encode(RoutingCostTable.defaults).write(to: url, options: .atomic)
    }
    return url
  }

  /// The table as "Automatic" sees it now: Otto's estimates with the person's edits applied.
  public func routingCostTableForEditing() -> RoutingCostTable {
    RoutingCostTable.load(overridesAt: routingCostTableURL)
  }

  /// Saves edits from the cost table editor. Throws plain-English problems instead of saving
  /// a table that routing could not use.
  public func saveRoutingCostTable(
    _ table: RoutingCostTable, title: (AgentProvider) -> String = \.rawValue
  ) throws {
    try table.save(to: routingCostTableURL, title: title)
  }
}
