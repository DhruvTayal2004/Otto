import Foundation
import OttoCore
import OttoModels
import OttoRuntime
import OttoSecurity
import OttoTools
import Testing

@testable import OttoServices

@Suite("Busy bot follow-up prompt queue (#201)")
@MainActor
struct BotPromptQueueTests {
  @MainActor
  private final class DeliveryState {
    var state: AgentLifecycleState = .working
    var shouldFail = true
    var delivered: [String] = []
  }

  private func makeServices() -> (ApplicationServices, CanvasStore, URL) {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let accounts = ProviderAccountStore(
      rootDirectory: root.appending(path: "accounts"),
      userHome: root.appending(path: "home"),
      secrets: InMemorySecretStore()
    )
    let store = CanvasStore()
    let services = ApplicationServices(
      store: store, providerAccounts: accounts, workspacePath: root.path
    )
    return (services, store, root)
  }

  private func settle(
    timeoutIterations: Int = 500,
    _ condition: @MainActor () async -> Bool
  ) async throws {
    for _ in 0..<timeoutIterations {
      if await condition() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    let satisfied = await condition()
    try #require(satisfied)
  }

  private func spawnControllableBot(
    services: ApplicationServices,
    store: CanvasStore,
    root: URL,
    name: String = "Taz"
  ) async throws -> (profile: AgentProfile, agentID: UUID, logFile: URL, releaseFlag: URL) {
    // Saved bots need a supported provider identity. The existing runtime below remains a
    // deterministic local shell fixture; opening this profile reuses that runtime.
    let profile = try services.saveAgentProfile(
      AgentProfile(name: name, jobTitle: "Planner", instructions: "Plan.", provider: .codex)
    )
    let agentID = try #require(
      store.dispatch(.createNode(kind: .agent, at: WorldPoint(x: 20, y: 20))).affectedNodeIDs.first
    )
    store.dispatch(.renameNode(id: agentID, name: profile.name))
    store.dispatch(
      .setAgentDefinition(
        id: agentID,
        definition: AgentDefinition(
          provider: .shell,
          workingDirectory: root.path,
          launchCommand: "/bin/sh",
          permissionMode: "workspaceWrite",
          profileID: profile.id
        )
      )
    )

    let logFile = root.appending(path: "received-prompts.log")
    let releaseFlag = root.appending(path: "release.flag")
    let script = """
      printf 'OTTO_STATUS:IDLE\\r\\n'
      while IFS= read -r line; do
        printf '%s\\n' "$line" >> "\(logFile.path)"
        printf 'OTTO_STATUS:WORKING\\r\\n'
        while [ ! -f "\(releaseFlag.path)" ]; do
          sleep 0.02
        done
        printf 'OTTO_STATUS:DONE\\r\\n'
      done
      """
    _ = try await services.supervisor.spawn(
      provider: .shell,
      specification: ProcessLaunchSpec(
        executable: "/bin/sh",
        arguments: ["-c", script],
        environment: ["NO_COLOR": "1"],
        workingDirectory: root.path
      ),
      id: agentID
    )
    try await settle {
      (try? await services.supervisor.snapshot(agentID: agentID))?.state == .idle
    }
    return (profile, agentID, logFile, releaseFlag)
  }

  private var voiceContext: ToolContext {
    ToolContext(
      actorID: "bot-queue-test",
      scopes: Set(ToolScope.allCases),
      source: .voice
    )
  }

  @Test("bot.send_prompt queues follow-ups in FIFO order when busy and auto-drains on completion")
  func busyBotPromptQueuesInFIFOOrderAndDrainsOnCompletion() async throws {
    let (services, store, root) = makeServices()
    defer { try? FileManager.default.removeItem(at: root) }
    await services.start()
    defer { services.stop() }

    let (_, agentID, logFile, releaseFlag) = try await spawnControllableBot(
      services: services, store: store, root: root, name: "Taz"
    )

    let firstSend = try await services.registry.call(
      name: "bot.send_prompt",
      input: try JSONValue.encode(BotSendPromptInput(bot: "Taz", prompt: "Initial task")),
      context: voiceContext
    ).decode(BotOpenOutput.self)
    #expect(firstSend.agentID == agentID)
    #expect(firstSend.queued == false)

    try await settle {
      (try? await services.supervisor.snapshot(agentID: agentID))?.state == .working
    }

    let queued1 = try await services.registry.call(
      name: "bot.send_prompt",
      input: try JSONValue.encode(BotSendPromptInput(bot: "Taz", prompt: "First follow-up")),
      context: voiceContext
    ).decode(BotOpenOutput.self)
    #expect(queued1.queued == true)
    #expect(queued1.queuePosition == 1)
    #expect(queued1.pendingCount == 1)
    #expect(
      queued1.message
        == "Queued (#1) for Taz — will run automatically once its current reply finishes."
    )

    let queued2 = try await services.registry.call(
      name: "bot.send_prompt",
      input: try JSONValue.encode(BotSendPromptInput(bot: "Taz", prompt: "Second follow-up")),
      context: voiceContext
    ).decode(BotOpenOutput.self)
    #expect(queued2.queued == true)
    #expect(queued2.queuePosition == 2)
    #expect(queued2.pendingCount == 2)
    #expect(
      queued2.message
        == "Queued (#2) for Taz — will run automatically once its current reply finishes."
    )

    let queueList = try await services.registry.call(
      name: "bot.queue_list",
      input: try JSONValue.encode(BotQueueListInput(bot: "Taz")),
      context: voiceContext
    ).decode(BotQueueListOutput.self)
    #expect(queueList.agentID == agentID)
    #expect(queueList.paused == false)
    #expect(queueList.items.map(\.position) == [1, 2])
    #expect(queueList.items.map(\.prompt) == ["First follow-up", "Second follow-up"])

    let bots = try await services.registry.call(
      name: "bot.list",
      input: .object([:]),
      context: voiceContext
    ).decode(BotListOutput.self)
    #expect(bots.bots.first(where: { $0.name == "Taz" })?.queuedPromptCount == 2)

    // Finish the initial turn so the queue drains automatically.
    try Data().write(to: releaseFlag)

    try await settle {
      guard services.messageQueue.pendingVisibleCount(agentID: agentID) == 0,
        let log = try? String(contentsOf: logFile, encoding: .utf8)
      else { return false }
      return log.contains("First follow-up") && log.contains("Second follow-up")
    }

    let log = try String(contentsOf: logFile, encoding: .utf8)
    let firstRange = try #require(log.range(of: "First follow-up"))
    let secondRange = try #require(log.range(of: "Second follow-up"))
    #expect(firstRange.lowerBound < secondRange.lowerBound)
  }

  @Test("Queued bot prompts persist across store reload and support targeted or full cancel")
  func queuedBotPromptsPersistAcrossReloadAndCancelWorks() async throws {
    let (services, store, root) = makeServices()
    defer { try? FileManager.default.removeItem(at: root) }
    await services.start()
    defer { services.stop() }

    let (_, agentID, _, _) = try await spawnControllableBot(
      services: services, store: store, root: root, name: "Taz"
    )

    _ = try await services.registry.call(
      name: "bot.send_prompt",
      input: try JSONValue.encode(BotSendPromptInput(bot: "Taz", prompt: "Hold turn")),
      context: voiceContext
    ).decode(BotOpenOutput.self)
    try await settle {
      (try? await services.supervisor.snapshot(agentID: agentID))?.state == .working
    }

    _ = try await services.registry.call(
      name: "bot.send_prompt",
      input: try JSONValue.encode(BotSendPromptInput(bot: "Taz", prompt: "Alpha")),
      context: voiceContext
    ).decode(BotOpenOutput.self)
    _ = try await services.registry.call(
      name: "bot.send_prompt",
      input: try JSONValue.encode(BotSendPromptInput(bot: "Taz", prompt: "Beta")),
      context: voiceContext
    ).decode(BotOpenOutput.self)

    // Reload directly from the persisted JSON under .otto/ to verify durability across restarts.
    let persistedURL = root.appending(path: ".otto/message-queues.json")
    let reloaded = AgentMessageQueue(
      url: persistedURL,
      state: { _ in .idle },
      send: { _, _ in }
    )
    #expect(reloaded.visibleMessages(agentID: agentID).map(\.text) == ["Alpha", "Beta"])
    #expect(reloaded.paused.contains(agentID))

    // Cancel the first item specifically via bot.queue_cancel.
    let listed = try await services.registry.call(
      name: "bot.queue_list",
      input: try JSONValue.encode(BotQueueListInput(bot: "Taz")),
      context: voiceContext
    ).decode(BotQueueListOutput.self)
    let firstID = try #require(listed.items.first?.id)

    let cancelOne = try await services.registry.call(
      name: "bot.queue_cancel",
      input: try JSONValue.encode(BotQueueCancelInput(bot: "Taz", messageID: firstID)),
      context: voiceContext
    ).decode(BotQueueCancelOutput.self)
    #expect(cancelOne.removedCount == 1)
    #expect(cancelOne.remainingCount == 1)

    // Cancel all remaining items via bot.queue_cancel without messageID.
    let cancelAll = try await services.registry.call(
      name: "bot.queue_cancel",
      input: try JSONValue.encode(BotQueueCancelInput(bot: "Taz")),
      context: voiceContext
    ).decode(BotQueueCancelOutput.self)
    #expect(cancelAll.removedCount == 1)
    #expect(cancelAll.remainingCount == 0)
  }

  @Test("clearVisible preserves internal notices and failed drain retains queued prompts")
  func clearVisiblePreservesInternalNoticesAndFailureRetainsQueuedPrompts() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appending(path: ".otto/message-queues.json")
    let botAgentID = UUID()

    let delivery = DeliveryState()

    let queue = AgentMessageQueue(
      url: url,
      state: { _ in delivery.state },
      send: { _, text in
        if delivery.shouldFail {
          throw AgentMessageQueue.DeliveryError.notAccepted("Fixture rejected send")
        }
        delivery.delivered.append(text)
        delivery.state = .working
      }
    )

    let notice =
      PromptSubmission.backgroundCompletionPrefix + "Background job finished.\n"
      + PromptSubmission.backgroundCompletionSuffix
    queue.enqueue(agentID: botAgentID, text: notice)
    queue.enqueue(agentID: botAgentID, text: "User follow-up 1")
    queue.enqueue(agentID: botAgentID, text: "User follow-up 2")
    #expect(queue.pendingVisibleCount(agentID: botAgentID) == 2)

    let cleared = queue.clearVisible(agentID: botAgentID)
    #expect(cleared == 2)
    #expect(queue.pendingVisibleCount(agentID: botAgentID) == 0)
    #expect(queue.hasPending(agentID: botAgentID) == true)

    // Now enqueue a user prompt and simulate a failing drain — nothing should be lost.
    queue.enqueue(agentID: botAgentID, text: "Do not lose me")
    delivery.state = .done
    queue.observe(agentID: botAgentID, state: .done)
    try await settle { queue.errors[botAgentID] != nil }
    #expect(queue.visibleMessages(agentID: botAgentID).map(\.text) == ["Do not lose me"])
    #expect(queue.paused.contains(botAgentID))

    // Verify persisted on disk even after failed delivery.
    let restored = AgentMessageQueue(url: url, state: { _ in .done }, send: { _, _ in })
    #expect(restored.visibleMessages(agentID: botAgentID).map(\.text) == ["Do not lose me"])

    // Recover and resume — prompt is delivered.
    delivery.shouldFail = false
    queue.resume(botAgentID)
    try await settle { delivery.delivered.contains(where: { $0.contains("Do not lose me") }) }
    #expect(queue.pendingVisibleCount(agentID: botAgentID) == 0)
  }
}
