import Foundation
import OttoApplicationTools
import OttoBrowser
import OttoCore
import OttoModels
import OttoTools
import Testing

@Suite("Browser open first-load reliability (#177)")
struct BrowserOpenReliabilityTests {
  @MainActor
  private func makeFixture() async throws -> (CanvasStore, BrowserRuntime, ToolRegistry) {
    let store = CanvasStore(snapshot: WorkspaceSnapshot.starter)
    let runtime = BrowserRuntime()
    let gate = BrowserOpenGate()
    let registry = ToolRegistry()
    try await registry.register(BrowserOpenTool(store: store, runtime: runtime, gate: gate))
    try await registry.register(BrowserOpenTabTool(store: store, runtime: runtime, gate: gate))
    return (store, runtime, registry)
  }

  private let voiceContext = ToolContext(
    actorID: "voice-test",
    scopes: [.canvasWrite, .canvasRead],
    source: .voice
  )

  @MainActor
  @Test("browser.open warms the renderer immediately and propagates load failures")
  func browserOpenWarmsRendererAndPropagatesFailures() async throws {
    let (_, runtime, registry) = try await makeFixture()
    @MainActor final class Tracker { var preparedURLs: [String] = [] }
    let tracker = Tracker()

    await runtime.setRendererPreparation { state in
      tracker.preparedURLs.append(state.url)
    }

    _ = try await registry.call(
      name: "browser.open",
      input: .object([
        "url": .string("https://example.com"),
        "x": .number(100),
        "y": .number(100),
      ]),
      context: voiceContext
    )
    #expect(tracker.preparedURLs == ["https://example.com"])

    // If the renderer reports a load failure, browser.open must fail instead of returning success.
    await runtime.setRendererPreparation { _ in
      throw BrowserRuntimeError.navigationFailed("Could not resolve host")
    }
    do {
      _ = try await registry.call(
        name: "browser.open",
        input: .object([
          "url": .string("https://does-not-exist.invalid"),
          "x": .number(100),
          "y": .number(100),
        ]),
        context: voiceContext
      )
      Issue.record("Expected browser.open to propagate renderer failure")
    } catch let error as BrowserRuntimeError {
      #expect(error.localizedDescription.contains("Could not resolve host"))
    }
  }

  @MainActor
  @Test("voice browser.open reuses the user's shared browser instead of an agent-owned browser")
  func voicePrefersUnownedSharedBrowserOverAgentOwnedBrowser() async throws {
    let (store, _, registry) = try await makeFixture()
    let firstOutput = try await registry.call(
      name: "browser.open",
      input: .object([
        "url": .string("https://first.example"),
        "x": .number(100),
        "y": .number(100),
      ]),
      context: voiceContext
    )
    let sharedBrowser = try firstOutput.decode(NodeCreateOutput.self).node

    // An agent opens its own private browser afterward.
    let agentID = UUID()
    let agentContext = ToolContext(
      actorID: "agent-test",
      scopes: [.canvasWrite, .canvasRead],
      source: .agent,
      sourceNodeID: agentID,
      sourceCanvasID: store.snapshot.activeCanvasID
    )
    let agentOutput = try await registry.call(
      name: "browser.open",
      input: .object([
        "url": .string("https://agent.example"),
        "x": .number(400),
        "y": .number(100),
      ]),
      context: agentContext
    )
    let agentBrowser = try agentOutput.decode(NodeCreateOutput.self).node
    #expect(agentBrowser.id != sharedBrowser.id)

    // Focus a non-browser node (e.g. user is focused on Chat), then voice opens another URL.
    _ = store.dispatch(.createNode(kind: .agent, at: WorldPoint(x: 0, y: 0)))
    let secondVoiceOutput = try await registry.call(
      name: "browser.open",
      input: .object([
        "url": .string("https://second.example"),
        "x": .number(100),
        "y": .number(100),
      ]),
      context: voiceContext
    )
    let targetNode = try secondVoiceOutput.decode(NodeCreateOutput.self).node
    #expect(targetNode.id == sharedBrowser.id)
  }
}
