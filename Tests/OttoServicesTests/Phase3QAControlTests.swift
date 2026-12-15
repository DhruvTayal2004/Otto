import Foundation
import OttoCore
import OttoModels
import OttoRuntime
import OttoTools
import Testing

@testable import OttoServices

/// Phase 3: Evidence-backed QA Checker, Scoped Cancellation (`ticket.cancel`) & Interrupt
/// (`bot.interrupt`), and Ticket Resource Locks (`resources`).
@MainActor
@Suite("Phase 3 QA & Control", .serialized)
struct Phase3QAControlTests {
  final class ScriptedJudge: StandardsJudge, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [String]
    private(set) var systemPrompts: [String] = []
    private(set) var userPrompts: [String] = []

    init(_ replies: [String]) { self.replies = replies }

    func ask(system: String, prompt: String) async throws -> String {
      lock.withLock {
        systemPrompts.append(system)
        userPrompts.append(prompt)
        return replies.count > 1 ? replies.removeFirst() : (replies.first ?? "")
      }
    }
  }

  @MainActor private final class Harness {
    let root: URL
    let services: ApplicationServices
    let chief: AgentProfile
    let designer: AgentProfile
    let researcher: AgentProfile
    let rogue: AgentProfile
    var sent: [(profile: UUID, message: String, hidden: String)] = []
    var interruptedNodes: [UUID] = []
    var nodes: [UUID: UUID] = [:]

    init(
      judge: ScriptedJudge? = nil,
      keyed: Set<OttoHarnessProvider> = [.openAI],
      initGitRepo: Bool = false
    ) async throws {
      root = FileManager.default.temporaryDirectory.appending(path: "phase3-\(UUID())")
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      if initGitRepo {
        Self.runGit(in: root.path, ["init"])
        Self.runGit(in: root.path, ["config", "user.email", "test@otto.local"])
        Self.runGit(in: root.path, ["config", "user.name", "Otto Test"])
        try "initial\n".write(
          to: root.appending(path: "README.md"), atomically: true, encoding: .utf8)
        Self.runGit(in: root.path, ["add", "README.md"])
        Self.runGit(in: root.path, ["commit", "-m", "init"])
      }
      services = ApplicationServices(store: CanvasStore(), workspacePath: root.path)
      await services.start()
      chief = try services.saveAgentProfile(
        AgentProfile(name: "Chief", instructions: "Run the team.", provider: .claudeCode))
      designer = try services.saveAgentProfile(
        AgentProfile(name: "Web Designer", instructions: "Design pages.", provider: .claudeCode))
      researcher = try services.saveAgentProfile(
        AgentProfile(name: "Researcher", instructions: "Research.", provider: .codex))
      rogue = try services.saveAgentProfile(
        AgentProfile(name: "Rogue Bot", instructions: "Unrelated peer.", provider: .codex))
      try services.setCEO(profileID: chief.id)

      services.standardsJudgeOverride = judge
      services.checkerKeysOverride = keyed
      services.ticketDispatchOverride = { [weak self] profile, message, hidden in
        guard let self else { return UUID() }
        self.sent.append((profile, message, hidden))
        if let existing = self.nodes[profile] { return existing }
        let node = UUID()
        self.nodes[profile] = node
        return node
      }
      services.botInterruptOverride = { [weak self] nodeID in
        self?.interruptedNodes.append(nodeID)
      }
    }

    func stop() {
      services.ticketDispatchOverride = nil
      services.botInterruptOverride = nil
      services.stop()
      try? FileManager.default.removeItem(at: root)
    }

    func settled(_ id: UUID) async throws -> Ticket {
      for _ in 0..<200 {
        if let ticket = services.tickets.ticket(id: id), !ticket.isChecking { return ticket }
        try await Task.sleep(for: .milliseconds(10))
      }
      throw CancellationError()
    }

    static func runGit(in dir: String, _ args: [String]) {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
      process.arguments = ["-C", dir] + args
      process.standardOutput = Pipe()
      process.standardError = Pipe()
      try? process.run()
      process.waitUntilExit()
    }
  }

  // MARK: 1. Evidence-backed QA Checker

  @Test("Evidence-backed Checker collects full 16k result, notes, verified artifacts, and git diff")
  func checkerGathersStructuredEvidence() async throws {
    let judge = ScriptedJudge([
      #"{"verdicts":[{"index":1,"outcome":"pass","evidence":"File exists and git diff confirmed"},{"index":2,"outcome":"unsure","evidence":"Requires human visual check"}]}"#
    ])
    let harness = try await Harness(judge: judge, initGitRepo: true)
    defer { harness.stop() }
    let services = harness.services

    // Create a local artifact file and modify a tracked file in the git repo.
    let previewURL = harness.root.appending(path: "preview.txt")
    try "Dark hero section export".write(to: previewURL, atomically: true, encoding: .utf8)
    try "initial\nupdated line\n".write(
      to: harness.root.appending(path: "README.md"), atomically: true, encoding: .utf8)

    let ticket = try await services.createTicket(
      title: "Dark redesign",
      assignee: harness.designer.id,
      creator: .bot(harness.chief.id),
      standards: [
        "Export preview file and include full comparison table",
        "Visual typography feels refined in Paper",
      ])
    _ = try services.noteOnTicket(
      id: ticket.id,
      text: "Exported preview artifact at `\(previewURL.path)` before handing back.",
      by: .bot(harness.designer.id))

    // Result longer than the old 4,000-char limit so we verify up to 16,000 chars is preserved.
    let longSection = String(repeating: "Row detail. ", count: 450)  // ~5,400 chars
    let fullResult = "\(longSection)\n## Top 5 Summary\nExported: `\(previewURL.path)`"
    #expect(fullResult.count > 5_000)

    _ = try await services.completeTicket(
      id: ticket.id, result: fullResult, by: .bot(harness.designer.id))
    let checked = try await harness.settled(ticket.id)

    #expect(checked.status == .review)
    #expect(checked.result?.contains("## Top 5 Summary") == true)
    #expect(judge.userPrompts.count == 1)
    let prompt = judge.userPrompts[0]
    let system = judge.systemPrompts[0]
    // Unclipped result (> 4k) reached the checker.
    #expect(prompt.contains("## Top 5 Summary"))
    // Ticket notes reached the checker.
    #expect(prompt.contains("TICKET NOTES & EVENTS"))
    #expect(prompt.contains("Exported preview artifact"))
    // Verified artifacts block includes existence, bytes, and modified timestamp.
    #expect(prompt.contains("VERIFIED ARTIFACTS"))
    #expect(prompt.contains("preview.txt"))
    #expect(prompt.contains("exists"))
    #expect(prompt.contains("bytes"))
    #expect(prompt.contains("modified "))
    // Bounded git status & diff summary included.
    #expect(prompt.contains("WORKSPACE GIT SUMMARY"))
    #expect(prompt.contains("README.md"))
    // Checker system instructions explicitly separate verifiable vs visual/human standards.
    #expect(system.contains("VERIFIABLE"))
    #expect(system.contains("HUMAN / VISUAL"))
  }

  @Test("Checker skips cleanly in 0ms when ticket has no standards")
  func checkerSkipsWhenNoStandards() async throws {
    let judge = ScriptedJudge([#"{"verdicts":[]}"#])
    let harness = try await Harness(judge: judge)
    defer { harness.stop() }
    let services = harness.services

    let ticket = try await services.createTicket(
      title: "Quick lookup", assignee: harness.researcher.id)
    let handed = try await services.completeTicket(
      id: ticket.id, result: "Answer: 42", by: .bot(harness.researcher.id))
    #expect(handed.status == .review)
    #expect(!handed.isChecking)
    #expect(judge.userPrompts.isEmpty)

    // Even if `runStandardsCheck` is invoked directly when standards are empty, it skips cleanly.
    _ = try services.tickets.update(id: ticket.id) { item in
      item.status = .doing
      item.checking = true
    }
    await services.runStandardsCheck(ticketID: ticket.id)
    let after = try #require(services.tickets.ticket(id: ticket.id))
    #expect(after.status == .review)
    #expect(!after.isChecking)
    #expect(judge.userPrompts.isEmpty)
  }

  // MARK: 2. Scoped Cancellation (`ticket.cancel`)

  @Test("ticket.cancel cancels an active ticket, interrupts its node, and releases locks")
  func ticketCancelInterruptsAndReleasesLocks() async throws {
    let harness = try await Harness()
    defer { harness.stop() }
    let services = harness.services

    let first = try await services.createTicket(
      title: "Edit homepage",
      assignee: harness.designer.id,
      creator: .bot(harness.chief.id),
      resources: ["workspace:Website"])
    let second = try await services.createTicket(
      title: "Update pricing",
      assignee: harness.researcher.id,
      creator: .bot(harness.chief.id),
      resources: ["workspace:website"])

    #expect(first.status == .doing)
    #expect(second.status == .todo)
    #expect(second.isWaitingOnResources)

    // Unrelated peer cannot cancel Chief's ticket.
    await #expect(throws: ToolRegistryError.self) {
      _ = try await services.cancelTicket(
        id: first.id, reason: "nope", by: .bot(harness.rogue.id))
    }

    // Chief cancels the active ticket.
    let cancelled = try await services.cancelTicket(
      id: first.id, reason: "Scope changed", by: .bot(harness.chief.id))
    #expect(cancelled.status == .cancelled)
    #expect(!cancelled.isOpen)
    #expect(cancelled.closedAt != nil)
    #expect(cancelled.events.last?.kind == .cancelled)
    #expect(cancelled.events.last?.text == "Scope changed")

    // Active assignee node was interrupted.
    #expect(harness.interruptedNodes == [try #require(first.agentNodeID)])

    // Queued second ticket was automatically dispatched once the lock was released.
    let promoted = try #require(services.tickets.ticket(id: second.id))
    #expect(promoted.status == .doing)
    #expect(!promoted.isWaitingOnResources)
    #expect(
      harness.sent.contains { $0.profile == harness.researcher.id && $0.message.contains("T-2") })

    // Cancelling an already-cancelled ticket fails cleanly.
    await #expect(throws: TicketStore.TicketError.self) {
      _ = try await services.cancelTicket(id: first.id, by: .person)
    }
  }

  // MARK: 3. Scoped Interrupt (`bot.interrupt`)

  @Test(
    "bot.interrupt enforces ownership: allowed for owner/CEO on delegated work, rejected for unrelated peer or user DM"
  )
  func botInterruptOwnershipEnforcement() async throws {
    let harness = try await Harness()
    defer { harness.stop() }
    let services = harness.services

    // 1. With no delegated ticket or message (e.g. an unrelated user DM turn), even CEO and
    // unrelated peers are rejected.
    await #expect(throws: ToolRegistryError.self) {
      _ = try await services.interruptDelegatedBot(
        harness.designer.name, reason: "stop", by: .bot(harness.rogue.id))
    }
    await #expect(throws: ToolRegistryError.self) {
      _ = try await services.interruptDelegatedBot(
        harness.designer.name, reason: "stop DM", by: .bot(harness.chief.id))
    }
    #expect(harness.interruptedNodes.isEmpty)

    // 2. Chief delegates a ticket to Web Designer -> Web Designer is now `.doing`.
    let ticket = try await services.createTicket(
      title: "Build hero",
      assignee: harness.designer.id,
      creator: .bot(harness.chief.id))
    let designerNode = try #require(ticket.agentNodeID)

    // Unrelated peer is still rejected.
    await #expect(throws: ToolRegistryError.self) {
      _ = try await services.interruptDelegatedBot(
        harness.designer.name, reason: "hijack", by: .bot(harness.rogue.id))
    }
    #expect(harness.interruptedNodes.isEmpty)

    // Delegating owner / CEO is allowed and interrupts the active node.
    let output = try await services.interruptDelegatedBot(
      harness.designer.name, reason: "New direction", by: .bot(harness.chief.id))
    #expect(output.interrupted == true)
    #expect(output.botID == harness.designer.id)
    #expect(harness.interruptedNodes == [designerNode])

    // 3. Queued `bot.message` delegation: sender can interrupt and cancel its own queued message,
    // while unrelated peer still cannot.
    let channel = try services.botChannels.ensureCanonicalChannel(for: harness.researcher.id)
    let delivery = try services.botMessageDeliveries.enqueue(
      BotMessageDelivery(
        idempotencyKey: "phase3-msg-1",
        humanTurnID: UUID(),
        senderProfileID: harness.chief.id,
        receiverProfileID: harness.researcher.id,
        channelID: channel.id,
        body: "Please benchmark X",
        trust: .peerUntrusted,
        hopCount: 0
      ))
    #expect(delivery.state == .queued)

    await #expect(throws: ToolRegistryError.self) {
      _ = try await services.interruptDelegatedBot(
        harness.researcher.name, by: .bot(harness.rogue.id))
    }
    let msgInterrupt = try await services.interruptDelegatedBot(
      harness.researcher.name, reason: "No longer needed", by: .bot(harness.chief.id))
    #expect(msgInterrupt.cancelledDeliveries == 1)
    #expect(services.botMessageDeliveries.delivery(id: delivery.id)?.state == .failed)
  }

  // MARK: 4. Resource Locks & Auto-Dispatch Queue

  @Test("Resource locks queue conflicting tickets and auto-dispatch FIFO on complete or block")
  func resourceLockQueueAndAutoDispatch() async throws {
    let harness = try await Harness()
    defer { harness.stop() }
    let services = harness.services

    // T-1 acquires "browser"; T-2 requests "Browser" (normalized match) -> queued;
    // T-3 requests "workspace:docs" (independent) -> dispatches immediately in parallel;
    // T-4 requests "browser" -> queued behind T-2.
    let t1 = try await services.createTicket(
      title: "Scrape site A", assignee: harness.researcher.id, resources: ["browser"])
    let t2 = try await services.createTicket(
      title: "Scrape site B", assignee: harness.designer.id, resources: [" Browser "])
    let t3 = try await services.createTicket(
      title: "Write docs", assignee: harness.chief.id, resources: ["workspace:docs"])
    let t4 = try await services.createTicket(
      title: "Scrape site C", assignee: harness.rogue.id, resources: ["browser"])

    #expect(t1.status == .doing)
    #expect(t2.status == .todo)
    #expect(t2.isWaitingOnResources)
    #expect(!t2.isUndelivered)
    #expect(!t2.needsPerson)
    #expect(t2.events.last?.text.contains("T-1") == true)
    #expect(t3.status == .doing)
    #expect(t4.status == .todo)
    #expect(t4.isWaitingOnResources)

    // Completing T-1 releases "browser" and automatically dispatches T-2 (FIFO), while T-4 stays queued.
    _ = try await services.completeTicket(
      id: t1.id, result: "Scraped A", by: .bot(harness.researcher.id))
    let t2After = try #require(services.tickets.ticket(id: t2.id))
    let t4After = try #require(services.tickets.ticket(id: t4.id))
    #expect(t2After.status == .doing)
    #expect(!t2After.isWaitingOnResources)
    #expect(t4After.status == .todo)
    #expect(t4After.isWaitingOnResources)

    // Blocking T-2 releases "browser" and automatically dispatches T-4.
    _ = try services.blockTicket(
      id: t2.id, question: "Need login", by: .bot(harness.designer.id))
    // Give the async release task scheduled by `blockTicket` a moment to promote T-4.
    var t4Promoted = services.tickets.ticket(id: t4.id)
    for _ in 0..<100 where t4Promoted?.status != .doing {
      try await Task.sleep(for: .milliseconds(10))
      t4Promoted = services.tickets.ticket(id: t4.id)
    }
    #expect(t4Promoted?.status == .doing)
    #expect(t4Promoted?.isWaitingOnResources == false)
  }
}
