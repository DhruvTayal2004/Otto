import Foundation
import OttoModels
import OttoRuntime

/// The tool (and model) a session hands implementation work to, after applying the project's
/// setting to what is actually installed.
struct CodingHandoffRoute: Equatable, Sendable {
  var provider: AgentProvider
  var model: String?
  /// The tool the project asked for when it is not installed and `provider` stands in for it.
  var unavailableChoice: AgentProvider?
  /// The route runs on the person's own local model, so it spends no paid tokens.
  var isLocalModel = false
}

enum CodingHandoffRouting {
  /// Order for automatic choice and for standing in when the chosen tool is missing. Dedicated
  /// coding CLIs come first and Claude Code last, so a Claude session hands work away from
  /// Claude, while a session in any other tool can still hand coding to Claude Code.
  static let preferenceOrder: [AgentProvider] = [
    .codex, .openCode, .antigravity, .cursor, .grok, .pi, .hermes, .openAI, .claudeCode,
  ]

  /// Tools that can take a hand-off: a terminal is not an agent, and parallel Kimi runs in one
  /// folder share a session (see `OrchestrationCreateTool.workerRejection`).
  static func canTakeWork(_ provider: AgentProvider) -> Bool {
    provider != .shell && provider != .kimi
  }

  /// Nil when nothing should be handed off: the setting is off, the session is a terminal, or no
  /// other suitable tool is installed. `localModel` is the Otto harness model ID of a local
  /// server the person set up (`local/<model>`); choosing automatically prefers it, because it
  /// costs nothing to run.
  static func resolve(
    _ setting: CodingHandoffSetting?, session: AgentProvider, installed: Set<AgentProvider>,
    localModel: String? = nil
  ) -> CodingHandoffRoute? {
    guard let setting, session != .shell else { return nil }
    let usable = { (provider: AgentProvider) in
      provider != session && canTakeWork(provider) && installed.contains(provider)
    }
    if let chosen = setting.provider {
      // A session that already is the chosen tool does its own coding.
      if chosen == session { return nil }
      if usable(chosen) {
        let model = setting.model?.trimmingCharacters(in: .whitespacesAndNewlines)
        return CodingHandoffRoute(provider: chosen, model: model?.isEmpty == false ? model : nil)
      }
      // The model belongs to the missing tool, so the stand-in runs on its own default.
      return automaticRoute(usable: usable, localModel: localModel).map {
        var route = $0
        route.unavailableChoice = chosen
        return route
      }
    }
    return automaticRoute(usable: usable, localModel: localModel)
  }

  private static func automaticRoute(
    usable: (AgentProvider) -> Bool, localModel: String?
  ) -> CodingHandoffRoute? {
    if let localModel, usable(.openAI) {
      return CodingHandoffRoute(provider: .openAI, model: localModel, isLocalModel: true)
    }
    return preferenceOrder.first(where: usable).map { CodingHandoffRoute(provider: $0) }
  }

  /// A known cheaper model inside a tool, used when small jobs stay with the session's own tool.
  static let cheapModels: [AgentProvider: String] = [.claudeCode: "haiku"]

  /// Where small jobs (summaries, quick lookups, small repetitive tasks) go. Unlike coding, they
  /// may stay in the session's own tool on a cheaper model, such as Claude Code on Haiku.
  static func resolveSmallJobs(
    _ setting: CodingHandoffSetting?, session: AgentProvider, installed: Set<AgentProvider>,
    localModel: String? = nil
  ) -> CodingHandoffRoute? {
    guard let setting, session != .shell else { return nil }
    let model = setting.model?.trimmingCharacters(in: .whitespacesAndNewlines)
    let chosenModel = model?.isEmpty == false ? model : nil
    if let chosen = setting.provider, canTakeWork(chosen),
      installed.contains(chosen) || chosen == session
    {
      // The session's own tool only helps with a different, cheaper model.
      if chosen == session && chosenModel == nil { return nil }
      return CodingHandoffRoute(provider: chosen, model: chosenModel)
    }
    if let localModel, session != .openAI, installed.contains(.openAI) {
      return CodingHandoffRoute(provider: .openAI, model: localModel, isLocalModel: true)
    }
    if let cheap = cheapModels[session] {
      return CodingHandoffRoute(provider: session, model: cheap)
    }
    return preferenceOrder.first {
      $0 != session && canTakeWork($0) && installed.contains($0)
    }.map { CodingHandoffRoute(provider: $0) }
  }

  static func smallJobsGuidance(for route: CodingHandoffRoute) -> String {
    let name = route.provider.rawValue
    let spawn =
      route.model.map { #"provider "\#(name)" and model "\#($0)""# } ?? #"provider "\#(name)""#
    let local =
      route.isLocalModel
      ? " That model runs on the person's own local server, so it spends no paid tokens." : ""
    return """
      Small jobs (project setting): send summaries, quick lookups and small repetitive tasks to       a cheaper agent instead of doing them in this session: start it with agent.spawn using       \(spawn), give it the exact input and the expected output, wait with event.wait, and use       its agent.get_result. Keep anything that needs this conversation's judgement here.\(local)
      """
  }

  /// The per-turn guidance. Planning, decisions and review stay in the session; self-contained
  /// coding goes to the route's tool, so one subscription is not spent on every edit.
  static func guidance(for route: CodingHandoffRoute) -> String {
    let name = route.provider.rawValue
    let spawn =
      route.model.map { #"provider "\#(name)" and model "\#($0)""# } ?? #"provider "\#(name)""#
    let standIn =
      route.unavailableChoice.map {
        " \($0.rawValue), the project's chosen coding tool, is not installed, so use \(name)."
      } ?? ""
    let local =
      route.isLocalModel
      ? " That model runs on the person's own local server, so it spends no paid tokens." : ""
    return """
      Coding hand-off (project setting): keep planning, design decisions and review in this \
      session. Hand self-contained implementation work, such as writing code, tests or repetitive \
      edits across files, to \(name): start it with agent.spawn using \(spawn), give it the plan \
      and the acceptance criteria, wait with event.wait, then review its work with \
      agent.get_result before reporting. For several independent parts, use orchestration.create \
      with \(name) workers. Do small edits, answers and anything the user asked you to do \
      yourself directly. If \(name) fails to start, say so and do the work here.\(standIn)\(local)
      """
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
    let installed = await providerInstallations.providers {
      Set(((try? await providerAvailability()) ?? []).filter(\.installed).map(\.provider))
    }
    let localModel = LocalModelConfiguration.load().map {
      OttoHarnessModelSelection.persistedID(provider: .local, modelID: $0.modelID)
    }
    let coding = CodingHandoffRouting.resolve(
      project.codingHandoff, session: session, installed: installed, localModel: localModel
    ).map(CodingHandoffRouting.guidance(for:))
    let smallJobs = CodingHandoffRouting.resolveSmallJobs(
      project.smallJobsHandoff, session: session, installed: installed, localModel: localModel
    ).map(CodingHandoffRouting.smallJobsGuidance(for:))
    let parts = [coding, smallJobs].compactMap { $0 }
    return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
  }
}
