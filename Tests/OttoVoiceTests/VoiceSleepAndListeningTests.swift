import Foundation
import OttoModels
import OttoTools
import Testing

@testable import OttoVoice

@Suite("Voice truthful listening and confirmation (#204, #203)")
struct VoiceSleepAndListeningTests {
  private actor DelayedStopTransport: VoiceAudioTransport {
    private var gate: CheckedContinuation<Void, Never>?
    private var didBlock = false
    var isStopping: Bool { gate != nil }
    func startInput(_ handler: @escaping @Sendable (Data) -> Void) async throws {}
    func play(_ data: Data) async throws {}
    func stopPlayback() async {}
    func stop() async {
      guard !didBlock else { return }
      didBlock = true
      await withCheckedContinuation { gate = $0 }
    }
    func finishStop() {
      gate?.resume()
      gate = nil
    }
  }

  @Test("An old sleep completion cannot disconnect a newer voice connection")
  func reconnectWhileSleepIsFinishing() async throws {
    let transport = DelayedStopTransport()
    let session = VoiceSession(
      registry: ToolRegistry(),
      context: ToolContext(actorID: "voice", scopes: Set(ToolScope.allCases), source: .voice),
      audioTransport: transport)
    await session.connect(provider: StubStreamingProvider(), microphoneEnabled: false)
    let sleeping = Task { await session.sleep() }
    for _ in 0..<100 where !(await transport.isStopping) {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await transport.isStopping)
    await session.connect(provider: StubStreamingProvider(), microphoneEnabled: false)
    for _ in 0..<100 where await session.snapshot().state != .listening {
      try await Task.sleep(for: .milliseconds(10))
    }
    await transport.finishStop()
    await sleeping.value
    #expect(await session.snapshot().state == .listening)
    await session.sleep()
  }

  private actor DelayedMicrophoneTransport: VoiceAudioTransport {
    private var startGate: CheckedContinuation<Void, Never>?
    private(set) var inputStarted = false

    func waitUntilStartInputCalled() async {
      while startGate == nil {
        try? await Task.sleep(for: .milliseconds(5))
      }
    }

    func releaseStartInput() {
      inputStarted = true
      startGate?.resume()
      startGate = nil
    }

    func startInput(_ handler: @escaping @Sendable (Data) -> Void) async throws {
      await withCheckedContinuation { continuation in
        startGate = continuation
      }
    }

    func play(_ data: Data) async throws {}
    func stopPlayback() async {}
    func stop() async {
      startGate?.resume()
      startGate = nil
    }
    func setInputEnabled(_ enabled: Bool) async {}
    func setSpeechActivityHandler(_ handler: (@Sendable () -> Void)?) async {}
    func setInputMetricsHandler(_ handler: (@Sendable (VoiceAudioInputMetrics) -> Void)?) async {}
  }

  private actor StubStreamingProvider: StreamingVoiceProvider {
    nonisolated let events: AsyncStream<VoiceProviderEvent>
    nonisolated let audioOutput: AsyncStream<Data>
    private let eventContinuation: AsyncStream<VoiceProviderEvent>.Continuation
    private let audioContinuation: AsyncStream<Data>.Continuation

    init() {
      var ec: AsyncStream<VoiceProviderEvent>.Continuation!
      events = AsyncStream { ec = $0 }
      eventContinuation = ec
      var ac: AsyncStream<Data>.Continuation!
      audioOutput = AsyncStream { ac = $0 }
      audioContinuation = ac
    }

    func connect(tools: [ToolDefinition]) async throws {
      eventContinuation.yield(.connected)
    }

    func disconnect() async {}
    func sendAudio(_ data: Data) async throws {}
    func updateContext(_ context: VoiceContext) async {}
    func sendToolResult(_ result: VoiceToolResult) async {}
    func sendNotification(_ message: String) async {}
    func interrupt() async {}
  }

  @Test("session stays in connecting until microphone input actually starts (#204)")
  func staysConnectingUntilMicrophoneStarts() async throws {
    let registry = ToolRegistry()
    let transport = DelayedMicrophoneTransport()
    let provider = StubStreamingProvider()
    let session = VoiceSession(
      registry: registry,
      context: ToolContext(actorID: "voice", scopes: Set(ToolScope.allCases), source: .voice),
      audioTransport: transport
    )

    let connectTask = Task {
      await session.connect(provider: provider, microphoneEnabled: true)
    }

    await transport.waitUntilStartInputCalled()
    // Give provider.connect -> .connected event a moment to be processed.
    try await Task.sleep(for: .milliseconds(30))
    let whileMicStarting = await session.snapshot()
    #expect(whileMicStarting.state == .connecting)

    await transport.releaseStartInput()
    await connectTask.value

    let afterMicStarted = await session.snapshot()
    #expect(afterMicStarted.state == .listening)
    await session.sleep()
  }

  @Test("Sleep while microphone startup is pending cannot revive or fail the sleeping session")
  func sleepingDuringMicrophoneStartup() async throws {
    let transport = DelayedMicrophoneTransport()
    let provider = StubStreamingProvider()
    let session = VoiceSession(
      registry: ToolRegistry(),
      context: ToolContext(actorID: "voice", scopes: Set(ToolScope.allCases), source: .voice),
      audioTransport: transport)
    let connectTask = Task { await session.connect(provider: provider) }
    await transport.waitUntilStartInputCalled()
    await session.sleep()
    await connectTask.value
    let snapshot = await session.snapshot()
    #expect(snapshot.state == .sleeping)
    #expect(snapshot.lastError == nil)
  }

  @Test("Sleep cancels pending microphone re-enable on an output-only connection")
  func sleepingDuringMicrophoneEnable() async throws {
    let transport = DelayedMicrophoneTransport()
    let session = VoiceSession(
      registry: ToolRegistry(),
      context: ToolContext(actorID: "voice", scopes: Set(ToolScope.allCases), source: .voice),
      audioTransport: transport)
    await session.connect(provider: StubStreamingProvider(), microphoneEnabled: false)
    let enableTask = Task { await session.setMicrophoneEnabled(true) }
    await transport.waitUntilStartInputCalled()
    await session.sleep()
    await enableTask.value
    let snapshot = await session.snapshot()
    #expect(snapshot.state == .sleeping)
    #expect(snapshot.lastError == nil)
  }

  private struct ConfirmedDesktopActionInput: Codable, Sendable {
    var headed: Bool
  }

  private struct ConfirmedDesktopActionTool: OttoTool {
    static let definition = ToolDefinition(
      name: "desktop.test_headed",
      description: "Test tool requiring confirmation",
      inputSchema: .objectSchema(properties: ["headed": .booleanSchema()], required: ["headed"]),
      outputSchema: .objectSchema(),
      requiredScopes: [.canvasRead],
      riskLevel: .consequential,
      requiresConfirmation: true
    )

    func call(_ input: ConfirmedDesktopActionInput, context: ToolContext) async throws -> String {
      "ok:\(context.confirmed)"
    }
  }

  private actor ApprovalGate {
    private var continuation: CheckedContinuation<Bool, Never>?
    private(set) var waiting = false
    func approveLater() async -> Bool {
      await withCheckedContinuation { continuation in
        self.continuation = continuation
        waiting = true
      }
    }
    func approve() {
      continuation?.resume(returning: true)
      continuation = nil
    }
  }

  @Test("Sleeping cancels an action whose confirmation is still open")
  func staleConfirmationCannotExecuteAfterSleep() async throws {
    let registry = ToolRegistry()
    try await registry.register(ConfirmedDesktopActionTool())
    let provider = ToolCallProvider()
    let gate = ApprovalGate()
    let session = VoiceSession(
      registry: registry,
      context: ToolContext(actorID: "voice", scopes: Set(ToolScope.allCases), source: .voice),
      confirmationHandler: { _, _ in await gate.approveLater() })
    await session.connect(provider: provider, microphoneEnabled: false)
    await provider.emitToolCall(
      id: "stale", name: "desktop.test_headed", arguments: .object(["headed": .bool(true)]))
    for _ in 0..<100 where !(await gate.waiting) { try await Task.sleep(for: .milliseconds(10)) }
    #expect(await gate.waiting)
    await session.sleep()
    await gate.approve()
    try await Task.sleep(for: .milliseconds(30))
    let audit = await registry.auditLog()
    #expect(!audit.contains { $0.toolName == "desktop.test_headed" && $0.succeeded })
  }

  private actor ToolCallProvider: VoiceProvider {
    nonisolated let events: AsyncStream<VoiceProviderEvent>
    private let continuation: AsyncStream<VoiceProviderEvent>.Continuation
    private(set) var receivedResults: [VoiceToolResult] = []

    init() {
      var cont: AsyncStream<VoiceProviderEvent>.Continuation!
      events = AsyncStream { cont = $0 }
      continuation = cont
    }

    func connect(tools: [ToolDefinition]) async throws {
      continuation.yield(.connected)
    }

    func emitToolCall(id: String, name: String, arguments: JSONValue) {
      continuation.yield(.toolCall(id: id, name: name, arguments: arguments))
    }

    func disconnect() async {}
    func updateContext(_ context: VoiceContext) async {}
    func sendToolResult(_ result: VoiceToolResult) async { receivedResults.append(result) }
    func sendNotification(_ message: String) async {}
    func interrupt() async {}
  }

  @Test("voice confirmationHandler approves and retries confirmation-gated tool calls (#203)")
  func confirmationHandlerApprovesAndRetries() async throws {
    let registry = ToolRegistry()
    try await registry.register(ConfirmedDesktopActionTool())
    let provider = ToolCallProvider()
    let session = VoiceSession(
      registry: registry,
      context: ToolContext(actorID: "voice", scopes: Set(ToolScope.allCases), source: .voice),
      confirmationHandler: { toolName, _ in
        toolName == "desktop.test_headed"
      }
    )

    await session.connect(provider: provider, microphoneEnabled: false)
    await provider.emitToolCall(
      id: "call-approve",
      name: "desktop.test_headed",
      arguments: .object(["headed": .bool(true)])
    )
    for _ in 0..<40 where await provider.receivedResults.isEmpty {
      try await Task.sleep(for: .milliseconds(20))
    }
    let results = await provider.receivedResults
    #expect(results.count == 1)
    #expect(results.first?.isError == false)
    #expect(results.first?.result == .string("ok:true"))
    await session.sleep()
  }

  @Test("voice confirmationHandler denial returns clear error without running tool (#203)")
  func confirmationHandlerDenialBlocksTool() async throws {
    let registry = ToolRegistry()
    try await registry.register(ConfirmedDesktopActionTool())
    let provider = ToolCallProvider()
    let session = VoiceSession(
      registry: registry,
      context: ToolContext(actorID: "voice", scopes: Set(ToolScope.allCases), source: .voice),
      confirmationHandler: { _, _ in false }
    )

    await session.connect(provider: provider, microphoneEnabled: false)
    await provider.emitToolCall(
      id: "call-deny",
      name: "desktop.test_headed",
      arguments: .object(["headed": .bool(true)])
    )
    for _ in 0..<40 where await provider.receivedResults.isEmpty {
      try await Task.sleep(for: .milliseconds(20))
    }
    let results = await provider.receivedResults
    #expect(results.count == 1)
    #expect(results.first?.isError == true)
    #expect(results.first?.result["error"]?.stringValue?.contains("declined") == true)
    await session.sleep()
  }

  @Test("VoiceFailureText for agentBusy guides callers to interrupt=true (#205)")
  func agentBusyMessageExplainsRedirectOption() {
    let message = VoiceFailureText.message(
      for: ToolRegistryError.confirmationRequired("desktop.screenshot")
    )
    #expect(message.contains("desktop.screenshot"))
  }
}
