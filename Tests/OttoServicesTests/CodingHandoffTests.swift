import Foundation
import OttoCore
import OttoModels
import OttoSecurity
import Testing

@testable import OttoServices

@MainActor
@Suite("Coding hand-off")
struct CodingHandoffTests {
  @Test func guidanceKeepsPlanningHereAndNamesTheCodingTool() throws {
    let text = try #require(
      ApplicationServices.codingHandoffGuidance(handingTo: .openCode, from: .claudeCode))
    #expect(text.contains("keep planning, design decisions and review in this session"))
    #expect(text.contains(#"agent.spawn using provider "OpenCode""#))
    #expect(text.contains("orchestration.create with OpenCode workers"))
    #expect(ApplicationServices.codingHandoffGuidance(handingTo: .openCode, from: .openCode) == nil)
    #expect(ApplicationServices.codingHandoffGuidance(handingTo: .shell, from: .claudeCode) == nil)
    #expect(ApplicationServices.codingHandoffGuidance(handingTo: .codex, from: .shell) == nil)
  }

  @Test func onlySessionsInAProjectWithACodingToolGetTheGuidance() throws {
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
          provider: .claudeCode, workingDirectory: base.path, launchCommand: "claude",
          permissionMode: "workspaceWrite")))
    let services = ApplicationServices(
      store: store, providerAccounts: accounts, workspacePath: base.path)
    #expect(services.codingHandoffContext(nodeID: nodeID) == nil)

    let project = try services.conversationProjects.create(name: "Trigify GTM")
    try services.conversationProjects.select(channelID: nodeID, projectID: project.id)
    #expect(services.codingHandoffContext(nodeID: nodeID) == nil)

    try services.conversationProjects.setCodingProvider(projectID: project.id, provider: .openCode)
    #expect(services.codingHandoffContext(nodeID: nodeID)?.contains("OpenCode") == true)

    try services.conversationProjects.setCodingProvider(projectID: project.id, provider: nil)
    #expect(services.codingHandoffContext(nodeID: nodeID) == nil)
  }

  @Test func codingToolIsSavedAndOlderProjectsStillLoad() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "handoff-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let projects = ConversationProjectStore(workspacePath: root.path)
    let project = try projects.create(name: "Trigify GTM")
    try projects.setCodingProvider(projectID: project.id, provider: .antigravity)
    let restored = ConversationProjectStore(workspacePath: root.path)
    #expect(restored.projects.first { $0.id == project.id }?.codingProvider == .antigravity)

    let older = #"{"id":"\#(UUID().uuidString)","name":"Old","isLegacyWorkspace":false}"#
    let decoded = try JSONDecoder().decode(ConversationProject.self, from: Data(older.utf8))
    #expect(decoded.codingProvider == nil)
  }
}
