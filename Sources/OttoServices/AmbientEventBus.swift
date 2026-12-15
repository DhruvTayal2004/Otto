import Darwin
import Foundation
import OttoModels

/// An ambient event pushed into the Proactive Engine without waiting for a polling interval.
public enum AmbientProactiveEvent: Sendable, Equatable {
  /// A local Git repository's `HEAD` or `logs/HEAD` changed (commit, checkout, rebase, merge).
  case gitCommitOrBranchChange(repoPath: String, changedPath: String)
  /// A webhook arrived via `RoutineEngine` or an external integration.
  case webhookReceived(slug: String, summary: String, payloadDigest: String? = nil)
  /// A Slack, Discord, or other messaging channel event pushed into Proactive.
  case messagingActivity(channel: String, source: String, summary: String, author: String? = nil)
  /// An agent finished a run, allowing Proactive to react immediately.
  case agentRunCompleted(nodeID: UUID, agentName: String?, summary: String, projectID: UUID? = nil)
  /// A calendar meeting boundary (upcoming T-15m or just-ended T+5m).
  case calendarBoundary(connectorID: String, eventID: String, title: String, isStartingSoon: Bool)
  /// Generic ambient signal pushed by any subsystem.
  case custom(
    source: String,
    title: String,
    summary: String,
    urgency: ProactiveUrgency = .normal,
    fingerprint: String,
    projectID: UUID? = nil
  )
}

/// Lightweight actor event bus with:
/// 1. Debounced `DispatchSourceFileSystemObject` watchers on local Git repositories
///    (`.git/HEAD` and `.git/logs/HEAD`, supporting git worktrees) so commits and branch switches
///    trigger `ProactiveRuntime` immediately instead of waiting for 60s polling.
/// 2. A clean `emit(_:)` entry point so webhooks, Slack/Discord listeners, and agent completions
///    push directly into Proactive.
public actor AmbientEventBus {
  public typealias EventHandler = @Sendable (AmbientProactiveEvent) async -> Void

  private final class FileWatcherHandle: @unchecked Sendable {
    let path: String
    let source: any DispatchSourceFileSystemObject

    init?(path: String, queue: DispatchQueue, onChange: @escaping @Sendable (Bool) -> Void) {
      let fd = open(path, O_EVTONLY)
      guard fd >= 0 else { return nil }
      self.path = path
      let mask: DispatchSource.FileSystemEvent = [.write, .extend, .attrib, .rename, .delete]
      let src = DispatchSource.makeFileSystemObjectSource(
        fileDescriptor: fd, eventMask: mask, queue: queue)
      self.source = src
      src.setEventHandler { [weak self] in
        guard let self else { return }
        let flags = self.source.data
        let needsRearm = flags.contains(.rename) || flags.contains(.delete)
        onChange(needsRearm)
      }
      src.setCancelHandler {
        close(fd)
      }
      src.resume()
    }

    func cancel() {
      source.cancel()
    }
  }

  private struct RepoWatch {
    var normalizedPath: String
    var handles: [FileWatcherHandle]
    var debounceTask: Task<Void, Never>?
  }

  private let queue = DispatchQueue(label: "otto.proactive.ambient-event-bus", qos: .utility)
  private let debounceInterval: Duration
  private var handler: EventHandler?
  private var repoWatches: [String: RepoWatch] = [:]
  public private(set) var emittedCount: Int = 0
  public private(set) var recentEvents: [AmbientProactiveEvent] = []

  public init(
    debounceInterval: Duration = .milliseconds(500),
    onEvent: EventHandler? = nil
  ) {
    self.debounceInterval = max(debounceInterval, .milliseconds(50))
    self.handler = onEvent
  }

  public func setHandler(_ handler: EventHandler?) {
    self.handler = handler
  }

  /// Pushes an ambient event directly into the Proactive pipeline.
  public func emit(_ event: AmbientProactiveEvent) async {
    emittedCount += 1
    recentEvents.append(event)
    if recentEvents.count > 100 {
      recentEvents.removeFirst(recentEvents.count - 100)
    }
    await handler?(event)
  }

  /// Currently watched Git repository paths.
  public var watchedRepositoryPaths: [String] {
    repoWatches.keys.sorted()
  }

  /// Starts watching `.git/HEAD` and `.git/logs/HEAD` for a local Git repository (or worktree).
  /// Idempotent per normalized path.
  @discardableResult
  public func watchGitRepository(at repoPath: String) -> Bool {
    let normalized = Self.normalizePath(repoPath)
    if repoWatches[normalized] != nil { return true }
    let handles = makeHandles(forNormalizedRepoPath: normalized)
    guard !handles.isEmpty else { return false }
    repoWatches[normalized] = RepoWatch(normalizedPath: normalized, handles: handles)
    return true
  }

  /// Stops watching a single Git repository.
  public func unwatchGitRepository(at repoPath: String) {
    let normalized = Self.normalizePath(repoPath)
    guard let existing = repoWatches.removeValue(forKey: normalized) else { return }
    existing.debounceTask?.cancel()
    for handle in existing.handles { handle.cancel() }
  }

  /// Reconciles the set of watched Git repositories to match `repoPaths`.
  public func syncWatchedGitRepositories(_ repoPaths: [String]) {
    let desired = Set(repoPaths.map(Self.normalizePath))
    for existing in Array(repoWatches.keys) where !desired.contains(existing) {
      unwatchGitRepository(at: existing)
    }
    for path in desired where repoWatches[path] == nil {
      _ = watchGitRepository(at: path)
    }
  }

  /// Stops all active file watchers and pending debounce tasks.
  public func stopAll() {
    for (_, watch) in repoWatches {
      watch.debounceTask?.cancel()
      for handle in watch.handles { handle.cancel() }
    }
    repoWatches.removeAll()
  }

  // MARK: - Internals

  private func makeHandles(forNormalizedRepoPath repoPath: String) -> [FileWatcherHandle] {
    guard let gitDir = Self.resolveGitDirectory(for: repoPath) else { return [] }
    let candidates = [
      gitDir.appending(path: "HEAD").path,
      gitDir.appending(path: "logs/HEAD").path,
      gitDir.path,
    ]
    var handles: [FileWatcherHandle] = []
    for candidate in candidates {
      if let handle = FileWatcherHandle(
        path: candidate, queue: queue,
        onChange: { [weak self] needsRearm in
          guard let self else { return }
          Task {
            await self.scheduleGitDebounce(
              repoPath: repoPath, changedPath: candidate, rearm: needsRearm)
          }
        })
      {
        handles.append(handle)
        // Prefer watching HEAD + logs/HEAD; only fall back to gitDir if neither file exists.
        if handles.count == 2 { break }
      }
    }
    return handles
  }

  private func scheduleGitDebounce(repoPath: String, changedPath: String, rearm: Bool) {
    guard var watch = repoWatches[repoPath] else { return }
    watch.debounceTask?.cancel()
    let delay = debounceInterval
    watch.debounceTask = Task { [weak self] in
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled, let self else { return }
      await self.fireGitChange(repoPath: repoPath, changedPath: changedPath, rearm: rearm)
    }
    repoWatches[repoPath] = watch
  }

  private func fireGitChange(repoPath: String, changedPath: String, rearm: Bool) async {
    guard var watch = repoWatches[repoPath] else { return }
    watch.debounceTask = nil
    if rearm {
      // Git updates HEAD atomically via lockfile rename; re-open FDs so future commits still fire.
      for handle in watch.handles { handle.cancel() }
      watch.handles = makeHandles(forNormalizedRepoPath: repoPath)
    }
    repoWatches[repoPath] = watch
    await emit(.gitCommitOrBranchChange(repoPath: repoPath, changedPath: changedPath))
  }

  static func normalizePath(_ raw: String) -> String {
    URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).standardizedFileURL.path
  }

  /// Resolves `.git` for both standard repositories (`.git/` directory) and worktrees
  /// (`.git` file containing `gitdir: <path>`).
  static func resolveGitDirectory(for repoPath: String) -> URL? {
    let repoURL = URL(fileURLWithPath: repoPath)
    let dotGit = repoURL.appending(path: ".git")
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) else {
      return nil
    }
    if isDirectory.boolValue { return dotGit }
    guard let content = try? String(contentsOf: dotGit, encoding: .utf8) else { return nil }
    let firstLine = content.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    guard firstLine.hasPrefix("gitdir:") else { return nil }
    let rawTarget = firstLine.dropFirst("gitdir:".count).trimmingCharacters(
      in: .whitespacesAndNewlines)
    guard !rawTarget.isEmpty else { return nil }
    if rawTarget.hasPrefix("/") {
      return URL(fileURLWithPath: rawTarget).standardizedFileURL
    }
    return repoURL.appending(path: rawTarget).standardizedFileURL
  }
}
