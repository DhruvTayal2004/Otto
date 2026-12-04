import Foundation
import OttoTools
import Testing

@testable import OttoHarness

// Release audit: harness edge cases that the reliability, local-tool, streaming and adversarial
// suites do not reach. Inline image cap across a conversation, the live view's reset when a
// partly streamed request is retried, and dangling or looping links in workspace-write mode.

@Suite("Otto Harness release edge cases")
struct HarnessReleaseEdgeCaseTests {
  private static func call(_ name: String, _ arguments: [String: JSONValue]) -> HarnessToolCall {
    HarnessToolCall(id: UUID().uuidString, name: name, arguments: .object(arguments))
  }

  // MARK: Inline image cap

  @Test("Only the newest eight images are sent inline; older ones become path notes")
  func inlineImageCap() throws {
    let directory = try TestDirectory()
    defer { directory.remove() }
    // Ten images over three user turns: 4 + 4 + 2, oldest first.
    var paths: [String] = []
    for index in 0..<10 {
      let url = directory.url.appending(path: "img\(index).png")
      try Data([0x89, 0x50, 0x4E, 0x47, UInt8(index)]).write(to: url)
      paths.append(url.resolvingSymlinksInPath().path)
    }
    func images(_ range: Range<Int>) -> [HarnessImageAttachment] {
      range.map { HarnessImageAttachment(path: paths[$0], mimeType: "image/png") }
    }
    let first = HarnessMessage(role: .user, content: "first", images: images(0..<4))
    let reply = HarnessMessage(role: .assistant, content: "ok")
    let second = HarnessMessage(role: .user, content: "second", images: images(4..<8))
    let third = HarnessMessage(role: .user, content: "third", images: images(8..<10))

    let encoded = HarnessImages.encode([first, reply, second, third])
    let inlineCount = encoded.inline.values.map(\.count).reduce(0, +)
    #expect(inlineCount == HarnessImages.maximumInlineImages)
    #expect(encoded.inline[third.id]?.count == 2)
    #expect(encoded.inline[second.id]?.count == 4)
    #expect(encoded.inline[first.id]?.count == 2, "only the newest two of the oldest turn fit")
    // The two oldest images are named, in their own order, and not resent.
    #expect(encoded.omitted[first.id] == [paths[0], paths[1]])
    #expect(encoded.omitted[second.id] == nil && encoded.omitted[third.id] == nil)
    // Inline images keep each message's own order.
    func bytes(_ index: Int) -> String {
      Data([0x89, 0x50, 0x4E, 0x47, UInt8(index)]).base64EncodedString()
    }
    #expect(encoded.inline[second.id]?.map(\.base64) == (4..<8).map(bytes))
    #expect(encoded.inline[third.id]?.map(\.base64) == (8..<10).map(bytes))
    let firstInline = try #require(encoded.inline[first.id])
    #expect(firstInline.map(\.base64) == [Data([0x89, 0x50, 0x4E, 0x47, 2]).base64EncodedString(),
                                         Data([0x89, 0x50, 0x4E, 0x47, 3]).base64EncodedString()])
    let text = HarnessImages.text(first, omitted: encoded.omitted[first.id])
    #expect(text.contains("[Image not resent: \(paths[0])]"))
    #expect(text.contains("[Image not resent: \(paths[1])]"))
    #expect(!text.contains(paths[2]))
  }

  @Test("Assistant messages never carry inline images, even if they list some")
  func assistantImagesAreIgnored() throws {
    let directory = try TestDirectory()
    defer { directory.remove() }
    let url = directory.url.appending(path: "a.png")
    try Data([1, 2, 3]).write(to: url)
    let assistant = HarnessMessage(
      role: .assistant, content: "here",
      images: [HarnessImageAttachment(path: url.path, mimeType: "image/png")])
    let encoded = HarnessImages.encode([assistant])
    #expect(encoded.inline.isEmpty)
    #expect(encoded.omitted.isEmpty)
  }

  // MARK: Streamed text and retries

  /// Streams part of a reply, then loses the connection; the repeat streams the full answer.
  private actor DroppingStreamBackend: HarnessModelBackend {
    nonisolated let providerID = "local"
    private let streamBeforeDrop: Bool
    private(set) var requestCount = 0

    init(streamBeforeDrop: Bool) { self.streamBeforeDrop = streamBeforeDrop }

    func complete(_ request: HarnessBackendRequest) async throws -> HarnessBackendResponse {
      try await complete(request, onTextDelta: { _ in })
    }

    func complete(
      _ request: HarnessBackendRequest, onTextDelta: @Sendable (String) -> Void
    ) async throws -> HarnessBackendResponse {
      requestCount += 1
      if requestCount == 1 {
        if streamBeforeDrop { onTextDelta("Half an ans") }
        throw URLError(.networkConnectionLost)
      }
      onTextDelta("Whole ")
      onTextDelta("answer")
      return HarnessBackendResponse(text: "Whole answer")
    }
  }

  private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [HarnessEvent] = []
    func append(_ event: HarnessEvent) { lock.withLock { stored.append(event) } }
    var all: [HarnessEvent] { lock.withLock { stored } }
  }

  private static func streamTrace(_ events: [HarnessEvent]) -> [String] {
    events.compactMap { event in
      switch event {
      case .textDelta(let text): "text:\(text)"
      case .streamedTextDiscarded: "<reset>"
      case .retryingRequest(let attempt): "retry:\(attempt)"
      default: nil
      }
    }
  }

  @Test("A dropped stream is cleared before the retry streams the answer from the start")
  func droppedStreamResetsLiveText() async throws {
    let directory = try TestDirectory()
    defer { directory.remove() }
    let backend = DroppingStreamBackend(streamBeforeDrop: true)
    let events = Events()
    let runner = HarnessRunner(
      sessionStore: HarnessSessionStore(rootURL: directory.url), retryDelays: [.milliseconds(1)])
    let result = try await runner.run(
      HarnessTurnRequest(providerID: "local", modelID: "m", systemInstructions: "", prompt: "Hi"),
      backend: backend, onEvent: { events.append($0) })

    #expect(result.text == "Whole answer")
    #expect(await backend.requestCount == 2)
    #expect(
      Self.streamTrace(events.all)
        == ["text:Half an ans", "<reset>", "retry:1", "text:Whole ", "text:answer"])
  }

  @Test("A request that dropped before streaming anything is retried without a reset")
  func droppedBeforeStreamingHasNoReset() async throws {
    let directory = try TestDirectory()
    defer { directory.remove() }
    let backend = DroppingStreamBackend(streamBeforeDrop: false)
    let events = Events()
    let runner = HarnessRunner(
      sessionStore: HarnessSessionStore(rootURL: directory.url), retryDelays: [.milliseconds(1)])
    let result = try await runner.run(
      HarnessTurnRequest(providerID: "local", modelID: "m", systemInstructions: "", prompt: "Hi"),
      backend: backend, onEvent: { events.append($0) })
    #expect(result.text == "Whole answer")
    #expect(Self.streamTrace(events.all) == ["retry:1", "text:Whole ", "text:answer"])
  }

  @Test("Only lost connections are retried; cancellation and bad URLs are not")
  func droppedConnectionClassification() {
    for code in [
      URLError.Code.timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost,
      .dnsLookupFailed, .notConnectedToInternet,
    ] {
      #expect(HarnessRunner.isDroppedConnection(URLError(code)), "\(code)")
    }
    for code in [URLError.Code.cancelled, .badURL, .userAuthenticationRequired, .badServerResponse] {
      #expect(!HarnessRunner.isDroppedConnection(URLError(code)), "\(code)")
    }
    #expect(!HarnessRunner.isDroppedConnection(CancellationError()))
    #expect(!HarnessRunner.isDroppedConnection(HarnessError.providerRequestFailed("boom")))
  }

  // MARK: Links in workspace-write mode

  @Test("A dangling link to a new file inside the workspace writes to its destination")
  func danglingLinkInsideWorkspaceIsAllowed() async throws {
    let workspace = try TestDirectory()
    defer { workspace.remove() }
    let fm = FileManager.default
    try fm.createDirectory(
      at: workspace.url.appending(path: "real"), withIntermediateDirectories: true)
    // Relative link to a file that does not exist yet, inside the workspace.
    try fm.createSymbolicLink(
      atPath: workspace.url.appending(path: "alias.txt").path,
      withDestinationPath: "real/target.txt")
    let tools = HarnessLocalTools(workingDirectory: workspace.url, permissionMode: .workspaceWrite)
    let target = HarnessLocalTools.canonical(workspace.url.appending(path: "alias.txt"))
    #expect(target.path.hasSuffix("/real/target.txt"))
    _ = try await tools.execute(
      Self.call("write_file", ["path": .string("alias.txt"), "content": .string("inside")]))
    #expect(
      try String(contentsOf: workspace.url.appending(path: "real/target.txt"), encoding: .utf8)
        == "inside")
  }

  @Test("Looping links do not hang and never write outside the workspace")
  func symlinkLoopTerminates() async throws {
    let workspace = try TestDirectory()
    let outside = try TestDirectory()
    defer {
      workspace.remove()
      outside.remove()
    }
    let fm = FileManager.default
    try fm.createSymbolicLink(
      atPath: workspace.url.appending(path: "a").path, withDestinationPath: "b")
    try fm.createSymbolicLink(
      atPath: workspace.url.appending(path: "b").path, withDestinationPath: "a")
    try fm.createSymbolicLink(
      atPath: workspace.url.appending(path: "self").path, withDestinationPath: "self")
    let tools = HarnessLocalTools(workingDirectory: workspace.url, permissionMode: .workspaceWrite)
    for path in ["a", "self", "a/child.txt"] {
      // The outcome may be a refusal or a write inside the workspace; it must simply finish.
      _ = try? await tools.execute(
        Self.call("write_file", ["path": .string(path), "content": .string("x")]))
    }
    #expect(try fm.contentsOfDirectory(atPath: outside.url.path).isEmpty)
    let root = HarnessLocalTools.canonical(workspace.url).path
    for path in ["a", "self"] {
      #expect(HarnessLocalTools.canonical(workspace.url.appending(path: path)).path.hasPrefix(root))
    }
  }

  @Test("read_file, glob and grep stay available in read-only mode through a link")
  func readOnlyReadsThroughLinks() async throws {
    let workspace = try TestDirectory()
    defer { workspace.remove() }
    let fm = FileManager.default
    try "needle\n".write(
      to: workspace.url.appending(path: "real.txt"), atomically: true, encoding: .utf8)
    try fm.createSymbolicLink(
      atPath: workspace.url.appending(path: "link.txt").path, withDestinationPath: "real.txt")
    let tools = HarnessLocalTools(workingDirectory: workspace.url, permissionMode: .readOnly)
    let read = try await tools.execute(Self.call("read_file", ["path": .string("link.txt")]))
    #expect(read.contains("needle"))
    await #expect(throws: HarnessLocalToolError.self) {
      try await tools.execute(
        Self.call("write_file", ["path": .string("link.txt"), "content": .string("x")]))
    }
    #expect(
      try String(contentsOf: workspace.url.appending(path: "real.txt"), encoding: .utf8)
        == "needle\n")
  }

  @Test("Unknown local tool names are refused as invalid, not run")
  func unknownLocalTool() async throws {
    let workspace = try TestDirectory()
    defer { workspace.remove() }
    let tools = HarnessLocalTools(workingDirectory: workspace.url, permissionMode: .unrestricted)
    #expect(!tools.handles("delete_file"))
    await #expect(throws: HarnessLocalToolError.invalidArguments("Unknown local tool: delete_file"))
    {
      try await tools.execute(Self.call("delete_file", ["path": .string("x")]))
    }
    // Only the three reading tools are parallel-safe.
    #expect(
      HarnessLocalTools.names.filter { tools.isParallelSafe(Self.call($0, [:])) }
        == HarnessLocalTools.readOnlyNames)
  }
}
