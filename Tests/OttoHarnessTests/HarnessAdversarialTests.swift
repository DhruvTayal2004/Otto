import Foundation
import OttoTools
import Testing

@testable import OttoHarness

// Adversarial checks on the harness boundary: writes that try to leave the workspace through
// links (including dangling ones), and parallel read-only batches whose tools finish out of
// order.

@Suite("Otto Harness adversarial: symlink escapes and parallel ordering")
struct HarnessAdversarialTests {
  private static func call(
    _ name: String, _ arguments: [String: JSONValue], id: String = UUID().uuidString
  )
    -> HarnessToolCall
  {
    HarnessToolCall(id: id, name: name, arguments: .object(arguments))
  }

  @Test("write_file and edit_file cannot escape the workspace through links, dangling or not")
  func symlinkEscapes() async throws {
    let workspace = try TestDirectory()
    let outside = try TestDirectory()
    defer {
      workspace.remove()
      outside.remove()
    }
    let fm = FileManager.default
    let secret = outside.url.appending(path: "id_rsa")
    try Data("PRIVATE".utf8).write(to: secret)
    // A link to an existing outside file, a dangling link to an outside file, and a dangling
    // link to an outside folder that does not exist yet.
    try fm.createSymbolicLink(at: workspace.url.appending(path: "key"), withDestinationURL: secret)
    try fm.createSymbolicLink(
      at: workspace.url.appending(path: "dangling.txt"),
      withDestinationURL: outside.url.appending(path: "planted.txt"))
    try fm.createSymbolicLink(
      at: workspace.url.appending(path: "later"),
      withDestinationURL: outside.url.appending(path: "newdir"))
    // A relative link chain: inner → ../.. style hop out of the workspace.
    try fm.createDirectory(
      at: workspace.url.appending(path: "nested"), withIntermediateDirectories: true)
    try fm.createSymbolicLink(
      atPath: workspace.url.appending(path: "nested/hop").path,
      withDestinationPath: "../../\(outside.url.lastPathComponent)/hop.txt")

    let tools = HarnessLocalTools(workingDirectory: workspace.url, permissionMode: .workspaceWrite)
    for path in ["key", "dangling.txt", "later/file.txt", "nested/hop"] {
      await #expect(throws: HarnessLocalToolError.self, "write_file \(path) must be blocked") {
        try await tools.execute(
          Self.call("write_file", ["path": .string(path), "content": .string("x")]))
      }
    }
    await #expect(throws: HarnessLocalToolError.self, "edit_file through a link must be blocked") {
      try await tools.execute(
        Self.call(
          "edit_file",
          [
            "path": .string("key"), "old_string": .string("PRIVATE"),
            "new_string": .string("pwned"),
          ]))
    }
    #expect(try String(contentsOf: secret, encoding: .utf8) == "PRIVATE")
    let leaked = try fm.contentsOfDirectory(atPath: outside.url.path)
    #expect(leaked == ["id_rsa"], "nothing was created outside: \(leaked)")
    // The links themselves are untouched.
    #expect(
      (try? fm.destinationOfSymbolicLink(atPath: workspace.url.appending(path: "dangling.txt").path))
        != nil)
  }

  /// Read-only tool calls that finish in reverse order: the first sleeps longest.
  private actor SlowFirstExecutor: HarnessToolExecutor {
    private(set) var finished: [String] = []
    func execute(_ call: HarnessToolCall) async throws -> String {
      let delay: Int
      switch call.id {
      case "c1": delay = 300
      case "c2": delay = 10
      default: delay = 120
      }
      try await Task.sleep(for: .milliseconds(delay))
      finished.append(call.id)
      return "result-\(call.id)"
    }
    nonisolated func isParallelSafe(_ call: HarnessToolCall) -> Bool { true }
  }

  @Test("A parallel read-only batch returns results in call order when #2 finishes before #1")
  func parallelOrder() async throws {
    let fixture = try TestDirectory()
    defer { fixture.remove() }
    let tool = HarnessTool(name: "notes_read", description: "Read", inputSchema: .object([:]))
    let backend = HandlerBackend { _, index in
      index == 0
        ? HarnessBackendResponse(
          providerContinuation: .string("r0"), text: "",
          toolCalls: ["c1", "c2", "c3"].map { Self.call("notes_read", [:], id: $0) })
        : HarnessBackendResponse(text: "done")
    }
    let executor = SlowFirstExecutor()
    let started = Date()
    _ = try await HarnessRunner(sessionStore: HarnessSessionStore(rootURL: fixture.url)).run(
      HarnessTurnRequest(
        sessionID: nil, providerID: "local", modelID: "m", systemInstructions: "sys", prompt: "go",
        tools: [tool]),
      backend: backend, toolExecutor: executor)
    #expect(Date().timeIntervalSince(started) < 1.5, "the batch ran concurrently")
    #expect(
      await executor.finished == ["c2", "c3", "c1"], "the tools really finished out of order")
    let requests = await backend.requests
    guard requests.count == 2, case .toolResults(let results) = requests[1].input else {
      Issue.record("expected the tool results to go back to the model")
      return
    }
    #expect(results.map(\.callID) == ["c1", "c2", "c3"])
    #expect(results.map(\.output) == ["result-c1", "result-c2", "result-c3"])
  }
}
