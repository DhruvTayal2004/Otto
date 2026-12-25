import Foundation
import OttoApplicationTools
import OttoModels
import OttoRuntime
import OttoTools
import Testing

@Suite("agent.send_prompt queues follow-ups for a busy session")
struct AgentFollowUpQueueTests {
  private let agentContext = ToolContext(
    actorID: "otto-agent-caller", scopes: [.agentControl], source: .agent)

  @Test("A busy session queues the prompt in order instead of refusing it")
  func busySessionQueues() async throws {
    let fixture = try await Fixture.busy()
    defer { fixture.stop() }

    let first = try await fixture.tool.call(
      AgentPromptInput(agentID: fixture.agentID, prompt: "first"), context: agentContext)
    let second = try await fixture.tool.call(
      AgentPromptInput(agentID: fixture.agentID, prompt: "second"), context: agentContext)

    #expect(first.queued == true)
    #expect(first.queuePosition == 1)
    #expect(first.message?.contains("delivered automatically") == true)
    #expect(second.queuePosition == 2)
    #expect(await fixture.queue.prompts == ["first", "second"])
    // Queuing never disturbs the turn that is running.
    let snapshot = try await fixture.supervisor.snapshot(agentID: fixture.agentID)
    #expect(snapshot.state == .working)
    #expect(snapshot.exitCode == nil)
  }

  @Test("Voice and the command line queue too; Otto's own sends and routines keep the old refusal")
  func callersThatQueue() async throws {
    let fixture = try await Fixture.busy()
    defer { fixture.stop() }
    for source in [ToolInvocationSource.voice, .cli] {
      let result = try await fixture.tool.call(
        AgentPromptInput(agentID: fixture.agentID, prompt: "from \(source.rawValue)"),
        context: ToolContext(actorID: "caller", scopes: [.agentControl], source: source))
      #expect(result.queued == true)
    }
    // The queue delivers through this tool as the app itself. If that call queued, a delivery
    // would re-queue itself forever, so it must reach the provider or be refused.
    for source in [ToolInvocationSource.userInterface, .automation, .system] {
      await #expect(throws: RuntimeError.self) {
        try await fixture.tool.call(
          AgentPromptInput(agentID: fixture.agentID, prompt: "direct"),
          context: ToolContext(actorID: "otto", scopes: [.agentControl], source: source))
      }
    }
    await #expect(throws: RuntimeError.self) {
      try await fixture.tool.call(
        AgentPromptInput(agentID: fixture.agentID, prompt: "no queue", queueIfBusy: false),
        context: agentContext)
    }
    #expect(await fixture.queue.prompts == ["from voice", "from cli"])
  }

  @Test("A free session with follow-ups already waiting keeps first-in, first-out order")
  func pendingFollowUpsAreNotOvertaken() async throws {
    let fixture = try await Fixture.busy()
    defer { fixture.stop() }
    _ = try await fixture.supervisor.stopIfPresent(agentID: fixture.agentID)
    try await fixture.wait { $0.exitCode != nil }
    _ = try await fixture.queue.enqueue(fixture.agentID, "waiting since earlier")

    let result = try await fixture.tool.call(
      AgentPromptInput(agentID: fixture.agentID, prompt: "newer"), context: agentContext)

    #expect(result.queued == true)
    #expect(result.queuePosition == 2)
    #expect(await fixture.queue.prompts == ["waiting since earlier", "newer"])
  }

  @Test("A paused queue says so, and the queue tools list and withdraw prompts")
  func pausedQueueAndQueueTools() async throws {
    let fixture = try await Fixture.busy()
    defer { fixture.stop() }
    await fixture.queue.setPaused(true)
    let queued = try await fixture.tool.call(
      AgentPromptInput(agentID: fixture.agentID, prompt: "held"), context: agentContext)
    #expect(queued.message?.contains("paused") == true)
    _ = try await fixture.tool.call(
      AgentPromptInput(agentID: fixture.agentID, prompt: "held too"), context: agentContext)

    let followUps = fixture.queue.followUps
    let listed = try await AgentQueueListTool(followUps: followUps).call(
      AgentStatusInput(agentID: fixture.agentID), context: agentContext)
    #expect(listed.paused)
    #expect(listed.items.map(\.prompt) == ["held", "held too"])
    #expect(listed.items.map(\.position) == [1, 2])

    let cancel = AgentQueueCancelTool(followUps: followUps)
    let one = try await cancel.call(
      AgentQueueCancelInput(agentID: fixture.agentID, messageID: listed.items[0].id),
      context: agentContext)
    #expect(one.removedCount == 1)
    #expect(one.remainingCount == 1)
    let rest = try await cancel.call(
      AgentQueueCancelInput(agentID: fixture.agentID), context: agentContext)
    #expect(rest.removedCount == 1)
    #expect(rest.remainingCount == 0)
  }

  @Test("The schema and description tell callers about queueing")
  func schemaDescribesQueueing() throws {
    let schema = AgentSendPromptTool.definition.inputSchema
    #expect(schema["properties"]?["queueIfBusy"] != nil)
    #expect(AgentSendPromptTool.definition.description.contains("queued"))
    let decoded = try JSONValue.object([
      "agentID": .string(UUID().uuidString), "prompt": .string("x"),
      "queueIfBusy": .bool(false),
    ]).decode(AgentPromptInput.self)
    #expect(decoded.queueIfBusy == false)
  }
}

/// An in-memory stand-in for the app's follow-up queue.
actor FakeFollowUpQueue {
  private var items: [AgentQueuedPrompt] = []
  private var paused = false
  private(set) var resumed = 0
  var prompts: [String] { items.map(\.prompt) }
  func setPaused(_ value: Bool) { paused = value }

  func enqueue(_ agentID: UUID, _ prompt: String) -> AgentFollowUpQueueState {
    items.append(AgentQueuedPrompt(id: UUID(), position: items.count + 1, prompt: prompt))
    return state(agentID)
  }
  func state(_ agentID: UUID) -> AgentFollowUpQueueState {
    AgentFollowUpQueueState(agentID: agentID, paused: paused, items: items)
  }
  func cancel(_ messageID: UUID?) -> Int {
    let before = items.count
    if let messageID { items.removeAll { $0.id == messageID } } else { items.removeAll() }
    return before - items.count
  }
  func resume() {
    paused = false
    resumed += 1
  }

  nonisolated var followUps: AgentFollowUpQueue {
    AgentFollowUpQueue(
      hasPending: { _ in await !self.prompts.isEmpty },
      enqueue: { id, prompt in await self.enqueue(id, prompt) },
      state: { id in await self.state(id) },
      cancel: { _, messageID in await self.cancel(messageID) },
      resume: { _ in await self.resume() })
  }
}

private struct Fixture {
  let supervisor: AgentSupervisor
  let agentID: UUID
  let queue: FakeFollowUpQueue
  let tool: AgentSendPromptTool

  /// A session in the middle of a turn that only ends when it is stopped.
  static func busy() async throws -> Fixture {
    let supervisor = AgentSupervisor()
    let adapter = BusyFixtureAdapter()
    let agentID = UUID()
    _ = try await supervisor.spawnOneShot(
      adapter: adapter,
      request: AgentLaunchRequest(
        workspacePath: FileManager.default.currentDirectoryPath, prompt: "hold"),
      id: agentID)
    let queue = FakeFollowUpQueue()
    let fixture = Fixture(
      supervisor: supervisor, agentID: agentID, queue: queue,
      tool: AgentSendPromptTool(
        supervisor: supervisor, adapters: [adapter], followUps: queue.followUps))
    try await fixture.wait { $0.state == .working }
    return fixture
  }

  func wait(until condition: (AgentRuntimeSnapshot) -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(8)
    while ContinuousClock.now < deadline {
      if condition(try await supervisor.snapshot(agentID: agentID)) { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    throw RuntimeError.launchFailed("Timed out waiting for the busy fixture")
  }

  func stop() {
    let supervisor = supervisor
    let agentID = agentID
    Task { _ = try? await supervisor.stopIfPresent(agentID: agentID) }
  }
}

private struct BusyFixtureAdapter: AgentAdapter {
  let provider = AgentProvider.codex
  func detectInstallation() async -> InstallationStatus {
    .installed(path: "/bin/sh", version: "fixture")
  }
  func availableModels() async -> [AgentModel] { [] }
  func buildLaunchSpec(_ request: AgentLaunchRequest) async throws -> ProcessLaunchSpec {
    let script =
      "printf '%s\\n' '{\"type\":\"thread.started\",\"thread_id\":\"busy-fixture\"}' '{\"type\":\"turn.started\"}'; while :; do sleep 1; done"
    return ProcessLaunchSpec(
      executable: "/bin/sh", arguments: ["-c", script], workingDirectory: request.workspacePath)
  }
}
