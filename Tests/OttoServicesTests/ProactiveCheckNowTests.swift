import Foundation
import OttoCore
import OttoModels
import Testing

@testable import OttoServices

// "Check now" must actually read every enabled source, wait for a background tick in flight,
// respect pause, and report what it checked and what failed.

/// Reads succeed with `items`, except connectors listed in `failing`, which throw. With
/// `holdFirstRead`, the first read waits until `release()` so a tick can be held in flight.
private actor ScriptedReader: ProactiveConnectorReader {
  let descriptors: [ProactiveConnectorDescriptor]
  var items: [ProactiveConnectorItem] = []
  var failing: Set<String> = []
  private(set) var reads: [String] = []
  private var holdFirstRead: Bool
  private var held: CheckedContinuation<Void, Never>?

  init(_ descriptors: [ProactiveConnectorDescriptor], holdFirstRead: Bool = false) {
    self.descriptors = descriptors
    self.holdFirstRead = holdFirstRead
  }

  func set(items: [ProactiveConnectorItem]) { self.items = items }
  func set(failing: Set<String>) { self.failing = failing }
  var isHolding: Bool { held != nil }

  func release() {
    held?.resume()
    held = nil
  }

  func connectors() async -> [ProactiveConnectorDescriptor] { descriptors }

  func read(connectorID: String, tool: String, arguments: [String: String]) async throws
    -> [ProactiveConnectorItem]
  {
    reads.append(connectorID)
    if holdFirstRead {
      holdFirstRead = false
      await withCheckedContinuation { held = $0 }
    }
    if failing.contains(connectorID) { throw ProactiveCheckError("Sign-in expired") }
    return items
  }
}

private struct NoGit: ProactiveGitInspecting {
  func isGitRepository(_ path: String) async -> Bool { false }
  func githubSlug(_ path: String) async -> String? { nil }
}

/// A checker for GitHub watchers that throws for the target "acme/broken".
private struct ScriptedChecker: ProactiveWatcherChecker {
  let kind = ProactiveWatcherKind.githubRepo
  func check(_ watcher: ProactiveWatcher, now: Date) async throws -> ProactiveCheckResult {
    if watcher.config.target == "acme/broken" { throw ProactiveCheckError("gh: not found") }
    return ProactiveCheckResult(signals: [], checkpoint: watcher.checkpoint)
  }
}

private final class MutableClock: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Date
  init(_ value: Date) { self.value = value }
  var now: Date {
    get { lock.withLock { value } }
    set { lock.withLock { value = newValue } }
  }
}

private let noon: Date = {
  var calendar = Calendar(identifier: .gregorian)
  calendar.timeZone = TimeZone(identifier: "UTC")!
  return calendar.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 12))!
}()

private let gmail = ProactiveConnectorDescriptor(
  id: "gmail:1111", name: "Gmail", kind: "gmail", pollable: true, defaultTool: "gmail.search",
  defaultArguments: ["query": "is:unread"])
private let outlook = ProactiveConnectorDescriptor(
  id: "outlook:2222", name: "Outlook", kind: "outlook", pollable: true,
  defaultTool: "outlook.search", defaultArguments: ["query": "is:unread"])

@MainActor
private func makeServices(reader: ScriptedReader, clock: MutableClock) -> (
  ApplicationServices, URL
) {
  let root = FileManager.default.temporaryDirectory.appending(path: "check-now-\(UUID())")
  try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  let services = ApplicationServices(store: CanvasStore(), workspacePath: root.path)
  services.proactive.mcpConfigPaths = ProactiveMCPConfigPaths()
  services.proactive.gitInspector = NoGit()
  services.proactive.connectorReader = reader
  services.proactive.clock = { clock.now }
  services.homeNewUpdates.clock = { clock.now }
  return (services, root)
}

@Suite("Proactive engine: watcher run summary")
struct ProactiveWatcherRunSummaryTests {
  @Test("Counts checked and failed watchers, records the error, and forceAll ignores intervals")
  func countsAndForce() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "run-summary-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ProactiveWatcherStore(workspacePath: root.path)
    let active = MutableClock(.distantPast)
    let engine = ProactiveWatcherEngine(
      store: store, checkers: [ScriptedChecker()],
      activityGate: { @Sendable now in now >= active.now })
    let good = try await store.add(
      ProactiveWatcher(name: "API", kind: .githubRepo, config: .init(target: "acme/api")))
    let bad = try await store.add(
      ProactiveWatcher(name: "Broken", kind: .githubRepo, config: .init(target: "acme/broken")))
    _ = try await store.add(
      ProactiveWatcher(name: "Off", kind: .githubRepo, enabled: false, config: .init(target: "x/y"))
    )

    let first = await engine.runWatchersDetailed(now: noon)
    #expect(first.active)
    #expect(first.checkedCount == 2, "disabled watchers never run")
    #expect(first.failedCount == 1)
    let broken = try #require(await store.watcher(id: bad.id))
    #expect(broken.lastError == "gh: not found")
    #expect(broken.consecutiveErrors == 1)
    #expect(await store.watcher(id: good.id)?.lastError == nil)

    // One second later nothing is due: a scheduled tick reads nothing, a forced one reads all.
    let later = noon.addingTimeInterval(1)
    #expect(await engine.runDueWatchers(now: later).isEmpty)
    #expect(await engine.runWatchersDetailed(now: later).checkedCount == 0)
    let forced = await engine.runWatchersDetailed(now: later, forceAll: true)
    #expect(forced.checkedCount == 2)
    #expect(forced.failedCount == 1)
    #expect(await store.watcher(id: bad.id)?.consecutiveErrors == 2)

    // Switched off or paused: nothing runs, even when forced.
    active.now = .distantFuture
    let off = await engine.runWatchersDetailed(now: later, forceAll: true)
    #expect(off == ProactiveWatcherRunSummary(active: false))
  }
}

@Suite("Proactive runtime: Check now", .serialized)
@MainActor
struct ProactiveCheckNowRuntimeTests {
  @Test("Check now reads every enabled source even when they were checked a second ago")
  func checksAllWhenNotDue() async throws {
    let reader = ScriptedReader([gmail, outlook])
    await reader.set(failing: ["outlook:2222"])
    let clock = MutableClock(noon)
    let (services, root) = makeServices(reader: reader, clock: clock)
    defer { try? FileManager.default.removeItem(at: root) }
    let runtime = services.proactive
    _ = await runtime.reconcileAutoTap()

    let scheduled = await runtime.runCycle()
    #expect(scheduled.watchersChecked == 2)
    #expect(scheduled.watchersFailed == 1, "one succeeds, one throws")
    #expect(scheduled.checkedAt == noon)
    #expect(await reader.reads.count == 2)

    clock.now = noon.addingTimeInterval(1)
    #expect(await runtime.runCycle().watchersChecked == 0, "a background tick skips what isn't due")
    #expect(await reader.reads.count == 2)

    let report = await runtime.checkNow()
    #expect(report.active)
    #expect(report.watchersChecked == 2)
    #expect(report.watchersFailed == 1)
    #expect(report.checkedAt == noon.addingTimeInterval(1))
    #expect(await reader.reads.count == 4, "both sources were read again")
    #expect(runtime.lastCycle == report)
  }

  @Test("Check now waits for a background tick in flight instead of returning a stale cycle")
  func waitsForInFlightTick() async throws {
    let reader = ScriptedReader([gmail], holdFirstRead: true)
    let clock = MutableClock(noon)
    let (services, root) = makeServices(reader: reader, clock: clock)
    defer { try? FileManager.default.removeItem(at: root) }
    let runtime = services.proactive
    _ = await runtime.reconcileAutoTap()
    services.startProactiveBackground(interval: .seconds(3600))
    defer { services.stopProactiveBackground() }
    let scheduler = try #require(runtime.scheduler)

    let tick = Task { await scheduler.fire() }
    for _ in 0..<200 where !(await reader.isHolding) {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await reader.isHolding, "the background tick is in flight")

    clock.now = noon.addingTimeInterval(1)
    let check = Task { await runtime.checkNow() }
    try await Task.sleep(for: .milliseconds(150))
    #expect(await reader.reads.count == 1, "Check now waits; it does not overlap the tick")

    await reader.release()
    #expect(await tick.value)
    let report = await check.value
    #expect(report.active)
    #expect(report.watchersChecked == 1, "Check now ran its own forced cycle")
    #expect(report.checkedAt == noon.addingTimeInterval(1))
    #expect(await reader.reads.count == 2)
    #expect(await scheduler.skippedOverlaps == 0)
    #expect(await scheduler.isBusy == false)
  }

  @Test("Check now respects pause and the global switch")
  func respectsPause() async throws {
    let reader = ScriptedReader([gmail])
    let clock = MutableClock(noon)
    let (services, root) = makeServices(reader: reader, clock: clock)
    defer { try? FileManager.default.removeItem(at: root) }
    let runtime = services.proactive
    _ = await runtime.reconcileAutoTap()

    _ = try await services.pauseProactive(until: noon.addingTimeInterval(3600))
    let paused = await runtime.checkNow()
    #expect(paused.active == false)
    #expect(paused.watchersChecked == 0)

    _ = try await services.pauseProactive(until: nil)
    _ = try await services.setProactiveGlobalEnabled(false)
    let off = await runtime.checkNow()
    #expect(off.active == false)
    #expect(off.watchersChecked == 0)
    #expect(await reader.reads.isEmpty, "nothing was read while paused or off")
  }

  @Test("The scheduler's exclusive run waits for a tick and blocks the timer while it runs")
  func schedulerExclusive() async throws {
    actor Log {
      var entries: [String] = []
      func add(_ entry: String) { entries.append(entry) }
    }
    let log = Log()
    let scheduler = ProactiveScheduler(interval: .seconds(3600)) {
      await log.add("tick-start")
      try? await Task.sleep(for: .milliseconds(120))
      await log.add("tick-end")
    }
    let tick = Task { await scheduler.fire() }
    try await Task.sleep(for: .milliseconds(30))
    let manual = Task {
      await scheduler.runExclusive { () async -> Int in
        await log.add("manual")
        try? await Task.sleep(for: .milliseconds(300))
        return 7
      }
    }
    try await Task.sleep(for: .milliseconds(150))
    // The manual run holds the slot now, so a timer tick is skipped rather than overlapping.
    #expect(await scheduler.fire() == false)
    #expect(await tick.value)
    #expect(await manual.value == 7)
    #expect(await log.entries == ["tick-start", "tick-end", "manual"])
    #expect(await scheduler.isBusy == false)
    #expect(await scheduler.fire())
  }
}

@Suite("Home New updates: Check now summary", .serialized)
@MainActor
struct HomeNewUpdatesCheckNowTests {
  @Test("Check now keeps a summary for the Watching popover with checked, new and failed counts")
  func summaryPersists() async throws {
    let reader = ScriptedReader([gmail, outlook])
    await reader.set(failing: ["outlook:2222"])
    let clock = MutableClock(noon)
    let (services, root) = makeServices(reader: reader, clock: clock)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = services.homeNewUpdates
    _ = await services.proactive.reconcileAutoTap()
    _ = await services.proactive.runCycle()
    await model.refresh(includingSources: true)
    #expect(model.lastCheck == nil)

    await reader.set(items: [ProactiveConnectorItem(id: "b", title: "Contract signed")])
    clock.now = noon.addingTimeInterval(1)
    await model.checkNow()
    #expect(!model.checking)
    let check = try #require(model.lastCheck)
    #expect(check.outcome == .checked(sources: 2, new: 1, failed: 1))
    #expect(check.checkedAt == noon.addingTimeInterval(1))
    let message = check.message(
      timeZone: TimeZone(identifier: "UTC")!, locale: Locale(identifier: "en_GB"))
    #expect(message == "Checked 2 sources · 1 new · 12:00 · 1 couldn’t be read")
    #expect(check.needsAttention)
    #expect(
      model.feedback == HomeNewUpdatesFeedback("1 new update. 1 couldn’t be read.", tone: .done))
    #expect(model.suggestions.count == 1)

    // The source rows were refreshed with the new check time and the failure.
    let outlookRow = try #require(
      model.sources.first { $0.sourceKey == ProactiveSourceKey.connector("outlook:2222") })
    #expect(outlookRow.lastError != nil)
    #expect(outlookRow.lastCheckedAt == noon.addingTimeInterval(1))
    #expect(
      model.sources.first { $0.sourceKey == ProactiveSourceKey.connector("gmail:1111") }?
        .lastCheckedAt == noon.addingTimeInterval(1))

    // The summary stays put (it is not a fading toast) until the next check.
    model.feedback = nil
    #expect(model.lastCheck == check)
  }

  @Test("Paused, no sources and nothing-new checks say so plainly")
  func plainOutcomes() async throws {
    let reader = ScriptedReader([gmail])
    let clock = MutableClock(noon)
    let (services, root) = makeServices(reader: reader, clock: clock)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = services.homeNewUpdates
    _ = await services.proactive.reconcileAutoTap()
    await model.refresh(includingSources: true)

    await model.checkNow()
    #expect(model.lastCheck?.outcome == .checked(sources: 1, new: 0, failed: 0))
    #expect(model.lastCheck?.needsAttention == false)
    #expect(model.feedback == HomeNewUpdatesFeedback("Checked 1 source. Nothing new.", tone: .done))

    await model.togglePause()
    await model.checkNow()
    #expect(model.lastCheck?.outcome == .paused)
    #expect(model.lastCheck?.message() == "Watching is paused")
    #expect(model.feedback?.tone == .attention)
    await model.togglePause()

    await model.setSource(ProactiveSourceKey.connector("gmail:1111"), on: false)
    await model.checkNow()
    #expect(model.lastCheck?.outcome == .noSources)
    #expect(model.lastCheck?.message() == "No sources turned on to check")
    #expect(model.feedback?.tone == .attention, "never a misleading “Checked. Nothing new.”")

    #expect(HomeNewUpdates.checkingLine(sources: 4) == "Checking 4 sources…")
    #expect(HomeNewUpdates.checkingLine(sources: 1) == "Checking 1 source…")
  }
}
