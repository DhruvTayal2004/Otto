import Foundation
import OttoModels
import OttoRuntime
import Testing

/// What Claude Code 2.x does when a headless run gets Ctrl-C, captured from the real CLI: it
/// prints a few more records, then a `result` marked `is_error` with the subtype
/// `error_during_execution`, and exits 0. Otto used to read that as a crash.
@Suite("An interrupted run is interrupted, not failed")
struct InterruptedRunTests {
  static let claudeInterruptScript = #"""
    emit() { printf '%s\n' "$1"; }
    on_int() {
      emit '{"type":"system","subtype":"commands_changed","session_id":"claude-fixture"}'
      emit '{"type":"user","message":{"role":"user","content":[]},"session_id":"claude-fixture"}'
      emit '{"type":"result","subtype":"error_during_execution","is_error":true,"session_id":"claude-fixture"}'
      exit 0
    }
    trap on_int INT
    emit '{"type":"system","subtype":"init","session_id":"claude-fixture"}'
    while :; do sleep 1; done
    """#

  @Test("Claude's error result after Ctrl-C leaves the run interrupted and reports no failure")
  func claudeInterrupt() async throws {
    let supervisor = AgentSupervisor()
    let failures = FailureLog()
    let listener = Task {
      for await event in supervisor.events {
        if case .stateChanged(_, let state, _) = event { await failures.record(state) }
      }
    }
    defer { listener.cancel() }
    let id = try await supervisor.spawn(
      provider: .claudeCode,
      specification: ProcessLaunchSpec(
        executable: "/bin/sh", arguments: ["-c", Self.claudeInterruptScript],
        workingDirectory: FileManager.default.currentDirectoryPath),
      parser: .forProvider(.claudeCode),
      successfulExitState: .done,
      executionMode: .oneShotProvider)
    defer { Task { _ = try? await supervisor.stopIfPresent(agentID: id) } }
    try await wait(supervisor, id) { $0.providerSessionID == "claude-fixture" }

    try await supervisor.interrupt(agentID: id)
    try await wait(supervisor, id) { $0.exitCode != nil }

    let final = try await supervisor.snapshot(agentID: id)
    #expect(final.state == .interrupted)
    #expect(final.exitCode == 0)
    // The session survives, so the conversation can be continued where it stopped.
    #expect(final.providerSessionID == "claude-fixture")
    #expect(!final.transcript.contains { $0.text.contains("run failed") })
    try await Task.sleep(for: .milliseconds(50))
    #expect(await failures.states.contains(.failed) == false)
    #expect(await failures.states.last == .interrupted)
  }

  @Test("A run that fails on its own is still a failure")
  func genuineFailureStillFails() async throws {
    let supervisor = AgentSupervisor()
    let script = #"""
      printf '%s\n' '{"type":"system","subtype":"init","session_id":"s"}'
      printf '%s\n' '{"type":"result","subtype":"error_during_execution","is_error":true,"result":"boom"}'
      exit 1
      """#
    let id = try await supervisor.spawn(
      provider: .claudeCode,
      specification: ProcessLaunchSpec(
        executable: "/bin/sh", arguments: ["-c", script],
        workingDirectory: FileManager.default.currentDirectoryPath),
      parser: .forProvider(.claudeCode),
      successfulExitState: .done,
      executionMode: .oneShotProvider)
    try await wait(supervisor, id) { $0.exitCode != nil }
    let final = try await supervisor.snapshot(agentID: id)
    #expect(final.state == .failed)
    #expect(final.transcript.contains { $0.text.contains("boom") })
  }

  private func wait(
    _ supervisor: AgentSupervisor, _ id: UUID, until condition: (AgentRuntimeSnapshot) -> Bool
  ) async throws {
    let deadline = ContinuousClock.now + .seconds(8)
    while ContinuousClock.now < deadline {
      if condition(try await supervisor.snapshot(agentID: id)) { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("Timed out waiting for the fixture run")
  }
}

private actor FailureLog {
  private(set) var states: [AgentLifecycleState] = []
  func record(_ state: AgentLifecycleState) { states.append(state) }
}
