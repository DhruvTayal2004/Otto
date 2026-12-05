import Foundation
import OttoTools
import Testing

@testable import OttoVoice

/// Failures of the Claude Code assistant behind local voice. A small shell script stands in for
/// the real command-line tool, so none of this needs a sign-in or spends anything.
/// One at a time: each running assistant keeps a reader waiting on its output, and several at once
/// would hold every thread of the shared pool and starve the rest of the voice tests.
@Suite("Claude Code voice assistant failures", .serialized)
struct ClaudeCodeVoiceBrainFailureTests {
  private static func fakeAssistant(_ body: String) throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appending(path: "otto-brain-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appending(path: "claude")
    try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
  }

  private static func brain(
    _ body: String, replyTimeout: Duration = .seconds(20), checksSignIn: Bool = false
  ) throws -> ClaudeCodeVoiceBrain {
    ClaudeCodeVoiceBrain(
      configuration: .init(
        executable: try fakeAssistant(body), instructions: "Test.",
        replyTimeout: replyTimeout, checksSignIn: checksSignIn))
  }

  private func firstFailure(of brain: ClaudeCodeVoiceBrain) async -> String? {
    for await event in brain.events {
      if case .failed(let message) = event { return message }
    }
    return nil
  }

  @Test("An assistant that never replies ends 'thinking' with a plain message", .timeLimit(.minutes(1)))
  func neverReplies() async throws {
    let brain = try Self.brain("cat > /dev/null", replyTimeout: .milliseconds(300))
    try await brain.start(tools: []) { _, _ in ("{}", false) }
    await brain.ask("Hello")
    let message = await firstFailure(of: brain)
    await brain.stop()
    #expect(message?.contains("did not answer") == true)
    #expect(message?.contains("/login") == true)
  }

  @Test("An assistant that exits with a sign-in error says to sign in again", .timeLimit(.minutes(1)))
  func exitsWithSignInError() async throws {
    let brain = try Self.brain(
      #"echo "Failed to authenticate: OAuth session expired and could not be refreshed" >&2; exit 1"#
    )
    try await brain.start(tools: []) { _, _ in ("{}", false) }
    let message = await firstFailure(of: brain)
    await brain.stop()
    #expect(message == ClaudeCodeSignIn.message)
  }

  @Test("An assistant that exits without a reason still gets a plain message", .timeLimit(.minutes(1)))
  func exitsWithoutReason() async throws {
    let brain = try Self.brain("exit 1")
    try await brain.start(tools: []) { _, _ in ("{}", false) }
    let message = await firstFailure(of: brain)
    await brain.stop()
    #expect(message?.contains("stopped") == true)
    #expect(message?.contains("Details") != true)
  }

  @Test("Sign-in failures become the plain message and other failures are left alone")
  func plainMessages() {
    #expect(
      ClaudeCodeSignIn.plainMessage(
        forAssistantError: "Failed to authenticate: OAuth session expired and could not be refreshed"
      ) == ClaudeCodeSignIn.message)
    #expect(ClaudeCodeSignIn.plainMessage(forAssistantError: "Limit reached") == "Limit reached")
  }

  @Test("Only a clear 'not logged in' counts as signed out")
  func readsSignInStatus() {
    #expect(ClaudeCodeSignIn.status(fromOutput: #"{"loggedIn": false}"#) == .signedOut)
    #expect(
      ClaudeCodeSignIn.status(fromOutput: #"{"loggedIn": true, "authMethod": "claude.ai"}"#)
        == .signedIn)
    #expect(ClaudeCodeSignIn.status(fromOutput: "unknown command") == .unknown)
    #expect(ClaudeCodeSignIn.status(fromOutput: "") == .unknown)
  }

  @Test("The sign-in check reads the tool's answer and gives up on a stuck tool")
  func checksSignInWithTheTool() async throws {
    let signedOut = try Self.fakeAssistant(#"echo '{"loggedIn": false}'; exit 1"#)
    #expect(await ClaudeCodeSignIn.check(executable: signedOut) == .signedOut)
    let stuck = try Self.fakeAssistant("exec sleep 30")
    #expect(await ClaudeCodeSignIn.check(executable: stuck, timeout: 0.3) == .unknown)
  }

  @Test("Voice does not start when Claude Code is signed out")
  func refusesToStartSignedOut() async throws {
    let brain = try Self.brain(#"echo '{"loggedIn": false}'; exit 1"#, checksSignIn: true)
    do {
      try await brain.start(tools: []) { _, _ in ("{}", false) }
      Issue.record("start should have thrown")
    } catch let error as LocalVoiceBrainError {
      #expect(error.errorDescription == ClaudeCodeSignIn.message)
    }
    await brain.stop()
  }
}
