import Foundation
import OttoApplicationTools
import OttoModels
import OttoRuntime
import OttoTools
import Testing

@Suite("Agent mid-run redirect via send_prompt(interrupt: true) (#205)")
struct AgentSendPromptRedirectTests {
  @Test("Redirect stops a provider that ignores interrupt and resumes its saved session")
  func redirectsUncooperativeProvider() async throws {
    let supervisor = AgentSupervisor()
    let agentID = UUID()
    let adapter = RedirectFixtureAdapter()
    defer { Task { _ = try? await supervisor.stopIfPresent(agentID: agentID) } }
    _ = try await supervisor.spawnOneShot(
      adapter: adapter,
      request: AgentLaunchRequest(
        workspacePath: FileManager.default.currentDirectoryPath, prompt: "hold"),
      id: agentID)
    try await waitFor(agentID: agentID, supervisor: supervisor) {
      $0.providerSessionID == "redirect-fixture"
    }
    let tool = AgentSendPromptTool(
      supervisor: supervisor, adapters: [adapter], interruptGrace: .milliseconds(400))
    _ = try await tool.call(
      AgentPromptInput(agentID: agentID, prompt: "redirected", interrupt: true),
      context: ToolContext(actorID: "redirect-test", scopes: [.agentControl]))
    try await waitFor(agentID: agentID, supervisor: supervisor) { $0.state == .done }
    let final = try await supervisor.snapshot(agentID: agentID)
    #expect(final.result == "redirected")
    #expect(final.providerSessionID == "redirect-fixture")
    _ = try await supervisor.stopIfPresent(agentID: agentID)
  }

  private func waitFor(
    agentID: UUID, supervisor: AgentSupervisor,
    condition: (AgentRuntimeSnapshot) -> Bool
  ) async throws {
    let deadline = ContinuousClock.now + .seconds(8)
    while ContinuousClock.now < deadline {
      if condition(try await supervisor.snapshot(agentID: agentID)) { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    throw RuntimeError.launchFailed("Timed out waiting for redirect fixture")
  }

  @Test("AgentPromptInput decodes interrupt flag and schema exposes it")
  func schemaAndInputExposeInterruptFlag() throws {
    let encoded: JSONValue = .object([
      "agentID": .string(UUID().uuidString),
      "prompt": .string("Stop running tests and check the UI instead"),
      "interrupt": .bool(true),
    ])
    let decoded = try encoded.decode(AgentPromptInput.self)
    #expect(decoded.interrupt == true)
    #expect(decoded.prompt == "Stop running tests and check the UI instead")

    let schema = AgentSendPromptTool.definition.inputSchema
    #expect(schema["properties"]?["interrupt"] != nil)
    #expect(AgentSendPromptTool.definition.description.contains("interrupt=true"))
  }
}

private struct RedirectFixtureAdapter: AgentAdapter {
  let provider = AgentProvider.codex
  func detectInstallation() async -> InstallationStatus {
    .installed(path: "/bin/sh", version: "fixture")
  }
  func availableModels() async -> [AgentModel] { [] }
  func buildLaunchSpec(_ request: AgentLaunchRequest) async throws -> ProcessLaunchSpec {
    let opening =
      "printf '%s\\n' '{\"type\":\"thread.started\",\"thread_id\":\"redirect-fixture\"}' '{\"type\":\"turn.started\"}'"
    let script: String
    if request.prompt == "hold" {
      script = "trap '' INT; " + opening + "; while :; do sleep 1; done"
    } else {
      guard request.resumeSessionID == "redirect-fixture" else {
        throw RuntimeError.launchFailed("Redirect discarded provider session")
      }
      script =
        opening
        + "; printf '%s\\n' '{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"redirected\"}}' '{\"type\":\"turn.completed\"}'"
    }
    return ProcessLaunchSpec(
      executable: "/bin/sh", arguments: ["-c", script], workingDirectory: request.workspacePath)
  }
}
