import Foundation
import OttoCore
import OttoModels
import Testing

@testable import OttoServices

private actor StubConnectorReader: ProactiveConnectorReader {
  let descriptors: [ProactiveConnectorDescriptor]
  init(_ descriptors: [ProactiveConnectorDescriptor]) { self.descriptors = descriptors }
  func connectors() async -> [ProactiveConnectorDescriptor] { descriptors }
  func read(connectorID: String, tool: String, arguments: [String: String]) async throws
    -> [ProactiveConnectorItem]
  { [] }
}

private struct NoGit: ProactiveGitInspecting {
  func isGitRepository(_ path: String) async -> Bool { false }
  func githubSlug(_ path: String) async -> String? { nil }
}

private let morning: Date = {
  var calendar = Calendar(identifier: .gregorian)
  calendar.timeZone = TimeZone(identifier: "UTC")!
  return calendar.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 9))!
}()

private let gmail = ProactiveConnectorDescriptor(
  id: "gmail:1111", name: "Gmail", kind: "gmail", pollable: true, defaultTool: "gmail.search",
  defaultArguments: ["query": "is:unread"])
private let notionSSE = ProactiveConnectorDescriptor(
  id: "mcpServer:notion", name: "Notion", kind: "mcpServer", pollable: false,
  note: "SSE-only server; Otto can’t poll it yet")

private func suggestion(
  _ title: String, urgency: ProactiveUrgency = .normal,
  action: ProactiveAction = .runPrompt(agent: nil, prompt: "Draft a reply to Dana.")
) -> ProactiveSuggestion {
  ProactiveSuggestion(
    title: title, reason: "\(title) came in an hour ago.", source: "Gmail", urgency: urgency,
    proposedAction: action, createdAt: morning)
}

@Suite("Home New updates: merging, badges, header and sources")
struct HomeNewUpdatesProactiveMergeTests {
  @Test("Brief updates and suggestions merge without duplicates; urgency maps to NEEDS YOU / FYI")
  func mergeAndBadges() throws {
    let brief = [
      BriefItem(id: "b1", kind: .update, title: "Invoice from Acme", origin: .otto),
      BriefItem(
        id: "b2", kind: .update, title: "Dana replied about pricing", needsYou: false,
        origin: .routine(UUID())),
      BriefItem(
        id: "b3", kind: .update, title: "PR #12 merged", origin: .otto,
        action: .openURL("https://github.com/acme/api/pull/12/")),
    ]
    let urgent = suggestion("Dana replied about pricing!", urgency: .urgent)
    let fyi = suggestion("Calendar moved", urgency: .low)
    let sameLink = suggestion(
      "acme/api: pull request merged", action: .openURL("https://github.com/acme/api/pull/12"))
    var resolved = suggestion("Already handled")
    resolved.status = .accepted

    let merged = HomeNewUpdates.merge(
      briefUpdates: brief, suggestions: [urgent, fyi, urgent, sameLink, resolved])

    #expect(
      merged.map(\.title) == [
        "Dana replied about pricing!", "Invoice from Acme", "Calendar moved",
        "acme/api: pull request merged",
      ])
    #expect(merged.count == Set(merged.map(\.id)).count)
    let urgentRow = try #require(merged.first)
    #expect(urgentRow.needsYou, "urgent → NEEDS YOU")
    #expect(HomeNewUpdates.suggestionID(for: urgentRow) == urgent.id)
    #expect(urgentRow.source == "Gmail")
    #expect(urgentRow.time == morning)
    #expect(urgentRow.reason == urgent.reason)
    #expect(urgentRow.origin == HomeNewUpdates.origin)
    let fyiRow = try #require(merged.first { $0.title == "Calendar moved" })
    #expect(!fyiRow.needsYou, "low → FYI")
    #expect(HomeNewUpdates.suggestionID(for: brief[0]) == nil)
    // A brief item that needed you keeps NEEDS YOU when a suggestion replaces it.
    var needy = brief[0]
    needy.needsYou = true
    let replaced = HomeNewUpdates.merge(
      briefUpdates: [needy], suggestions: [suggestion("Invoice from ACME")])
    #expect(replaced.count == 1)
    #expect(replaced[0].needsYou)
    #expect(HomeNewUpdates.suggestionID(for: replaced[0]) != nil)
  }

  @Test("The header reads Watching · N, or Paused when snoozed or off")
  func headerSummary() {
    let sources = [
      ProactiveSourceStatus(
        sourceKey: "wake", name: "Welcome back", kind: "wake", category: .local, state: .enabled),
      ProactiveSourceStatus(
        sourceKey: "git:/a", name: "a", kind: "git", category: .local, state: .enabled),
      ProactiveSourceStatus(
        sourceKey: "connector:gmail:1", name: "Gmail", kind: "gmail", category: .external,
        state: .availableForOptIn),
    ]
    var policy = ProactiveWatchPolicy()
    let watching = HomeNewUpdates.summary(policy: policy, sources: sources, now: morning)
    #expect(watching.label == "Watching · 2")
    #expect(watching.isActive)
    policy.pausedUntil = morning.addingTimeInterval(3600)
    let paused = HomeNewUpdates.summary(policy: policy, sources: sources, now: morning)
    #expect(paused.label == "Paused")
    #expect(paused.state == .paused(until: morning.addingTimeInterval(3600)))
    #expect(
      HomeNewUpdates.summary(
        policy: policy, sources: sources, now: morning.addingTimeInterval(7200)
      )
      .label == "Watching · 2", "an expired snooze is watching again")
    policy.proactiveEnabled = false
    #expect(HomeNewUpdates.summary(policy: policy, sources: sources, now: morning).state == .off)
    #expect(
      HomeNewUpdates.summary(policy: policy, sources: sources, now: morning).label == "Paused")
  }

  @Test("Sources split into local, connected feeds and other tools; errors read as plain English")
  func sourceGroups() throws {
    let groups = HomeNewUpdates.sourceGroups([
      ProactiveSourceStatus(
        sourceKey: "wake", name: "Welcome back", kind: "wake", category: .local, state: .enabled),
      ProactiveSourceStatus(
        sourceKey: "github:acme/api", name: "acme/api", kind: "github", category: .project,
        state: .disabledByUser),
      ProactiveSourceStatus(
        sourceKey: "mcp:notion", name: "Notion", kind: "mcp", category: .external,
        state: .unavailable, note: "SSE-only server"),
      ProactiveSourceStatus(
        sourceKey: "connector:gmail:1", name: "Gmail", kind: "gmail", category: .external,
        state: .enabled, lastError: "Token expired"),
    ])
    #expect(groups.local.map(\.name) == ["acme/api", "Welcome back"])
    #expect(groups.local.map(\.isOn) == [false, true])
    // v2.2: only feeds you can toggle are in the main list; the rest are tucked away.
    #expect(groups.connected.map(\.name) == ["Gmail"])
    #expect(groups.other.map(\.name) == ["Notion"])
    let notion = try #require(groups.other.first)
    #expect(!notion.isToggleable)
    #expect(notion.detail == "SSE-only server")
    #expect(groups.connected[0].isToggleable && groups.connected[0].isOn)
    #expect(
      groups.connected[0].detail == "Needs reconnecting before Otto can check it.",
      "raw errors are turned into plain English")
  }

  @Test("Watching popover list sizes to its rows, opens near size, and caps where it scrolls")
  func sourcesListHeight() {
    func row(_ id: String) -> HomeNewUpdates.SourceRow {
      HomeNewUpdates.SourceRow(
        id: id, name: id, kind: "mcp", isOn: true, isToggleable: true, detail: nil,
        lastCheckedAt: nil)
    }
    let empty = HomeNewUpdates.SourceGroups(local: [], connected: [])
    #expect(HomeNewUpdates.estimatedSourcesListHeight(empty, showsOther: false) == 24)

    // The screenshot case: four feeds plus a collapsed Other tools header.
    let four = HomeNewUpdates.SourceGroups(
      local: [row("a")], connected: [row("b"), row("c"), row("d")], other: [row("x"), row("y")])
    let collapsed = HomeNewUpdates.estimatedSourcesListHeight(four, showsOther: false)
    let expanded = HomeNewUpdates.estimatedSourcesListHeight(four, showsOther: true)
    #expect(collapsed == 4 * 44 + 3 * 34, "never the ~90pt a bare ScrollView collapses to")
    #expect(expanded == collapsed + 2 * 44, "expanding Other tools grows the list")

    let many = HomeNewUpdates.SourceGroups(
      local: (0..<20).map { row("l\($0)") }, connected: [])
    #expect(
      HomeNewUpdates.sourcesListHeight(
        measured: nil,
        estimate: HomeNewUpdates.estimatedSourcesListHeight(many, showsOther: false))
        == HomeNewUpdates.sourcesListMaxHeight)

    #expect(HomeNewUpdates.sourcesListHeight(measured: 212, estimate: 300) == 212, "measured wins")
    #expect(
      HomeNewUpdates.sourcesListHeight(measured: 0, estimate: 300) == 300, "unlaid-out falls back")
    #expect(HomeNewUpdates.sourcesListHeight(measured: 900, estimate: 300) == 380)
  }
}

@MainActor
@Suite("Home New updates: live actions through ApplicationServices", .serialized)
struct HomeNewUpdatesProactiveLiveTests {
  private func services() -> (ApplicationServices, HomeNewUpdatesModel, URL) {
    let root = FileManager.default.temporaryDirectory.appending(path: "home-updates-\(UUID())")
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let services = ApplicationServices(store: CanvasStore(), workspacePath: root.path)
    services.proactive.mcpConfigPaths = ProactiveMCPConfigPaths()
    services.proactive.gitInspector = NoGit()
    services.proactive.connectorReader = StubConnectorReader([gmail, notionSSE])
    services.proactive.clock = { morning }
    let model = services.homeNewUpdates
    model.clock = { morning }
    return (services, model, root)
  }

  private func propose(_ suggestion: ProactiveSuggestion, in services: ApplicationServices)
    async throws -> ProactiveSuggestion
  {
    guard
      case .admitted(let admitted) = try await services.proactiveSuggestions.propose(
        suggestion, now: morning)
    else { throw ProactiveCheckError("not admitted") }
    return admitted
  }

  @Test("Work on this accepts the suggestion and hands its action prompt to a new session")
  func workOnAccepts() async throws {
    let (services, model, root) = services()
    defer { try? FileManager.default.removeItem(at: root) }
    let added = try await propose(suggestion("Dana replied", urgency: .urgent), in: services)
    await model.refresh()
    let row = try #require(model.updates(merging: []).first)
    #expect(row.needsYou)

    let handoff = await model.workOn(row)
    guard case .startSession(let prompt) = handoff else {
      Issue.record("expected a new session, got \(handoff)")
      return
    }
    #expect(prompt.contains("Draft a reply to Dana."))
    #expect(prompt.contains("Dana replied"))
    #expect(prompt.contains("Ask me before sending"))
    #expect(await services.proactiveSuggestions.suggestion(id: added.id)?.status == .accepted)
    #expect(model.updates(merging: []).isEmpty, "accepted rows leave New updates")
    #expect(await services.proactive.learning.tallies.values.contains { $0.accepted == 1 })
  }

  @Test("Not useful dismisses with suppressSimilar and mutes the next similar suggestion")
  func notUsefulSuppresses() async throws {
    let (services, model, root) = services()
    defer { try? FileManager.default.removeItem(at: root) }
    let watcher = UUID()
    var noisy = suggestion("Weekly newsletter")
    noisy.watcherID = watcher
    noisy.watcherKind = .connectorPoll
    let added = try await propose(noisy, in: services)
    await model.refresh()
    let row = try #require(model.updates(merging: []).first)

    await model.notUseful(row)
    #expect(await services.proactiveSuggestions.suggestion(id: added.id)?.status == .dismissed)
    #expect(model.feedback?.tone == .done)
    #expect(model.updates(merging: []).isEmpty)
    #expect(await services.proactive.learning.tallies.values.contains { $0.dismissed == 1 })
    var again = suggestion("Weekly newsletter")
    again.watcherID = watcher
    again.watcherKind = .connectorPoll
    let outcome = try await services.proactiveSuggestions.propose(again, now: morning)
    guard case .suppressed = outcome else {
      Issue.record("similar suggestion should be suppressed, got \(outcome)")
      return
    }
  }

  @Test("Always do this promotes to a live routine and says so")
  func makeRoutinePromotes() async throws {
    let (services, model, root) = services()
    defer { try? FileManager.default.removeItem(at: root) }
    let added = try await propose(
      suggestion(
        "New issues on acme/api",
        action: .runPrompt(agent: nil, prompt: "Summarise the new issues on acme/api.")),
      in: services)
    await model.refresh()
    let row = try #require(model.updates(merging: []).first)

    await model.makeRoutine(row)
    #expect(await services.proactiveSuggestions.suggestion(id: added.id)?.status == .promoted)
    #expect(
      services.routines.routines.contains { $0.name == "New issues on acme/api" && $0.enabled })
    #expect(model.feedback?.tone == .done)
    #expect(model.feedback?.message.contains("live") == true)
    #expect(model.updates(merging: []).isEmpty)
  }

  @Test("Source toggles, global switch and pause move the header between Watching and Paused")
  func togglesAndHeader() async throws {
    let (services, model, root) = services()
    defer { try? FileManager.default.removeItem(at: root) }
    _ = await services.proactive.reconcileAutoTap()
    await model.refresh(includingSources: true)
    let gmailKey = ProactiveSourceKey.connector("gmail:1111")
    #expect(model.sources.first { $0.sourceKey == gmailKey }?.state == .enabled, "on by default")
    #expect(model.sourceGroups.other.contains { $0.name == "Notion" && !$0.isToggleable })
    #expect(!model.sourceGroups.connected.contains { $0.name == "Notion" })
    let before = model.summary.watchingCount

    await model.setSource(gmailKey, on: false)
    #expect(model.sources.first { $0.sourceKey == gmailKey }?.state == .disabledByUser)
    #expect(model.summary.watchingCount == before - 1)
    #expect(model.busySources.isEmpty)
    for _ in 0..<2 { _ = await services.proactive.reconcileAutoTap() }
    await model.refreshSources()
    #expect(
      model.sources.first { $0.sourceKey == gmailKey }?.state == .disabledByUser, "opt-out sticks")

    await model.setSource(gmailKey, on: true)
    #expect(model.sources.first { $0.sourceKey == gmailKey }?.state == .enabled)
    #expect(model.summary.label == "Watching · \(before)")

    await model.togglePause()
    #expect(model.summary.label == "Paused")
    #expect(model.policy.pausedUntil == morning.addingTimeInterval(7200))
    await model.togglePause()
    #expect(model.summary.isActive)

    await model.setWatching(false)
    #expect(model.summary.state == .off)
    await model.checkNow()
    #expect(model.feedback?.tone == .attention, "nothing is polled while off")
    await model.setWatching(true)
    #expect(model.summary.isActive)
    await model.checkNow()
    #expect(model.feedback == HomeNewUpdatesFeedback("Checked 1 source. Nothing new.", tone: .done))
    #expect(model.lastCheck?.outcome == .checked(sources: 1, new: 0, failed: 0))
    #expect(!model.checking)
  }

  @Test("start() loads the sources so the Watching popover opens with its full list")
  func startLoadsSources() async throws {
    let (services, model, root) = services()
    defer { try? FileManager.default.removeItem(at: root) }
    _ = await services.proactive.reconcileAutoTap()
    #expect(model.sources.isEmpty)
    model.start()
    for _ in 0..<40 where model.sources.isEmpty {
      try await Task.sleep(for: .milliseconds(50))
    }
    #expect(!model.sources.isEmpty, "sources are ready before the popover is ever opened")
    #expect(model.sourceGroups.connected.contains { $0.name == "Gmail" })
  }

  @Test("New updates refreshes live when the Proactive runtime reports a change")
  func liveRefresh() async throws {
    let (services, model, root) = services()
    defer { try? FileManager.default.removeItem(at: root) }
    model.start()
    _ = try await propose(suggestion("Build failed on main", urgency: .urgent), in: services)
    services.proactive.noteChange()
    _ = try await services.pauseProactive(until: morning.addingTimeInterval(600))
    for _ in 0..<40 where model.suggestions.isEmpty || model.policy.pausedUntil == nil {
      try await Task.sleep(for: .milliseconds(50))
    }
    #expect(model.suggestions.map(\.title) == ["Build failed on main"])
    #expect(model.summary.label == "Paused")
  }
}
