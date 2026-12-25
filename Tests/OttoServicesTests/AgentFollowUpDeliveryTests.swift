import Foundation
import OttoApplicationTools
import OttoModels
import OttoRuntime
import OttoTools
import Testing

@testable import OttoServices

/// The real follow-up queue driven through the real `agent.send_prompt` tool and supervisor,
/// against a provider fixture that behaves like Claude Code (including how it answers Ctrl-C).
@MainActor
@Suite("Follow-ups reach a busy session by themselves")
struct AgentFollowUpDeliveryTests {
  @Test("Prompts sent during a turn arrive in order once it ends, in the same session")
  func deliveredAfterTheTurnEnds() async throws {
    let rig = Rig()
    defer { rig.shutDown() }
    try await rig.start(prompt: "slow first turn")

    let one = try await rig.send("follow-up one")
    let two = try await rig.send("follow-up two")
    #expect(one.queued == true)
    #expect(two.queuePosition == 2)
    #expect(rig.launches.count == 1)

    rig.finishSlowTurn()
    try await rig.settle { rig.launches.count == 2 }
    #expect(
      rig.launches[1].prompt
        == ["follow-up one", "follow-up two"].joined(
          separator: AgentMessageQueue.mergedMessageSeparator))
    #expect(rig.launches[1].resumedSession == "claude-fixture")
    try await rig.settle { !rig.queue.hasPending(agentID: rig.agentID) }
    #expect(!rig.states.contains(.failed))
    #expect(!rig.states.contains(.interrupted))
  }

  @Test("interrupt=true stops the turn without a failure, keeps the session and the queue")
  func redirectKeepsSessionAndQueue() async throws {
    let rig = Rig()
    defer { rig.shutDown() }
    try await rig.start(prompt: "hold")
    let queued = try await rig.send("queued before the redirect")
    #expect(queued.queued == true)

    let redirected = try await rig.send("do this instead", interrupt: true)

    #expect(redirected.queued != true)
    try await rig.settle { rig.launches.count == 3 }
    #expect(
      rig.launches.map(\.prompt) == ["hold", "do this instead", "queued before the redirect"])
    // Both continuations resume the interrupted conversation instead of starting a new one.
    #expect(rig.launches[1].resumedSession == "claude-fixture")
    #expect(rig.launches[2].resumedSession == "claude-fixture")
    #expect(rig.states.contains(.interrupted))
    #expect(!rig.states.contains(.failed))
    #expect(!rig.queue.paused.contains(rig.agentID))
  }

  @Test("A person's Stop still holds the queue until they resume it")
  func manualInterruptStillPauses() async throws {
    let rig = Rig()
    defer { rig.shutDown() }
    try await rig.start(prompt: "hold")
    _ = try await rig.send("waiting")

    try await rig.supervisor.interrupt(agentID: rig.agentID)
    try await rig.settle { rig.queue.paused.contains(rig.agentID) }
    try await Task.sleep(for: .milliseconds(300))
    #expect(rig.launches.count == 1)
    #expect(rig.queue.visibleMessages(agentID: rig.agentID).map(\.text) == ["waiting"])
  }
}

@MainActor
private final class Rig {
  struct Launch: Equatable {
    var prompt: String
    var resumedSession: String?
  }

  let supervisor = AgentSupervisor()
  let agentID = UUID()
  private let recorder = LaunchRecorder()
  /// The "slow first turn" runs until this file appears, so the test decides when it ends.
  private let gate = FileManager.default.temporaryDirectory.appending(
    path: "otto-follow-up-gate-\(UUID().uuidString)")
  private(set) var states: [AgentLifecycleState] = []
  private var pump: Task<Void, Never>?
  private(set) lazy var adapter: ClaudeLikeAdapter = ClaudeLikeAdapter(
    recorder: recorder, gate: gate)
  private(set) var queue: AgentMessageQueue!
  private(set) var tool: AgentSendPromptTool!

  init() {
    let supervisor = supervisor
    queue = AgentMessageQueue(
      state: { id in try? await supervisor.snapshot(agentID: id).state },
      send: { [unowned self] id, text in
        // The app delivers queued prompts as itself, through the same tool.
        _ = try await self.tool.call(
          AgentPromptInput(agentID: id, prompt: text),
          context: ToolContext(
            actorID: "otto-ui", scopes: [.agentControl], source: .userInterface))
      })
    tool = AgentSendPromptTool(
      supervisor: supervisor, adapters: [adapter],
      followUps: AgentFollowUpQueue(
        hasPending: { [unowned self] id in await self.queue.hasPending(agentID: id) },
        enqueue: { [unowned self] id, text in await self.enqueue(id, text) },
        state: { [unowned self] id in await self.queueState(id) },
        cancel: { _, _ in 0 },
        resume: { [unowned self] id in await self.queue.resume(id) }))
  }

  var launches: [Launch] { recorder.launches.map { Launch(prompt: $0.0, resumedSession: $0.1) } }

  private func enqueue(_ id: UUID, _ text: String) -> AgentFollowUpQueueState {
    queue.enqueue(agentID: id, text: text)
    return queueState(id)
  }

  private func queueState(_ id: UUID) -> AgentFollowUpQueueState {
    AgentFollowUpQueueState(
      agentID: id, paused: queue.paused.contains(id),
      items: queue.visibleMessages(agentID: id).enumerated().map {
        AgentQueuedPrompt(id: $1.id, position: $0 + 1, prompt: $1.text)
      })
  }

  func start(prompt: String) async throws {
    // What ApplicationServices does for every lifecycle event: tell the queue the current state.
    pump = Task { [weak self, supervisor, agentID] in
      for await event in supervisor.events {
        switch event {
        case .stateChanged, .completed, .exited:
          // The state each event announced, so a brief one (interrupted, just before the
          // session resumes) is never missed by sampling a moment too late.
          if case .stateChanged(_, let announced, _) = event { self?.states.append(announced) }
          guard let snapshot = try? await supervisor.snapshot(agentID: agentID) else { continue }
          self?.states.append(snapshot.state)
          self?.queue.observe(agentID: agentID, state: snapshot.state)
        default: continue
        }
      }
    }
    _ = try await supervisor.spawnOneShot(
      adapter: adapter,
      request: AgentLaunchRequest(
        workspacePath: FileManager.default.currentDirectoryPath, prompt: prompt),
      id: agentID)
    try await settle {
      (try? await self.supervisor.snapshot(agentID: self.agentID))?.providerSessionID != nil
    }
  }

  func send(_ prompt: String, interrupt: Bool? = nil) async throws -> AgentStatusOutput {
    try await tool.call(
      AgentPromptInput(agentID: agentID, prompt: prompt, interrupt: interrupt),
      context: ToolContext(actorID: "otto-agent-other", scopes: [.agentControl], source: .agent))
  }

  func settle(_ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(15)
    while ContinuousClock.now < deadline {
      if await condition() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("Timed out; launches so far: \(launches)")
  }

  func finishSlowTurn() {
    FileManager.default.createFile(atPath: gate.path, contents: nil)
  }

  func shutDown() {
    try? FileManager.default.removeItem(at: gate)
    pump?.cancel()
    queue.pauseAll()
    let supervisor = supervisor
    let agentID = agentID
    Task { _ = try? await supervisor.stopIfPresent(agentID: agentID) }
  }
}

private final class LaunchRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var recorded: [(String, String?)] = []
  var launches: [(String, String?)] { lock.withLock { recorded } }
  func record(_ prompt: String, _ session: String?) {
    lock.withLock { recorded.append((prompt, session)) }
  }
}

/// Speaks Claude Code's stream-json. "hold" runs until Ctrl-C, which it answers the way the real
/// CLI does: an `error_during_execution` result, then exit 0. "slow first turn" runs until the
/// test lets it finish. Anything else takes a moment and succeeds.
private struct ClaudeLikeAdapter: AgentAdapter {
  let provider = AgentProvider.claudeCode
  let recorder: LaunchRecorder
  let gate: URL

  func detectInstallation() async -> InstallationStatus {
    .installed(path: "/bin/sh", version: "fixture")
  }
  func availableModels() async -> [AgentModel] { [] }
  func buildLaunchSpec(_ request: AgentLaunchRequest) async throws -> ProcessLaunchSpec {
    let prompt = request.prompt ?? ""
    recorder.record(prompt, request.resumeSessionID)
    let script: String
    if prompt == "hold" {
      script = #"""
        emit() { printf '%s\n' "$1"; }
        on_int() {
          emit '{"type":"system","subtype":"commands_changed","session_id":"claude-fixture"}'
          emit '{"type":"result","subtype":"error_during_execution","is_error":true,"session_id":"claude-fixture"}'
          exit 0
        }
        trap on_int INT
        emit '{"type":"system","subtype":"init","session_id":"claude-fixture"}'
        while :; do sleep 1; done
        """#
    } else if prompt == "slow first turn" {
      script = """
        printf '%s\\n' '{"type":"system","subtype":"init","session_id":"claude-fixture"}'
        while [ ! -e '\(gate.path)' ]; do sleep 0.05; done
        printf '%s\\n' '{"type":"result","subtype":"success","is_error":false,"result":"ok","session_id":"claude-fixture"}'
        """
    } else {
      script = #"""
        printf '%s\n' '{"type":"system","subtype":"init","session_id":"claude-fixture"}'
        sleep 0.4
        printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"ok","session_id":"claude-fixture"}'
        """#
    }
    return ProcessLaunchSpec(
      executable: "/bin/sh", arguments: ["-c", script], workingDirectory: request.workspacePath)
  }
}
