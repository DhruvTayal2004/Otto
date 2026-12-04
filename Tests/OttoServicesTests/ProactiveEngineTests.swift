import Foundation
import OttoModels
import OttoTools
import Testing

@testable import OttoServices

/// Canned command output keyed by the joined argument list.
private actor FakeRunner: ProactiveCommandRunning {
  var responses: [String: ProactiveCommandResult] = [:]
  private(set) var calls: [[String]] = []

  func set(_ arguments: [String], _ result: ProactiveCommandResult) {
    responses[arguments.joined(separator: " ")] = result
  }

  func run(_ arguments: [String], currentDirectory: String?, timeout: TimeInterval) async throws
    -> ProactiveCommandResult
  {
    calls.append(arguments)
    guard let result = responses[arguments.joined(separator: " ")] else {
      return ProactiveCommandResult(exitCode: 1, stdout: "", stderr: "unexpected command")
    }
    return result
  }
}

private actor CardBox {
  var card: HomeCard?
  init(_ card: HomeCard?) { self.card = card }
  func set(_ card: HomeCard?) { self.card = card }
}

private actor SignalSink {
  var batches: [[ProactiveSignal]] = []
  func add(_ signals: [ProactiveSignal]) { batches.append(signals) }
}

@Suite("Proactive engine")
struct ProactiveEngineTests {
  private func root() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "proactive-\(UUID())")
  }

  private let base = Date(timeIntervalSince1970: 1_790_000_000)

  private func suggestion(
    _ title: String, source: String = "GitHub · acme/api",
    kind: ProactiveWatcherKind? = .githubRepo,
    fingerprint: String? = nil, urgency: ProactiveUrgency = .normal, at: Date
  ) -> ProactiveSuggestion {
    ProactiveSuggestion(
      title: title, reason: "Because.", source: source, watcherKind: kind,
      signalFingerprint: fingerprint, urgency: urgency,
      proposedAction: .runPrompt(agent: nil, prompt: "Look at \(title)"), createdAt: at)
  }

  // MARK: Suggestion store

  @Test("Same fingerprint or title within the cooldown is a duplicate; after it, it is new")
  func dedupeAndCooldown() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ProactiveSuggestionStore(workspacePath: root.path, cooldown: 3600)

    let first = try await store.propose(
      suggestion("New issue #42", fingerprint: "gh:42", at: base), now: base)
    guard case .admitted(let admitted) = first else {
      Issue.record("expected admission")
      return
    }
    let sameSignal = try await store.propose(
      suggestion("Different words", fingerprint: "gh:42", at: base),
      now: base.addingTimeInterval(60))
    #expect(sameSignal == .duplicate(existingID: admitted.id))
    let sameTitle = try await store.propose(
      suggestion("  new ISSUE   #42!", at: base), now: base.addingTimeInterval(120))
    #expect(sameTitle == .duplicate(existingID: admitted.id))

    let later = base.addingTimeInterval(3601)
    let afterCooldown = try await store.propose(
      suggestion("New issue #42", fingerprint: "gh:42", at: later), now: later)
    guard case .admitted = afterCooldown else {
      Issue.record("expected admission after the cooldown")
      return
    }
    #expect(await store.pendingSuggestions(now: later).count == 2)
    await #expect(throws: ProactiveSuggestionStore.StoreError.emptyTitle) {
      try await store.propose(self.suggestion("   ", at: later), now: later)
    }
  }

  @Test("Not useful writes a rule that blocks matching suggestions and lets others through")
  func suppressionLearning() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ProactiveSuggestionStore(workspacePath: root.path)
    guard
      case .admitted(let noisy) = try await store.propose(
        suggestion("3 new issues", at: base), now: base)
    else {
      Issue.record("expected admission")
      return
    }
    let rule = try #require(try await store.dismiss(id: noisy.id, suppressSimilar: true, now: base))
    #expect(rule.source == "GitHub · acme/api")
    #expect(rule.watcherKind == .githubRepo)
    #expect(await store.suggestion(id: noisy.id)?.status == .dismissed)

    let blocked = try await store.propose(suggestion("A brand new PR", at: base), now: base)
    #expect(blocked == .suppressed(ruleID: rule.id))
    let otherRepo = try await store.propose(
      suggestion("A brand new PR", source: "GitHub · acme/web", at: base), now: base)
    guard case .admitted = otherRepo else {
      Issue.record("a different source should still be admitted")
      return
    }
    let otherKind = try await store.propose(
      suggestion("Followers rose", kind: .homeCardDelta, at: base), now: base)
    guard case .admitted = otherKind else {
      Issue.record("a different watcher kind should still be admitted")
      return
    }

    // A plain dismissal learns nothing.
    guard
      case .admitted(let plain) = try await store.propose(
        suggestion("Weekly numbers", source: "Home · KPIs", kind: .homeCardDelta, at: base),
        now: base)
    else {
      Issue.record("expected admission")
      return
    }
    #expect(try await store.dismiss(id: plain.id, suppressSimilar: false, now: base) == nil)
    #expect(await store.suppressionRules.count == 1)

    // Keyword rules only block suggestions mentioning the keyword.
    guard
      case .admitted(let deps) = try await store.propose(
        suggestion("Dependabot bump lodash", source: "GitHub · acme/web", at: base), now: base)
    else {
      Issue.record("expected admission")
      return
    }
    try await store.dismiss(id: deps.id, suppressSimilar: true, keyword: "dependabot", now: base)
    if case .admitted = try await store.propose(
      suggestion("Dependabot bump react", source: "GitHub · acme/web", at: base), now: base)
    {
      Issue.record("keyword rule should block")
    }
    guard
      case .admitted = try await store.propose(
        suggestion("Crash on launch", source: "GitHub · acme/web", at: base), now: base)
    else {
      Issue.record("keyword rule should not block unrelated titles")
      return
    }
  }

  @Test("Quiet hours hold normal pushes and let urgent ones through when allowed")
  func quietHours() async throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
    func at(_ hour: Int) -> Date {
      calendar.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: hour))!
    }
    let policy = QuietHoursPolicy(enabled: true, startHour: 22, endHour: 7, allowUrgentBypass: true)
    #expect(policy.isQuiet(at: at(23), calendar: calendar))
    #expect(policy.isQuiet(at: at(3), calendar: calendar))
    #expect(!policy.isQuiet(at: at(7), calendar: calendar))
    #expect(!policy.isQuiet(at: at(14), calendar: calendar))

    let should = ProactiveSuggestionStore.shouldDeliverPushNow
    #expect(!should(.normal, policy, at(23), calendar))
    #expect(!should(.low, policy, at(2), calendar))
    #expect(should(.urgent, policy, at(23), calendar))
    #expect(should(.normal, policy, at(9), calendar))
    let strict = QuietHoursPolicy(startHour: 22, endHour: 7, allowUrgentBypass: false)
    #expect(!should(.urgent, strict, at(23), calendar))
    #expect(should(.normal, .off, at(23), calendar))
    let daytime = QuietHoursPolicy(startHour: 9, endHour: 17)
    #expect(daytime.isQuiet(at: at(12), calendar: calendar))
    #expect(!daytime.isQuiet(at: at(18), calendar: calendar))

    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ProactiveSuggestionStore(workspacePath: root.path)
    try await store.propose(suggestion("Normal thing", at: at(22)), now: at(22))
    try await store.propose(
      suggestion("Prod is down", source: "Monitor", urgency: .urgent, at: at(22)), now: at(22))
    let pushable = await store.pushableSuggestions(policy: policy, now: at(23), calendar: calendar)
    #expect(pushable.map(\.title) == ["Prod is down"])
    #expect(await store.pendingSuggestions(now: at(23)).first?.urgency == .urgent)
  }

  @Test("Promotion marks the suggestion and returns a routine blueprint")
  func promotion() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ProactiveSuggestionStore(workspacePath: root.path)
    guard
      case .admitted(let prompt) = try await store.propose(
        ProactiveSuggestion(
          title: "Triage new issues", reason: "Three arrived.", source: "GitHub · acme/api",
          proposedAction: .runPrompt(agent: "Coda", prompt: "Triage acme/api issues"),
          createdAt: base),
        now: base)
    else {
      Issue.record("expected admission")
      return
    }
    let blueprint = try await store.promoteToRoutineBlueprint(id: prompt.id, now: base)
    #expect(
      blueprint
        == ProactiveRoutineBlueprint(
          name: "Triage new issues", cron: ProactiveRoutineBlueprint.defaultCron,
          prompt: "Triage acme/api issues", agent: "Coda", sourceSuggestionID: prompt.id))
    #expect(await store.suggestion(id: prompt.id)?.status == .promoted)
    await #expect(throws: ProactiveSuggestionStore.StoreError.notPending) {
      try await store.promoteToRoutineBlueprint(id: prompt.id, now: self.base)
    }

    guard
      case .admitted(let routine) = try await store.propose(
        ProactiveSuggestion(
          title: "Watch signups", reason: "Signups dipped.", source: "Home",
          proposedAction: .createRoutine(
            name: "Signup check", cron: "0 8 * * *", prompt: "Check signups"),
          createdAt: base), now: base)
    else {
      Issue.record("expected admission")
      return
    }
    let custom = try await store.promoteToRoutineBlueprint(id: routine.id, now: base)
    #expect(custom.cron == "0 8 * * *")
    #expect(custom.name == "Signup check")
  }

  @Test("Expired suggestions leave the pending list and are pruned")
  func expiry() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ProactiveSuggestionStore(workspacePath: root.path, retention: 86_400)
    var short = suggestion("Short lived", at: base)
    short.expiresAt = base.addingTimeInterval(60)
    try await store.propose(short, now: base)
    try await store.propose(suggestion("Long lived", at: base), now: base)
    let later = base.addingTimeInterval(120)
    #expect(await store.pendingSuggestions(now: later).map(\.title) == ["Long lived"])
    #expect(try await store.pruneExpired(now: later) == 1)
    #expect(await store.suggestions.first { $0.title == "Short lived" }?.status == .expired)
    #expect(try await store.pruneExpired(now: later.addingTimeInterval(86_401)) == 1)
    #expect(await store.suggestions.map(\.title) == ["Long lived"])
  }

  @Test("Suggestions, rules and watchers survive a reload")
  func persistence() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ProactiveSuggestionStore(workspacePath: root.path)
    guard
      case .admitted(let first) = try await store.propose(
        suggestion("Noisy", at: base), now: base)
    else {
      Issue.record("expected admission")
      return
    }
    try await store.dismiss(id: first.id, suppressSimilar: true, now: base)
    try await store.propose(
      ProactiveSuggestion(
        title: "Open the dashboard", reason: "It moved.", source: "Home",
        proposedAction: .openURL("https://example.com"), createdAt: base), now: base)

    let reloaded = ProactiveSuggestionStore(workspacePath: root.path)
    #expect(await reloaded.suggestions == store.suggestions)
    #expect(await reloaded.suppressionRules.count == 1)
    #expect(await reloaded.persistenceError == nil)
    #expect(
      FileManager.default.fileExists(
        atPath: root.appending(path: ".otto/proactive/suggestions.json").path))
    // The learned rule still applies after reload.
    if case .admitted = try await reloaded.propose(suggestion("Noisy again", at: base), now: base) {
      Issue.record("rule should survive reload")
    }

    let watchers = ProactiveWatcherStore(workspacePath: root.path)
    let watcher = try await watchers.add(
      ProactiveWatcher(
        name: "Repo", kind: .githubRepo, config: .init(target: "acme/api"),
        checkpoint: ["max.issue": "7"], createdAt: base))
    let reloadedWatchers = ProactiveWatcherStore(workspacePath: root.path)
    #expect(await reloadedWatchers.watchers == [watcher])
  }

  // MARK: Watchers

  @Test("GitHub: first poll baselines, a new issue is raised once, unchanged polls are silent")
  func githubWatcher() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let runner = FakeRunner()
    let issues = [
      "gh", "issue", "list", "--repo", "acme/api", "--state", "open", "--limit", "30", "--json",
      "number,title,url",
    ]
    var prs = issues
    prs[1] = "pr"
    await runner.set(
      issues,
      .init(
        exitCode: 0,
        stdout: #"[{"number":40,"title":"Old","url":"https://github.com/acme/api/issues/40"}]"#))
    await runner.set(prs, .init(exitCode: 0, stdout: "[]"))

    let store = ProactiveWatcherStore(workspacePath: root.path)
    let sink = SignalSink()
    let engine = ProactiveWatcherEngine(
      store: store, checkers: [GitHubRepoWatcherChecker(runner: runner)],
      onSignals: { await sink.add($0) })
    let watcher = try await store.add(
      ProactiveWatcher(
        name: "API", kind: .githubRepo, intervalSeconds: 300, config: .init(target: "acme/api"),
        createdAt: base))

    #expect(try await engine.runWatcher(id: watcher.id, now: base).isEmpty)
    #expect(await store.watcher(id: watcher.id)?.checkpoint["max.issue"] == "40")

    await runner.set(
      issues,
      .init(
        exitCode: 0,
        stdout:
          #"[{"number":42,"title":"Crash on save","url":"https://github.com/acme/api/issues/42"},{"number":40,"title":"Old","url":null}]"#
      ))
    let raised = try await engine.runWatcher(id: watcher.id, now: base.addingTimeInterval(300))
    #expect(raised.count == 1)
    #expect(raised.first?.fingerprint == "github:acme/api:issue:42")
    #expect(raised.first?.url == "https://github.com/acme/api/issues/42")
    #expect(raised.first?.metadata["watcher"] == "API")
    #expect(await sink.batches.count == 1)

    #expect(try await engine.runWatcher(id: watcher.id, now: base.addingTimeInterval(600)).isEmpty)
    #expect(await sink.batches.count == 1)

    // Not due yet: runDueWatchers skips it without calling gh.
    let callsBefore = await runner.calls.count
    #expect(await engine.runDueWatchers(now: base.addingTimeInterval(700)).isEmpty)
    #expect(await runner.calls.count == callsBefore)

    // Failures are recorded and back the watcher off instead of throwing.
    await runner.set(issues, .init(exitCode: 1, stdout: "", stderr: "HTTP 502"))
    #expect(try await engine.runWatcher(id: watcher.id, now: base.addingTimeInterval(900)).isEmpty)
    let failed = try #require(await store.watcher(id: watcher.id))
    #expect(failed.consecutiveErrors == 1)
    #expect(failed.lastError?.contains("HTTP 502") == true)
    #expect(!failed.isDue(at: base.addingTimeInterval(900 + 400)))
    #expect(failed.isDue(at: base.addingTimeInterval(900 + 600)))
  }

  @Test("Git: unpushed commits past the threshold are raised once and again after clearing")
  func gitWatcher() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let runner = FakeRunner()
    let path = "/tmp/acme"
    let status = ["git", "--no-optional-locks", "-C", path, "status", "--porcelain"]
    let ahead = ["git", "-C", path, "rev-list", "--count", "@{upstream}..HEAD"]
    await runner.set(status, .init(exitCode: 0, stdout: " M a.swift\n"))
    await runner.set(ahead, .init(exitCode: 0, stdout: "0\n"))

    let store = ProactiveWatcherStore(workspacePath: root.path)
    let engine = ProactiveWatcherEngine(
      store: store, checkers: [GitWorkspaceWatcherChecker(runner: runner)])
    let watcher = try await store.add(
      ProactiveWatcher(
        name: "Acme", kind: .gitWorkspace,
        config: .init(target: path, dirtyFileThreshold: 3, unpushedCommitThreshold: 2),
        createdAt: base))

    #expect(try await engine.runWatcher(id: watcher.id, now: base).isEmpty)

    await runner.set(ahead, .init(exitCode: 0, stdout: "3\n"))
    let raised = try await engine.runWatcher(id: watcher.id, now: base.addingTimeInterval(60))
    #expect(raised.map(\.title) == ["3 unpushed commits in acme"])
    #expect(raised.first?.metadata[ProactiveSignal.promptKey]?.contains("Do not push") == true)
    let stored = try #require(await store.watcher(id: watcher.id))
    #expect(stored.lastSignalFingerprint != nil)
    #expect(stored.activeFingerprints == ["git:/tmp/acme:unpushed"])

    // Still unpushed: nothing new.
    await runner.set(ahead, .init(exitCode: 0, stdout: "4\n"))
    #expect(try await engine.runWatcher(id: watcher.id, now: base.addingTimeInterval(120)).isEmpty)

    // Dirty files cross the threshold: only that new condition is raised.
    await runner.set(status, .init(exitCode: 0, stdout: " M a\n M b\n?? c\n"))
    let dirty = try await engine.runWatcher(id: watcher.id, now: base.addingTimeInterval(180))
    #expect(dirty.map(\.fingerprint) == ["git:/tmp/acme:dirty"])

    // Everything pushed and committed clears the state; a later recurrence is raised again.
    await runner.set(status, .init(exitCode: 0, stdout: ""))
    await runner.set(ahead, .init(exitCode: 0, stdout: "0\n"))
    #expect(try await engine.runWatcher(id: watcher.id, now: base.addingTimeInterval(240)).isEmpty)
    #expect(await store.watcher(id: watcher.id)?.lastSignalFingerprint == nil)
    await runner.set(ahead, .init(exitCode: 0, stdout: "2\n"))
    #expect(
      try await engine.runWatcher(id: watcher.id, now: base.addingTimeInterval(300)).count == 1)
  }

  @Test("Home card: a 20%+ drop is raised once; small moves and unchanged polls are silent")
  func homeCardWatcher() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let cardID = UUID()
    func card(_ signups: String, _ visits: String, updated: Date) -> HomeCard {
      HomeCard(
        id: cardID, title: "KPIs", style: .metrics,
        rows: [
          HomeCardRow(label: "Signups", value: signups),
          HomeCardRow(label: "Visits", value: visits),
          HomeCardRow(label: "Note", value: "n/a"),
        ], updatedAt: updated)
    }
    let box = CardBox(card("1,000", "5k", updated: base))
    let store = ProactiveWatcherStore(workspacePath: root.path)
    let engine = ProactiveWatcherEngine(
      store: store, checkers: [HomeCardDeltaWatcherChecker { _ in await box.card }])
    let watcher = try await store.add(
      ProactiveWatcher(
        name: "KPIs", kind: .homeCardDelta, config: .init(target: "KPIs", staleAfterHours: 24),
        createdAt: base))

    #expect(try await engine.runWatcher(id: watcher.id, now: base).isEmpty)
    #expect(try await engine.runWatcher(id: watcher.id, now: base.addingTimeInterval(60)).isEmpty)

    await box.set(card("750", "5.5k", updated: base.addingTimeInterval(3600)))
    let raised = try await engine.runWatcher(id: watcher.id, now: base.addingTimeInterval(3700))
    #expect(raised.map(\.title) == ["Signups dropped 25% on KPIs"])
    #expect(raised.first?.metadata["previous"] == "1000")
    #expect(raised.first?.urgency == .normal)

    #expect(try await engine.runWatcher(id: watcher.id, now: base.addingTimeInterval(3800)).isEmpty)

    // A collapse is urgent.
    await box.set(card("300", "5.5k", updated: base.addingTimeInterval(7200)))
    let crash = try await engine.runWatcher(id: watcher.id, now: base.addingTimeInterval(7300))
    #expect(crash.first?.urgency == .urgent)

    // Stale after 24h: raised once while it stays stale.
    let stale = try await engine.runWatcher(
      id: watcher.id, now: base.addingTimeInterval(7200 + 90_000))
    #expect(stale.map(\.title) == ["KPIs has not updated in a while"])
    #expect(
      try await engine.runWatcher(id: watcher.id, now: base.addingTimeInterval(7200 + 95_000))
        .isEmpty)

    // A missing card is an error on the watcher, not a crash.
    await box.set(nil)
    #expect(
      try await engine.runWatcher(id: watcher.id, now: base.addingTimeInterval(200_000)).isEmpty)
    #expect(await store.watcher(id: watcher.id)?.lastError?.contains("no longer exists") == true)
  }

  @Test("Wake: 45 minutes away offers a catch-up once; a short break does not")
  func wakeWatcher() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ProactiveWatcherStore(workspacePath: root.path)
    let sink = SignalSink()
    let engine = ProactiveWatcherEngine(
      store: store, checkers: [MacWakeWatcherChecker()], onSignals: { await sink.add($0) })
    let watcher = try await store.add(
      ProactiveWatcher(name: "Welcome back", kind: .macWake, createdAt: base))

    // Wake watchers never poll.
    #expect(await engine.runDueWatchers(now: base).isEmpty)
    #expect(await store.watcher(id: watcher.id)?.lastCheckedAt == nil)

    let back = base.addingTimeInterval(45 * 60)
    let raised = await engine.recordReturn(awaySince: base, returnedAt: back)
    #expect(raised.map(\.title) == ["Welcome back"])
    #expect(raised.first?.summary.contains("45 minutes") == true)
    #expect(raised.first?.urgency == .low)
    #expect(try await engine.runWatcher(id: watcher.id, now: back.addingTimeInterval(30)).isEmpty)

    let shortBreak = back.addingTimeInterval(3600)
    #expect(
      await engine.recordReturn(
        awaySince: shortBreak, returnedAt: shortBreak.addingTimeInterval(600)
      )
      .isEmpty)
    #expect(await sink.batches.count == 1)
  }

  @Test("Signals become suggestions that dedupe across repeated detections")
  func signalRouting() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let suggestions = ProactiveSuggestionStore(workspacePath: root.path)
    let signal = ProactiveSignal(
      watcherID: UUID(), kind: .githubRepo, title: "New issue on acme/api: Crash",
      summary: "#42 was opened.", fingerprint: "github:acme/api:issue:42", detectedAt: base,
      metadata: ["source": "GitHub · acme/api"], url: "https://github.com/acme/api/issues/42")
    let made = ProactiveSuggestion(signal: signal, source: "GitHub · acme/api")
    #expect(made.proposedAction == .openURL("https://github.com/acme/api/issues/42"))
    #expect(made.watcherKind == .githubRepo)
    #expect(made.expiresAt == base.addingTimeInterval(3 * 86_400))
    guard case .admitted = try await suggestions.propose(made, now: base) else {
      Issue.record("expected admission")
      return
    }
    let again = ProactiveSuggestion(signal: signal, source: "GitHub · acme/api")
    guard case .duplicate = try await suggestions.propose(again, now: base.addingTimeInterval(60))
    else {
      Issue.record("expected a duplicate")
      return
    }

    var prompted = signal
    prompted.metadata[ProactiveSignal.promptKey] = "Triage it"
    #expect(
      ProactiveSuggestion(signal: prompted, source: "x").proposedAction
        == .runPrompt(agent: nil, prompt: "Triage it"))
  }

  @Test("The process runner captures output and enforces its timeout")
  func processRunner() async throws {
    let runner = ProcessCommandRunner()
    let echo = try await runner.run(["echo", "hello"], currentDirectory: nil, timeout: 10)
    #expect(echo.exitCode == 0)
    #expect(echo.stdout == "hello\n")
    let failing = try await runner.run(["false"], currentDirectory: nil, timeout: 10)
    #expect(failing.exitCode != 0)
    let started = Date()
    await #expect(throws: ProactiveCheckError.self) {
      try await runner.run(["sleep", "5"], currentDirectory: nil, timeout: 0.3)
    }
    #expect(Date().timeIntervalSince(started) < 4)
  }

  @Test("Tool input validation builds suggestions and watchers or explains what is wrong")
  func toolSupport() throws {
    let suggestion = try ProactiveToolSupport.suggestion(
      from: ProactiveProposeInput(
        title: "Reply to Jo", reason: "Jo is waiting.", urgency: "URGENT",
        actionPrompt: "Draft a reply to Jo", agent: " "),
      defaultSource: "Coda", now: base)
    #expect(suggestion.source == "Coda")
    #expect(suggestion.urgency == .urgent)
    #expect(suggestion.proposedAction == .runPrompt(agent: nil, prompt: "Draft a reply to Jo"))
    #expect(suggestion.expiresAt == base.addingTimeInterval(72 * 3600))
    #expect(throws: ToolRegistryError.self) {
      try ProactiveToolSupport.suggestion(
        from: ProactiveProposeInput(title: "x", reason: "y", url: "http://insecure"),
        defaultSource: "a", now: self.base)
    }
    #expect(throws: ToolRegistryError.self) {
      try ProactiveToolSupport.suggestion(
        from: ProactiveProposeInput(title: "x", reason: "y", urgency: "asap", actionPrompt: "p"),
        defaultSource: "a", now: self.base)
    }

    let repo = try ProactiveToolSupport.watcher(
      from: ProactiveCreateWatcherInput(
        name: "API", kind: "github", target: "acme/api", intervalMinutes: 1),
      now: base)
    #expect(repo.kind == .githubRepo)
    #expect(repo.intervalSeconds == 300)
    #expect(throws: ToolRegistryError.self) {
      try ProactiveToolSupport.watcher(
        from: ProactiveCreateWatcherInput(name: "Bad", kind: "githubRepo", target: "--help/x"),
        now: self.base)
    }
    #expect(throws: ToolRegistryError.self) {
      try ProactiveToolSupport.watcher(
        from: ProactiveCreateWatcherInput(name: "Cal", kind: "calendarUpcoming"), now: self.base)
    }
    let home = try ProactiveToolSupport.watcher(
      from: ProactiveCreateWatcherInput(
        name: "KPIs", kind: "homeCardDelta", target: "KPIs", thresholdPercent: 30),
      now: base)
    #expect(home.config.thresholdPercent == 30)
    let git = try ProactiveToolSupport.watcher(
      from: ProactiveCreateWatcherInput(
        name: "Tmp", kind: "git", target: FileManager.default.temporaryDirectory.path),
      now: base)
    #expect(git.kind == .gitWorkspace)
  }
}
