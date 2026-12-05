import Foundation
import OttoCore
import OttoModels
import OttoRuntime
import OttoSecurity
import Testing

@testable import OttoServices

@MainActor
@Suite("Usage limit: switch tool")
struct UsageLimitProviderSwitchTests {
  private func definition(
    _ provider: AgentProvider = .claudeCode, folder: String = "/work/repo",
    profileID: UUID? = nil
  ) -> AgentDefinition {
    var definition = AgentDefinition(
      provider: provider, workingDirectory: folder,
      launchCommand: provider.defaultLaunchCommand, permissionMode: "workspaceWrite",
      model: "claude-opus-5-5", effort: "high", profileID: profileID,
      profileInstructions: "Keep replies short.")
    definition.executionStrategy = .scriptedWorkflow
    definition.resumeSessionID = "session-1"
    return definition
  }

  @Test func switchedDefinitionDropsTheOldProvidersSettingsAndKeepsTheRest() {
    let account = UUID()
    var original = definition()
    original.accountID = account
    let switched = ApplicationServices.definition(
      original, switchedTo: .openCode, workingDirectory: "/workspace")
    #expect(switched.provider == .openCode)
    #expect(switched.launchCommand == "opencode")
    #expect(switched.model == nil)
    #expect(switched.effort == nil)
    #expect(switched.resumeSessionID == nil)
    // Scripted workflows are Claude Code only; delegated work survives a switch.
    #expect(switched.executionStrategy == nil)
    #expect(switched.workingDirectory == "/workspace")
    #expect(switched.accountID == account)
    #expect(switched.permissionMode == "workspaceWrite")
    #expect(switched.profileInstructions == "Keep replies short.")

    var delegated = definition()
    delegated.executionStrategy = .delegated
    #expect(
      ApplicationServices.definition(delegated, switchedTo: .codex, workingDirectory: "/w")
        .executionStrategy == .delegated)
  }

  @Test func onlyClaudeCodeAndCodexStayInTheProjectSourceFolder() {
    let original = definition(folder: "/work/repo")
    let folders = ["/work/repo"]
    #expect(
      ApplicationServices.workingDirectory(
        afterSwitching: original, to: .openCode, projectFolder: nil,
        projectSourceFolders: folders, workspacePath: "/workspace") == "/workspace")
    #expect(
      ApplicationServices.workingDirectory(
        afterSwitching: original, to: .codex, projectFolder: "/work/repo",
        projectSourceFolders: folders, workspacePath: "/workspace") == "/work/repo")
    // A session that never ran in the project's folder keeps its own folder.
    #expect(
      ApplicationServices.workingDirectory(
        afterSwitching: definition(folder: "/workspace/notes"), to: .openCode, projectFolder: nil,
        projectSourceFolders: folders, workspacePath: "/workspace") == "/workspace/notes")
  }

  @Test func fallbackToolIsSavedPerProjectAndOlderProjectsStillLoad() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "switch-tool-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let projects = ConversationProjectStore(workspacePath: root.path)
    let project = try projects.create(name: "Trigify GTM")
    try projects.setUsageLimitPolicy(
      projectID: project.id, policy: .switchProvider, fallbackAccountID: nil)
    try projects.setUsageLimitFallbackProvider(projectID: project.id, provider: .openCode)
    let restored = ConversationProjectStore(workspacePath: root.path)
    let saved = try #require(restored.projects.first { $0.id == project.id })
    #expect(saved.usageLimitPolicy == .switchProvider)
    #expect(saved.usageLimitFallbackProvider == .openCode)

    let older = #"{"id":"\#(UUID().uuidString)","name":"Old","isLegacyWorkspace":false}"#
    let decoded = try JSONDecoder().decode(ConversationProject.self, from: Data(older.utf8))
    #expect(decoded.usageLimitFallbackProvider == nil)
  }

  /// When the conversation cannot move (the fallback is the provider that just ran out, the
  /// session is a bot, or no tool is chosen), Otto falls back to asking, as before.
  @Test(
    arguments: [
      (AgentProvider.claudeCode, false),  // same provider as the limited run
      (AgentProvider.openCode, true),  // a bot keeps its profile's provider
      (AgentProvider?.none, false),  // no tool chosen
    ] as [(AgentProvider?, Bool)])
  func limitFallsBackToAskingWhenTheSessionCannotMove(
    fallback: AgentProvider?, isBot: Bool
  ) async throws {
    let base = FileManager.default.temporaryDirectory.appending(path: "switch-tool-\(UUID())")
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
    let original = definition(folder: base.path, profileID: isBot ? UUID() : nil)
    store.dispatch(.setAgentDefinition(id: nodeID, definition: original))
    let services = ApplicationServices(
      store: store, providerAccounts: accounts, workspacePath: base.path)
    let project = try services.conversationProjects.create(name: "Trigify GTM")
    try services.conversationProjects.select(channelID: nodeID, projectID: project.id)
    try services.conversationProjects.setUsageLimitPolicy(
      projectID: project.id, policy: .switchProvider, fallbackAccountID: nil)
    try services.conversationProjects.setUsageLimitFallbackProvider(
      projectID: project.id, provider: fallback)

    await services.handleUsageLimit(
      AgentRuntimeSnapshot(
        id: nodeID, runID: UUID(), provider: .claudeCode, state: .failed, confidence: 0,
        result: "You've hit your limit · resets 2pm", lastPrompt: "draft the Q3 summary"))

    let notice = try #require(services.usageLimits.notices[nodeID])
    #expect(notice.prompt == "draft the Q3 summary")
    let saved = store.snapshot.canvases.flatMap(\.nodes).first { $0.id == nodeID }?
      .agentDefinition
    #expect(saved == original)
  }
}
