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

  @Test func automaticPrefersAFreeLocalModelWhenOneIsSetUp() {
    let local = CodingHandoffRouting.resolve(
      .automatic, session: .claudeCode, installed: [.claudeCode, .codex, .openAI],
      localModel: "local/qwen3:8b")
    #expect(
      local == CodingHandoffRoute(provider: .openAI, model: "local/qwen3:8b", isLocalModel: true))
    // Standing in for a missing tool also prefers the free local model.
    #expect(
      CodingHandoffRouting.resolve(
        CodingHandoffSetting(provider: .antigravity), session: .claudeCode,
        installed: [.codex, .openAI], localModel: "local/qwen3:8b")?.isLocalModel == true)
    // A chosen, installed tool always wins over the local model.
    #expect(
      CodingHandoffRouting.resolve(
        CodingHandoffSetting(provider: .codex), session: .claudeCode, installed: [.codex, .openAI],
        localModel: "local/qwen3:8b")?.provider == .codex)
    // Without Otto's harness available, or when the session is the harness, no local route.
    #expect(
      CodingHandoffRouting.resolve(
        .automatic, session: .claudeCode, installed: [.codex], localModel: "local/qwen3:8b")?
        .provider == .codex)
    #expect(
      CodingHandoffRouting.resolve(
        .automatic, session: .openAI, installed: [.openAI, .codex], localModel: "local/qwen3:8b")?
        .provider == .codex)
    let text = CodingHandoffRouting.guidance(for: local!)
    #expect(text.contains(#"provider "OpenAI API" and model "local/qwen3:8b""#))
    #expect(text.contains("spends no paid tokens"))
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
    #expect(text.contains("orchestration.create with OpenCode workers"))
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
    let services = ApplicationServices(
      store: store, providerAccounts: accounts, workspacePath: base.path)
    // Pretend this Mac has Codex and OpenCode, without running real detection.
    _ = await services.providerInstallations.providers { [.codex, .openCode] }
    #expect(await services.codingHandoffContext(nodeID: nodeID) == nil)

    let project = try services.conversationProjects.create(name: "Trigify GTM")
    try services.conversationProjects.select(channelID: nodeID, projectID: project.id)
    #expect(await services.codingHandoffContext(nodeID: nodeID) == nil)

    try services.conversationProjects.setCodingHandoff(projectID: project.id, .automatic)
    #expect(await services.codingHandoffContext(nodeID: nodeID)?.contains("OpenCode") == true)

    try services.conversationProjects.setCodingHandoff(projectID: project.id, nil)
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
