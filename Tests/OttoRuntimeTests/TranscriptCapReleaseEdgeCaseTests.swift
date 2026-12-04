import Foundation
import OttoModels
import OttoRuntime
import Testing

// Release audit: the 200-entry conversation transcript and restored steps. The store's cap is
// covered in FailedStepMarkerTests; these drive the supervisor's own restore and append path.

@Suite("Transcript cap release edge cases", .serialized)
struct TranscriptCapReleaseEdgeCaseTests {
  private typealias Turn = ProviderSessionStore.Turn

  private func spawnIdleAgent(_ supervisor: AgentSupervisor) async throws -> UUID {
    try await supervisor.spawn(
      provider: .shell,
      specification: ProcessLaunchSpec(
        executable: "/bin/sh", arguments: ["-c", "sleep 20"],
        workingDirectory: FileManager.default.temporaryDirectory.path),
      initialState: .working)
  }

  @Test("Restoring a step-heavy history through the supervisor keeps every message")
  func supervisorRestoreKeepsMessages() async throws {
    let supervisor = AgentSupervisor()
    let id = try await spawnIdleAgent(supervisor)
    defer { Task { try? await supervisor.stop(agentID: id) } }

    var turns: [Turn] = []
    for index in 1...80 {
      turns.append(Turn(role: .user, text: "question \(index)"))
      for step in 1...5 {
        turns.append(
          Turn(role: .activity, text: "read \(index)-\(step)", kind: .toolCall, detail: "Read"))
      }
      turns.append(Turn(role: .assistant, text: "answer \(index)"))
    }
    // 160 messages and 400 steps: uncapped, steps would push 360 entries out of the window.
    try await supervisor.restoreTranscript(agentID: id, turns: turns)
    let transcript = try await supervisor.snapshot(agentID: id).transcript
    #expect(transcript.count <= 200)
    let messages = transcript.filter { $0.kind != .toolCall && $0.role != .activity }
    #expect(messages.count == 160)
    #expect(messages.first?.text == "question 1")
    #expect(messages.last?.text == "answer 80")
    let steps = transcript.filter { $0.kind == .toolCall }
    #expect(steps.count == 5, "only the last completed turn keeps its steps")
    #expect(steps.allSatisfy { $0.text.hasPrefix("read 80-") })
  }

  @Test("The live transcript never grows past 200 entries and drops the oldest first")
  func liveTranscriptIsBounded() async throws {
    let supervisor = AgentSupervisor()
    let id = try await spawnIdleAgent(supervisor)
    defer { Task { try? await supervisor.stop(agentID: id) } }
    for index in 1...250 {
      try await supervisor.appendLocalTranscript(
        agentID: id, role: index.isMultiple(of: 2) ? .assistant : .user, kind: .text,
        text: "entry \(index)")
    }
    let transcript = try await supervisor.snapshot(agentID: id).transcript
      .filter { $0.text.hasPrefix("entry ") }
    #expect(transcript.count == 200)
    #expect(transcript.first?.text == "entry 51")
    #expect(transcript.last?.text == "entry 250")
  }

  @Test("A step limit of zero or below keeps messages and drops every step")
  func zeroAndNegativeLimits() {
    let turns: [Turn] = [
      Turn(role: .user, text: "q"),
      Turn(role: .activity, text: "ls", kind: .toolCall, detail: "Bash"),
      Turn(role: .activity, text: "Step failed: boom", kind: .notice),
      Turn(role: .assistant, text: "a"),
    ]
    for limit in [0, -5] {
      let capped = ProviderSessionStore.cappingRestoredSteps(turns, limit: limit)
      #expect(capped.map(\.text) == ["q", "a"], "limit \(limit)")
    }
  }
}
