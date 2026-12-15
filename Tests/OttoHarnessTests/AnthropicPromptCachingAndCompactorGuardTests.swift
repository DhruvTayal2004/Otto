import Foundation
import OttoTools
import Testing

@testable import OttoHarness

@Suite("Anthropic prompt caching and compaction guards")
struct AnthropicPromptCachingAndCompactorGuardTests {
  @Test("Anthropic attaches ephemeral cache_control to system, last tool, and latest message only")
  func anthropicCacheBreakpoints() throws {
    let backend = AnthropicMessagesBackend(apiKey: "test")
    let request = HarnessBackendRequest(
      systemInstructions: "You are Otto.",
      modelID: "claude-sonnet-4-5",
      input: .conversation([
        HarnessMessage(role: .user, content: "first turn"),
        HarnessMessage(role: .assistant, content: "first reply"),
        HarnessMessage(role: .user, content: "second turn"),
      ]),
      tools: [
        HarnessTool(
          name: "tool.one", description: "First tool",
          inputSchema: .object(["type": .string("object")])),
        HarnessTool(
          name: "tool.two", description: "Second tool",
          inputSchema: .object(["type": .string("object")])),
      ])

    let data = try backend.requestBody(for: request)
    let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

    let systemBlocks = try #require(json["system"] as? [[String: Any]])
    #expect(systemBlocks.count == 1)
    #expect(systemBlocks[0]["text"] as? String == "You are Otto.")
    #expect((systemBlocks[0]["cache_control"] as? [String: Any])?["type"] as? String == "ephemeral")

    let tools = try #require(json["tools"] as? [[String: Any]])
    #expect(tools.count == 2)
    #expect(tools[0]["cache_control"] == nil)
    #expect((tools[1]["cache_control"] as? [String: Any])?["type"] as? String == "ephemeral")

    let messages = try #require(json["messages"] as? [[String: Any]])
    #expect(messages.count == 3)
    // Earlier messages stay plain without cache_control.
    #expect(messages[0]["content"] as? String == "first turn")
    #expect(messages[1]["content"] as? String == "first reply")
    let lastBlocks = try #require(messages[2]["content"] as? [[String: Any]])
    #expect(lastBlocks.count == 1)
    #expect(lastBlocks[0]["text"] as? String == "second turn")
    #expect((lastBlocks[0]["cache_control"] as? [String: Any])?["type"] as? String == "ephemeral")
  }

  @Test("Multi-turn tool continuations keep only one message cache breakpoint")
  func anthropicMultiTurnStripsStaleBreakpoints() throws {
    let backend = AnthropicMessagesBackend(apiKey: "test")
    let prior: [JSONValue] = [
      .object([
        "role": .string("user"),
        "content": .array([
          .object([
            "type": .string("text"),
            "text": .string("earlier"),
            "cache_control": .object(["type": .string("ephemeral")]),
          ])
        ]),
      ]),
      .object([
        "role": .string("assistant"),
        "content": .array([
          .object(["type": .string("thinking"), "thinking": .string("private")]),
          .object([
            "type": .string("tool_use"),
            "id": .string("call-1"),
            "name": .string("search"),
            "input": .object([:]),
          ]),
        ]),
      ]),
    ]
    let request = HarnessBackendRequest(
      systemInstructions: "sys",
      modelID: "claude-sonnet-4-5",
      input: .toolResults([HarnessToolResult(callID: "call-1", output: "ok")]),
      providerContinuation: .object(["messages": .array(prior)]))

    let data = try backend.requestBody(for: request)
    let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let messages = try #require(json["messages"] as? [[String: Any]])
    #expect(messages.count == 3)

    let firstBlocks = try #require(messages[0]["content"] as? [[String: Any]])
    #expect(firstBlocks[0]["cache_control"] == nil)

    let lastBlocks = try #require(messages[2]["content"] as? [[String: Any]])
    #expect(lastBlocks[0]["type"] as? String == "tool_result")
    #expect((lastBlocks[0]["cache_control"] as? [String: Any])?["type"] as? String == "ephemeral")
  }

  @Test("Compactor circuit breaker trips after 3 consecutive failures and stops calling backend")
  func compactionCircuitBreaker() async {
    let compactor = HarnessCompactor(policy: .init(maxConsecutiveFailures: 3))
    let backend = CountingCompactorBackend(shouldFail: true)
    let pending = HarnessMessage(role: .user, content: "next")

    var session = makeSession(messageCount: 30, bytesEach: 2_000)
    for attempt in 1...3 {
      let outcome = await compactor.compactIfNeeded(
        session, pending: pending, overheadTokens: 500, contextWindow: 16_384,
        backend: backend, modelID: "tiny")
      #expect(outcome.foldedMessages > 0)
      #expect(compactor.consecutiveFailures(for: session.id) == attempt)
      // Re-seed messages for the next failure attempt.
      session.messages = makeSession(id: session.id, messageCount: 30, bytesEach: 2_000).messages
    }

    #expect(compactor.isCircuitOpen(for: session.id))
    let callsBefore = await backend.callCount()

    // 4th attempt is short-circuited without calling the backend.
    let skipped = await compactor.compactIfNeeded(
      session, pending: pending, overheadTokens: 500, contextWindow: 16_384,
      backend: backend, modelID: "tiny")
    #expect(skipped.foldedMessages == 0)
    #expect(await backend.callCount() == callsBefore)

    // Resetting restores compaction.
    compactor.resetCircuitBreaker(for: session.id)
    #expect(!compactor.isCircuitOpen(for: session.id))
  }

  @Test(
    "90%-TTL and idle-aware compaction guard defers active re-compaction until idle or 90% full")
  func compactionTTLAndIdleGuard() async {
    let compactor = HarnessCompactor(
      policy: .init(
        triggerFraction: 0.6,
        targetFraction: 0.3,
        urgentTriggerFraction: 0.9,
        cacheTTLSeconds: 300))
    let backend = CountingCompactorBackend(shouldFail: false)
    let pending = HarnessMessage(role: .user, content: "next")
    let baseTime = Date(timeIntervalSince1970: 1_700_000_000)

    // ~70% full (above 60% trigger, below 90% urgent ceiling), compacted 60s ago, updated 10s ago.
    var session = makeSession(messageCount: 40, bytesEach: 2_000)
    session.compaction = HarnessCompaction(
      summary: "prior summary",
      foldedMessageCount: 10,
      contextWindowTokens: 32_768,
      updatedAt: baseTime.addingTimeInterval(-60))
    session.updatedAt = baseTime.addingTimeInterval(-10)

    let deferred = await compactor.compactIfNeeded(
      session, pending: pending, overheadTokens: 500, contextWindow: 32_768,
      backend: backend, modelID: "tiny", now: baseTime)
    #expect(deferred.foldedMessages == 0)
    #expect(await backend.callCount() == 0)

    // Once idle >= 270s (90% of 300s TTL), compaction proceeds.
    session.updatedAt = baseTime.addingTimeInterval(-275)
    let afterIdle = await compactor.compactIfNeeded(
      session, pending: pending, overheadTokens: 500, contextWindow: 32_768,
      backend: backend, modelID: "tiny", now: baseTime)
    #expect(afterIdle.foldedMessages > 0)
    #expect(await backend.callCount() > 0)

    // Even when active and recently compacted, hitting >= 90% urgent ceiling compacts immediately.
    var urgentSession = makeSession(messageCount: 60, bytesEach: 2_000)
    urgentSession.compaction = HarnessCompaction(
      summary: "prior summary",
      foldedMessageCount: 10,
      contextWindowTokens: 32_768,
      updatedAt: baseTime.addingTimeInterval(-10))
    urgentSession.updatedAt = baseTime.addingTimeInterval(-2)

    let urgent = await compactor.compactIfNeeded(
      urgentSession, pending: pending, overheadTokens: 500, contextWindow: 32_768,
      backend: backend, modelID: "tiny", now: baseTime)
    #expect(urgent.foldedMessages > 0)
  }

  private func makeSession(
    id: String = HarnessSession.makeID(),
    messageCount: Int,
    bytesEach: Int
  ) -> HarnessSession {
    var session = HarnessSession(id: id, providerID: "local", modelID: "tiny")
    session.messages = (0..<messageCount).map {
      HarnessMessage(
        role: $0.isMultiple(of: 2) ? .user : .assistant,
        content: "message \($0) " + String(repeating: "x", count: bytesEach))
    }
    return session
  }
}

private actor CountingCompactorBackend: HarnessModelBackend {
  nonisolated let providerID = "local"
  private let shouldFail: Bool
  private var calls = 0

  init(shouldFail: Bool) {
    self.shouldFail = shouldFail
  }

  func complete(_ request: HarnessBackendRequest) async throws -> HarnessBackendResponse {
    calls += 1
    if shouldFail {
      throw HarnessError.providerRequestFailed("summariser unavailable")
    }
    return HarnessBackendResponse(text: "COMPACT-SUMMARY")
  }

  func callCount() -> Int { calls }
}
