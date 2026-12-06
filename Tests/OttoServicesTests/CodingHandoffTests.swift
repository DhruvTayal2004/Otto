import Foundation
import OttoCore
import OttoModels
import OttoRuntime
import OttoSecurity
import Testing

@testable import OttoServices

@MainActor
@Suite("Coding hand-off")
struct CodingHandoffTests {
  private func route(
    _ setting: CodingHandoffSetting?, session: AgentProvider, installed: Set<AgentProvider>
  ) -> CodingHandoffRoute? {
    CodingHandoffRouting.resolve(setting, session: session, installed: installed)
  }

  @Test func aChosenInstalledToolIsUsedWithItsModel() {
    let chosen = CodingHandoffSetting(provider: .openCode, model: " qwen3-coder ")
    #expect(
      route(chosen, session: .claudeCode, installed: [.claudeCode, .openCode])
        == CodingHandoffRoute(provider: .openCode, model: "qwen3-coder"))
    #expect(
      route(
        CodingHandoffSetting(provider: .openCode, model: "  "), session: .claudeCode,
        installed: [.openCode])?.model == nil)
    // A session that already is the chosen tool does its own coding.
    #expect(route(chosen, session: .openCode, installed: [.openCode, .codex]) == nil)
  }

  @Test func aMissingChoiceFallsBackToTheBestInstalledToolOnItsDefaultModel() {
    let chosen = CodingHandoffSetting(provider: .antigravity, model: "gemini-3-pro")
    #expect(
      route(chosen, session: .claudeCode, installed: [.claudeCode, .openCode])
        == CodingHandoffRoute(provider: .openCode, unavailableChoice: .antigravity))
    #expect(route(chosen, session: .claudeCode, installed: [.claudeCode]) == nil)
  }

  @Test func automaticNeverAssumesClaude() {
    // A Claude session hands work away from Claude when another tool is installed.
    #expect(
      route(.automatic, session: .claudeCode, installed: [.claudeCode, .openCode, .codex])?
        .provider == .codex)
    // A Codex user without Claude is routed to what they have.
    #expect(
      route(.automatic, session: .codex, installed: [.codex, .openAI])?.provider == .openAI)
    // And Claude Code is still a valid target for sessions in other tools.
    #expect(
      route(.automatic, session: .codex, installed: [.codex, .claudeCode])?.provider == .claudeCode)
    #expect(route(.automatic, session: .codex, installed: [.codex]) == nil)
  }

  @Test func aLocalModelLeadsSmallJobsAndCodingOnceRatedAbleEnough() {
    let installed: Set<AgentProvider> = [.claudeCode, .codex, .openAI]
    let local = "local/qwen3:8b"
    // The default table rates local models for light work (ability 2): small jobs, not coding.
    #expect(
      CodingHandoffRouting.resolveSmallJobs(
        .automatic, session: .claudeCode, installed: installed, localModel: local)
        == CodingHandoffRoute(provider: .openAI, model: local, isLocalModel: true))
    #expect(
      CodingHandoffRouting.resolve(
        .automatic, session: .claudeCode, installed: installed, localModel: local)?.provider
        == .codex)
    // Rated able (for example a strong local coding model), it leads coding too: it is free.
    let able = RoutingCostTable.defaults.merging(
      RoutingCostTable(entries: [.init(provider: .openAI, model: "local/*", cost: 0, ability: 4)]))
    let routes = CodingHandoffRouting.rankedRoutes(
      .automatic, session: .claudeCode,
      sources: CodingHandoffSources(installed: installed, localModel: local, costs: able))
    #expect(routes.first == CodingHandoffRoute(provider: .openAI, model: local, isLocalModel: true))
    let text = CodingHandoffRouting.guidance(for: routes)
    #expect(text.contains(#"provider "OpenAI API" and model "local/qwen3:8b""#))
    #expect(text.contains("spends no paid tokens"))
    // A chosen, installed tool always wins, and a harness session never routes to itself.
    #expect(
      CodingHandoffRouting.resolve(
        CodingHandoffSetting(provider: .codex), session: .claudeCode, installed: installed,
        localModel: local)?.provider == .codex)
    #expect(
      CodingHandoffRouting.resolve(
        .automatic, session: .openAI, installed: [.openAI, .codex], localModel: local)?.provider
        == .codex)
  }

  @Test func costTableOverridesChangeTheOrderAndPrefixesMatchModels() {
    let table = RoutingCostTable.defaults
    #expect(table.entry(provider: .openAI, model: "gemini/gemini-flash-latest")?.cost == 0)
    #expect(table.entry(provider: .openAI, model: "openai/gpt-5.6")?.cost == 2)
    #expect(table.entry(provider: .claudeCode, model: "haiku")?.ability == 3)
    #expect(table.entry(provider: .claudeCode, model: nil)?.ability == 5)
    // Someone on a flat-rate OpenCode plan marks it free and strong: it now leads coding.
    let mine = table.merging(
      RoutingCostTable(entries: [.init(provider: .openCode, cost: 0, ability: 4)]))
    let sources = { (costs: RoutingCostTable) in
      CodingHandoffSources(installed: [.claudeCode, .codex, .openCode, .antigravity], costs: costs)
    }
    #expect(
      CodingHandoffRouting.rankedRoutes(.automatic, session: .claudeCode, sources: sources(table))
        .map(\.provider) == [.antigravity, .codex, .openCode])
    #expect(
      CodingHandoffRouting.rankedRoutes(.automatic, session: .claudeCode, sources: sources(mine))
        .first?.provider == .openCode)
    // Out-of-range values are clamped, and tools missing from the table get middle values.
    let odd = RoutingCostTable(entries: [.init(provider: .pi, cost: 9, ability: -3)])
    #expect(odd.entries.first?.cost == 4 && odd.entries.first?.ability == 1)
    #expect(
      CodingHandoffRouting.bestValue(
        [CodingHandoffRoute(provider: .hermes)], role: .coding,
        costs: RoutingCostTable(entries: [])) == [CodingHandoffRoute(provider: .hermes)])
  }

  @Test func overridesFileIsReadAndAMissingOrBrokenFileKeepsTheDefaults() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "costs-\(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appending(path: "routing-costs.json")
    #expect(RoutingCostTable.load(overridesAt: file) == .defaults)
    try Data("not json".utf8).write(to: file)
    #expect(RoutingCostTable.load(overridesAt: file) == .defaults)
    try Data(#"{"entries":[{"provider":"Codex","cost":0,"ability":5}]}"#.utf8).write(to: file)
    let loaded = RoutingCostTable.load(overridesAt: file)
    #expect(loaded.entry(provider: .codex, model: nil)?.cost == 0)
    #expect(loaded.entry(provider: .codex, model: nil)?.ability == 5)
    #expect(loaded.entry(provider: .claudeCode, model: "haiku")?.ability == 3)
  }

  @Test func smallJobsCanStayInTheSameToolOnACheaperModel() {
    let small = {
      (
        setting: CodingHandoffSetting?, session: AgentProvider, installed: Set<AgentProvider>,
        local: String?
      ) in
      CodingHandoffRouting.resolveSmallJobs(
        setting, session: session, installed: installed, localModel: local)
    }
    #expect(
      small(
        CodingHandoffSetting(provider: .claudeCode, model: "haiku"), .claudeCode, [.claudeCode], nil
      )
        == CodingHandoffRoute(provider: .claudeCode, model: "haiku"))
    // The session's own tool without a cheaper model would change nothing.
    #expect(
      small(CodingHandoffSetting(provider: .claudeCode), .claudeCode, [.claudeCode], nil) == nil)
    #expect(
      small(
        CodingHandoffSetting(provider: .openCode, model: "small"), .claudeCode, [.openCode], nil)
        == CodingHandoffRoute(provider: .openCode, model: "small"))
    // Automatic: a free local model first, then the session tool's cheap model, then another tool.
    #expect(
      small(.automatic, .claudeCode, [.claudeCode, .openAI], "local/qwen3:8b")
        == CodingHandoffRoute(provider: .openAI, model: "local/qwen3:8b", isLocalModel: true))
    #expect(
      small(.automatic, .claudeCode, [.claudeCode], nil)
        == CodingHandoffRoute(provider: .claudeCode, model: "haiku"))
    #expect(small(.automatic, .codex, [.codex, .openCode], nil)?.provider == .openCode)
    // A chosen tool that is not installed falls back to automatic.
    #expect(
      small(CodingHandoffSetting(provider: .antigravity), .claudeCode, [.claudeCode], nil)?.model
        == "haiku")
    #expect(small(nil, .claudeCode, [.claudeCode], nil) == nil)
    #expect(small(.automatic, .shell, [.codex], nil) == nil)
    let text = CodingHandoffRouting.smallJobsGuidance(
      for: CodingHandoffRoute(provider: .claudeCode, model: "haiku"))
    #expect(text.contains("summaries, quick lookups and small repetitive tasks"))
    #expect(text.contains(#"provider "Claude Code" and model "haiku""#))
  }

  @Test func freeRoutesComeFirstAndPaidToolsBecomeFallbacks() {
    let sources = CodingHandoffSources(
      installed: [.claudeCode, .codex, .openCode, .openAI], localModel: "local/qwen3:8b",
      freeTierModels: ["gemini/gemini-flash-latest", "groq/llama-3.3-70b-versatile"])
    let coding = CodingHandoffRouting.rankedRoutes(
      .automatic, session: .claudeCode, sources: sources)
    // Coding needs ability 3: the free Gemini tier leads, light free models drop out.
    #expect(coding.map(\.model) == ["gemini/gemini-flash-latest", nil, nil, nil])
    #expect(coding.map(\.provider) == [.openAI, .codex, .openCode, .openAI])
    #expect(coding[0].isFreeTier && !coding[1].isFree)
    // A chosen, installed tool leads; the best-value routes back it up.
    let chosen = CodingHandoffRouting.rankedRoutes(
      CodingHandoffSetting(provider: .codex, model: "gpt-5.6"), session: .claudeCode,
      sources: sources)
    #expect(chosen.first == CodingHandoffRoute(provider: .codex, model: "gpt-5.6"))
    #expect(chosen.dropFirst().first?.isFreeTier == true)
    // Small jobs weigh price more: free routes, then Claude's cheaper model.
    let small = CodingHandoffRouting.rankedSmallJobRoutes(
      .automatic, session: .claudeCode, sources: sources)
    #expect(
      small.prefix(4).map(\.model) == [
        "gemini/gemini-flash-latest", "local/qwen3:8b", "groq/llama-3.3-70b-versatile", "haiku",
      ])
    // Without Otto's harness there are no free routes.
    let noHarness = CodingHandoffRouting.rankedRoutes(
      .automatic, session: .claudeCode,
      sources: CodingHandoffSources(installed: [.codex], freeTierModels: ["gemini/x"]))
    #expect(noHarness == [CodingHandoffRoute(provider: .codex)])
  }

  @Test func guidanceNamesFallbacksForUsageAndRateLimits() {
    let text = CodingHandoffRouting.guidance(for: [
      CodingHandoffRoute(provider: .openAI, model: "gemini/gemini-flash-latest", isFreeTier: true),
      CodingHandoffRoute(provider: .codex), CodingHandoffRoute(provider: .openCode),
      CodingHandoffRoute(provider: .pi),
    ])
    #expect(text.contains("free tier, so it spends no paid tokens but is rate-limited"))
    #expect(
      text.contains(
        #"If it reports a usage or rate limit, start the work again with provider "Codex", then with provider "OpenCode"."#
      ))
    #expect(!text.contains("Pi"))
    #expect(
      !CodingHandoffRouting.guidance(for: [CodingHandoffRoute(provider: .codex)]).contains(
        "rate limit"))
  }

  @Test func terminalsKimiAndAnUnsetSettingNeverTakeWork() {
    #expect(route(nil, session: .claudeCode, installed: [.codex]) == nil)
    #expect(route(.automatic, session: .shell, installed: [.codex]) == nil)
    #expect(
      route(.automatic, session: .claudeCode, installed: [.claudeCode, .kimi, .shell]) == nil)
    #expect(
      route(
        CodingHandoffSetting(provider: .kimi), session: .claudeCode,
        installed: [.kimi, .codex])
        == CodingHandoffRoute(provider: .codex, unavailableChoice: .kimi))
    #expect(CodingHandoffRouting.preferenceOrder.allSatisfy(CodingHandoffRouting.canTakeWork))
  }

  @Test func guidanceNamesTheToolTheModelAndAnyStandIn() {
    let text = CodingHandoffRouting.guidance(
      for: CodingHandoffRoute(provider: .openCode, model: "qwen3-coder"))
    #expect(text.contains("keep planning, design decisions and review in this session"))
    #expect(text.contains(#"agent.spawn using provider "OpenCode" and model "qwen3-coder""#))
    #expect(text.contains("leave each assignment's provider empty"))
    #expect(!text.contains("not installed"))
    let standIn = CodingHandoffRouting.guidance(
      for: CodingHandoffRoute(provider: .codex, unavailableChoice: .antigravity))
    #expect(standIn.contains(#"agent.spawn using provider "Codex","#))
    #expect(standIn.contains("Antigravity, the project's chosen coding tool, is not installed"))
  }

  @Test func installedToolsAreCheckedAgainOnlyAfterTheCacheExpires() async {
    let cache = ProviderInstallationCache(lifetime: 60)
    let start = Date(timeIntervalSince1970: 1_000)
    var detections = 0
    let first = await cache.providers(now: start) {
      detections += 1
      return [.codex]
    }
    let cached = await cache.providers(now: start.addingTimeInterval(30)) {
      detections += 1
      return [.openCode]
    }
    let refreshed = await cache.providers(now: start.addingTimeInterval(61)) {
      detections += 1
      return [.openCode]
    }
    #expect(first == [.codex])
    #expect(cached == [.codex])
    #expect(refreshed == [.openCode])
    #expect(detections == 2)
  }

  @Test func onlySessionsInAProjectThatHandsOffWorkGetTheGuidance() async throws {
    let base = FileManager.default.temporaryDirectory.appending(path: "handoff-\(UUID())")
    defer { try? FileManager.default.removeItem(at: base) }
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let accounts = ProviderAccountStore(
      rootDirectory: base.appending(path: "otto"), userHome: base.appending(path: "home"),
      secrets: InMemorySecretStore())
    let canvas = OttoCanvas(name: "Main")
    let store = CanvasStore(
      snapshot: WorkspaceSnapshot(canvases: [canvas], activeCanvasID: canvas.id))
    let nodeID = try #require(
      store.dispatch(.createNode(kind: .agent, at: WorldPoint(x: 0, y: 0))).affectedNodeIDs.first)
    store.dispatch(
      .setAgentDefinition(
        id: nodeID,
        definition: AgentDefinition(
          provider: .codex, workingDirectory: base.path, launchCommand: "codex",
          permissionMode: "workspaceWrite")))
    // A private secret store keeps the test away from the developer's real secrets.
    let secrets = InMemorySecretStore()
    let services = ApplicationServices(
      store: store, secrets: secrets, providerAccounts: accounts, workspacePath: base.path)
    // Pretend this Mac has Codex, OpenCode and Otto's harness, without running real detection.
    _ = await services.providerInstallations.providers { [.codex, .openCode, .openAI] }
    #expect(await services.codingHandoffContext(nodeID: nodeID) == nil)

    let project = try services.conversationProjects.create(name: "Trigify GTM")
    try services.conversationProjects.select(channelID: nodeID, projectID: project.id)
    #expect(await services.codingHandoffContext(nodeID: nodeID) == nil)

    try services.conversationProjects.setCodingHandoff(projectID: project.id, .automatic)
    let paid = try #require(await services.codingHandoffContext(nodeID: nodeID))
    #expect(paid.contains(#"agent.spawn using provider "OpenCode""#))
    #expect(
      paid.contains(
        #"If it reports a usage or rate limit, start the work again with provider "OpenAI API""#))

    // With a free-tier key saved, the free route leads and the paid tools become fallbacks.
    try await secrets.set("test-key", for: OttoHarnessProvider.gemini.credentialKey)
    let free = try #require(await services.codingHandoffContext(nodeID: nodeID))
    #expect(free.contains(#"provider "OpenAI API" and model "gemini/gemini-flash-latest""#))
    #expect(free.contains("free tier"))
    #expect(free.contains(#"start the work again with provider "OpenCode""#))

    try services.conversationProjects.setSmallJobsHandoff(
      projectID: project.id, CodingHandoffSetting(provider: .codex, model: "gpt-5.4-mini"))
    let both = try #require(await services.codingHandoffContext(nodeID: nodeID))
    #expect(both.contains("Coding hand-off") && both.contains("Small jobs"))

    try services.conversationProjects.setCodingHandoff(projectID: project.id, nil)
    #expect(
      await services.codingHandoffContext(nodeID: nodeID)?.contains("Coding hand-off") == false)
    try services.conversationProjects.setSmallJobsHandoff(projectID: project.id, nil)
    #expect(await services.codingHandoffContext(nodeID: nodeID) == nil)
  }

  @Test func settingIsSavedAndOlderProjectsStillLoad() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "handoff-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let projects = ConversationProjectStore(workspacePath: root.path)
    let project = try projects.create(name: "Trigify GTM")
    let setting = CodingHandoffSetting(provider: .openAI, model: "qwen3:8b")
    try projects.setCodingHandoff(projectID: project.id, setting)
    let restored = ConversationProjectStore(workspacePath: root.path)
    #expect(restored.projects.first { $0.id == project.id }?.codingHandoff == setting)

    let older = #"{"id":"\#(UUID().uuidString)","name":"Old","isLegacyWorkspace":false}"#
    let decoded = try JSONDecoder().decode(ConversationProject.self, from: Data(older.utf8))
    #expect(decoded.codingHandoff == nil)
  }

  /// After a restart a chat's node exists but has no runtime yet. Its first follow-up must still
  /// carry the project's hand-off guidance, with the chosen model.
  @Test func aRestoredChatStillGetsTheHandoffOnItsFirstPrompt() async throws {
    let base = FileManager.default.temporaryDirectory.appending(path: "handoff-\(UUID())")
    defer { try? FileManager.default.removeItem(at: base) }
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let accounts = ProviderAccountStore(
      rootDirectory: base.appending(path: "otto"), userHome: base.appending(path: "home"),
      secrets: InMemorySecretStore())
    let canvas = OttoCanvas(name: "Main")
    let store = CanvasStore(
      snapshot: WorkspaceSnapshot(canvases: [canvas], activeCanvasID: canvas.id))
    let nodeID = try #require(
      store.dispatch(.createNode(kind: .agent, at: WorldPoint(x: 0, y: 0))).affectedNodeIDs.first)
    store.dispatch(
      .setAgentDefinition(
        id: nodeID,
        definition: AgentDefinition(
          provider: .codex, workingDirectory: base.path, launchCommand: "codex",
          permissionMode: "workspaceWrite")))
    let services = ApplicationServices(
      store: store, secrets: InMemorySecretStore(), providerAccounts: accounts,
      workspacePath: base.path)
    _ = await services.providerInstallations.providers { [.codex, .openCode] }
    let project = try services.conversationProjects.create(name: "Restored")
    try services.conversationProjects.select(channelID: nodeID, projectID: project.id)
    try services.conversationProjects.setCodingHandoff(
      projectID: project.id, CodingHandoffSetting(provider: .openCode, model: "opencode/free"))
    await services.installMemoryBootstrapProvider()

    let prompts = PromptLog()
    _ = try await services.supervisor.spawnOneShot(
      adapter: PromptRecordingAdapter(log: prompts),
      request: AgentLaunchRequest(workspacePath: base.path, prompt: "Write the parser"),
      id: nodeID)
    let sent = try #require(await prompts.prompts.first)
    #expect(sent.contains(#"provider "OpenCode" and model "opencode/free""#))
    #expect(sent.contains("Write the parser"))
    await services.supervisor.stopAll()
  }
}

private actor PromptLog {
  var prompts: [String] = []
  func record(_ prompt: String?) { prompts.append(prompt ?? "") }
}

private struct PromptRecordingAdapter: AgentAdapter {
  let provider = AgentProvider.codex
  let log: PromptLog

  func detectInstallation() async -> InstallationStatus {
    .installed(path: "/bin/sh", version: "fixture")
  }

  func availableModels() async -> [AgentModel] { [] }

  func buildLaunchSpec(_ request: AgentLaunchRequest) async throws -> ProcessLaunchSpec {
    await log.record(request.prompt)
    return ProcessLaunchSpec(
      executable: "/bin/sh", arguments: ["-c", "true"], workingDirectory: request.workspacePath)
  }
}
