import CryptoKit
import Foundation
import OttoModels

// Tier-1 watchers: deterministic diffs that cost no model calls. A poll that finds nothing new
// emits zero signals and wakes zero agents; only a changed condition reaches `onSignals`.

// MARK: - Watcher store

/// Watchers and their per-poll memory, persisted to `.otto/proactive/watchers.json`.
public actor ProactiveWatcherStore {
  private struct State: Codable {
    var schemaVersion = 1
    var watchers: [ProactiveWatcher] = []
  }

  public enum StoreError: Error, LocalizedError, Equatable {
    case emptyName, tooMany, unknownWatcher
    /// Auto-Tap already made a watcher for this source.
    case duplicateSource
    case unavailable(String)
    public var errorDescription: String? {
      switch self {
      case .emptyName: "Give the watcher a name."
      case .tooMany: "Otto keeps at most \(ProactiveWatcherStore.maximumWatchers) watchers."
      case .unknownWatcher: "That watcher no longer exists."
      case .duplicateSource: "Otto already watches that source."
      case .unavailable(let reason): "Watchers could not be saved: \(reason)"
      }
    }
  }

  public static let maximumWatchers = 50
  private var state = State()
  public private(set) var persistenceError: String?
  private let fileURL: URL
  /// Open `beginBatch` calls. While one is open, check results stay in memory and are
  /// written once, when the last batch ends.
  private var batchDepth = 0
  /// Check results not yet on disk.
  public private(set) var hasUnsavedChanges = false
  /// Times `watchers.json` was written (tests).
  public private(set) var saveCount = 0

  public init(workspacePath: String) {
    fileURL = URL(fileURLWithPath: workspacePath).appending(path: ".otto/proactive/watchers.json")
    // A damaged file is set aside and the last good copy used; Proactive never stays off.
    if let saved = WorkspaceJSONFile.loadRecovering(
      State.self, from: fileURL, fileManager: .default)
    {
      state = saved
    }
  }

  public var watchers: [ProactiveWatcher] { state.watchers }

  public func watcher(id: UUID) -> ProactiveWatcher? { state.watchers.first { $0.id == id } }

  @discardableResult
  public func add(_ watcher: ProactiveWatcher) throws -> ProactiveWatcher {
    var candidate = watcher
    candidate.name = String(watcher.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
    guard !candidate.name.isEmpty else { throw StoreError.emptyName }
    guard state.watchers.count < Self.maximumWatchers else { throw StoreError.tooMany }
    // Checked inside the actor so two concurrent Auto-Tap passes cannot both add one.
    if let key = candidate.config.sourceKey,
      state.watchers.contains(where: { $0.config.sourceKey == key })
    {
      throw StoreError.duplicateSource
    }
    var next = state
    next.watchers.append(candidate)
    try persist(next)
    return candidate
  }

  @discardableResult
  public func update(id: UUID, _ change: @Sendable (inout ProactiveWatcher) -> Void) throws
    -> ProactiveWatcher
  {
    guard let index = state.watchers.firstIndex(where: { $0.id == id }) else {
      throw StoreError.unknownWatcher
    }
    var next = state
    change(&next.watchers[index])
    next.watchers[index].id = id
    try persist(next)
    return next.watchers[index]
  }

  public func remove(id: UUID) throws {
    var next = state
    next.watchers.removeAll { $0.id == id }
    try persist(next)
  }

  /// Records what one check found. Inside a batch it changes memory only (the batch's end
  /// writes it); outside one it is saved at once, like `update`.
  @discardableResult
  public func recordCheck(id: UUID, _ change: @Sendable (inout ProactiveWatcher) -> Void) throws
    -> ProactiveWatcher
  {
    guard batchDepth > 0 else { return try update(id: id, change) }
    guard let index = state.watchers.firstIndex(where: { $0.id == id }) else {
      throw StoreError.unknownWatcher
    }
    change(&state.watchers[index])
    state.watchers[index].id = id
    hasUnsavedChanges = true
    return state.watchers[index]
  }

  /// Starts a batch: one cycle's check results are written together when it ends, so 50
  /// watchers cost one write (plus its `.bak`) per cycle instead of 50.
  public func beginBatch() { batchDepth += 1 }

  /// Ends a batch, writing everything it recorded once the last open batch ends. Always
  /// called, including after a deadline or cancellation cut the cycle short.
  public func endBatch() {
    batchDepth = max(0, batchDepth - 1)
    if batchDepth == 0 { flush() }
  }

  /// Writes check results still in memory. A failed write is kept for the next try.
  public func flush() {
    guard hasUnsavedChanges else { return }
    do {
      try WorkspaceJSONFile.saveKeepingBackup(state, to: fileURL, fileManager: .default)
      saveCount += 1
      hasUnsavedChanges = false
      persistenceError = nil
    } catch {
      persistenceError = error.localizedDescription
    }
  }

  private func persist(_ next: State) throws {
    do {
      try WorkspaceJSONFile.saveKeepingBackup(next, to: fileURL, fileManager: .default)
      saveCount += 1
      state = next
      // `next` was built on top of any batched results, so they are on disk now too.
      hasUnsavedChanges = false
      persistenceError = nil
    } catch {
      persistenceError = error.localizedDescription
      throw StoreError.unavailable(error.localizedDescription)
    }
  }
}

// MARK: - Checker contract

public struct ProactiveCheckResult: Sendable, Equatable {
  /// Every condition true right now. The engine raises only the ones that are new.
  public var signals: [ProactiveSignal]
  /// What the checker wants back on the next poll.
  public var checkpoint: [String: String]

  public init(signals: [ProactiveSignal] = [], checkpoint: [String: String] = [:]) {
    self.signals = signals
    self.checkpoint = checkpoint
  }
}

public protocol ProactiveWatcherChecker: Sendable {
  var kind: ProactiveWatcherKind { get }
  func check(_ watcher: ProactiveWatcher, now: Date) async throws -> ProactiveCheckResult
}

public struct ProactiveCheckError: Error, LocalizedError, Equatable {
  public var message: String
  public init(_ message: String) { self.message = message }
  public var errorDescription: String? { message }
}

// MARK: - Command runner

public struct ProactiveCommandResult: Sendable, Equatable {
  public var exitCode: Int32
  public var stdout: String
  public var stderr: String
  public init(exitCode: Int32, stdout: String, stderr: String = "") {
    self.exitCode = exitCode
    self.stdout = stdout
    self.stderr = stderr
  }
}

/// Runs a command without a shell. Injected so checkers can be tested with canned output.
public protocol ProactiveCommandRunning: Sendable {
  func run(_ arguments: [String], currentDirectory: String?, timeout: TimeInterval) async throws
    -> ProactiveCommandResult
}

/// `/usr/bin/env <arguments>` with prompts disabled, Homebrew on PATH and a hard timeout.
public struct ProcessCommandRunner: ProactiveCommandRunning {
  public init() {}

  private final class Box: @unchecked Sendable {
    let lock = NSLock()
    let process = Process()
    var stderr = Data()
    var timedOut = false
    var cancelled = false

    /// Cancelled (a "Check now" deadline): stop the command now rather than at its timeout.
    func cancel() {
      lock.lock()
      cancelled = true
      lock.unlock()
      if process.isRunning { process.terminate() }
    }
  }

  public func run(_ arguments: [String], currentDirectory: String?, timeout: TimeInterval)
    async throws -> ProactiveCommandResult
  {
    let box = Box()
    return try await withTaskCancellationHandler {
      try await run(arguments, currentDirectory: currentDirectory, timeout: timeout, box: box)
    } onCancel: {
      box.cancel()
    }
  }

  private func run(
    _ arguments: [String], currentDirectory: String?, timeout: TimeInterval, box: Box
  ) async throws -> ProactiveCommandResult {
    try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global(qos: .utility).async {
        let process = box.process
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        if let currentDirectory {
          process.currentDirectoryURL = URL(fileURLWithPath: currentDirectory)
        }
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] =
          "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
          + (environment["PATH"].map { ":" + $0 } ?? "")
        environment["GH_PROMPT_DISABLED"] = "1"
        environment["GH_NO_UPDATE_NOTIFIER"] = "1"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        do {
          box.lock.lock()
          let cancelledEarly = box.cancelled
          box.lock.unlock()
          if cancelledEarly { throw CancellationError() }
          try process.run()
        } catch {
          continuation.resume(throwing: error)
          return
        }
        // Cancelled between the check above and the launch: stop it now.
        box.lock.lock()
        let cancelledDuringLaunch = box.cancelled
        box.lock.unlock()
        if cancelledDuringLaunch, process.isRunning { process.terminate() }
        let deadline = DispatchWorkItem {
          box.lock.lock()
          box.timedOut = true
          box.lock.unlock()
          if box.process.isRunning { box.process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        let readErrors = DispatchGroup()
        readErrors.enter()
        DispatchQueue.global(qos: .utility).async {
          let data = errors.fileHandleForReading.readDataToEndOfFile()
          box.lock.lock()
          box.stderr = data
          box.lock.unlock()
          readErrors.leave()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        readErrors.wait()
        process.waitUntilExit()
        deadline.cancel()
        box.lock.lock()
        let timedOut = box.timedOut
        let cancelled = box.cancelled
        let stderr = box.stderr
        box.lock.unlock()
        if cancelled {
          continuation.resume(throwing: CancellationError())
          return
        }
        if timedOut {
          continuation.resume(
            throwing: ProactiveCheckError("\(arguments.first ?? "Command") timed out"))
          return
        }
        continuation.resume(
          returning: ProactiveCommandResult(
            exitCode: process.terminationStatus, stdout: String(decoding: data, as: UTF8.self),
            stderr: String(decoding: stderr, as: UTF8.self)))
      }
    }
  }
}

// MARK: - GitHub

/// New open issues and pull requests since the last poll, read with `gh`. The first poll only
/// records where things stand so an existing backlog does not flood the user.
public struct GitHubRepoWatcherChecker: ProactiveWatcherChecker {
  public let kind = ProactiveWatcherKind.githubRepo
  private let runner: any ProactiveCommandRunning
  private let timeout: TimeInterval
  public static let maxSignalsPerPoll = 5

  public init(
    runner: any ProactiveCommandRunning = ProcessCommandRunner(), timeout: TimeInterval = 20
  ) {
    self.runner = runner
    self.timeout = timeout
  }

  struct Item: Decodable, Equatable {
    var number: Int
    var title: String
    var url: String?
  }

  public static func isValidRepository(_ slug: String) -> Bool {
    slug.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9_.-]+$"#, options: .regularExpression)
      != nil
  }

  public func check(_ watcher: ProactiveWatcher, now: Date) async throws -> ProactiveCheckResult {
    guard let repo = watcher.config.target?.trimmingCharacters(in: .whitespaces),
      Self.isValidRepository(repo)
    else { throw ProactiveCheckError("Set the repository as owner/name.") }
    var checkpoint = watcher.checkpoint
    var signals: [ProactiveSignal] = []
    for (noun, command) in [("issue", "issue"), ("pull request", "pr")] {
      let items = try await list(command, repo: repo)
      let key = "max.\(command)"
      let highest = items.map(\.number).max()
      guard let seen = checkpoint[key].flatMap(Int.init) else {
        checkpoint[key] = String(highest ?? 0)
        continue
      }
      let fresh = items.filter { $0.number > seen }.sorted { $0.number < $1.number }
      checkpoint[key] = String(max(seen, highest ?? seen))
      for item in fresh.suffix(Self.maxSignalsPerPoll) {
        signals.append(
          ProactiveSignal(
            watcherID: watcher.id, kind: kind, title: "New \(noun) on \(repo): \(item.title)",
            summary: "#\(item.number) was opened on \(repo) since Otto last looked.",
            fingerprint: "github:\(repo.lowercased()):\(command):\(item.number)", detectedAt: now,
            metadata: ["source": "GitHub · \(repo)", "number": String(item.number)],
            url: item.url))
      }
    }
    return ProactiveCheckResult(signals: signals, checkpoint: checkpoint)
  }

  private func list(_ command: String, repo: String) async throws -> [Item] {
    let result = try await runner.run(
      [
        "gh", command, "list", "--repo", repo, "--state", "open", "--limit", "30", "--json",
        "number,title,url",
      ], currentDirectory: nil, timeout: timeout)
    guard result.exitCode == 0 else {
      let reason = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
      throw ProactiveCheckError(
        "gh \(command) list failed: \(reason.isEmpty ? "exit \(result.exitCode)" : String(reason.prefix(200)))"
      )
    }
    do {
      return try JSONDecoder().decode([Item].self, from: Data(result.stdout.utf8))
    } catch {
      throw ProactiveCheckError("gh returned output Otto could not read.")
    }
  }
}

// MARK: - Git workspace

/// Uncommitted files or unpushed commits past a threshold in a local checkout. Each condition
/// is raised once while it holds and can be raised again after it clears.
public struct GitWorkspaceWatcherChecker: ProactiveWatcherChecker {
  public let kind = ProactiveWatcherKind.gitWorkspace
  private let runner: any ProactiveCommandRunning
  private let timeout: TimeInterval
  public static let defaultDirtyFileThreshold = 15
  public static let defaultUnpushedCommitThreshold = 1

  public init(
    runner: any ProactiveCommandRunning = ProcessCommandRunner(), timeout: TimeInterval = 15
  ) {
    self.runner = runner
    self.timeout = timeout
  }

  public func check(_ watcher: ProactiveWatcher, now: Date) async throws -> ProactiveCheckResult {
    guard let raw = watcher.config.target, !raw.trimmingCharacters(in: .whitespaces).isEmpty else {
      throw ProactiveCheckError("Set the folder to watch.")
    }
    let path = (raw.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
    let status = try await runner.run(
      ["git", "--no-optional-locks", "-C", path, "status", "--porcelain"], currentDirectory: nil,
      timeout: timeout)
    guard status.exitCode == 0 else {
      throw ProactiveCheckError("\(path) is not a Git checkout Otto can read.")
    }
    let dirty = status.stdout.split(whereSeparator: \.isNewline).count
    let ahead = try await runner.run(
      ["git", "-C", path, "rev-list", "--count", "@{upstream}..HEAD"], currentDirectory: nil,
      timeout: timeout)
    // No upstream means nothing to push to; that is not an error worth reporting.
    let unpushed =
      ahead.exitCode == 0
      ? Int(ahead.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 : 0

    let name = URL(fileURLWithPath: path).lastPathComponent
    let dirtyLimit = max(watcher.config.dirtyFileThreshold ?? Self.defaultDirtyFileThreshold, 1)
    let unpushedLimit = max(
      watcher.config.unpushedCommitThreshold ?? Self.defaultUnpushedCommitThreshold, 1)
    let metadata = [
      "source": "Git · \(name)", "path": path, "dirtyFiles": String(dirty),
      "unpushedCommits": String(unpushed),
    ]
    var signals: [ProactiveSignal] = []
    if dirty >= dirtyLimit {
      var detail = metadata
      detail[ProactiveSignal.promptKey] =
        "Review the \(dirty) uncommitted files in \(path) and suggest how to commit them in logical pieces. Do not commit anything."
      signals.append(
        ProactiveSignal(
          watcherID: watcher.id, kind: kind, title: "\(dirty) uncommitted files in \(name)",
          summary: "Work in \(path) has not been committed yet.",
          fingerprint: "git:\(path):dirty", detectedAt: now, metadata: detail))
    }
    if unpushed >= unpushedLimit {
      var detail = metadata
      detail[ProactiveSignal.promptKey] =
        "Summarise the \(unpushed) unpushed commits in \(path) and say whether they look ready to push. Do not push."
      signals.append(
        ProactiveSignal(
          watcherID: watcher.id, kind: kind,
          title: "\(unpushed) unpushed commit\(unpushed == 1 ? "" : "s") in \(name)",
          summary: "\(path) is ahead of its upstream branch.",
          fingerprint: "git:\(path):unpushed", detectedAt: now, metadata: detail))
    }
    return ProactiveCheckResult(signals: signals, checkpoint: watcher.checkpoint)
  }
}

// MARK: - Home card metrics

/// A Home card's numbers moving by at least `thresholdPercent` (20% by default) between polls,
/// or the card not being updated for `staleAfterHours` (48 by default).
public struct HomeCardDeltaWatcherChecker: ProactiveWatcherChecker {
  public typealias CardProvider = @Sendable (String) async -> HomeCard?
  public let kind = ProactiveWatcherKind.homeCardDelta
  private let card: CardProvider
  public static let defaultThresholdPercent = 20.0
  public static let defaultStaleAfterHours = 48.0

  public init(card: @escaping CardProvider) { self.card = card }

  public func check(_ watcher: ProactiveWatcher, now: Date) async throws -> ProactiveCheckResult {
    guard let reference = watcher.config.target, !reference.isEmpty else {
      throw ProactiveCheckError("Set the Home card to watch.")
    }
    guard let card = await card(reference) else {
      throw ProactiveCheckError("The Home card \(reference) no longer exists.")
    }
    let threshold = max(watcher.config.thresholdPercent ?? Self.defaultThresholdPercent, 0.1)
    var checkpoint: [String: String] = [:]
    var signals: [ProactiveSignal] = []
    let source = "Home · \(card.title)"
    for row in card.rows {
      guard let value = row.number else { continue }
      let key = "metric.\(row.id)"
      checkpoint[key] = String(value)
      guard let previous = watcher.checkpoint[key].flatMap(Double.init), previous != value
      else { continue }
      let change: Double =
        previous == 0 ? (value > 0 ? 100 : -100) : (value - previous) / abs(previous) * 100
      guard abs(change) >= threshold else { continue }
      let direction = change < 0 ? "dropped" : "rose"
      let percent = String(format: "%.0f%%", abs(change))
      signals.append(
        ProactiveSignal(
          watcherID: watcher.id, kind: kind,
          title: "\(row.label) \(direction) \(percent) on \(card.title)",
          summary:
            "\(row.label) went from \(Self.format(previous)) to \(row.value ?? Self.format(value)).",
          urgency: change <= -50 ? .urgent : .normal,
          fingerprint: "home:\(card.id):\(row.id):\(value)", detectedAt: now,
          metadata: [
            "source": source, "card": card.title, "metric": row.label,
            "previous": Self.format(previous), "current": Self.format(value),
            "changePercent": String(format: "%.1f", change),
            ProactiveSignal.promptKey:
              "\(row.label) on the \(card.title) Home card \(direction) \(percent). Find out why and summarise what, if anything, I should do.",
          ], url: row.url))
    }
    let staleHours = watcher.config.staleAfterHours ?? Self.defaultStaleAfterHours
    if staleHours > 0, now.timeIntervalSince(card.updatedAt) > staleHours * 3600 {
      let updated = ISO8601DateFormatter().string(from: card.updatedAt)
      signals.append(
        ProactiveSignal(
          watcherID: watcher.id, kind: kind, title: "\(card.title) has not updated in a while",
          summary: "The card was last updated \(updated), over \(Int(staleHours)) hours ago.",
          fingerprint: "home:\(card.id):stale:\(updated)", detectedAt: now,
          metadata: [
            "source": source, "card": card.title,
            ProactiveSignal.promptKey:
              "The \(card.title) Home card has gone stale. Check the automation that keeps it fresh and refresh it.",
          ]))
    }
    return ProactiveCheckResult(signals: signals, checkpoint: checkpoint)
  }

  private static func format(_ value: Double) -> String {
    value.rounded() == value ? String(Int(value)) : String(format: "%.2f", value)
  }
}

// MARK: - Mac wake

/// Offers a "Welcome back" catch-up after the user has been away (asleep or idle) for at least
/// `minAwayMinutes` (30 by default). It never polls: the app records wakes as they happen.
public actor MacWakeWatcherChecker: ProactiveWatcherChecker {
  public nonisolated let kind = ProactiveWatcherKind.macWake
  public static let defaultMinAwayMinutes = 30.0

  public struct Return: Sendable, Equatable {
    public var awaySince: Date
    public var returnedAt: Date
  }

  public private(set) var lastReturn: Return?

  public init() {}

  public func record(awaySince: Date, returnedAt: Date) {
    guard returnedAt > awaySince else { return }
    lastReturn = Return(awaySince: awaySince, returnedAt: returnedAt)
  }

  public func check(_ watcher: ProactiveWatcher, now: Date) async throws -> ProactiveCheckResult {
    guard let lastReturn else { return ProactiveCheckResult(checkpoint: watcher.checkpoint) }
    let minimum = max(watcher.config.minAwayMinutes ?? Self.defaultMinAwayMinutes, 1)
    let minutes = lastReturn.returnedAt.timeIntervalSince(lastReturn.awaySince) / 60
    // A catch-up is only worth offering soon after the return.
    guard minutes >= minimum, now.timeIntervalSince(lastReturn.returnedAt) < 15 * 60 else {
      return ProactiveCheckResult(checkpoint: watcher.checkpoint)
    }
    let away = minutes >= 120 ? "\(Int(minutes / 60)) hours" : "\(Int(minutes)) minutes"
    let signal = ProactiveSignal(
      watcherID: watcher.id, kind: kind, title: "Welcome back",
      summary: "You were away for \(away). Otto can catch you up on what changed.",
      urgency: .low,
      fingerprint: "wake:\(Int(lastReturn.returnedAt.timeIntervalSince1970))", detectedAt: now,
      metadata: [
        "source": "Otto", "awayMinutes": String(Int(minutes)),
        ProactiveSignal.promptKey:
          "I have been away for \(away). Catch me up: what finished, what failed and what needs me now.",
      ])
    return ProactiveCheckResult(signals: [signal], checkpoint: watcher.checkpoint)
  }
}

// MARK: - Engine

/// What one pass over the watchers did: the new signals, how many watchers actually ran and
/// how many of those failed (each failure is also recorded on its watcher).
public struct ProactiveWatcherRunSummary: Sendable, Equatable {
  public var signals: [ProactiveSignal]
  public var checkedCount: Int
  public var failedCount: Int
  /// False when Proactive was switched off or snoozed, so nothing ran.
  public var active: Bool
  /// Due watchers the pass did not finish: still running when the deadline passed (they were
  /// cancelled and wrote nothing) or never started. They are checked on a later pass.
  public var skippedCount: Int
  /// The deadline passed (or the pass was cancelled) before every due watcher finished.
  public var timedOut: Bool

  public init(
    signals: [ProactiveSignal] = [], checkedCount: Int = 0, failedCount: Int = 0,
    active: Bool = true, skippedCount: Int = 0, timedOut: Bool = false
  ) {
    self.signals = signals
    self.checkedCount = checkedCount
    self.failedCount = failedCount
    self.active = active
    self.skippedCount = skippedCount
    self.timedOut = timedOut
  }
}

public actor ProactiveWatcherEngine {
  public typealias SignalHandler = @Sendable ([ProactiveSignal]) async -> Void
  /// Whether watchers may run at all right now (the global switch and snooze).
  public typealias ActivityGate = @Sendable (Date) async -> Bool

  public let store: ProactiveWatcherStore
  private var checkers: [ProactiveWatcherKind: any ProactiveWatcherChecker] = [:]
  private var onSignals: SignalHandler?
  private var activityGate: ActivityGate?
  private var running: Set<UUID> = []

  public init(
    store: ProactiveWatcherStore, checkers: [any ProactiveWatcherChecker],
    onSignals: SignalHandler? = nil, activityGate: ActivityGate? = nil
  ) {
    self.store = store
    for checker in checkers { self.checkers[checker.kind] = checker }
    self.onSignals = onSignals
    self.activityGate = activityGate
  }

  public func setActivityGate(_ gate: ActivityGate?) { activityGate = gate }

  /// False while Proactive is switched off or snoozed.
  public func isActive(at now: Date) async -> Bool {
    guard let activityGate else { return true }
    return await activityGate(now)
  }

  public func setSignalHandler(_ handler: SignalHandler?) { onSignals = handler }

  public func supports(_ kind: ProactiveWatcherKind) -> Bool { checkers[kind] != nil }

  /// Checks every enabled watcher whose interval has passed. Wake watchers are event-driven
  /// and only run from `recordReturn`.
  @discardableResult
  public func runDueWatchers(now: Date = .now) async -> [ProactiveSignal] {
    await runWatchersDetailed(now: now).signals
  }

  /// Checks enabled watchers and reports how many ran, failed and were cut short. Scheduled
  /// passes check only due watchers (interval, backoff and `options` respected); `forceAll`
  /// checks every enabled watcher now, as "Check now" does. Wake watchers never run here.
  ///
  /// With a `deadline`, the pass returns once it passes even if some sources hang: those are
  /// cancelled (an MCP server is killed with its whole process group), record nothing and
  /// count as skipped. Check results are written to `watchers.json` once, at the end.
  @discardableResult
  public func runWatchersDetailed(
    now: Date = .now, forceAll: Bool = false, options: ProactiveSchedulingOptions = .exact,
    deadline: Duration? = nil
  ) async -> ProactiveWatcherRunSummary {
    guard await isActive(at: now) else { return ProactiveWatcherRunSummary(active: false) }
    // `forceAll` ignores the interval and the error backoff alike: a person pressing "Check
    // now" retries a failing source at once.
    let enabled = await store.watchers.filter { watcher in
      watcher.kind != .macWake && watcher.enabled && checkers[watcher.kind] != nil
    }
    let due = forceAll ? enabled : options.select(enabled, at: now)
    guard !due.isEmpty else { return ProactiveWatcherRunSummary() }
    // A few at a time, so one slow or hanging source cannot hold up the healthy ones. Results
    // are kept in watcher order so a cycle's signals read the same however reads interleave.
    let ids = due.map(\.id)
    let collector = OutcomeCollector(count: ids.count)
    let limit = Self.maxConcurrentChecks
    await store.beginBatch()
    let work = Task {
      await withTaskGroup(of: (Int, CheckOutcome?).self) { group in
        var next = 0
        func launch() {
          guard next < ids.count, !Task.isCancelled else { return }
          let index = next
          let id = ids[index]
          next += 1
          group.addTask {
            (index, try? await self.checkWatcher(id: id, now: now, slot: (collector, index)))
          }
        }
        for _ in 0..<min(limit, ids.count) { launch() }
        while let (index, outcome) = await group.next() {
          _ = collector.claim(index, outcome ?? CheckOutcome(failed: true))
          launch()
        }
      }
    }
    let finished = await ProactiveDeadline.wait(for: work, deadline: deadline)
    if !finished { work.cancel() }
    await store.endBatch()
    var summary = ProactiveWatcherRunSummary(timedOut: !finished)
    // Closing first means a check still in flight can no longer write a baseline whose
    // signals this summary would miss: it finds the slot closed and records nothing.
    for outcome in collector.close() {
      guard let outcome, !outcome.cancelled else {
        summary.skippedCount += 1
        continue
      }
      guard outcome.ran else { continue }
      summary.checkedCount += 1
      if outcome.failed { summary.failedCount += 1 }
      summary.signals += outcome.signals
    }
    return summary
  }

  /// One slot per due watcher. A check claims its slot before it records anything, and the
  /// pass closes the collector before it reads it, so every recorded baseline's signals are
  /// in the summary and nothing is recorded after it was read.
  final class OutcomeCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var outcomes: [CheckOutcome?]
    private var closed = false
    init(count: Int) { outcomes = Array(repeating: nil, count: count) }

    /// Fills an empty slot. False when the pass already returned or the slot is taken.
    func claim(_ index: Int, _ outcome: CheckOutcome) -> Bool {
      lock.withLock {
        guard !closed, outcomes[index] == nil else { return false }
        outcomes[index] = outcome
        return true
      }
    }

    func close() -> [CheckOutcome?] {
      lock.withLock {
        closed = true
        return outcomes
      }
    }
  }

  /// Watchers read at once during one pass.
  public static let maxConcurrentChecks = 4

  /// Checks one watcher now and returns only the signals that are new since its last check.
  /// A failing check is recorded on the watcher (and backs it off) rather than thrown.
  @discardableResult
  public func runWatcher(id: UUID, now: Date = .now) async throws -> [ProactiveSignal] {
    try await checkWatcher(id: id, now: now).signals
  }

  struct CheckOutcome: Sendable {
    var signals: [ProactiveSignal] = []
    /// False when the watcher was already being checked, so this call did nothing.
    var ran = true
    var failed = false
    /// Cut short by a deadline or cancellation: nothing was recorded.
    var cancelled = false
  }

  private func checkWatcher(
    id: UUID, now: Date, slot: (OutcomeCollector, Int)? = nil
  ) async throws -> CheckOutcome {
    guard let watcher = await store.watcher(id: id) else {
      throw ProactiveWatcherStore.StoreError.unknownWatcher
    }
    guard let checker = checkers[watcher.kind] else {
      throw ProactiveCheckError("Otto cannot watch \(watcher.kind.rawValue) yet.")
    }
    guard !running.contains(id) else { return CheckOutcome(ran: false) }
    running.insert(id)
    defer { running.remove(id) }

    let result: ProactiveCheckResult
    do {
      result = try await checker.check(watcher, now: now)
    } catch {
      // A read cut short by a deadline says nothing about the source: no error, no backoff.
      if Task.isCancelled { return CheckOutcome(ran: false, cancelled: true) }
      let failure = CheckOutcome(failed: true)
      if let (collector, index) = slot, !collector.claim(index, failure) {
        return CheckOutcome(ran: false, cancelled: true)
      }
      let message = error.localizedDescription
      try await store.recordCheck(id: id) {
        $0.lastCheckedAt = now
        $0.lastError = message
        $0.consecutiveErrors += 1
      }
      return failure
    }

    // A read can take seconds. If the person turned this source (or Proactive) off, snoozed
    // it, or the watcher was removed while it was in flight, the answer is thrown away: no
    // signals and no new baseline, exactly as if the read had never happened.
    guard let latest = await store.watcher(id: id), latest.enabled, await isActive(at: now) else {
      return CheckOutcome(ran: false)
    }
    // Finished just as the deadline passed: treated like a read that never completed.
    if Task.isCancelled { return CheckOutcome(ran: false, cancelled: true) }

    var seen = Set<String>()
    let current = result.signals.filter { seen.insert($0.fingerprint).inserted }
    let previous = Set(watcher.activeFingerprints)
    let fresh = current.filter { !previous.contains($0.fingerprint) }.map { signal in
      var stamped = signal
      stamped.metadata["watcher"] = watcher.name
      stamped.projectID = stamped.projectID ?? watcher.projectID
      stamped.projectName = stamped.projectName ?? watcher.projectName
      stamped.sourceConnector = stamped.sourceConnector ?? watcher.sourceConnector
      return stamped
    }
    let fingerprints = current.map(\.fingerprint)
    let digest = Self.digest(fingerprints)
    let checkpoint = result.checkpoint
    let outcome = CheckOutcome(signals: fresh)
    if let (collector, index) = slot, !collector.claim(index, outcome) {
      return CheckOutcome(ran: false, cancelled: true)
    }
    try await store.recordCheck(id: id) {
      $0.lastCheckedAt = now
      $0.lastError = nil
      $0.consecutiveErrors = 0
      $0.activeFingerprints = fingerprints
      $0.lastSignalFingerprint = digest
      $0.checkpoint = checkpoint
    }
    if !fresh.isEmpty, let onSignals { await onSignals(fresh) }
    return outcome
  }

  /// Records the user coming back (Mac wake or return from idle) and runs wake watchers now.
  @discardableResult
  public func recordReturn(awaySince: Date, returnedAt: Date = .now) async -> [ProactiveSignal] {
    guard let wake = checkers[.macWake] as? MacWakeWatcherChecker,
      await isActive(at: returnedAt)
    else { return [] }
    await wake.record(awaySince: awaySince, returnedAt: returnedAt)
    var raised: [ProactiveSignal] = []
    for watcher in await store.watchers where watcher.kind == .macWake && watcher.enabled {
      raised += (try? await runWatcher(id: watcher.id, now: returnedAt)) ?? []
    }
    return raised
  }

  static func digest(_ fingerprints: [String]) -> String? {
    guard !fingerprints.isEmpty else { return nil }
    let hash = SHA256.hash(data: Data(fingerprints.sorted().joined(separator: "\n").utf8))
    return hash.prefix(12).map { String(format: "%02x", $0) }.joined()
  }
}
