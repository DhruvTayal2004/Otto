import Foundation
import OttoApplicationTools
import OttoCore
import OttoModels
import OttoRuntime
import OttoTools
import Testing

@testable import OttoServices

/// Automations must say when they cannot work instead of hanging: a preflight names the access
/// a run lacks, health tracks success and stalls, approvals say who is asking, and approval
/// prompts relayed to a chat cannot be spammed by one broken automation (#131–#136, #117, #124).
@MainActor
@Suite(.serialized)
struct RoutineTrustTests {
  // MARK: Preflight

  @Test func readOnlyRoutineThatNeedsBrowserAndShellIsFlagged() {
    let report = RoutinePermissionPreflight.evaluate(
      instruction:
        "Open https://example.com/status, then run the command `npm test` in the terminal.",
      toolAllowlist: nil, permissionMode: nil)
    #expect(report.requiredCapabilities == [.browser, .shell])
    #expect(report.effectiveMode == RoutinePermissionPreflight.readOnly)
    #expect(report.suggestedMode == RoutinePermissionPreflight.workspaceWrite)
    #expect(report.isBlocking)
    let message = report.missing.first ?? ""
    #expect(message.contains("use the browser and run shell commands"))
    #expect(message.contains("Allow it to make changes"))
  }

  @Test func readingAndSummarisingNeedsNothingMore() {
    for instruction in [
      "Summarise yesterday's GitHub issues and reply with the three most urgent.",
      "Read my calendar and write a short plan for the day.",
      "Check the weather forecast for London.",
    ] {
      let report = RoutinePermissionPreflight.evaluate(
        instruction: instruction, toolAllowlist: nil, permissionMode: nil)
      #expect(report.requiredCapabilities.isEmpty, "\(instruction)")
      #expect(!report.isBlocking)
    }
  }

  @Test func explicitAllowListOutranksTheInstructionWording() {
    // The wording mentions a shell, but the person listed only reading tools.
    let reading = RoutinePermissionPreflight.evaluate(
      instruction: "Look at what the shell scripts in the repo do.",
      toolAllowlist: ["docs.read", "browser.inspect"], permissionMode: "readOnly")
    #expect(reading.requiredCapabilities.isEmpty)
    let writing = RoutinePermissionPreflight.evaluate(
      instruction: "Tidy up.", toolAllowlist: ["mcp__otto__terminal_run", "Write"],
      permissionMode: "readOnly")
    #expect(writing.requiredCapabilities == [.shell, .fileWrite])
    #expect(writing.isBlocking)
  }

  @Test func workspaceAccessClearsTheBlockButWarnsAboutApprovals() {
    let report = RoutinePermissionPreflight.evaluate(
      instruction: "Run the script and send an email to the team with the output.",
      toolAllowlist: nil, permissionMode: "workspaceWrite")
    #expect(!report.isBlocking)
    #expect(report.approvalsExpected.count == 2)
    let full = RoutinePermissionPreflight.evaluate(
      instruction: "Run the script.", toolAllowlist: nil, permissionMode: "unrestricted")
    #expect(!full.isBlocking && full.approvalsExpected.isEmpty)
  }

  // MARK: Health

  @Test func healthReadsFromTheRoutinesRecord() {
    var routine = Routine(
      name: "Digest", instruction: "Summarise the news.",
      trigger: .schedule(cron: nil, intervalSeconds: 3_600),
      target: .spawnProvider(provider: "Claude Code"), enabled: true)
    #expect(routine.health.status == .healthy)
    routine.consecutiveFailures = 1
    routine.lastError = "Agent run failed"
    #expect(routine.health.status == .needsAttention)
    #expect(routine.health.reason?.contains("Agent run failed") == true)
    routine.consecutiveFailures = RoutineHealth.stalledAfterFailures
    #expect(routine.health.status == .stalled)
    #expect(routine.health.reason?.contains("last 3 runs failed") == true)
    routine.consecutiveFailures = 0
    routine.stalledReason = "Waited 15 min for approval"
    #expect(routine.health == RoutineHealth(status: .stalled, reason: "Waited 15 min for approval"))
    routine.enabled = false
    #expect(routine.health.status == .paused)

    var needsAccess = Routine(
      name: "Checker", instruction: "Run the command `make check`.",
      trigger: .schedule(cron: nil, intervalSeconds: 3_600),
      target: .spawnProvider(provider: "Claude Code"), enabled: true, permissionMode: "readOnly")
    #expect(needsAccess.health.status == .needsAttention)
    needsAccess.permissionMode = "workspaceWrite"
    #expect(needsAccess.health.status == .healthy)
  }

  @Test func editsCannotOverwriteHealthAndAccessChangesClearAStall() throws {
    let harness = Harness()
    var routine = try harness.store.save(
      Routine(
        name: "Sync", instruction: "Summarise the inbox.",
        trigger: .schedule(cron: nil, intervalSeconds: 3_600),
        target: .spawnProvider(provider: "Claude Code"), enabled: true,
        permissionMode: "readOnly"))
    let when = Date(timeIntervalSince1970: 1_000)
    harness.store.recordHealth(id: routine.id) {
      $0.lastSuccessfulRunAt = when
      $0.consecutiveFailures = 4
      $0.stalledReason = "Waited too long"
    }
    let revision = try #require(harness.store.routine(id: routine.id)).revision
    #expect(revision == routine.revision, "Recording health is not an edit")

    // A tool passing the routine back cannot reset or forge its record.
    routine.consecutiveFailures = 0
    routine.stalledReason = nil
    routine.lastSuccessfulRunAt = .now
    routine.name = "Inbox sync"
    var saved = try harness.store.save(routine)
    #expect(saved.lastSuccessfulRunAt == when)
    #expect(saved.consecutiveFailures == 4)
    #expect(saved.stalledReason == "Waited too long")

    // Giving it more access is a fresh start.
    saved.permissionMode = "workspaceWrite"
    saved = try harness.store.save(saved)
    #expect(saved.stalledReason == nil)
    #expect(saved.consecutiveFailures == 0)
    #expect(saved.lastSuccessfulRunAt == when)
  }

  // MARK: Engine

  @Test func preflightStopsARunThatWouldHangAndRecordsWhy() async throws {
    let harness = Harness()
    let routine = try harness.store.save(
      Routine(
        name: "Deploy check", instruction: "Run the command `swift build` and report errors.",
        trigger: .schedule(cron: nil, intervalSeconds: 3_600),
        target: .spawnProvider(provider: "Claude Code"), enabled: true,
        permissionMode: "readOnly"))
    let result = try await harness.engine.fire(routine)
    guard case .skipped(let reason) = result else {
      Issue.record("Expected the run to be held back, got \(result)")
      return
    }
    #expect(reason.hasPrefix("permission:"))
    #expect(harness.started.isEmpty, "No agent may start")
    let run = try #require(harness.store.recentRuns(routineID: routine.id, limit: 1).first)
    #expect(run.outcome == .failed)
    #expect(run.error?.contains("Not started") == true)
    #expect(run.error?.contains("run shell commands") == true)
    #expect(harness.store.routine(id: routine.id)?.health.status == .needsAttention)
  }

  @Test func successAndFailureKeepTheHealthRecord() async throws {
    let harness = Harness()
    let routine = try harness.store.save(harness.summary(name: "Digest"))

    _ = try await harness.engine.fire(routine)
    try await harness.finish(failed: false)
    var saved = try #require(harness.store.routine(id: routine.id))
    #expect(saved.lastSuccessfulRunAt != nil)
    #expect(saved.consecutiveFailures == 0)
    #expect(saved.health.status == .healthy)

    for _ in 0..<RoutineHealth.stalledAfterFailures {
      _ = try await harness.engine.fire(try #require(harness.store.routine(id: routine.id)))
      try await harness.finish(failed: true)
    }
    saved = try #require(harness.store.routine(id: routine.id))
    #expect(saved.consecutiveFailures == RoutineHealth.stalledAfterFailures)
    #expect(saved.health.status == .stalled)
    #expect(saved.lastSuccessfulRunAt != nil, "The last success is kept through failures")

    _ = try await harness.engine.fire(saved)
    try await harness.finish(failed: false)
    #expect(harness.store.routine(id: routine.id)?.health.status == .healthy)
  }

  @Test func aRunWaitingTooLongOnAnApprovalIsStoppedAndMarkedStalled() async throws {
    let harness = Harness()
    let routine = try harness.store.save(harness.summary(name: "Nightly sync"))
    guard case .fired(_, let node) = try await harness.engine.fire(routine) else {
      Issue.record("Expected the run to start")
      return
    }
    // Under the limit nothing happens.
    harness.waits[node] = RoutinePermissionWait(
      reason: "Bash: rm -rf build", since: Date.now.addingTimeInterval(-60))
    await harness.engine.checkStalledRuns(now: .now)
    #expect(harness.engine.isRunning(routineID: routine.id))

    harness.waits[node] = RoutinePermissionWait(
      reason: "Bash: rm -rf build", since: Date.now.addingTimeInterval(-20 * 60))
    await harness.engine.checkStalledRuns(now: .now)
    #expect(!harness.engine.isRunning(routineID: routine.id))
    #expect(harness.stalled == [node])
    let run = try #require(harness.store.recentRuns(routineID: routine.id, limit: 1).first)
    #expect(run.outcome == .failed)
    #expect(run.error?.contains("Bash: rm -rf build") == true)
    let saved = try #require(harness.store.routine(id: routine.id))
    #expect(saved.health.status == .stalled)
    #expect(saved.health.reason?.contains("Waited 20 min") == true)
    #expect(saved.consecutiveFailures == 1)
  }

  // MARK: MCP output

  @Test func routineListAndGetCarryHealthAndPreflight() throws {
    var routine = Routine(
      name: "Checker", instruction: "Run the command `make check`.",
      trigger: .schedule(cron: nil, intervalSeconds: 3_600),
      target: .spawnProvider(provider: "Claude Code"), enabled: true, permissionMode: "readOnly")
    routine.lastSuccessfulRunAt = Date(timeIntervalSince1970: 5_000)
    let data = try JSONEncoder().encode([RoutineListEntry(routine)])
    let object = try #require(
      (try JSONSerialization.jsonObject(with: data) as? [[String: Any]])?.first)
    #expect(object["name"] as? String == "Checker", "Routine fields stay at the top level")
    let health = try #require(object["health"] as? [String: Any])
    #expect(health["status"] as? String == "needsAttention")
    let preflight = try #require(object["preflight"] as? [String: Any])
    #expect((preflight["missing"] as? [String])?.isEmpty == false)
    // Older readers that decode a plain Routine still work.
    let plain = try JSONDecoder().decode([Routine].self, from: data)
    #expect(plain.first?.lastSuccessfulRunAt == routine.lastSuccessfulRunAt)
    let roundTrip = try JSONDecoder().decode([RoutineListEntry].self, from: data)
    #expect(roundTrip.first?.health.status == .needsAttention)

    let detail = RoutineDetail(routine: routine, recentRuns: [], isRunning: false)
    #expect(detail.health?.status == .needsAttention)
    #expect(detail.preflight?.requiredCapabilities == [.shell])
  }

  @Test func oldRoutineFilesDecodeWithoutHealth() throws {
    let routine = Routine(
      name: "Old", instruction: "Summarise.", trigger: .schedule(cron: nil, intervalSeconds: 60),
      target: .spawnProvider(provider: "Claude Code"))
    var object = try #require(
      try JSONSerialization.jsonObject(with: JSONEncoder().encode(routine)) as? [String: Any])
    object["lastSuccessfulRunAt"] = nil
    object["consecutiveFailures"] = nil
    object["stalledReason"] = nil
    let decoded = try JSONDecoder().decode(
      Routine.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(decoded.consecutiveFailures == nil)
    #expect(decoded.health.status == .paused)
  }

  // MARK: Smart defaults and source labels

  @Test func newAutomationsGetEnoughAccessButNeverFullAccess() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "otto-trust-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let services = ApplicationServices(store: CanvasStore(), workspacePath: root.path)
    let shell = Routine(
      name: "Builder", instruction: "Run the command `swift build` and tell me if it fails.",
      trigger: .schedule(cron: nil, intervalSeconds: 3_600),
      target: .spawnProvider(provider: "Claude Code"))
    let unset: (AgentProvider) -> String? = { _ in nil }
    #expect(
      services.defaultRoutinePermissionMode(for: shell, providerDefault: unset)
        == "workspaceWrite")
    #expect(
      services.defaultRoutinePermissionMode(for: shell, providerDefault: { _ in "unrestricted" })
        == "workspaceWrite", "Never more than workspace access")
    #expect(
      services.defaultRoutinePermissionMode(for: shell, providerDefault: { _ in "readOnly" })
        == nil, "A read-only provider default is respected")
    let reading = Routine(
      name: "Reader", instruction: "Summarise the news.",
      trigger: .schedule(cron: nil, intervalSeconds: 3_600),
      target: .spawnProvider(provider: "Claude Code"))
    #expect(services.defaultRoutinePermissionMode(for: reading, providerDefault: unset) == nil)
    var chosen = shell
    chosen.permissionMode = "readOnly"
    #expect(
      services.defaultRoutinePermissionMode(for: chosen) == "readOnly",
      "A choice the creator made is kept")

    // A read-only bot keeps its automations read only; the preflight explains instead.
    let bot = try services.createBot(BotCreationRequest(name: "Quiet", responsibility: "Read"))
    var profile = try #require(services.agentProfiles.profile(id: bot.id))
    profile.permissionMode = "readOnly"
    _ = try services.agentProfiles.save(profile)
    var botRoutine = shell
    botRoutine.target = .spawnProfile(profileID: bot.id)
    #expect(services.defaultRoutinePermissionMode(for: botRoutine) == nil)
  }

  @Test func approvalCardsNameTheAutomationAskingForThem() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "otto-trust-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let services = ApplicationServices(store: CanvasStore(), workspacePath: root.path)
    let routine = try services.routines.save(
      Routine(
        name: "Nightly sync", instruction: "Summarise.",
        trigger: .schedule(cron: nil, intervalSeconds: 3_600),
        target: .spawnProvider(provider: "Claude Code")))
    let node = try #require(
      services.store.dispatch(.createNode(kind: .agent, at: WorldPoint(x: 0, y: 0)))
        .affectedNodeIDs.first)
    #expect(services.approvalSourceKey(for: node) == "node:\(node.uuidString)")
    services.office.setSession(node, path: OfficeStore.automationRunKey(routine.id))
    #expect(services.approvalSourceLabel(for: node) == "Automation “Nightly sync”")
    #expect(services.approvalSourceKey(for: node) == "routine:\(routine.id.uuidString)")

    services.queueAttention(
      nodeID: node, canvasID: services.store.activeCanvas.id, state: .waitingPermission,
      reason: "Bash: git push")
    let item = try #require(services.attentionItems.first { $0.nodeID == node })
    #expect(item.source == "Automation “Nightly sync”")
    #expect(item.labelledReason == "Automation “Nightly sync”: Bash: git push")
  }

  // MARK: Relay throttle

  @Test func throttleDropsDuplicatesAndCapsARunawayAutomation() {
    var throttle = ApprovalRelayThrottle()
    let start = Date(timeIntervalSince1970: 10_000)
    let routine = "routine:\(UUID().uuidString)"
    #expect(
      throttle.decide(sourceKey: routine, reason: "Bash: x", openReasons: [], now: start) == .send)
    // The same request while the earlier one is still open is not sent again.
    #expect(
      throttle.decide(
        sourceKey: routine, reason: "Bash: x", openReasons: ["Bash: x"], now: start)
        == .duplicate)
    #expect(
      throttle.decide(sourceKey: routine, reason: "Bash: y", openReasons: [], now: start) == .send)
    #expect(
      throttle.decide(sourceKey: routine, reason: "Bash: z", openReasons: [], now: start) == .send)
    // Fourth within the window: held, with one notice, then silence.
    #expect(
      throttle.decide(sourceKey: routine, reason: "Bash: w", openReasons: [], now: start)
        == .throttled(notify: true))
    var held = 0
    for index in 0..<50 {
      if throttle.decide(
        sourceKey: routine, reason: "Bash: \(index)", openReasons: [],
        now: start.addingTimeInterval(Double(index)))
        == .throttled(notify: false)
      {
        held += 1
      }
    }
    #expect(held == 50, "Fifty more requests send nothing")
    // Other sources are unaffected, and the window ends.
    #expect(
      throttle.decide(sourceKey: "node:a", reason: "Bash: x", openReasons: [], now: start)
        == .send)
    #expect(
      throttle.decide(
        sourceKey: routine, reason: "Bash: later", openReasons: [],
        now: start.addingTimeInterval(31 * 60)) == .send)
  }

  // MARK: Harness

  @MainActor private final class Harness {
    let root: URL
    let store: RoutineStore
    let bus = OttoEventBus()
    var started: [UUID] = []
    var waits: [UUID: RoutinePermissionWait] = [:]
    var stalled: [UUID] = []
    var engine: RoutineEngine!

    init() {
      root = FileManager.default.temporaryDirectory.appending(path: "otto-trust-\(UUID())")
      store = RoutineStore(workspacePath: root.path)
      engine = RoutineEngine(
        store: store, eventBus: bus, tickSeconds: 3_600,
        executor: { [unowned self] _, _ in
          let node = UUID()
          self.started.append(node)
          return node
        },
        resultProvider: { _ in "Done." },
        deliveryHandler: { _, _, _ in },
        retryDelaySeconds: 3_600,
        permissionWaitProbe: { [unowned self] node in self.waits[node] },
        stallHandler: { [unowned self] _, node, _ in self.stalled.append(node) },
        permissionWaitLimitSeconds: 15 * 60)
      engine.start()
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func summary(name: String) -> Routine {
      Routine(
        name: name, instruction: "Summarise the inbox.",
        trigger: .schedule(cron: nil, intervalSeconds: 3_600),
        target: .spawnProvider(provider: "Claude Code"), enabled: true,
        permissionMode: "readOnly")
    }

    /// Ends the latest run and waits for the engine to record it.
    func finish(failed: Bool) async throws {
      let node = try #require(started.last)
      let before = store.runsRevision
      // The engine subscribes to the event bus on its own task; let it get there first.
      try await Task.sleep(for: .milliseconds(100))
      bus.publish(OttoEvent(type: failed ? .agentRunFailed : .agentRunCompleted, nodeID: node))
      let deadline = ContinuousClock.now + .seconds(5)
      while store.runsRevision == before, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
      }
    }
  }
}
