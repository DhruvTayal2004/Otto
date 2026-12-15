import Combine
import Foundation
import OttoApplicationTools
import OttoModels
import OttoTools

#if canImport(AppKit)
  import AppKit
#endif

/// What one proactive cycle did. Counts only: no external text.
public struct ProactiveCycleReport: Codable, Sendable, Equatable {
  public var ranAt: Date
  public var signals: Int
  public var suggestionsAdded: Int
  public var duplicates: Int
  public var suppressed: Int
  public var pushed: Int
  public var heldForQuietHours: Int
  /// Pending project digests that absorbed new signals.
  public var merged: Int
  /// Project pulse records written to the Brain.
  public var brainObservations: Int
  /// Signals dropped as noise (bots, automated senders, muted channels…).
  public var filteredNoise: Int
  /// False when Proactive was switched off or snoozed, so nothing ran.
  public var active: Bool
  /// Watchers that actually ran this cycle.
  public var watchersChecked: Int
  /// Of those, how many could not be read (each also keeps its `lastError`).
  public var watchersFailed: Int
  /// When the watchers were read. Set for manual "Check now" and scheduled cycles alike.
  public var checkedAt: Date?
  /// Due sources the cycle did not finish before its deadline (cut short, nothing recorded).
  public var watchersSkipped: Int = 0
  /// The cycle's deadline passed before every due source finished.
  public var timedOut: Bool = false
  /// Loose (project-less) updates past the per-cycle cap, folded into one "more updates" card.
  public var foldedUpdates: Int = 0
  /// Why a scheduled tick did nothing: `asleep` or `thermal`. Nil when it ran.
  public var skippedReason: String?

  public init(
    ranAt: Date, signals: Int = 0, suggestionsAdded: Int = 0, duplicates: Int = 0,
    suppressed: Int = 0, pushed: Int = 0, heldForQuietHours: Int = 0, merged: Int = 0,
    brainObservations: Int = 0, filteredNoise: Int = 0, active: Bool = true,
    watchersChecked: Int = 0, watchersFailed: Int = 0, checkedAt: Date? = nil
  ) {
    self.watchersChecked = watchersChecked
    self.watchersFailed = watchersFailed
    self.checkedAt = checkedAt
    self.filteredNoise = filteredNoise
    self.active = active
    self.merged = merged
    self.brainObservations = brainObservations
    self.ranAt = ranAt
    self.signals = signals
    self.suggestionsAdded = suggestionsAdded
    self.duplicates = duplicates
    self.suppressed = suppressed
    self.pushed = pushed
    self.heldForQuietHours = heldForQuietHours
  }
}

/// The live Proactive Engine for one workspace: the watcher engine with Otto's real checkers,
/// the 60-second scheduler, the push bridge into `notify.user`, and the Mac sleep/wake hooks.
/// Owned by `ApplicationServices`, so every opened space has its own and stopping the space
/// stops it.
@MainActor
public final class ProactiveRuntime {
  public let engine: ProactiveWatcherEngine
  public let pushBridge: ProactivePushBridge
  public let policy: ProactivePolicyStore
  public let autoTap: ProactiveAutoTapService
  public let learning: ProactiveLearningLoop
  /// Event-driven ambient bus (Git FSEvents/DispatchSource + webhook/messaging/agent pushes).
  public let ambientBus: AmbientEventBus
  /// Tier-2 read-only background prep service that stages drafts into HomeReviewStore.
  public let silentPrep: ProactiveSilentPrepService
  /// Scores and routes proactive signals to HomeBrief, SideAgentDock, or NotchIsland.
  public let interruptionRouter: ProactiveInterruptionRouter
  /// Set false in tests or power-constrained contexts to disable Tier-2 silent prep.
  public var silentPrepEnabled = true
  /// Deterministic by default; set `synthesizer.reasoning` to let a model word digests.
  public var synthesizer = ProactiveSynthesizer()
  /// Sends a "Do it" prompt to an agent. Nil uses `ApplicationServices.sendPrompt`.
  public var dispatcher: (@MainActor (UUID, String, String) async throws -> Void)?
  public private(set) var lastAutoTap: ProactiveAutoTapReport?
  private let readerBox: ProactiveConnectorReaderBox
  private let gitBox: ProactiveGitInspectorBox
  private var reconcileTask: Task<Void, Never>?
  private var changeSubscriptions: [AnyCancellable] = []
  public private(set) var scheduler: ProactiveScheduler?
  /// Injectable so tests can move time across sleep, wake and quiet hours.
  public var clock: @Sendable () -> Date = { .now }
  public var calendar: Calendar = .current
  /// Reads opted-in MCP servers. Tests shorten its timeout or inject a URL session.
  public var mcpClient = ProactiveMCPClient()
  /// Where MCP servers are configured. Tests point this at a temporary directory.
  public var mcpConfigPaths: ProactiveMCPConfigPaths
  /// Used for `${VAR}` expansion in MCP configuration; values are never stored.
  public var mcpEnvironment: [String: String] = ProcessInfo.processInfo.environment
  /// What Otto learned about each configured MCP server (feed or tool, and how to read it).
  public let mcpCatalog: ProactiveMCPCatalogStore
  public private(set) var lastCycle: ProactiveCycleReport?
  public private(set) var awaySince: Date?
  /// Parsed MCP configuration, reused until a configuration file changes.
  public let mcpDiscoveryCache = ProactiveMCPDiscoveryCache()
  /// Low Power Mode and the thermal state, read at every background tick. Tests inject one.
  public var powerState: @Sendable () -> ProactivePowerState = { .current() }
  /// Between `systemWillSleep` and `systemDidWake`: background ticks do nothing.
  public private(set) var isSystemAsleep = false
  /// The longest a manual "Check now" takes, including the Auto-Tap look before it. Sources
  /// still reading when it passes are cancelled and reported as not finished.
  public var checkNowDeadline: Duration = .seconds(25)
  /// The longest a background tick runs, so it ends before the next one is due.
  public var backgroundTickDeadline: Duration = .seconds(50)
  /// Loose updates (no project) that each get their own card per cycle; the rest are folded
  /// into one, so a burst across 50 sources cannot flood New updates.
  public static let maxLooseSuggestionsPerCycle = 6
  /// Fires on the main actor whenever suggestions, sources or the policy may have changed, so
  /// Home's New updates can refresh without polling.
  public let changes = PassthroughSubject<Void, Never>()
  private weak var services: ApplicationServices?
  private var observers: [NSObjectProtocol] = []

  init(services: ApplicationServices) {
    self.services = services
    let reader = ProactiveConnectorReaderBox(LiveProactiveConnectorReader(services: services))
    let git = ProactiveGitInspectorBox(CommandGitInspector())
    readerBox = reader
    gitBox = git
    let policy = ProactivePolicyStore(workspacePath: services.defaultWorkspacePath)
    self.policy = policy
    mcpConfigPaths = .standard(
      homeDirectory: NSHomeDirectory(), workspacePath: services.defaultWorkspacePath)
    learning = ProactiveLearningLoop(workspacePath: services.defaultWorkspacePath)
    mcpCatalog = ProactiveMCPCatalogStore(workspacePath: services.defaultWorkspacePath)
    autoTap = ProactiveAutoTapService(
      watchers: services.proactiveWatchers, policy: policy, git: git)
    engine = services.makeProactiveWatcherEngine(connectorReader: reader, policy: policy)
    pushBridge = ProactivePushBridge(workspacePath: services.defaultWorkspacePath) {
      [weak services] push in
      await services?.deliverProactivePush(push) ?? false
    }
    let bus = AmbientEventBus()
    ambientBus = bus
    silentPrep = ProactiveSilentPrepService(
      workspacePath: services.defaultWorkspacePath,
      reviewStager: { [weak services] review in
        try await MainActor.run {
          guard let services else { throw ProactiveCheckError("Otto is not running.") }
          return try services.homeReviews.add(review)
        }
      }
    )
    interruptionRouter = ProactiveInterruptionRouter(
      briefSink: { [weak services] payload in
        await MainActor.run {
          guard let services else { return }
          _ = try? services.dailyBrief.add([
            BriefItem(
              kind: .update,
              title: payload.title,
              reason: payload.summary,
              source: payload.source,
              needsYou: payload.urgency == .urgent,
              origin: .agent("otto-proactive")
            )
          ])
        }
      }
    )
    Task { [weak self] in
      await bus.setHandler { [weak self] event in
        await self?.handleAmbientEvent(event)
      }
    }
  }

  public var isBackgroundRunning: Bool { scheduler != nil }

  /// Tells Home (and anything else listening) to re-read suggestions and the policy.
  public func noteChange() {
    changes.send()
  }

  /// "Check now": reads every enabled source right now, ignoring intervals and backoff.
  /// Paused or switched off, it returns at once with `active == false`. It first reconciles
  /// Auto-Tap so freshly discovered sources have watchers, then runs a forced cycle through
  /// the scheduler, waiting for a background tick already in flight rather than skipping.
  @discardableResult
  public func checkNow() async -> ProactiveCycleReport {
    let now = clock()
    guard await policy.policy.isActive(at: now) else {
      let report = ProactiveCycleReport(ranAt: now, active: false, checkedAt: now)
      lastCycle = report
      noteChange()
      return report
    }
    // One budget for the whole click. Auto-Tap's look at new MCP servers gets part of it; a
    // look still running when that runs out is cancelled (and records nothing), and the
    // watchers it already knows are read with what is left.
    let budget = checkNowDeadline
    let started = ContinuousClock.now
    let reconcile = Task { await self.reconcileAutoTap() }
    if !(await ProactiveDeadline.wait(for: reconcile, deadline: budget * 0.4)) {
      reconcile.cancel()
    }
    let remaining: @Sendable () -> Duration = {
      max(budget - (ContinuousClock.now - started), .milliseconds(200))
    }
    let report: ProactiveCycleReport
    if let scheduler {
      // A background tick in flight is waited for, but only for half of what is left; then it
      // is cancelled, since this click re-reads every source anyway.
      report = await scheduler.runExclusive(preemptAfter: remaining() / 2) { [weak self] in
        guard let self else { return ProactiveCycleReport(ranAt: now, active: false) }
        return await self.runCycle(forceAll: true, deadline: remaining())
      }
    } else {
      report = await runCycle(forceAll: true, deadline: remaining())
    }
    noteChange()
    return report
  }

  /// What reads connected integrations. Tests swap in a fake; the live one is read-only.
  public var connectorReader: any ProactiveConnectorReader {
    get { readerBox.current }
    set { readerBox.current = newValue }
  }

  /// What finds project repositories. Tests swap in a fake.
  public var gitInspector: any ProactiveGitInspecting {
    get { gitBox.current }
    set { gitBox.current = newValue }
  }

  /// Creates starter watchers for the workspace's projects, Home cards and connections, and
  /// switches off any the person turned off. Safe to call any number of times.
  @discardableResult
  public func reconcileAutoTap() async -> ProactiveAutoTapReport {
    guard let services else { return ProactiveAutoTapReport() }
    // Look at new or changed MCP servers first (schemas only), so feeds start watching.
    await services.refreshProactiveMCPCatalog()
    let inventory = await services.proactiveAutoTapInventory(reader: readerBox)
    let report = await autoTap.reconcile(inventory, now: clock())
    lastAutoTap = report
    await syncAmbientGitWatchers()
    return report
  }

  /// Keeps `ambientBus` file-system watchers aligned with enabled local Git watchers.
  func syncAmbientGitWatchers() async {
    guard let services else { return }
    let gitPaths = await services.proactiveWatchers.watchers
      .filter { $0.kind == .gitWorkspace && $0.enabled }
      .compactMap(\.config.target)
    await ambientBus.syncWatchedGitRepositories(gitPaths)
  }

  /// Pushes an ambient event (webhook, Slack/Discord, agent completion, Git change) directly
  /// into Proactive without waiting for the 60s polling loop.
  public func emitAmbientEvent(_ event: AmbientProactiveEvent) async {
    await ambientBus.setHandler { [weak self] incoming in
      await self?.handleAmbientEvent(incoming)
    }
    await ambientBus.emit(event)
  }

  /// Handles one ambient event from `ambientBus`.
  func handleAmbientEvent(_ event: AmbientProactiveEvent) async {
    let now = clock()
    guard let services, await policy.policy.isActive(at: now) else { return }
    switch event {
    case .gitCommitOrBranchChange(let repoPath, _):
      let normalized = AmbientEventBus.normalizePath(repoPath)
      let matching = await services.proactiveWatchers.watchers.filter { watcher in
        guard watcher.kind == .gitWorkspace, watcher.enabled, let target = watcher.config.target
        else { return false }
        return AmbientEventBus.normalizePath(target) == normalized
      }
      var raised: [ProactiveSignal] = []
      for watcher in matching {
        raised += (try? await engine.runWatcher(id: watcher.id, now: now)) ?? []
      }
      let live = await stillWatched(raised, now: now)
      guard !live.isEmpty else { return }
      let report = await process(live, now: now)
      if report.suggestionsAdded > 0 || report.merged > 0 { noteChange() }

    case .webhookReceived(let slug, let summary, let payloadDigest):
      let signal = ProactiveSignal(
        watcherID: Self.ambientWatcherID,
        kind: .connectorPoll,
        title: "Webhook /\(slug) received",
        summary: ProactiveSanitizer.redact(summary),
        urgency: .normal,
        fingerprint:
          "ambient:webhook:\(slug):\(payloadDigest ?? String(Int(now.timeIntervalSince1970)))",
        detectedAt: now,
        metadata: [
          "source": "Webhook · /\(slug)",
          ProactiveSignal.untrustedKey: "true",
          ProactiveSignal.promptKey:
            "Review webhook /\(slug) payload summary and recommend next steps: \(ProactiveSanitizer.fence(summary, source: "Webhook", limit: 240))",
        ],
        sourceConnector: "Webhook",
        confidenceScore: 0.72
      )
      let report = await process([signal], now: now)
      if report.suggestionsAdded > 0 || report.merged > 0 { noteChange() }

    case .messagingActivity(let channel, let source, let summary, let author):
      let cleanChannel = ProactiveSanitizer.clean(channel, limit: 60)
      let cleanSource = ProactiveSanitizer.clean(source, limit: 40)
      var metadata: [String: String] = [
        "source": cleanSource,
        "channel": cleanChannel,
        ProactiveSignal.untrustedKey: "true",
        ProactiveSignal.promptKey:
          "Review this update in \(cleanSource) #\(cleanChannel) and tell me whether it needs action: \(ProactiveSanitizer.fence(summary, source: cleanSource, limit: 240))",
      ]
      if let author, !author.isEmpty {
        metadata["author"] = ProactiveSanitizer.clean(author, limit: 60)
      }
      let signal = ProactiveSignal(
        watcherID: Self.ambientWatcherID,
        kind: .connectorPoll,
        title: "\(cleanSource) #\(cleanChannel) activity",
        summary: ProactiveSanitizer.fence(summary, source: cleanSource, limit: 280),
        urgency: .normal,
        fingerprint:
          "ambient:msg:\(cleanSource.lowercased()):\(cleanChannel.lowercased()):\(ProactiveWatcherEngine.digest([summary]) ?? "0")",
        detectedAt: now,
        metadata: metadata,
        sourceConnector: cleanSource,
        confidenceScore: 0.70
      )
      let report = await process([signal], now: now)
      if report.suggestionsAdded > 0 || report.merged > 0 { noteChange() }

    case .agentRunCompleted(let nodeID, let agentName, let summary, let projectID):
      let label = agentName ?? "Agent"
      let signal = ProactiveSignal(
        watcherID: Self.ambientWatcherID,
        kind: .macWake,
        title: "\(label) finished a run",
        summary: ProactiveSanitizer.redact(String(summary.prefix(280))),
        urgency: .normal,
        fingerprint:
          "ambient:agent:\(nodeID.uuidString.lowercased()):\(Int(now.timeIntervalSince1970))",
        detectedAt: now,
        metadata: [
          "source": label,
          "nodeID": nodeID.uuidString,
          ProactiveSignal.promptKey:
            "Review the completed output from \(label): \(String(summary.prefix(400)))",
        ],
        projectID: projectID,
        confidenceScore: 0.75
      )
      let report = await process([signal], now: now)
      if report.suggestionsAdded > 0 || report.merged > 0 { noteChange() }

    case .calendarBoundary(let connectorID, let eventID, let title, let isStartingSoon):
      let cleanTitle = ProactiveSanitizer.clean(title, limit: 100)
      let phase = isStartingSoon ? "upcoming" : "ended"
      let signal = ProactiveSignal(
        watcherID: Self.ambientWatcherID,
        kind: .calendarUpcoming,
        title: isStartingSoon ? "\(cleanTitle) starts soon" : "\(cleanTitle) just ended",
        summary: isStartingSoon
          ? "\(cleanTitle) is starting soon. Otto can prepare a brief."
          : "\(cleanTitle) just ended. Capture follow-ups while fresh.",
        urgency: isStartingSoon ? .urgent : .normal,
        fingerprint: "calendar:\(connectorID):\(phase):\(eventID)",
        detectedAt: now,
        metadata: [
          "source": "Google Calendar",
          "connector": connectorID,
          "eventID": eventID,
          "phase": phase,
          ProactiveSignal.untrustedKey: "true",
        ],
        sourceConnector: "Google Calendar",
        confidenceScore: isStartingSoon ? 0.85 : 0.78
      )
      let report = await process([signal], now: now)
      if report.suggestionsAdded > 0 || report.merged > 0 { noteChange() }

    case .custom(let source, let title, let summary, let urgency, let fingerprint, let projectID):
      let signal = ProactiveSignal(
        watcherID: Self.ambientWatcherID,
        kind: .connectorPoll,
        title: ProactiveSanitizer.clean(title, limit: 120),
        summary: ProactiveSanitizer.redact(summary),
        urgency: urgency,
        fingerprint: fingerprint,
        detectedAt: now,
        metadata: ["source": ProactiveSanitizer.clean(source, limit: 60)],
        projectID: projectID,
        confidenceScore: urgency == .urgent ? 0.85 : 0.70
      )
      let report = await process([signal], now: now)
      if report.suggestionsAdded > 0 || report.merged > 0 { noteChange() }
    }
  }

  private static let ambientWatcherID = UUID(uuidString: "00000000-0000-0000-0000-00000000A1B2")!

  /// Turns watching of one source (a project, connector, repository, folder, Home card or
  /// "wake") on or off, persists it and applies it to existing watchers at once. Turning a
  /// source back on is the only way its watchers come back.
  @discardableResult
  public func setSourceWatching(_ key: String, watching: Bool) async throws
    -> ProactiveWatchPolicy
  {
    // Under Auto-Tap's lock: a reconcile already running finishes first, and one that starts
    // now reads this change. Neither can write a stale view of the policy over it.
    let updated = try await applySourceWatching(key, watching: watching)
    if watching { await reconcileAutoTap() }
    noteChange()
    return updated
  }

  private func applySourceWatching(_ key: String, watching: Bool) async throws
    -> ProactiveWatchPolicy
  {
    let lock = autoTap.mutationLock
    await lock.acquire()
    defer { lock.release() }
    let updated = try await policy.update { $0.setWatching(key, watching) }
    guard let services else { return updated }
    for watcher in await services.proactiveWatchers.watchers
    where ProactiveSourceKey.keys(for: watcher).contains(key) {
      let enable = watching && updated.isWatching(ProactiveSourceKey.keys(for: watcher))
      if watcher.enabled != enable {
        _ = try? await services.proactiveWatchers.update(id: watcher.id) { $0.enabled = enable }
      }
    }
    return updated
  }

  /// Reconciles shortly after projects, connections or Home cards change.
  func scheduleReconcile() {
    reconcileTask?.cancel()
    reconcileTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(2))
      guard !Task.isCancelled else { return }
      await self?.reconcileAutoTap()
    }
  }

  /// Starts the background loop and the sleep/wake hooks. Idempotent.
  func startBackground(interval: Duration) {
    guard scheduler == nil else { return }
    let scheduler = ProactiveScheduler(interval: interval) { [weak self] in
      await self?.runScheduledTick()
    }
    self.scheduler = scheduler
    observeSleepAndWake()
    if let services {
      changeSubscriptions = [
        services.conversationProjects.objectWillChange.sink { [weak self] _ in
          self?.scheduleReconcile()
        },
        services.appConnections.objectWillChange.sink { [weak self] _ in
          self?.scheduleReconcile()
        },
        services.botConnections.objectWillChange.sink { [weak self] _ in
          self?.scheduleReconcile()
        },
      ]
    }
    let bus = ambientBus
    Task { [weak self] in
      await bus.setHandler { [weak self] event in
        await self?.handleAmbientEvent(event)
      }
      await self?.reconcileAutoTap()
      await scheduler.start()
    }
  }

  func stopBackground() {
    if let scheduler { Task { await scheduler.stop() } }
    scheduler = nil
    let bus = ambientBus
    Task { await bus.stopAll() }
    reconcileTask?.cancel()
    reconcileTask = nil
    changeSubscriptions.removeAll()
    #if canImport(AppKit)
      let center = NSWorkspace.shared.notificationCenter
      for observer in observers { center.removeObserver(observer) }
    #endif
    observers.removeAll()
  }

  /// Checks every due watcher (every enabled one with `forceAll`) and turns what is new into
  /// suggestions (and urgent pushes).
  @discardableResult
  public func runCycle(
    forceAll: Bool = false, options: ProactiveSchedulingOptions = .exact, deadline: Duration? = nil
  ) async -> ProactiveCycleReport {
    let now = clock()
    // Switched off or snoozed: nothing is polled, so nothing is spent.
    guard await policy.policy.isActive(at: now) else {
      let report = ProactiveCycleReport(ranAt: now, active: false, checkedAt: now)
      lastCycle = report
      return report
    }
    var pruned = 0
    if let services {
      pruned = (try? await services.proactiveSuggestions.pruneExpired(now: now)) ?? 0
    }
    let run = await engine.runWatchersDetailed(
      now: now, forceAll: forceAll, options: options, deadline: deadline)
    // Turned off, snoozed or a source opted out while the reads were in flight: what they
    // found must not reach Home, the Brain or a push.
    let live = await stillWatched(run.signals, now: now)
    var report = await process(live, now: now)
    report.active = run.active
    report.watchersChecked = run.checkedCount
    report.watchersFailed = run.failedCount
    report.watchersSkipped = run.skippedCount
    report.timedOut = run.timedOut
    report.checkedAt = now
    lastCycle = report
    if pruned > 0 || report.suggestionsAdded > 0 || report.merged > 0 || run.failedCount > 0 {
      noteChange()
    }
    return report
  }

  /// One background tick: nothing while the Mac sleeps or is critically hot; otherwise the
  /// due watchers, at most `maxScheduledPerTick` of them (longest overdue first), with
  /// jittered intervals that double in Low Power Mode or when the Mac is warm.
  @discardableResult
  public func runScheduledTick() async -> ProactiveCycleReport {
    let now = clock()
    let power = powerState()
    if isSystemAsleep || power.skipsBackgroundTicks {
      var report = ProactiveCycleReport(ranAt: now, checkedAt: now)
      report.skippedReason = isSystemAsleep ? "asleep" : "thermal"
      lastCycle = report
      return report
    }
    return await runCycle(options: .background(power), deadline: backgroundTickDeadline)
  }

  /// The signals whose watcher still exists, is on and is still watched by the person, with
  /// Proactive itself still on and not snoozed. Empty otherwise.
  func stillWatched(_ signals: [ProactiveSignal], now: Date) async -> [ProactiveSignal] {
    guard !signals.isEmpty, let services else { return signals }
    let current = await policy.policy
    guard current.isActive(at: now) else { return [] }
    let live = Set(
      await services.proactiveWatchers.watchers
        .filter { $0.enabled && current.isWatching(ProactiveSourceKey.keys(for: $0)) }
        .map(\.id))
    return signals.filter { live.contains($0.watcherID) }
  }

  /// The Mac is going to sleep: remember when the person left.
  public func systemWillSleep(at date: Date? = nil) {
    awaySince = date ?? clock()
    isSystemAsleep = true
  }

  /// The Mac woke: offer a catch-up when the person was away long enough.
  @discardableResult
  public func systemDidWake(at date: Date? = nil) async -> ProactiveCycleReport? {
    let returnedAt = date ?? clock()
    isSystemAsleep = false
    guard let away = awaySince else { return nil }
    awaySince = nil
    let signals = await engine.recordReturn(awaySince: away, returnedAt: returnedAt)
    let report = await process(signals, now: returnedAt)
    if report.suggestionsAdded > 0 || report.merged > 0 { noteChange() }
    return report
  }

  /// Signals → (learning gate) → project digests → suggestions → pushes and Brain pulse.
  func process(_ signals: [ProactiveSignal], now: Date) async -> ProactiveCycleReport {
    var report = ProactiveCycleReport(ranAt: now, signals: signals.count)
    guard let services, !signals.isEmpty else { return report }
    let store = services.proactiveSuggestions
    let projects = await services.proactiveProjectRefs()
    // Defense in depth: checkers already drop noise, but nothing external reaches Home or the
    // Brain without passing the person's noise rules here too.
    let noise = ProactiveNoiseFilter(policy: await policy.policy.noise)
    var kept: [ProactiveSignal] = []
    for signal in synthesizer.attribute(signals, projects: projects) {
      if noise.verdict(signal) != nil {
        report.filteredNoise += 1
      } else if await learning.shouldSuppress(signal) {
        report.suppressed += 1
      } else {
        kept.append(signal)
      }
    }
    guard !kept.isEmpty else { return report }
    try? await store.recordSignals(kept, now: now)

    // One digest per project (folding in a still-pending one), one suggestion per loose signal.
    var groups: [(projectID: UUID?, name: String?, signals: [ProactiveSignal])] = []
    for signal in kept {
      if let projectID = signal.projectID,
        let index = groups.firstIndex(where: { $0.projectID == projectID })
      {
        groups[index].signals.append(signal)
      } else {
        groups.append((signal.projectID, signal.projectName, [signal]))
      }
    }
    // A burst of loose updates (no project) is capped: the most urgent keep their own card,
    // the rest share one "more updates" card.
    var overflow: [ProactiveSignal] = []
    let loose = groups.indices.filter { groups[$0].projectID == nil }
    if loose.count > Self.maxLooseSuggestionsPerCycle {
      let ranked = loose.sorted { lhs, rhs in
        let left = groups[lhs].signals[0]
        let right = groups[rhs].signals[0]
        return left.urgency == right.urgency ? lhs < rhs : left.urgency > right.urgency
      }
      let folded = Set(ranked.dropFirst(Self.maxLooseSuggestionsPerCycle - 1))
      overflow = folded.sorted().flatMap { groups[$0].signals }
      groups = groups.indices.filter { !folded.contains($0) }.map { groups[$0] }
      report.foldedUpdates = overflow.count
    }
    var overflowSuggestion: ProactiveSuggestion?
    if !overflow.isEmpty {
      overflowSuggestion = await foldedSuggestion(overflow, now: now)
      if overflowSuggestion != nil { groups.append((nil, nil, overflow)) }
    }
    for group in groups {
      var combined = group.signals
      var replacing: ProactiveSuggestion?
      if let projectID = group.projectID,
        let pending = await store.pendingProjectDigest(projectID: projectID, now: now)
      {
        let prior = await store.signals(ids: pending.relatedSignalIDs)
        let fresh = Set(combined.map(\.fingerprint))
        combined = prior.filter { !fresh.contains($0.fingerprint) } + combined
        replacing = pending
      }
      let isOverflow = group.projectID == nil && group.signals.count > 1
      guard
        var suggestion = isOverflow
          ? overflowSuggestion
          : await synthesizer.suggestion(
            for: combined, projectID: group.projectID, projectName: group.name, now: now)
      else { continue }
      suggestion.confidenceScore = await learning.score(suggestion, signals: combined)
      let outcome: ProactiveSuggestionStore.Outcome
      do {
        if let replacing {
          outcome = try await store.supersede(id: replacing.id, with: suggestion, now: now)
        } else {
          outcome = try await store.propose(suggestion, now: now)
        }
      } catch {
        continue
      }
      let added: ProactiveSuggestion
      switch outcome {
      case .admitted(let suggestion):
        report.suggestionsAdded += 1
        added = suggestion
      case .merged(let suggestion, _):
        report.merged += 1
        added = suggestion
      case .duplicate:
        report.duplicates += 1
        continue
      case .suppressed:
        report.suppressed += 1
        continue
      }
      // Tier-2 Silent Prep: stage ready-to-approve drafts for high-confidence suggestions.
      var stagedReviewID: UUID?
      if silentPrepEnabled {
        let prepOutcome = await silentPrep.prepareIfEligible(
          suggestion: added,
          signals: combined,
          powerState: powerState(),
          now: now,
          calendar: calendar
        )
        if case .staged(let reviewID, _) = prepOutcome {
          stagedReviewID = reviewID
        }
      }
      // Route to HomeBrief, SideAgentDockOverlay, or NotchIslandOverlay by interruptScore.
      let currentPolicy = await policy.policy
      var matchedProfileID: UUID?
      var matchedAgentName: String?
      if case .runPrompt(let agent, _) = added.proposedAction, let agent {
        matchedAgentName = agent
        let trimmed = agent.trimmingCharacters(in: CharacterSet(charactersIn: "@ "))
        matchedProfileID =
          services.agentProfiles.activeProfiles.first {
            $0.handle.caseInsensitiveCompare(trimmed) == .orderedSame
              || $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
          }?.id
      }
      _ = await interruptionRouter.route(
        suggestion: added,
        reviewID: stagedReviewID,
        agentName: matchedAgentName,
        profileID: matchedProfileID,
        quietHours: currentPolicy.quietHours,
        now: now,
        calendar: calendar
      )
      // Only the new urgent signals can make a push; ones already pushed are deduplicated.
      let urgentKeys = group.signals.filter { $0.urgency == .urgent }.map(\.fingerprint)
      if added.urgency == .urgent {
        switch await offerPush(for: added, keys: urgentKeys, now: now) {
        case .pushed: report.pushed += 1
        case .quietHours: report.heldForQuietHours += 1
        default: break
        }
      }
      // Only reinforced, substantive project activity becomes a (proposed, expiring) Brain
      // note; the Durable Signal Gate in `observe` decides. Everything else stays in the feed.
      if let projectID = group.projectID, let name = group.name,
        ProactiveDurableSignalGate.admits(combined),
        let brain = try? services.brainForProject(
          ConversationProjectContext(projectID: projectID, name: name))
      {
        if await learning.observe(
          projectID: projectID, projectName: name, signals: group.signals, approved: false,
          brain: brain, corroborating: combined, suggestionID: added.id, now: now) != nil
        {
          report.brainObservations += 1
        }
      }
    }
    return report
  }

  /// One card for the loose updates past the per-cycle cap: the most urgent one leads, the
  /// rest are listed as evidence, and its identity is the set of updates it holds.
  func foldedSuggestion(_ signals: [ProactiveSignal], now: Date) async -> ProactiveSuggestion? {
    let ordered = signals.sorted { $0.urgency > $1.urgency }
    guard let lead = ordered.first,
      var card = await synthesizer.suggestion(
        for: [lead], projectID: nil, projectName: nil, now: now)
    else { return nil }
    let sources = ordered.map { $0.metadata["source"] ?? $0.sourceConnector ?? "Otto" }
      .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
    let named = sources.prefix(3).joined(separator: ", ") + (sources.count > 3 ? " and more" : "")
    card.title = ProactiveSanitizer.clean(
      "\(ordered.count) more updates from \(named)", limit: 160)
    card.reason = ProactiveSanitizer.redact(
      "Otto grouped \(ordered.count) updates so they don’t crowd New updates. "
        + ordered.prefix(4).map(ProactiveSynthesizer.evidenceLine(for:)).joined(separator: " · "))
    card.evidence = ordered.prefix(ProactiveSynthesizer.maxEvidence).map(
      ProactiveSynthesizer.evidenceLine(for:))
    card.relatedSignalIDs = ordered.map(\.id)
    card.signalFingerprint =
      "proactive:folded:" + (ProactiveWatcherEngine.digest(ordered.map(\.fingerprint)) ?? "none")
    card.urgency = lead.urgency
    return card
  }

  func offerPush(for suggestion: ProactiveSuggestion, keys: [String], now: Date) async
    -> ProactivePushOutcome
  {
    let policy = await policy.policy
    let push = ProactivePush(
      suggestionID: suggestion.id, title: suggestion.title, body: suggestion.reason,
      urgency: suggestion.urgency, dedupeKeys: keys)
    return await pushBridge.offer(
      push, quietHours: policy.quietHours, maxDailyPushes: policy.maxDailyPushes, now: now,
      calendar: calendar)
  }

  private func observeSleepAndWake() {
    #if canImport(AppKit)
      let center = NSWorkspace.shared.notificationCenter
      observers = [
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) {
          [weak self] _ in
          MainActor.assumeIsolated { self?.systemWillSleep() }
        },
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) {
          [weak self] _ in
          MainActor.assumeIsolated {
            guard let self else { return }
            Task { await self.systemDidWake() }
          }
        },
      ]
    #endif
  }
}

extension ApplicationServices {
  /// The workspace's Proactive Engine, created on first use.
  public var proactive: ProactiveRuntime {
    if let proactiveRuntimeStorage { return proactiveRuntimeStorage }
    let runtime = ProactiveRuntime(services: self)
    proactiveRuntimeStorage = runtime
    return runtime
  }

  /// Starts the 60-second watcher loop and the sleep/wake hooks. The app opts in after
  /// `start()`; tests and the command line never poll unless they ask to.
  public func startProactiveBackground(interval: Duration = .seconds(60)) {
    proactive.startBackground(interval: interval)
  }

  /// Pushes an ambient event directly into the workspace's Proactive Engine.
  public func emitProactiveAmbientEvent(_ event: AmbientProactiveEvent) async {
    await proactive.emitAmbientEvent(event)
  }

  func stopProactiveBackground() {
    proactiveRuntimeStorage?.stopBackground()
  }

  /// What Auto-Tap may watch: projects with folders, Home cards with numbers, connections.
  func proactiveAutoTapInventory(reader: any ProactiveConnectorReader) async
    -> ProactiveAutoTapInventory
  {
    let projects = conversationProjects.projects
      .filter { !$0.sourceFolders.isEmpty }
      .map {
        ProactiveAutoTapInventory.Project(id: $0.id, name: $0.name, folders: $0.sourceFolders)
      }
    let cards = homeCards.cards
      .filter { card in card.rows.contains { $0.number != nil } }
      .map { ProactiveAutoTapInventory.HomeCardRef(id: $0.id, title: $0.title) }
    let connectors = await reader.connectors()
    return ProactiveAutoTapInventory(projects: projects, connectors: connectors, homeCards: cards)
  }

  /// Hands one urgent suggestion to `notify.user` as Otto itself, so it reaches Telegram and a
  /// Mac notification when they are available and Home otherwise.
  func deliverProactivePush(_ push: ProactivePush) async -> Bool {
    let title = String(("Otto noticed: " + push.title).prefix(NotifyUserTool.maxTitleLength))
    let body = String(push.body.prefix(NotifyUserTool.maxBodyLength))
    let output = await notifyUser(
      NotifyUserInput(title: title, body: body.isEmpty ? push.title : body, urgency: .urgent),
      context: ToolContext(actorID: "otto-proactive", scopes: [.agentRead], source: .system))
    return !output.delivered.isEmpty
  }
}
