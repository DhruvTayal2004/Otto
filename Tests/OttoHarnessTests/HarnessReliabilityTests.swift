import Foundation
import OttoTools
import Testing

@testable import OttoHarness

@Suite("Otto Harness reliability: round budget, checkpoints, empty and truncated replies")
struct HarnessReliabilityTests {
  private static let tool = HarnessTool(
    name: "notes_read", description: "Read notes", inputSchema: .object([:]))

  private static func toolCall(_ index: Int) -> HarnessBackendResponse {
    HarnessBackendResponse(
      providerContinuation: .string("r\(index)"), text: "Let me check \(index)…",
      toolCalls: [
        HarnessToolCall(
          id: "call-\(index)", name: "notes_read", arguments: .object(["n": .number(Double(index))])
        )
      ])
  }

  private static func request(_ prompt: String = "Investigate", sessionID: String? = nil)
    -> HarnessTurnRequest
  {
    HarnessTurnRequest(
      sessionID: sessionID, providerID: "local", modelID: "m", systemInstructions: "sys",
      prompt: prompt, tools: [tool])
  }

  @Test("The default tool-round budget is 80")
  func defaultBudget() {
    #expect(HarnessRunner.defaultMaximumToolRounds == 80)
  }

  @Test("Two rounds before the cap, the model is told to wrap up")
  func wrapUpReminder() async throws {
    let fixture = try TestDirectory()
    defer { fixture.remove() }
    let backend = HandlerBackend { request, index in
      index < 3 ? Self.toolCall(index) : HarnessBackendResponse(text: "Final")
    }
    let runner = HarnessRunner(
      sessionStore: HarnessSessionStore(rootURL: fixture.url), maximumToolRounds: 5)
    let result = try await runner.run(
      Self.request(), backend: backend, toolExecutor: EchoExecutor())
    #expect(result.text == "Final")
    let requests = await backend.requests
    func lastOutput(_ index: Int) -> String? {
      guard case .toolResults(let results) = requests[index].input else { return nil }
      return results.last?.output
    }
    #expect(lastOutput(3)?.contains("Only two model rounds remain") == true)
    #expect(lastOutput(1)?.contains("Only two model rounds remain") == false)
    #expect(lastOutput(2)?.contains("Only two model rounds remain") == false)
  }

  @Test("At the round cap, one tool-free synthesis request answers from completed work")
  func forcedSynthesis() async throws {
    let fixture = try TestDirectory()
    defer { fixture.remove() }
    let store = HarnessSessionStore(rootURL: fixture.url)
    let backend = HandlerBackend { request, index in
      request.tools.isEmpty
        ? HarnessBackendResponse(text: "Summary of findings") : Self.toolCall(index)
    }
    let events = Events()
    let result = try await HarnessRunner(sessionStore: store, maximumToolRounds: 3).run(
      Self.request(), backend: backend, toolExecutor: EchoExecutor(),
      onEvent: { events.append($0) })

    #expect(result.text == "Summary of findings")
    #expect(events.values.contains(.forcedSynthesis))
    let requests = await backend.requests
    #expect(requests.count == 4)
    let synthesis = try #require(requests.last)
    #expect(synthesis.tools.isEmpty)
    let conversation = try #require(synthesis.conversationMessages)
    #expect(conversation.last?.content.contains("tool-call budget") == true)
    // The two executed rounds reach the model; the third round's calls were never run.
    let work = conversation.dropLast().last?.content ?? ""
    #expect(work.contains("echo:call-0") && work.contains("echo:call-1"))
    #expect(!work.contains("echo:call-2"))

    let saved = try await store.load(sessionID: result.sessionID)
    #expect(saved.inFlightCheckpoint == nil)
    #expect(saved.messages.last?.content.hasSuffix("Summary of findings") == true)
    #expect(saved.messages.last?.content.contains("ran out of tool rounds") == true)
  }

  @Test("If forced synthesis is empty too, the turn fails but keeps a checkpoint")
  func synthesisFailure() async throws {
    let fixture = try TestDirectory()
    defer { fixture.remove() }
    let store = HarnessSessionStore(rootURL: fixture.url)
    let backend = HandlerBackend { request, index in
      request.tools.isEmpty ? HarnessBackendResponse(text: "  ") : Self.toolCall(index)
    }
    let events = Events()
    await #expect(throws: HarnessError.toolLoopLimitExceeded) {
      try await HarnessRunner(sessionStore: store, maximumToolRounds: 2).run(
        Self.request(), backend: backend, toolExecutor: EchoExecutor(),
        onEvent: { events.append($0) })
    }
    let id = try #require(events.sessionID)
    let saved = try await store.load(sessionID: id)
    #expect(saved.inFlightCheckpoint == nil)
    #expect(saved.messages.map(\.role) == [.user, .assistant])
    let note = saved.messages.last?.content ?? ""
    #expect(note.contains("[Otto checkpoint]"))
    #expect(note.contains("notes_read") && note.contains("echo:call-0"))
  }

  @Test("A cap of zero fails immediately")
  func zeroCap() async throws {
    let fixture = try TestDirectory()
    defer { fixture.remove() }
    let backend = HandlerBackend { _, _ in HarnessBackendResponse(text: "never") }
    await #expect(throws: HarnessError.toolLoopLimitExceeded) {
      try await HarnessRunner(
        sessionStore: HarnessSessionStore(rootURL: fixture.url), maximumToolRounds: 0
      ).run(Self.request(), backend: backend)
    }
    #expect(await backend.requests.isEmpty)
  }

  @Test("Narration from a tool round is never returned as the answer; an empty reply is nudged")
  func staleTextAndNudge() async throws {
    let fixture = try TestDirectory()
    defer { fixture.remove() }
    let backend = HandlerBackend { request, index in
      switch index {
      case 0: Self.toolCall(0)
      case 1: HarnessBackendResponse(text: "")
      default: HarnessBackendResponse(text: "The real answer")
      }
    }
    let result = try await HarnessRunner(sessionStore: HarnessSessionStore(rootURL: fixture.url))
      .run(Self.request(), backend: backend, toolExecutor: EchoExecutor())
    #expect(result.text == "The real answer")
    let requests = await backend.requests
    #expect(requests.count == 3)
    #expect(requests[2].tools.isEmpty)
    #expect(requests[2].conversationMessages?.last?.content.contains("empty") == true)
  }

  @Test("An empty reply after the nudge fails instead of returning stale narration")
  func nudgeOnlyOnce() async throws {
    let fixture = try TestDirectory()
    defer { fixture.remove() }
    let backend = HandlerBackend { _, index in
      index == 0 ? Self.toolCall(0) : HarnessBackendResponse(text: "\n")
    }
    await #expect(throws: HarnessError.missingFinalResponse) {
      try await HarnessRunner(sessionStore: HarnessSessionStore(rootURL: fixture.url))
        .run(Self.request(), backend: backend, toolExecutor: EchoExecutor())
    }
    #expect(await backend.requests.count == 3)
  }

  @Test("A reply cut off by the output limit is continued at most twice and stitched")
  func truncationContinues() async throws {
    let fixture = try TestDirectory()
    defer { fixture.remove() }
    let backend = HandlerBackend { _, index in
      switch index {
      case 0: HarnessBackendResponse(text: "The quick brown", stopReason: .length)
      case 1: HarnessBackendResponse(text: " fox jumps", stopReason: .length)
      default: HarnessBackendResponse(text: " over the lazy dog.", stopReason: .length)
      }
    }
    let events = Events()
    let result = try await HarnessRunner(sessionStore: HarnessSessionStore(rootURL: fixture.url))
      .run(Self.request(), backend: backend, onEvent: { events.append($0) })
    #expect(result.text == "The quick brown fox jumps over the lazy dog.")
    let requests = await backend.requests
    #expect(requests.count == 3)
    let continuation = try #require(requests[1].conversationMessages)
    #expect(continuation.dropLast().last?.role == .assistant)
    #expect(continuation.dropLast().last?.content == "The quick brown")
    #expect(continuation.last?.content.contains("cut off") == true)
    #expect(
      events.values.filter { if case .continuingTruncatedReply = $0 { true } else { false } }
        .count == 2)
  }

  @Test("Stitching drops a restated overlap")
  func stitchOverlap() {
    #expect(
      HarnessRunner.stitch("We inspected the parser module", "the parser module and found")
        == "We inspected the parser module and found")
    #expect(HarnessRunner.stitch("abc", "def") == "abcdef")
  }

  @Test("A failed turn persists its tool work, and the next turn sees it")
  func failureCheckpoint() async throws {
    let fixture = try TestDirectory()
    defer { fixture.remove() }
    let store = HarnessSessionStore(rootURL: fixture.url)
    let failing = HandlerBackend { _, index in
      if index == 0 { return Self.toolCall(0) }
      throw HarnessError.providerRequestFailed("Rate limited")
    }
    let events = Events()
    await #expect(throws: HarnessError.self) {
      try await HarnessRunner(sessionStore: store, retryDelays: []).run(
        Self.request(), backend: failing, toolExecutor: EchoExecutor(),
        onEvent: { events.append($0) })
    }
    let id = try #require(events.sessionID)
    let saved = try await store.load(sessionID: id)
    #expect(saved.inFlightCheckpoint == nil)
    let note = try #require(saved.messages.last)
    #expect(note.role == .assistant)
    #expect(note.content.contains("Rate limited"))
    #expect(note.content.contains("echo:call-0"))

    let next = HandlerBackend { _, _ in HarnessBackendResponse(text: "Continuing") }
    _ = try await HarnessRunner(sessionStore: store).run(
      Self.request("continue", sessionID: id), backend: next)
    let history = try #require(await next.requests.first?.conversationMessages)
    #expect(history.map(\.role) == [.user, .assistant, .user])
    #expect(history[1].content.contains("echo:call-0"))
  }

  @Test("A stopped turn checkpoints before the cancellation propagates")
  func cancellationCheckpoint() async throws {
    let fixture = try TestDirectory()
    defer { fixture.remove() }
    let store = HarnessSessionStore(rootURL: fixture.url)
    let backend = HandlerBackend { _, index in Self.toolCall(index) }
    let events = Events()
    await #expect(throws: CancellationError.self) {
      try await HarnessRunner(sessionStore: store).run(
        Self.request(), backend: backend, toolExecutor: EchoExecutor(cancelAfter: 1),
        onEvent: { events.append($0) })
    }
    let saved = try await store.load(sessionID: try #require(events.sessionID))
    let note = saved.messages.last?.content ?? ""
    #expect(note.contains("it was stopped"))
    #expect(note.contains("echo:call-0"))
  }

  @Test("Tool work left by a killed process is recovered on the next turn")
  func orphanCheckpoint() async throws {
    let fixture = try TestDirectory()
    defer { fixture.remove() }
    let store = HarnessSessionStore(rootURL: fixture.url)
    var session = HarnessSession(providerID: "local", modelID: "m")
    session.messages = [HarnessMessage(role: .user, content: "Audit the repo")]
    var checkpoint = HarnessCheckpoint()
    checkpoint.record(
      HarnessToolCall(id: "c", name: "grep", arguments: .object([:])), output: "12 matches",
      failed: false)
    session.inFlightCheckpoint = checkpoint
    try await store.save(session)

    let backend = HandlerBackend { _, _ in HarnessBackendResponse(text: "ok") }
    _ = try await HarnessRunner(sessionStore: store).run(
      Self.request("?", sessionID: session.id), backend: backend)
    let history = try #require(await backend.requests.first?.conversationMessages)
    #expect(history.map(\.role) == [.user, .assistant, .user])
    #expect(history[1].content.contains("12 matches"))
    #expect(try await store.load(sessionID: session.id).inFlightCheckpoint == nil)
  }

  @Test("Sessions saved before checkpoints existed still decode")
  func legacySessionDecodes() throws {
    let json = #"""
      {"schemaVersion":1,"id":"otto_6F9619FF-8B86-D011-B42D-00C04FC964FF","providerID":"openai",
       "modelID":"gpt","createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z",
       "messages":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","role":"user","content":"hi",
       "createdAt":"2026-01-01T00:00:00Z"}]}
      """#
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let session = try decoder.decode(HarnessSession.self, from: Data(json.utf8))
    #expect(session.inFlightCheckpoint == nil)
    #expect(session.messages.first?.content == "hi")
  }

  @Test("Checkpoints stay bounded")
  func checkpointBounds() {
    var checkpoint = HarnessCheckpoint()
    for index in 0..<60 {
      checkpoint.record(
        HarnessToolCall(id: "\(index)", name: "read", arguments: .object([:])),
        output: String(repeating: "x", count: 10_000), failed: false)
    }
    #expect(checkpoint.steps.count == HarnessCheckpoint.maximumSteps)
    #expect(checkpoint.omittedSteps == 20)
    #expect(checkpoint.steps.allSatisfy { $0.result.count < 1_400 })
    #expect(checkpoint.rendered(characterBudget: 5_000).count < 7_000)
    #expect(checkpoint.rendered().contains("earlier tool calls omitted"))
  }

  @Test("Finish and stop reasons are normalised for all three backends")
  func stopReasons() throws {
    let chat = OpenAIChatCompletionsBackend(
      apiKey: "", providerID: "local", providerDisplayName: "Local",
      endpoint: URL(string: "http://127.0.0.1:1/v1/chat/completions")!)
    let chatResponse = try chat.parseResponse(
      Data(
        #"{"choices":[{"finish_reason":"length","message":{"role":"assistant","content":"Hal"}}]}"#
          .utf8), priorMessages: [])
    #expect(chatResponse.stopReason == .length)
    #expect(chatResponse.wasTruncated)

    let anthropic = AnthropicMessagesBackend(apiKey: "")
    let anthropicResponse = try anthropic.parseResponse(
      Data(#"{"stop_reason":"max_tokens","content":[{"type":"text","text":"Hal"}]}"#.utf8),
      priorMessages: [])
    #expect(anthropicResponse.wasTruncated)
    let anthropicDone = try anthropic.parseResponse(
      Data(#"{"stop_reason":"end_turn","content":[{"type":"text","text":"Hi"}]}"#.utf8),
      priorMessages: [])
    #expect(anthropicDone.stopReason == .completed)

    let responses = OpenAIResponsesBackend(apiKey: "")
    let incomplete = try responses.parseResponse(
      Data(
        #"{"id":"r","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[]}"#
          .utf8))
    #expect(incomplete.wasTruncated)
    let completed = try responses.parseResponse(
      Data(#"{"id":"r","status":"completed","output":[]}"#.utf8))
    #expect(completed.stopReason == .completed)
    #expect(HarnessStopReason.normalize("tool_calls") == .toolUse)
    #expect(HarnessStopReason.normalize("content_filter") == .contentFilter)
    #expect(HarnessStopReason.normalize(nil) == nil)
  }
}

// MARK: - Test doubles shared by the harness suites

actor HandlerBackend: HarnessModelBackend {
  nonisolated let providerID = "local"
  private let handler: @Sendable (HarnessBackendRequest, Int) throws -> HarnessBackendResponse
  private(set) var requests: [HarnessBackendRequest] = []

  init(_ handler: @escaping @Sendable (HarnessBackendRequest, Int) throws -> HarnessBackendResponse)
  {
    self.handler = handler
  }

  func complete(_ request: HarnessBackendRequest) async throws -> HarnessBackendResponse {
    let index = requests.count
    requests.append(request)
    return try handler(request, index)
  }
}

/// Answers every call with `echo:<call id>`; optionally throws `CancellationError` after `cancelAfter` calls.
actor EchoExecutor: HarnessToolExecutor {
  private let cancelAfter: Int?
  private(set) var calls: [HarnessToolCall] = []

  init(cancelAfter: Int? = nil) { self.cancelAfter = cancelAfter }

  func execute(_ call: HarnessToolCall) async throws -> String {
    if let cancelAfter, calls.count >= cancelAfter { throw CancellationError() }
    calls.append(call)
    return "echo:\(call.id)"
  }
}

final class Events: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [HarnessEvent] = []

  func append(_ event: HarnessEvent) { lock.withLock { stored.append(event) } }
  var values: [HarnessEvent] { lock.withLock { stored } }
  var sessionID: String? {
    values.lazy.compactMap { if case .sessionStarted(let id) = $0 { id } else { nil } }.first
  }
}

struct TestDirectory {
  let url: URL

  init() throws {
    url = FileManager.default.temporaryDirectory
      .appending(path: "otto-harness-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  }

  func remove() { try? FileManager.default.removeItem(at: url) }
}
