import Foundation
import OttoTools
import Testing

@testable import OttoHarness

@Suite("Otto Harness streaming, parallel tools and on-demand tool loading")
struct HarnessStreamingTests {
  private static func objects(_ sse: String) -> [[String: Any]] {
    sse.split(separator: "\n").compactMap { HarnessSSE.parse(line: String($0)) }
  }

  @Test("SSE lines yield data objects and skip events, comments and [DONE]")
  func sseLines() {
    #expect(HarnessSSE.parse(line: #"data: {"a":1}"#)?["a"] as? Int == 1)
    #expect(HarnessSSE.parse(line: #"data:{"a":2}"#)?["a"] as? Int == 2)
    #expect(HarnessSSE.parse(line: "event: message_start") == nil)
    #expect(HarnessSSE.parse(line: ": keep-alive") == nil)
    #expect(HarnessSSE.parse(line: "data: [DONE]") == nil)
    #expect(
      HarnessSSE.rejectedStreaming(
        status: 400, body: Data(#"{"error":{"message":"stream is not supported"}}"#.utf8)))
    #expect(
      !HarnessSSE.rejectedStreaming(
        status: 401, body: Data(#"{"error":{"message":"bad stream key"}}"#.utf8)))
  }

  @Test("A Chat Completions stream rebuilds text, tool calls, finish reason and usage")
  func chatCompletionsStream() throws {
    let sse = #"""
      data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"Let me "}}]}
      data: {"choices":[{"index":0,"delta":{"content":"look."}}]}
      data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"read_file","arguments":"{\"pa"}}]}}]}
      data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"th\":\"a.txt\"}"}}]}}]}
      data: {"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}
      data: {"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":4}}
      data: [DONE]
      """#
    var accumulator = ChatCompletionsStreamAccumulator()
    var deltas: [String] = []
    for object in Self.objects(sse) {
      if let delta = try accumulator.ingest(object) { deltas.append(delta) }
    }
    #expect(deltas == ["Let me ", "look."])
    let backend = OpenAIChatCompletionsBackend(
      apiKey: "", providerID: "deepseek", providerDisplayName: "DeepSeek",
      endpoint: URL(string: "https://example.invalid/v1/chat/completions")!)
    let response = try backend.parseResponse(
      JSONSerialization.data(withJSONObject: accumulator.responseObject), priorMessages: [])
    #expect(response.text == "Let me look.")
    #expect(response.toolCalls.first?.id == "call_1")
    #expect(response.toolCalls.first?.arguments == .object(["path": .string("a.txt")]))
    #expect(response.stopReason == .toolUse)
    #expect(response.usage == HarnessTokenUsage(inputTokens: 10, outputTokens: 4))

    let body = try backend.requestBody(
      for: HarnessBackendRequest(
        systemInstructions: "", modelID: "m",
        input: .conversation([HarnessMessage(role: .user, content: "hi")])),
      stream: true)
    let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    #expect(object["stream"] as? Bool == true)
    #expect((object["stream_options"] as? [String: Any])?["include_usage"] as? Bool == true)
  }

  @Test("An Anthropic stream keeps thinking, text and tool input")
  func anthropicStream() throws {
    let sse = #"""
      event: message_start
      data: {"type":"message_start","message":{"usage":{"input_tokens":20,"output_tokens":1}}}
      data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}
      data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Plan."}}
      data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig"}}
      data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}
      data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Checking"}}
      data: {"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"tu_1","name":"grep","input":{}}}
      data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"pattern\":"}}
      data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"\"x\"}"}}
      data: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":30}}
      data: {"type":"message_stop"}
      """#
    var accumulator = AnthropicStreamAccumulator()
    var deltas: [String] = []
    for object in Self.objects(sse) {
      if let delta = try accumulator.ingest(object) { deltas.append(delta) }
    }
    #expect(deltas == ["Checking"])
    let response = try AnthropicMessagesBackend(apiKey: "").parseResponse(
      JSONSerialization.data(withJSONObject: accumulator.responseObject), priorMessages: [])
    #expect(response.text == "Checking")
    #expect(response.toolCalls.first?.arguments == .object(["pattern": .string("x")]))
    #expect(response.stopReason == .toolUse)
    #expect(response.usage == HarnessTokenUsage(inputTokens: 20, outputTokens: 30))
    // The thinking block and its signature are carried into the tool continuation.
    guard case .object(let continuation) = response.providerContinuation,
      case .array(let messages) = continuation["messages"],
      case .object(let assistant) = messages.last,
      case .array(let content) = assistant["content"],
      case .object(let thinking) = content.first
    else {
      Issue.record("Missing continuation")
      return
    }
    #expect(thinking["signature"] == .string("sig"))

    var failing = AnthropicStreamAccumulator()
    #expect(throws: HarnessError.self) {
      _ = try failing.ingest(["type": "error", "error": ["message": "overloaded"]])
    }
  }

  @Test("A Responses stream sends text deltas and parses the completed response")
  func responsesStream() throws {
    let sse = #"""
      data: {"type":"response.output_text.delta","delta":"Hel"}
      data: {"type":"response.output_text.delta","delta":"lo"}
      data: {"type":"response.completed","response":{"id":"resp_1","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Hello"}]}],"usage":{"input_tokens":3,"output_tokens":2}}}
      """#
    var accumulator = ResponsesStreamAccumulator()
    var deltas: [String] = []
    for object in Self.objects(sse) {
      if let delta = try accumulator.ingest(object) { deltas.append(delta) }
    }
    #expect(deltas == ["Hel", "lo"])
    let response = try OpenAIResponsesBackend(apiKey: "").parseResponse(
      JSONSerialization.data(withJSONObject: try #require(accumulator.finalResponse)))
    #expect(response.text == "Hello")
    #expect(response.providerContinuation == .string("resp_1"))
    #expect(response.stopReason == .completed)

    var failed = ResponsesStreamAccumulator()
    #expect(throws: HarnessError.providerRequestFailed("quota")) {
      _ = try failed.ingest([
        "type": "response.failed", "response": ["error": ["message": "quota"]],
      ])
    }
  }

  @Test("Chat Completions streams over HTTP and falls back when a server rejects streaming")
  func chatCompletionsOverHTTP() async throws {
    let host = "stream-\(UUID().uuidString.lowercased()).test"
    let sse = """
      data: {"choices":[{"index":0,"delta":{"content":"Hi "}}]}

      data: {"choices":[{"index":0,"delta":{"content":"there"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    StubProtocol.register(host: host) { request in
      let body = request.bodyData.flatMap {
        try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
      }
      if body?["stream"] as? Bool == true {
        return (200, Data(sse.utf8))
      }
      return (
        200, Data(#"{"choices":[{"finish_reason":"stop","message":{"content":"plain"}}]}"#.utf8)
      )
    }
    let backend = OpenAIChatCompletionsBackend(
      apiKey: "", providerID: "local", providerDisplayName: "Local",
      endpoint: URL(string: "http://\(host)/v1/chat/completions")!, session: StubProtocol.session)
    let collected = Collected()
    let response = try await backend.complete(
      HarnessBackendRequest(
        systemInstructions: "", modelID: "m",
        input: .conversation([HarnessMessage(role: .user, content: "hi")])),
      onTextDelta: { collected.append($0) })
    #expect(response.text == "Hi there")
    #expect(collected.values == ["Hi ", "there"])
    #expect(response.stopReason == .completed)

    let rejecting = "reject-\(UUID().uuidString.lowercased()).test"
    StubProtocol.register(host: rejecting) { request in
      let body = request.bodyData.flatMap {
        try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
      }
      if body?["stream"] as? Bool == true {
        return (400, Data(#"{"error":{"message":"stream not supported"}}"#.utf8))
      }
      return (
        200, Data(#"{"choices":[{"finish_reason":"stop","message":{"content":"plain"}}]}"#.utf8)
      )
    }
    let fallback = try await OpenAIChatCompletionsBackend(
      apiKey: "", providerID: "local", providerDisplayName: "Local",
      endpoint: URL(string: "http://\(rejecting)/v1/chat/completions")!,
      session: StubProtocol.session
    ).complete(
      HarnessBackendRequest(
        systemInstructions: "", modelID: "m",
        input: .conversation([HarnessMessage(role: .user, content: "hi")])),
      onTextDelta: { _ in })
    #expect(fallback.text == "plain")
  }

  @Test("The runner forwards streamed text and discards narration before tool calls")
  func runnerStreamsDeltas() async throws {
    let directory = try TestDirectory()
    defer { directory.remove() }
    let backend = StreamingBackend(replies: [
      (
        ["Let me ", "check"],
        HarnessBackendResponse(
          providerContinuation: .string("r1"), text: "Let me check",
          toolCalls: [HarnessToolCall(id: "c1", name: "notes_read", arguments: .object([:]))])
      ),
      (["The ", "answer"], HarnessBackendResponse(text: "The answer")),
    ])
    let events = Events()
    let result = try await HarnessRunner(sessionStore: HarnessSessionStore(rootURL: directory.url))
      .run(
        HarnessTurnRequest(
          providerID: "local", modelID: "m", systemInstructions: "", prompt: "q",
          tools: [HarnessTool(name: "notes_read", description: "", inputSchema: .object([:]))]),
        backend: backend, toolExecutor: EchoExecutor(), onEvent: { events.append($0) })
    #expect(result.text == "The answer")
    let streamed = events.values.compactMap { event -> String? in
      switch event {
      case .textDelta(let text): text
      case .streamedTextDiscarded: "<reset>"
      default: nil
      }
    }
    #expect(streamed == ["Let me ", "check", "<reset>", "The ", "answer"])
  }

  @Test("Read-only calls run concurrently, mutating calls alone, results keep call order")
  func parallelToolExecution() async throws {
    let directory = try TestDirectory()
    defer { directory.remove() }
    let calls = [
      HarnessToolCall(id: "r1", name: "read", arguments: .object([:])),
      HarnessToolCall(id: "r2", name: "read", arguments: .object([:])),
      HarnessToolCall(id: "r3", name: "read", arguments: .object([:])),
      HarnessToolCall(id: "w1", name: "write", arguments: .object([:])),
      HarnessToolCall(id: "r4", name: "read", arguments: .object([:])),
    ]
    let backend = HandlerBackend { _, index in
      index == 0
        ? HarnessBackendResponse(providerContinuation: .string("r"), toolCalls: calls)
        : HarnessBackendResponse(text: "done")
    }
    let executor = ConcurrencyProbe()
    let store = HarnessSessionStore(rootURL: directory.url)
    let result = try await HarnessRunner(sessionStore: store).run(
      HarnessTurnRequest(providerID: "local", modelID: "m", systemInstructions: "", prompt: "go"),
      backend: backend, toolExecutor: executor)
    let requests = await backend.requests
    guard case .toolResults(let results) = requests[1].input else {
      Issue.record("Expected tool results")
      return
    }
    #expect(results.map(\.callID) == ["r1", "r2", "r3", "w1", "r4"])
    #expect(results.map(\.output) == ["out:r1", "out:r2", "out:r3", "out:w1", "out:r4"])
    let log = await executor.log
    #expect(await executor.maximumConcurrentReads >= 2)
    // The write starts only after the three reads before it finished, and the last read after it.
    let writeStart = try #require(log.firstIndex(of: "start:w1"))
    for id in ["r1", "r2", "r3"] {
      #expect(try #require(log.firstIndex(of: "end:\(id)")) < writeStart)
    }
    #expect(try #require(log.firstIndex(of: "end:w1")) < log.firstIndex(of: "start:r4")!)
    let saved = try await store.load(sessionID: result.sessionID)
    #expect(saved.toolReceipts?.map(\.callID) == ["r1", "r2", "r3", "w1", "r4"])
    #expect(saved.toolReceipts?.allSatisfy { $0.state == "completed" } == true)
  }

  private static func ottoTool(_ name: String, _ description: String = "Does a thing.")
    -> HarnessTool
  {
    HarnessTool(name: name, description: description, inputSchema: .object([:]))
  }

  private static func makeCatalog() -> HarnessToolCatalog {
    let actual = [
      "docs_read": "docs.read", "browser_open": "browser.open",
      "routine_create": "routine.create", "ticket_list": "ticket.list",
      "media_play": "media.play",
    ]
    return HarnessToolCatalog(
      fixed: HarnessLocalTools.definitions + HarnessToolCatalog.metaTools,
      tools: [
        ottoTool("docs_read"), ottoTool("browser_open"),
        ottoTool("routine_create", "Create a scheduled routine. Runs prompts on a cron."),
        ottoTool("ticket_list", "List tickets on the board."), ottoTool("media_play"),
      ],
      actualNames: actual)
  }

  @Test("Only core Otto tools are offered until others are loaded; the rest are cataloged")
  func catalogBasics() async throws {
    let catalog = Self.makeCatalog()
    let names = await catalog.activeTools().map(\.name)
    #expect(names.contains("read_file") && names.contains("load_otto_tools"))
    #expect(names.contains("docs_read") && names.contains("browser_open"))
    #expect(!names.contains("routine_create") && !names.contains("media_play"))
    #expect(catalog.catalogText.contains("- routine_create: Create a scheduled routine."))
    #expect(!catalog.catalogText.contains("docs_read"))

    let loaded = try await catalog.handleMetaCall(
      HarnessToolCall(
        id: "1", name: "load_otto_tools",
        arguments: .object(["names": .array([.string("routine.create"), .string("nope")])])))
    #expect(loaded.contains("routine_create") && loaded.contains("Not found: nope"))
    #expect(await catalog.activeTools().map(\.name).contains("routine_create"))

    let found = try await catalog.handleMetaCall(
      HarnessToolCall(
        id: "2", name: "search_otto_tools", arguments: .object(["query": .string("tickets")])))
    #expect(found.contains("ticket_list"))
    #expect(await catalog.isActive("ticket_list"))
    #expect(!(await catalog.isActive("media_play")))
  }

  @Test("Tools loaded mid-turn are offered from the next round; direct calls auto-load")
  func dynamicLoadingInRunner() async throws {
    let directory = try TestDirectory()
    defer { directory.remove() }
    let catalog = Self.makeCatalog()
    let backend = HandlerBackend { _, index in
      switch index {
      case 0:
        HarnessBackendResponse(
          providerContinuation: .string("r0"),
          toolCalls: [
            HarnessToolCall(
              id: "l", name: "load_otto_tools",
              arguments: .object(["names": .array([.string("routine_create")])]))
          ])
      case 1:
        HarnessBackendResponse(
          providerContinuation: .string("r1"),
          toolCalls: [HarnessToolCall(id: "m", name: "media_play", arguments: .object([:]))])
      default: HarnessBackendResponse(text: "done")
      }
    }
    let remote = EchoExecutor()
    let executor = HarnessCompositeExecutor(
      local: HarnessLocalTools(workingDirectory: directory.url, permissionMode: .readOnly),
      catalog: catalog, remote: remote,
      actualNames: [
        "routine_create": "routine.create", "media_play": "media.play",
        "docs_read": "docs.read", "browser_open": "browser.open", "ticket_list": "ticket.list",
      ])
    _ = try await HarnessRunner(sessionStore: HarnessSessionStore(rootURL: directory.url)).run(
      HarnessTurnRequest(
        providerID: "local", modelID: "m", systemInstructions: "", prompt: "schedule it",
        tools: await catalog.activeTools(), toolSet: catalog),
      backend: backend, toolExecutor: executor)
    let rounds = await backend.requests.map { Set($0.tools.map(\.name)) }
    #expect(!rounds[0].contains("routine_create"))
    #expect(rounds[1].contains("routine_create"))
    #expect(!rounds[1].contains("media_play"))
    // media_play was never loaded, yet it ran through Otto and is offered afterwards.
    #expect(await remote.calls.map(\.name) == ["media_play"])
    #expect(rounds[2].contains("media_play"))
  }

  @Test("Parallel safety: local reads and read-verb Otto tools only")
  func parallelSafety() throws {
    let directory = try TestDirectory()
    defer { directory.remove() }
    let executor = HarnessCompositeExecutor(
      local: HarnessLocalTools(workingDirectory: directory.url, permissionMode: .unrestricted),
      catalog: Self.makeCatalog(), remote: nil,
      actualNames: [
        "docs_read": "docs.read", "ticket_list": "ticket.list", "routine_create": "routine.create",
      ])
    func safe(_ name: String) -> Bool {
      executor.isParallelSafe(HarnessToolCall(id: "x", name: name, arguments: .object([:])))
    }
    #expect(safe("read_file") && safe("grep") && safe("glob"))
    #expect(!safe("edit_file") && !safe("write_file") && !safe("exec_command"))
    #expect(safe("docs_read") && safe("ticket_list"))
    #expect(!safe("routine_create") && !safe("load_otto_tools") && !safe("unknown_tool"))
    #expect(HarnessToolCatalog.isReadOnly(actualName: "memory.search"))
    #expect(HarnessToolCatalog.isReadOnly(actualName: "agent.get_result"))
    #expect(!HarnessToolCatalog.isReadOnly(actualName: "terminal.run"))
    #expect(!HarnessToolCatalog.isReadOnly(actualName: "docs.write"))
  }
}

// MARK: - Doubles

private actor StreamingBackend: HarnessModelBackend {
  nonisolated let providerID = "local"
  private var replies: [([String], HarnessBackendResponse)]

  init(replies: [([String], HarnessBackendResponse)]) { self.replies = replies }

  func complete(_ request: HarnessBackendRequest) async throws -> HarnessBackendResponse {
    replies.removeFirst().1
  }

  func complete(
    _ request: HarnessBackendRequest, onTextDelta: @Sendable (String) -> Void
  ) async throws -> HarnessBackendResponse {
    let (deltas, response) = replies.removeFirst()
    deltas.forEach(onTextDelta)
    return response
  }
}

/// Calls named "read" are parallel-safe and take a moment; others mutate.
private actor ConcurrencyProbe: HarnessToolExecutor {
  private(set) var log: [String] = []
  private var running = 0
  private(set) var maximumConcurrentReads = 0

  func execute(_ call: HarnessToolCall) async throws -> String {
    log.append("start:\(call.id)")
    if call.name == "read" {
      running += 1
      maximumConcurrentReads = max(maximumConcurrentReads, running)
    }
    try await Task.sleep(for: .milliseconds(call.id == "r1" ? 80 : 20))
    if call.name == "read" { running -= 1 }
    log.append("end:\(call.id)")
    return "out:\(call.id)"
  }

  nonisolated func isParallelSafe(_ call: HarnessToolCall) -> Bool { call.name == "read" }
}

private final class Collected: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [String] = []
  func append(_ value: String) { lock.withLock { stored.append(value) } }
  var values: [String] { lock.withLock { stored } }
}

private final class StubProtocol: URLProtocol, @unchecked Sendable {
  typealias Handler = @Sendable (URLRequest) -> (Int, Data)
  private static let lock = NSLock()
  nonisolated(unsafe) private static var handlers: [String: Handler] = [:]

  static let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubProtocol.self]
    return URLSession(configuration: configuration)
  }()

  static func register(host: String, _ handler: @escaping Handler) {
    lock.withLock { handlers[host] = handler }
  }

  override class func canInit(with request: URLRequest) -> Bool {
    lock.withLock { handlers[request.url?.host ?? ""] != nil }
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let handler = Self.lock.withLock { Self.handlers[request.url?.host ?? ""] }
    guard let handler, let url = request.url else { return }
    let (status, body) = handler(request)
    let response = HTTPURLResponse(
      url: url, statusCode: status, httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "text/event-stream"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: body)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

extension URLRequest {
  /// URLProtocol sees uploads as a stream rather than `httpBody`.
  fileprivate var bodyData: Data? {
    if let httpBody { return httpBody }
    guard let stream = httpBodyStream else { return nil }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4_096)
    while stream.hasBytesAvailable {
      let count = stream.read(&buffer, maxLength: buffer.count)
      guard count > 0 else { break }
      data.append(buffer, count: count)
    }
    return data
  }
}
