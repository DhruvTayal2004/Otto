import Foundation
import OttoTools
import Testing

@testable import OttoVoice

@Suite("Local voice assistant stalls", .serialized)
struct LocalVoiceBrainStallTests {
  /// A stand-in assistant that reads requests and never answers, and records each start.
  private func silentAssistant() throws -> (executable: URL, starts: URL) {
    let directory = FileManager.default.temporaryDirectory
      .appending(path: "voice-stall-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let starts = directory.appending(path: "starts")
    let script = directory.appending(path: "assistant.sh")
    try "#!/bin/sh\necho start >> '\(starts.path)'\ncat > /dev/null\n"
      .write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    return (script, starts)
  }

  private func firstEvent(of brain: ClaudeCodeVoiceBrain) async -> LocalVoiceBrainEvent? {
    var iterator = brain.events.makeAsyncIterator()
    return await iterator.next()
  }

  @Test("A silent assistant is reported as failed, then started again for the next request")
  func stallThenRestart() async throws {
    let (executable, starts) = try silentAssistant()
    let brain = ClaudeCodeVoiceBrain(
      configuration: LocalVoiceBrainConfiguration(
        executable: executable, instructions: "test", silenceLimit: .seconds(1)))
    try await brain.start(tools: []) { _, _ in (text: "", isError: false) }

    await brain.ask("hello")
    let first = await firstEvent(of: brain)
    guard case .failed? = first else {
      Issue.record("expected a failure, got \(String(describing: first))")
      return
    }

    await brain.ask("hello again")
    let second = await firstEvent(of: brain)
    guard case .failed(let reason)? = second, reason.contains("too long") else {
      Issue.record("expected a second stall, got \(String(describing: second))")
      return
    }
    await brain.stop()

    let launches = try String(contentsOf: starts, encoding: .utf8)
      .split(separator: "\n").count
    #expect(launches == 2, "launches: \(launches)")
  }
}
