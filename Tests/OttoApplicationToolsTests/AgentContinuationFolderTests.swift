import Foundation
import OttoCore
import OttoModels
import OttoRuntime
import OttoTools
import OttoWorktrees
import Testing

@testable import OttoApplicationTools

/// A follow-up or resume must run where the agent was started, with the model and effort the
/// person last chose, not in the Otto workspace on the provider default.
@Suite("Agent continuations keep folder and model")
struct AgentContinuationFolderTests {
  private let repository = FileManager.default.temporaryDirectory
    .appending(path: "continuation-repo-\(UUID())").path
  private let workspace = FileManager.default.temporaryDirectory
    .appending(path: "continuation-workspace-\(UUID())").path

  private func completedAgent(supervisor: AgentSupervisor) async throws -> (CanvasStore, UUID) {
    try FileManager.default.createDirectory(atPath: repository, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: workspace, withIntermediateDirectories: true)
    let canvas = OttoCanvas(name: "Continuation")
    let store = await CanvasStore(
      snapshot: WorkspaceSnapshot(canvases: [canvas], activeCanvasID: canvas.id))
    let repository = repository
    let nodeID: UUID = try await MainActor.run {
      guard
        let id = store.dispatch(.createNode(kind: .agent, at: WorldPoint(x: 0, y: 0)))
          .affectedNodeIDs.first
      else { throw RuntimeError.launchFailed("node creation failed") }
      store.dispatch(
        .setAgentDefinition(
          id: id,
          definition: AgentDefinition(
            provider: .codex, workingDirectory: repository, launchCommand: "codex",
            permissionMode: "workspaceWrite", model: "chosen-model", effort: "high")))
      return id
    }
    _ = try await supervisor.spawn(
      provider: .codex,
      specification: ProcessLaunchSpec(
        executable: "/bin/sh",
        arguments: [
          "-c",
          "printf '%s\\n' '{\"type\":\"thread.started\",\"thread_id\":\"session-fixture\"}' '{\"type\":\"turn.started\"}' '{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"Original\"}}' '{\"type\":\"turn.completed\"}'",
        ],
        workingDirectory: repository),
      id: nodeID,
      parser: .codex(CodexOutputParser()))
    let deadline = ContinuousClock.now + .seconds(5)
    while try await supervisor.snapshot(agentID: nodeID).exitCode == nil {
      guard ContinuousClock.now < deadline else { throw RuntimeError.launchFailed("no exit") }
      try await Task.sleep(for: .milliseconds(10))
    }
    return (store, nodeID)
  }

  @Test("A follow-up prompt runs in the agent's own folder")
  func followUpKeepsFolder() async throws {
    let supervisor = AgentSupervisor()
    defer { Task { await supervisor.stopAll() } }
    let (store, nodeID) = try await completedAgent(supervisor: supervisor)
    let log = LaunchLog()
    let tool = AgentSendPromptTool(
      supervisor: supervisor, store: store, workspacePath: workspace,
      adapters: [RecordingAdapter(log: log)])
    _ = try await tool.call(
      AgentPromptInput(agentID: nodeID, prompt: "next"),
      context: ToolContext(actorID: "test", scopes: [.agentControl]))
    let request = try #require(await log.requests.first)
    #expect(request.workspacePath == repository)
    #expect(request.model == "chosen-model")
    #expect(request.effort == "high")
  }

  @Test("Resume runs in the agent's own folder on the model and effort last chosen")
  func resumeKeepsFolderAndModel() async throws {
    let supervisor = AgentSupervisor()
    defer { Task { await supervisor.stopAll() } }
    let (store, nodeID) = try await completedAgent(supervisor: supervisor)
    let log = LaunchLog()
    let tool = AgentResumeTool(
      supervisor: supervisor, store: store, workspacePath: workspace,
      worktreeSessions: WorktreeSessionStore(), adapters: [RecordingAdapter(log: log)])
    _ = try await tool.call(
      AgentResumeInput(agentID: nodeID, prompt: "carry on"),
      context: ToolContext(actorID: "test", scopes: [.agentControl]))
    let request = try #require(await log.requests.first)
    #expect(request.workspacePath == repository)
    #expect(request.model == "chosen-model")
    #expect(request.effort == "high")
  }

  @Test("A model given to resume still wins over the saved one")
  func resumeExplicitModelWins() async throws {
    let supervisor = AgentSupervisor()
    defer { Task { await supervisor.stopAll() } }
    let (store, nodeID) = try await completedAgent(supervisor: supervisor)
    let log = LaunchLog()
    let tool = AgentResumeTool(
      supervisor: supervisor, store: store, workspacePath: workspace,
      worktreeSessions: WorktreeSessionStore(), adapters: [RecordingAdapter(log: log)])
    _ = try await tool.call(
      AgentResumeInput(agentID: nodeID, prompt: "carry on", model: "override", effort: "low"),
      context: ToolContext(actorID: "test", scopes: [.agentControl]))
    let request = try #require(await log.requests.first)
    #expect(request.model == "override")
    #expect(request.effort == "low")
  }
}

private actor LaunchLog {
  var requests: [AgentLaunchRequest] = []
  func record(_ request: AgentLaunchRequest) { requests.append(request) }
}

private struct RecordingAdapter: AgentAdapter {
  let provider = AgentProvider.codex
  let log: LaunchLog

  func detectInstallation() async -> InstallationStatus {
    .installed(path: "/bin/sh", version: "fixture")
  }

  func availableModels() async -> [AgentModel] { [] }

  func buildLaunchSpec(_ request: AgentLaunchRequest) async throws -> ProcessLaunchSpec {
    await log.record(request)
    return ProcessLaunchSpec(
      executable: "/bin/sh",
      arguments: [
        "-c",
        "printf '%s\\n' '{\"type\":\"thread.started\",\"thread_id\":\"session-fixture\"}' '{\"type\":\"turn.completed\"}'",
      ],
      workingDirectory: request.workspacePath)
  }
}
