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

  public init(
    ranAt: Date, signals: Int = 0, suggestionsAdded: Int = 0, duplicates: Int = 0,
    suppressed: Int = 0, pushed: Int = 0, heldForQuietHours: Int = 0, merged: Int = 0,
    brainObservations: Int = 0
  ) {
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
  public private(set) var lastCycle: ProactiveCycleReport?
  public private(set) var awaySince: Date?
  private weak var services: ApplicationServices?
  private var observers: [NSObjectProtocol] = []

  init(services: ApplicationServices) {
    self.services = services
    let reader = ProactiveConnectorReaderBox(LiveProactiveConnectorReader(services: services))
    let git = ProactiveGitInspectorBox(CommandGitInspector())
    readerBox = reader
    gitBox = git
    policy = ProactivePolicyStore(workspacePath: services.defaultWorkspacePath)
    learning = ProactiveLearningLoop(workspacePath: services.defaultWorkspacePath)
    autoTap = ProactiveAutoTapService(
      watchers: services.proactiveWatchers, policy: policy, git: git)
    engine = services.makeProactiveWatcherEngine(connectorReader: reader)
    pushBridge = ProactivePushBridge(workspacePath: services.defaultWorkspacePath) {
      [weak services] push in
      await services?.deliverProactivePush(push) ?? false
    }
  }

  public var isBackgroundRunning: Bool { scheduler != nil }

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
    let inventory = await services.proactiveAutoTapInventory(reader: readerBox)
    let report = await autoTap.reconcile(inventory, now: clock())
    lastAutoTap = report
    return report
  }

  /// Turns watching of one source (a project, connector, repository, folder, Home card or
  /// "wake") on or off, persists it and applies it to existing watchers at once. Turning a
  /// source back on is the only way its watchers come back.
  @discardableResult
  public func setSourceWatching(_ key: String, watching: Bool) async throws
    -> ProactiveWatchPolicy
  {
    let updated = try await policy.update { $0.setWatching(key, watching) }
    guard let services else { return updated }
    for watcher in await services.proactiveWatchers.watchers
    where ProactiveSourceKey.keys(for: watcher).contains(key) {
      let enable = watching && updated.isWatching(ProactiveSourceKey.keys(for: watcher))
      if watcher.enabled != enable {
        _ = try? await services.proactiveWatchers.update(id: watcher.id) { $0.enabled = enable }
      }
    }
    if watching { await reconcileAutoTap() }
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
      await self?.runCycle()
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
    Task { [weak self] in
      await self?.reconcileAutoTap()
      await scheduler.start()
    }
  }

  func stopBackground() {
    if let scheduler { Task { await scheduler.stop() } }
    scheduler = nil
    reconcileTask?.cancel()
    reconcileTask = nil
    changeSubscriptions.removeAll()
    #if canImport(AppKit)
      let center = NSWorkspace.shared.notificationCenter
      for observer in observers { center.removeObserver(observer) }
    #endif
    observers.removeAll()
  }

  /// Checks every due watcher and turns what is new into suggestions (and urgent pushes).
  @discardableResult
  public func runCycle() async -> ProactiveCycleReport {
    let now = clock()
    let signals = await engine.runDueWatchers(now: now)
    let report = await process(signals, now: now)
    lastCycle = report
    return report
  }

  /// The Mac is going to sleep: remember when the person left.
  public func systemWillSleep(at date: Date? = nil) {
    awaySince = date ?? clock()
  }

  /// The Mac woke: offer a catch-up when the person was away long enough.
  @discardableResult
  public func systemDidWake(at date: Date? = nil) async -> ProactiveCycleReport? {
    let returnedAt = date ?? clock()
    guard let away = awaySince else { return nil }
    awaySince = nil
    let signals = await engine.recordReturn(awaySince: away, returnedAt: returnedAt)
    return await process(signals, now: returnedAt)
  }

  /// Signals → (learning gate) → project digests → suggestions → pushes and Brain pulse.
  func process(_ signals: [ProactiveSignal], now: Date) async -> ProactiveCycleReport {
    var report = ProactiveCycleReport(ranAt: now, signals: signals.count)
    guard let services, !signals.isEmpty else { return report }
    let store = services.proactiveSuggestions
    let projects = await services.proactiveProjectRefs()
    var kept: [ProactiveSignal] = []
    for signal in synthesizer.attribute(signals, projects: projects) {
      if await learning.shouldSuppress(signal) {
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
      guard
        var suggestion = await synthesizer.suggestion(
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
      // Only the new urgent signals can make a push; ones already pushed are deduplicated.
      let urgentKeys = group.signals.filter { $0.urgency == .urgent }.map(\.fingerprint)
      if added.urgency == .urgent {
        switch await offerPush(for: added, keys: urgentKeys, now: now) {
        case .pushed: report.pushed += 1
        case .quietHours: report.heldForQuietHours += 1
        default: break
        }
      }
      // Corroborated project activity (or anything from outside the Mac) goes to the Brain as
      // a proposed observation.
      if let projectID = group.projectID, let name = group.name,
        combined.count > 1 || group.signals.contains(where: \.isExternal),
        let brain = try? services.brainForProject(
          ConversationProjectContext(projectID: projectID, name: name))
      {
        if await learning.observe(
          projectID: projectID, projectName: name, signals: group.signals, approved: false,
          brain: brain, now: now) != nil
        {
          report.brainObservations += 1
        }
      }
    }
    return report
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
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main)
        { [weak self] _ in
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

  func stopProactiveBackground() {
    proactiveRuntimeStorage?.stopBackground()
  }

  /// What Auto-Tap may watch: projects with folders, Home cards with numbers, connections.
  func proactiveAutoTapInventory(reader: any ProactiveConnectorReader) async
    -> ProactiveAutoTapInventory
  {
    let projects = conversationProjects.projects
      .filter { !$0.sourceFolders.isEmpty }
      .map { ProactiveAutoTapInventory.Project(id: $0.id, name: $0.name, folders: $0.sourceFolders) }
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
